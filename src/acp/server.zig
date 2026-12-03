const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const testing_allocator = @import("../core/shared/testing_allocator.zig");
const managed_execution = @import("../core/execution/managed_execution.zig");
const config_runtime = @import("../core/config/config_runtime.zig");
const io_mod = @import("../core/shared/io.zig");
const host_target = @import("../core/hosts/target.zig");
const hooks_host = @import("../core/hooks_host/hooks_host.zig");
const runtime_user_hooks = @import("../core/agent/runtime/user_hooks.zig");
const runtime_lifecycle = @import("../core/agent/runtime/lifecycle.zig");
const sandbox_policy = if (host_target.is_wasm) struct {} else @import("../core/runner/runner.zig");
const runtime_profile = @import("../core/hosts/runtime_profile.zig");

/// Only hosts with `durable_sessions` enabled open an fx v2 session store.
/// Every wasm surface sets `.durable_sessions = false`, so v2 accepted-input
/// records and notices compile out of all wasm builds under that shared rule.
pub const has_v2_session_store = runtime_profile.host.durable_sessions;
const jsonrpc = @import("../protocol/jsonrpc.zig");
const transport = @import("transport.zig");
const frame_writer = @import("../protocol/libfx/writer.zig");
const session_info = @import("../protocol/libfx/session_info.zig");
const acp_types = @import("../protocol/acp/types.zig");
const fx_messages = @import("../protocol/libfx/fx_messages.zig");
const turn_sink = @import("../protocol/libfx/sink.zig");
const Need = turn_sink.Need;
const UserChunk = turn_sink.UserChunk;
const client_info = @import("../protocol/libfx/client_info.zig");
const sessions = @import("sessions.zig");
const leader_mod = @import("leader.zig");
const takeover_mod = @import("takeover.zig");
const prompt_handler = @import("prompt.zig");
const prompt_test_controls = @import("../protocol/libfx/prompt_test_controls.zig");
const startup_state = @import("../core/config/startup_state.zig");
const skill_loading = @import("../libfx/skills/skills.zig").skill_loading;
const settings_catalog = @import("../core/config/settings_catalog.zig");
const setting_change = @import("../core/config/setting_change.zig");
const compactor = @import("../libfx/compactor/compactor.zig");
const builtin_skills = @import("../builtins/skills.zig");
const builtin_tools = @import("../builtins/tools.zig");
const credentials = @import("../core/auth/credentials.zig");
const secret = @import("../core/auth/secret.zig");
const auth_runtime = @import("../core/auth/auth_runtime.zig");
const command_auth = if (build_options.libfx) struct {} else @import("../core/auth/command_auth.zig");
const model_provider = @import("../core/config/model_provider.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const gateway_provider = @import("../core/gateway/gateway_provider.zig");
const token_pass = @import("../core/gateway/token_pass.zig");
const token_pass_check = @import("../core/gateway/token_pass_check.zig");
const model_catalog = @import("../core/gateway/model_catalog.zig");
const model_capabilities = @import("../core/config/model_capabilities.zig");
const hooks = @import("../libfx/hooks/hooks.zig");
const mcp_host = @import("../core/mcp_host/host.zig");
const mode_registry = @import("../core/modes/mode_registry.zig");
const skill_runtime = @import("../libfx/skills/skills.zig").skill_runtime;
const session_codec = @import("../core/session/session_codec.zig");
const session_log = @import("../core/session/session_log.zig");
const session_store = @import("../core/session/session_store.zig");
const session_adapter = @import("../core/session/session_adapter.zig");
const turn_capture = @import("../core/workspace/turn_capture.zig");
const session_runtime = @import("../core/session/session.zig");
const session_title_generation = @import("../core/session/session_title_generation.zig");
const worker_runtime = @import("../core/agent/worker_runtime.zig");
const terminal_client_runtime = @import("../core/terminal/client.zig");
const subagent_tool_host = @import("../core/subagent/tool_host.zig");
const subagent_reports = @import("../core/subagent/reports.zig");
const subagent_child_state = @import("../core/subagent/child_state.zig");
const subagent_authority = @import("../core/subagent/authority.zig");
const types = @import("../core/shared/types.zig");
const context_contract = @import("../core/workspace/context_contract.zig");
const workspace_access = @import("../core/workspace/workspace_access.zig");
const web_fetch_runtime = @import("../host/tools/web_fetch_runtime.zig");
const web_search_runtime = @import("../host/tools/web_search_runtime.zig");
const elicitation = @import("../libfx/mcp/mcp.zig").elicitation;
const tool_mcp_runtime = @import("../core/tooling/tooling.zig").tool_mcp_runtime;
const permissions = @import("../libfx/permissions/permissions.zig");
const host_tool_runtime = @import("../host/tools/host_tool_runtime.zig");
const tool_dispatch = @import("../core/tooling/tooling.zig").tool_dispatch;
const agent_checkpoint = @import("../core/agent/runtime/checkpoint.zig");
const host_attachments = @import("../core/hosts/host_attachments.zig");
const image_attachments = @import("../core/images/image_attachments.zig");
const libfx_steering = @import("../protocol/libfx/libfx_steering.zig");
const prompt_line = @import("../protocol/libfx/prompt_line.zig");
const connection = @import("../protocol/libfx/connection.zig");
const journal_events = @import("../core/agent/runtime/journal.zig");
const libfx_journal = @import("../protocol/libfx/libfx_journal.zig");
const libfx_checkpoint = @import("../protocol/libfx/libfx_checkpoint.zig");
const sh_fx = @import("../protocol/fx/sh_fx.zig");
const tool_call_identities = @import("../libfx/mcp/mcp.zig").tool_call_identities;
const mcp_access_policy = @import("../libfx/mcp/mcp.zig").access_policy;
const workspace_binding = @import("workspace_binding.zig");
const configured_providers = @import("configured_providers.zig");
const provider_set = @import("../core/gateway/provider_set.zig");
const process_host = @import("process_host/process_host.zig");
const session_store_paths = @import("../core/session/session_store_paths.zig");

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
    session_cancel,
    session_new,
    session_load,
    session_resume,
    session_close,
    session_list,
    session_delete,
    session_status,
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
    unknown,

    fn parse(method: []const u8) AcpMethod {
        if (std.mem.eql(u8, method, "$/cancel_request")) return .request_cancel;
        if (std.mem.eql(u8, method, "initialize")) return .initialize;
        if (std.mem.eql(u8, method, "session/cancel")) return .session_cancel;
        if (std.mem.eql(u8, method, "session/new")) return .session_new;
        if (std.mem.eql(u8, method, "session/load")) return .session_load;
        if (std.mem.eql(u8, method, "session/resume")) return .session_resume;
        if (std.mem.eql(u8, method, "session/close")) return .session_close;
        if (std.mem.eql(u8, method, "session/list")) return .session_list;
        if (std.mem.eql(u8, method, "session/delete")) return .session_delete;
        if (std.mem.eql(u8, method, "session/status")) return .session_status;
        if (std.mem.eql(u8, method, "session/prompt")) return .session_prompt;
        if (std.mem.eql(u8, method, "session/set_config_option")) return .session_set_config_option;
        if (std.mem.eql(u8, method, "session/set_mode")) return .session_set_mode;
        if (std.mem.eql(u8, method, sh_fx.method.session_checkpoint)) return .libfx_checkpoint;
        if (std.mem.eql(u8, method, sh_fx.method.session_restore)) return .libfx_restore;
        if (std.mem.eql(u8, method, sh_fx.method.session_new)) return .libfx_new;
        if (std.mem.eql(u8, method, sh_fx.method.session_steer)) return .libfx_steer;
        if (std.mem.eql(u8, method, sh_fx.method.session_withdraw_steer)) return .libfx_withdraw;
        if (std.mem.eql(u8, method, sh_fx.method.session_end_turn_for_steer)) return .libfx_handoff;
        if (std.mem.eql(u8, method, sh_fx.method.session_yield)) return .libfx_yield;
        if (std.mem.eql(u8, method, sh_fx.method.session_follow_up)) return .libfx_follow_up;
        if (std.mem.eql(u8, method, sh_fx.method.journal_snapshot)) return .libfx_snapshot;
        if (std.mem.eql(u8, method, sh_fx.method.journal_open)) return .libfx_journal_open;
        if (std.mem.eql(u8, method, sh_fx.method.journal_stage_images)) return .libfx_journal_images;
        if (std.mem.eql(u8, method, "mcp/message")) return .mcp_message;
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
            // Answered during a turn; the running turn keeps its own copy of
            // the settings (TurnSettings), and the change applies from
            // the next turn, as in the TUI.
            .session_set_config_option,
            // A snapshot of the session's status, answered at once.
            .session_status,
            => false,
            .session_list,
            .session_delete,
            .session_prompt,
            .libfx_checkpoint,
            .libfx_restore,
            .libfx_snapshot,
            .libfx_journal_open,
            .libfx_journal_images,
            .mcp_message,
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

fn decideSessionTarget(open_count: usize, found: bool, supplied: ?std.json.Value) SessionTargetDecision {
    if (open_count == 0) return .inactive;
    const value = supplied orelse return .missing;
    if (value != .string or value.string.len == 0) return .missing;
    return if (found) .exact else .mismatch;
}

pub const Config = @import("config.zig").Config;

pub const OutboundKind = enum {
    permission,
    elicitation,
    host_tool,
    /// MCP over ACP request to a client-served MCP server.
    mcp_message,
    /// libfx journal flush: the host answers once it holds every event.
    journal,
};

pub const OutboundResponse = struct {
    result_json: ?[]u8 = null,
    error_json: ?[]u8 = null,
    cancelled: bool = false,
    /// The client can't answer: its input has ended. It is not a cancel, so
    /// `cancelled` stays false and a caller sees a request with no result: a
    /// permission request is denied, and a host tool or an elicitation gets an
    /// error result, while the turn goes on.
    no_client: bool = false,

    pub fn deinit(self: *OutboundResponse, alloc: Allocator) void {
        if (self.result_json) |value| alloc.free(value);
        if (self.error_json) |value| alloc.free(value);
        self.* = undefined;
    }
};

/// A request that a session's turn waits for. It names the connection it was
/// sent to and that connection's request id, so an answer can only come from
/// the connection that was asked.
pub const OutboundRequest = struct {
    connection: ConnectionId,
    id: u64,
};

const PendingOutbound = struct {
    kind: OutboundKind,
    response: ?OutboundResponse = null,
    /// The permission question this request is one client's copy of, or null for any other request.
    question: ?u64 = null,
    /// Whether the client was offered "allow for this session" with its question.
    may_always: bool = false,
    /// Whether the request reached its client. A question's copy that never did is never cancelled.
    written: bool = false,
};

/// The copies of the open permission question, kept so a client that joins while it waits gets the same
/// params. Owned by the process allocator; freed when the question ends. Read and freed under `audience_mutex`.
pub const OpenQuestion = struct {
    id: u64,
    sender_params: []u8,
    other_params: []u8,
};

/// The client requests one session's turns have open, with their answers. The
/// table is the session's own, so a request is answered in the session it
/// belongs to. Guarded by `mutex`. A request takes a connection's
/// `outbound_mutex` first, then this `mutex`, and `endClientInput` takes them in
/// that order too.
pub const SessionOutbound = struct {
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    pending: std.AutoHashMapUnmanaged(OutboundRequest, PendingOutbound) = .empty,
    /// The id the next permission question takes. Guarded by `mutex`.
    next_question: u64 = 1,
    /// The question that is open, if any. Guarded by `mutex`; changed under `audience_mutex` too.
    open_question: ?OpenQuestion = null,
};

/// The most requests to the client that one session's turns can wait for.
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

/// A session's workspace: the root its `cwd` names, what may be read and
/// written there, its project skills, and its project context. ACP v1 says a
/// session's cwd MUST be used for that session, so each session of `fx acp`
/// keeps its own (`tests/tla/acp/AcpSessions.tla` OwnWorkspace). The libfx
/// kernel and the web core hold one session, which uses the launch workspace.
pub const Workspace = struct {
    /// Owned by the server allocator.
    root: []u8 = &.{},
    access: workspace_access.WorkspaceAccess = .{},
    skills: skill_runtime.Runtime = .{},
    /// Gathered again at each turn's start.
    context_snapshot: context_contract.GatheredContextSnapshot = .{},
    /// A session's own workspace holds its folder's permission rules, which the
    /// session reads; the launch workspace holds none.
    permission_rules: types.PermissionRuleSet = .{},

    pub fn deinit(self: *Workspace, alloc: Allocator) void {
        self.access.deinit(alloc);
        self.permission_rules.deinit(alloc);
        if (self.root.len > 0) alloc.free(self.root);
        // libfx's kernel loads no skills, so its build leaves the skill runtime out.
        if (comptime !build_options.libfx_kernel) self.skills.deinit(alloc);
        self.context_snapshot.deinit(alloc);
        self.* = .{};
    }
};

/// One client of a session. A turn reads and writes its client through this record and never
/// through the client's connection, so no turn touches a connection frame. The session owns
/// each record until the session is freed, so a turn that holds a record never reads freed
/// memory, even after the client left. The values are copies taken when the client joined.
/// `writer` is the connection's writer. It is used only under `audience_mutex` and only while
/// `gone` is false: the connection's leave sets `gone` under that lock before its frame ends.
pub const Member = struct {
    connection_id: ConnectionId,
    /// The process host, which outlives every connection.
    host: *Host,
    gone: bool = false,
    writer: *frame_writer.Writer,
    initialized: bool,
    terminal_ui: bool,
    client_notices: bool,
    client_compaction: bool,
    client_elicitation: elicitation.Capabilities,
    extensions: sh_fx.Set,
    host_tools: host_tool_runtime.Runtime,
    terminal_client: terminal_client_runtime.Runtime,
    /// The client's `clientInfo`, copied from the connection when the client joined.
    client_info: ?client_info.Info = null,
    /// Set on the opener of a session until its answer is written, so its list of clients
    /// goes out after the answer. Under `audience_mutex`.
    list_held: bool = false,
    /// The connection default credential, copied when the client joined. A turn that changes it
    /// changes this copy, never the connection's.
    gateway_source_preference: ?types.CredentialSource = null,
    credential_source: ?types.CredentialSource = null,
    /// The process allocator. It owns this record and everything the record holds.
    alloc: Allocator,
    /// Guards `next_outbound_request_id` and `input_ended`. Taken alone or before a
    /// session's `turn.outbound.mutex`.
    outbound_mutex: std.Io.Mutex = .init,
    next_outbound_request_id: u64 = 1,
    /// Set when the client's input ends. Guarded by `outbound_mutex`.
    input_ended: bool = false,
    legacy_url_mutex: std.Io.Mutex = .init,
    pending_legacy_urls: std.ArrayList(PendingLegacyUrl) = .empty,
    /// Holders of this record: the session's member list (one), each connection membership
    /// (one), and each read that takes a hold (`holdMain`). The last `drop` frees it.
    refs: std.atomic.Value(usize) = std.atomic.Value(usize).init(1),

    /// Adds a holder. The caller holds the session's `audience_mutex`, so the record is still listed or held.
    pub fn hold(self: *Member) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    /// Drops a holder, and frees the record with the last one.
    pub fn drop(self: *Member) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) self.destroy();
    }

    /// Whether steering updates carry `sh.fx/steerInput`: `fx acp`'s clients
    /// list `sh.fx/promptDelivery`, and a libfx host lists `sh.fx/hostSteering`.
    pub fn sendsSteerInput(self: *const Member) bool {
        return self.extensions.contains(.prompt_delivery) or self.extensions.contains(.host_steering);
    }

    /// Frees the record and what it holds. `drop` calls it with the last holder, and a record that
    /// was never listed is freed here directly.
    pub fn destroy(self: *Member) void {
        self.host_tools.deinit();
        if (self.host.cfg.allowsNativeTools()) self.terminal_client.deinit();
        if (self.client_info) |*info| info.deinit();
        for (self.pending_legacy_urls.items) |*pending| pending.deinit(self.alloc);
        self.pending_legacy_urls.deinit(self.alloc);
        self.alloc.destroy(self);
    }
};

/// The running turn's flags and bookkeeping, embedded by value in its session
/// (`ActiveSessionState.turn`), so it lives and locks as the session does.
/// `session()` gets back to the session from `&session.turn`.
pub const SessionTurn = struct {
    /// The home of the session store while workspace captures are on, set
    /// when the session opens; null when they are off (D98).
    capture_home: ?[]const u8 = null,
    /// The current turn's workspace captures.
    turn_capture: turn_capture.TurnCapture = .{},
    /// The summary of the session's latest finished turn, its times and the
    /// tokens fx counted, for that turn's response. The turn's worker writes
    /// it and then answers the prompt (`promptWorkerMain`), so both happen on
    /// one thread.
    turn_summary: ?types.TurnSummary = null,
    cancel_flag: std.atomic.Value(bool) = .init(false),
    /// Set with `cancel_flag` only by a cancel that stops the turn: the
    /// client's `session/cancel`, its closed steering, or a host tool it
    /// cancelled. A steer that cuts the reply short sets `cancel_flag` alone,
    /// so the turn's workspace captures, which watch this, keep running (D98).
    /// Cleared as each prompt starts.
    turn_cancel: std.atomic.Value(bool) = .init(false),
    /// The host asked the running libfx turn to stop at its next safe point
    /// (`libfx/yield`). Cleared when a prompt starts.
    yield_requested: std.atomic.Value(bool) = .init(false),
    pending_prompt_id: ?jsonrpc.RequestId = null,
    steering: libfx_steering.Runtime = .{},
    /// The steers for the next turn and the queued prompts, which wait for
    /// the running turn to end. Taken with `lockLine`, before every other lock
    /// of the session but `settings_mutex` (see `ActiveSessionState.session_write_mutex`).
    waiting_prompts: prompt_line.Line = .{},
    /// The connections dropped from the audience whose late steers and queued
    /// prompts the line may still hold. The next `lockLine` takes them out.
    left_waiting: LeftWaiting = .{},

    /// The turns running in this session, or null when none runs.
    prompt: ?*ActivePrompt = null,
    /// Configured with this session's credential and model before each turn.
    web_search_runtime: web_search_runtime.Runtime = web_search_runtime.Runtime.init(.{}),
    /// The client requests this session's turns have open, with their answers.
    outbound: SessionOutbound = .{},
    /// What a client that joins the running turn needs to see of it. Guarded by
    /// `ActiveSessionState.audience_mutex`, so it has the order the audience saw.
    running_copy: RunningCopy = .{},

    /// The session that holds this turn half.
    pub fn session(self: *SessionTurn) *ActiveSessionState {
        return @alignCast(@fieldParentPtr("turn", self));
    }
};

test "a session's turn half leads back to its session" {
    var session: ActiveSessionState = undefined;
    try std.testing.expectEqual(&session, session.turn.session());
}

pub const ActiveSessionState = struct {
    /// The process host, which outlives the session. `openSession` sets it; a test
    /// session may leave it null.
    host: ?*Host = null,
    /// The live members, in join order. The first one is the main client. Each listed
    /// record holds one reference. Changed only under `audience_mutex`.
    members: std.ArrayList(*Member) = .empty,
    /// The record of the last member that left. It keeps the list's reference while the session
    /// has no member, so a kept turn can still read the main client. Null while `members` is not empty.
    last_main: ?*Member = null,
    /// Set when `members` changes and the list of clients is not sent yet. Each audience
    /// unlock sends the list when it is set. Under `audience_mutex`.
    list_dirty: bool = false,
    /// How many connection memberships list this session. Under `audience_mutex`.
    holders: usize = 0,
    /// Set when the session closes. A closed session is freed by its last holder. Under `audience_mutex`.
    closed: bool = false,
    /// Set in the same hold of `audience_mutex` as the decision to close the session: the last holder's
    /// (`keepIfLastHolder`), the last member's close (`leaveWithInput`), or the close's start. A join that
    /// finds it set is refused (`joinSession`), so no client joins a session whose close has begun.
    close_decided: bool = false,
    /// The state fx reported last for this session: what `session/status` and `session/list`
    /// give, and what each state update sent. Set in the hold of `audience_mutex` that sends
    /// the update, before the update goes out, so status never says running for a turn whose
    /// idle went out (`tests/tla/acp/AcpSessionState.tla` StatusTruthful). Under `audience_mutex`.
    reported_state: sh_fx.SessionState = .idle,
    /// `&own_workspace`, or the launch workspace for the one session of the
    /// libfx kernel and the web core.
    workspace: *Workspace = undefined,
    own_workspace: Workspace = .{},
    /// The session's subagent mail: reports and messages its turns run next.
    worker: worker_runtime.WorkerRuntime = .{},
    /// What each report queued in `worker` answers, oldest first, so the
    /// prompt can show it on the subagent call that sent the work (decision
    /// 26). Guarded by `report_mutex`, which also covers posting the report,
    /// so both stay in the same order.
    report_calls: std.ArrayList(ReportCall) = .empty,
    report_mutex: std.Io.Mutex = .init,
    /// A v2 session's children (D22), borrowed by `subagent_host`.
    subagent_v2_children: ?*subagent_child_state.V2Children = null,
    subagent_host: ?*subagent_tool_host.Runtime = null,
    /// The Gateway team of the session's credential. Owned, like `api_key`
    /// and `account_id`: each session keeps its own credential, so one
    /// session's refresh or provider change never touches another's.
    gateway_team: ?[]u8 = null,
    observer_hooks: ?@import("../protocol/libfx/libfx_hooks.zig").Config = null,
    /// The user's hooks for this session's own workspace, or null when hooks are off or on Wasm.
    /// `openSession` opens it; the session ends and frees it when the session is freed.
    user_hooks: UserHooksSlot = if (host_target.is_wasm) {} else null,
    session_id: []u8,
    /// The saved session; null on the wasm host, which keeps `wasm_state`.
    v2: ?*session_adapter.Session = null,
    wasm_state: ?session_codec.DurableSessionState = null,
    wasm_revision: ?[]u8 = null,
    /// A session's locks, in the one order every path takes them; a section that holds one takes
    /// only later ones:
    ///
    ///   1. `settings_mutex`
    ///   2. the line, `turn.waiting_prompts` (`lockLine`)
    ///   3. the host's `subagent_authority_mutex`
    ///   4. `session_write_mutex`
    ///   5. `audience_mutex` (`lockAudience`)
    ///   6. the steering runtime's lock (`turn.steering`), and `turn.left_waiting`'s
    ///
    /// Below all of them: the host's `catalog_mutex`, a member's writer and outbound locks, and the
    /// session log's own locks (`session_adapter.Session`); none of them takes a lock above. So a
    /// follower dropped under the audience lock leaves its line input for the line's next hold
    /// (`dropFollowerInputLocked`).
    session_write_mutex: std.Io.Mutex = .init,
    /// The writer a turn sends its updates and requests through. Its callback hands
    /// each frame to the session's main connection, so a turn holds no connection.
    /// `openSession` sets it, because the callback needs the session's address.
    client_writer: frame_writer.Writer = undefined,
    /// Guards `members`, and keeps one turn's updates in order across every
    /// member of the audience. Taken after the line and `session_write_mutex`
    /// (see `session_write_mutex`); while it is held, only the steering
    /// runtime's lock, `left_waiting`'s, a member's writer lock, and the log's
    /// locks are taken.
    audience_mutex: std.Io.Mutex = .init,
    /// Guards the session's settings: `model`, `provider`, the credential
    /// fields, `fast_mode`, `ultrafast_mode` and `effort`. The request thread
    /// holds it while `session/set_config_option` changes them; a turn holds it
    /// while it picks its credential and copies them, and while it publishes a
    /// renewed credential. It is the first lock of the session's order (see
    /// `session_write_mutex`), and the host's `catalog_mutex` is below all of them.
    settings_mutex: std.Io.Mutex = .init,
    /// Input plus output tokens of the latest main-model completion, the
    /// context `usage_update` reports; 0 until a completion reports both.
    /// `usize` keeps it atomic on wasm32.
    context_used: std.atomic.Value(usize) = .init(0),
    model: []u8,
    provider: model_provider.ProviderId = .gateway,
    /// The configured providers that `provider` is bound to, held for the session:
    /// its opener's at first, and the connection's that last changed `provider`
    /// after that. Read under `settings_mutex`, and changed with `provider`.
    providers: ?*configured_providers.List = null,
    mode: []const u8,
    /// `workspace.root`.
    workspace_root: []const u8,
    /// Owned by the server allocator.
    api_key: []const u8,
    credential_source: ?types.CredentialSource = null,
    credential_refresh_after_ms: ?i64 = null,
    account_id: ?[]const u8 = null,
    agent_step_limit: usize,
    max_tool_result_bytes: usize,
    fast_mode: bool,
    ultrafast_mode: bool = false,
    effort: types.ReasoningEffort,
    first_call_tool_choice: types.ToolChoice,
    permission_mode: types.PermissionMode,
    permission_rules: types.PermissionRuleSet,
    /// The connection defaults this session copied when it opened (`openSession`). It keeps
    /// them when its main client changes, so it never reads the connection for them.
    context_limits: config_runtime.context_limits.Values = .{},
    toolbox_behind: config_runtime.tool_placement.Behind = config_runtime.tool_placement.behindToolbox(.{}, &.{}),
    auto_compact_percent: u8 = compactor.default_percent,
    context_enabled: bool = true,
    session_titles: bool = true,
    cache_warming: bool = true,
    workspace_capture: bool = false,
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
    /// Guarded by `tool_identities_mutex`: a load can replay them while the
    /// session's turn records more.
    tool_identities: tool_call_identities.Record = .{},
    tool_identities_mutex: std.Io.Mutex = .init,
    turn: SessionTurn = .{},
    /// Uses of this session that `SharedSessions.retain` took. A close waits for
    /// them to end. Guarded by the shared table's `mutex`.
    uses: usize = 0,
    uses_done: std.Io.Condition = .init,
    /// Set when the host passed a journal; every state change is sent to it.
    journal: ?libfx_journal.Journal = null,
    /// Images the host staged from its store for the journal it opens next.
    /// Owned by the server allocator; cleared once the journal opens.
    staged_images: session_codec.StagedImages = .{},
    /// What the last open that found images missing needs staged, all told:
    /// an open turn's tool images can take a session past one window and one
    /// prompt, and what a running session held must reopen.
    staging_needed: StagedTotals = .{},

    /// `host`'s providers with this session's configured ones. The caller holds
    /// `settings_mutex`, or a lock that a change of `provider` takes.
    pub fn providerSet(self: *const ActiveSessionState, host: *const Host) provider_set.Set {
        return configured_providers.setWith(host.cfg.provider_set, self.providers);
    }

    /// The session's hooks runtime, or null (also on Wasm, which runs none).
    pub fn hooksRuntime(self: *ActiveSessionState) ?*runtime_lifecycle.UserHooksRuntime {
        if (comptime host_target.is_wasm) {
            return null;
        } else {
            return if (self.user_hooks) |*rt| rt else null;
        }
    }

    pub fn retainGrant(self: *ActiveSessionState, alloc: Allocator, tool_name: []const u8, target_path: []const u8, shell_epoch: u64) !void {
        for (self.session_grants) |*grant| {
            if (!std.mem.eql(u8, grant.tool_name, tool_name) or
                !std.mem.eql(u8, grant.target_path, target_path)) continue;
            permissions.advanceGrantShellEpoch(grant, shell_epoch);
            return;
        }

        const name_copy = try alloc.dupe(u8, tool_name);
        errdefer alloc.free(name_copy);
        const target_copy = try alloc.dupe(u8, target_path);
        errdefer alloc.free(target_copy);
        const next = try alloc.alloc(types.PermissionGrant, self.session_grants.len + 1);
        errdefer alloc.free(next);
        if (self.session_grants.len > 0) {
            @memmove(next[0..self.session_grants.len], self.session_grants);
            alloc.free(self.session_grants);
        }
        next[next.len - 1] = .{ .tool_name = name_copy, .target_path = target_copy, .shell_epoch = shell_epoch };
        self.session_grants = next;
    }
};

const ActivePrompt = struct {
    /// The process host, which outlives every connection, so a turn never holds
    /// the frame of the connection that started it.
    host: *Host,
    /// The session whose turns this worker runs. It stays open until the
    /// worker is reaped.
    session: *ActiveSessionState,
    /// Whether the client that sent the prompt listed `sh.fx/usage` and
    /// `sh.fx/promptDelivery` when the turn started. The answer keeps that shape
    /// when the sender has left.
    usage_shown: bool = false,
    delivery_shown: bool = false,
    /// Whether the sender of the turn that runs listed `sh.fx/keepTurnOnDisconnect`.
    /// Such a turn finishes and is saved when the last client leaves, even if that
    /// client did not list it. `startNextTurn` sets it again for each turn this
    /// record runs, since each has its own sender.
    keep_turn: bool = false,
    alloc: Allocator,
    msg: jsonrpc.Message,
    /// The connection that sent the prompt this turn runs; its answer goes there. A turn
    /// of steers has no prompt of its own: each steer's answer goes to that steer's sender.
    from: ConnectionId = no_connection,
    /// Set once the prompt's own answer is written: by the turn's end, or by a close while
    /// others remain (`answerClosingTurn`). Cleared when the worker starts the next turn in
    /// this record. Read and set under `audience_mutex`.
    answered: bool = false,
    /// Mode and permission policy captured when the prompt was dispatched.
    /// Mid-turn mode changes apply to the next prompt, never the running one.
    mode: []const u8,
    permission_mode: types.PermissionMode,
    /// The steers that started the running turn together, each with its sender,
    /// answered with `next_turn`. Empty for a turn a prompt started.
    /// Owned by `alloc`. The worker replaces `msg` and these between turns
    /// while it holds the session's `waiting_prompts` mutex.
    group_ids: []libfx_steering.Sender = &.{},
    /// The session log record that accepted the next turn's input, which that turn takes
    /// over (`prompt_handler.handlePromptWithInputId`): its save delivers it with the user
    /// item. Null for input the log never accepted. Set by the worker between turns.
    input_id: ?u64 = null,
    /// The usage of every turn the prompt ran, its own and each report turn
    /// after it. The response reports it. Written by the prompt's own thread.
    usage: types.Usage = .{},
    thread: if (host_target.is_wasm) void else std.Thread = if (host_target.is_wasm) {} else undefined,
    reapable: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

/// The sessions this process has open, with the uses each one holds. The table
/// lives in `process_host/session_table.zig`; the server names it here.
pub const SharedSessions = process_host.SessionTable(ActiveSessionState);

/// The process's shared parts: its store, leader, session table, catalog, and
/// runtimes. See `process_host/process_host.zig`.
pub const Host = process_host.ProcessHost(ActiveSessionState);

/// A process host for a test's connections. Its config is undefined, as the test
/// connections' always were, so no test may read it, except the kernel switches,
/// which name the full `fx acp` kernel, and the home, which is unset.
pub fn testHost(alloc: Allocator) Host {
    var host: Host = .{
        .alloc = alloc,
        .cfg = undefined,
        .store = null,
        .web_fetch_runtime = web_fetch_runtime.Runtime.init(.{}),
        .managed_executions = managed_execution.Runtime.init(alloc),
        .lifecycle_runtime = hooks.Runtime.init(alloc),
        .lifecycle_view = hooks.RuntimeView.empty(),
    };
    if (comptime builtin.is_test) {
        host.cfg.allow_acp_mcp = true;
        host.cfg.allow_native_tools = true;
        host.cfg.minimal_kernel = false;
    }
    // A session's hooks runtime reads the home when it opens.
    host.cfg.home_override = null;
    return host;
}

const LeaderInfo = process_host.LeaderInfo;

/// One session a connection has open, as its main client or as a follower. The membership
/// holds one reference to the connection's record, so the record outlives the membership.
pub const Membership = struct {
    session: *ActiveSessionState,
    member: *Member,
};

/// A session's user hooks runtime: none on Wasm, which runs no hooks.
const UserHooksSlot = if (host_target.is_wasm) void else ?hooks_host.Runtime;

pub const ServerState = struct {
    /// The configured providers of this connection's settings at `initialize`.
    /// Each session bound to one and each of its turns hold the list too.
    providers: ?*configured_providers.List = null,
    alloc: Allocator,
    /// The process's shared parts: its store, leader, session table, catalog,
    /// and runtimes. Every connection of the process points at the same host.
    host: *Host,
    writer: frame_writer.Writer,
    /// This connection's id, which its waiting input carries (see `ConnectionId`).
    connection_id: ConnectionId = no_connection,
    initialized: bool = false,
    /// Selects fx's terminal or embedded base prompt for this connection.
    terminal_ui: bool = true,
    client_fs_read: bool = false,
    client_fs_write: bool = false,
    client_terminal: bool = false,
    /// The client shows ACP v1 Session Notices (`session.notices`).
    client_notices: bool = false,
    /// The client takes ACP v1's compaction updates (`session.compaction`).
    client_compaction: bool = false,
    client_elicitation: elicitation.Capabilities = .{},
    /// The client's `clientInfo` from `initialize`, copied into each member the connection joins.
    client_info: ?client_info.Info = null,
    /// The directory `fx acp` was launched in, or `--workspace`'s: the
    /// workspace of the libfx kernel's and the web core's one session, and
    /// where a native session's workspace starts before its `cwd`.
    launch: Workspace = .{},
    /// The default credential, which each session copies when it opens.
    /// Only the reader thread changes it.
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
    /// The profile's speeds, kept while nothing chose the model, so new
    /// sessions follow the team's start model (`token_pass.startModel`), and
    /// the answer that start model was last set for.
    token_pass_start: ?struct { fast_mode: bool, ultrafast_mode: bool, has_pass: bool = false } = null,
    process_provider_override: bool = false,
    permission_mode: types.PermissionMode = .ask,
    permission_rules: types.PermissionRuleSet = .{},
    agent_step_limit: usize = 0,
    max_tool_result_bytes: usize = 64 * 1024,
    auto_compact_percent: u8 = compactor.default_percent,
    context_limits: config_runtime.context_limits.Values = .{},
    /// The built-in tools offered through toolbox, fixed for the server.
    toolbox_behind: config_runtime.tool_placement.Behind = config_runtime.tool_placement.behindToolbox(.{}, &.{}),
    fast_mode: bool = false,
    ultrafast_mode: bool = false,
    configured_ultrafast_mode: bool = false,
    process_ultrafast_override: ?bool = null,
    effort: types.ReasoningEffort = .auto,
    first_call_tool_choice: types.ToolChoice = .auto,
    context_enabled: bool = true,
    session_titles: bool = true,
    cache_warming: bool = true,
    /// `experimental.workspace_capture`, from startup.
    workspace_capture: bool = false,
    /// `experimental.hooks`, from startup. Each session copies it when it opens.
    experimental_hooks: bool = false,
    /// This connection's memberships, oldest first: each session it has open, as its main
    /// client or as a follower. Only this connection's reader thread changes the list, so it has no lock.
    memberships: std.ArrayList(Membership) = .empty,
    terminal_client: terminal_client_runtime.Runtime = .{},
    /// The record this connection has before a session it opens or loads adopts it. Only the
    /// reader thread uses it.
    pending_member: ?*Member = null,
    /// The v1 roots of the paged `session/list` in progress, owned by `sessions.zig`.
    session_listing: ?sessions.SessionListing = null,
    terminate_connection: bool = false,
    /// Set when the connection ends, so the sessions its end closes report the reason exit.
    ending: bool = false,
    host_tools: host_tool_runtime.Runtime = .{},
    /// The extensions that both fx and the client list at `initialize`. fx
    /// sends an extension's notifications and `_meta` keys only for these.
    extensions: sh_fx.Set = .empty,
    /// What a socket connection answers `initialize` with beyond the stdio answer:
    /// this process's pid and the sessions it leads. Null on stdio, whose answer is unchanged.
    leader_info: ?LeaderInfo = null,

    pub fn deinit(self: *ServerState) void {
        self.ending = true;
        // No hint reaches this connection's writer after this.
        self.host.list_watchers.forget(self.host.alloc, self.connection_id);
        if (self.pending_member) |member| {
            markMemberGone(member);
            member.drop();
        }
        // Terminals end with this process. Ending them first also releases
        // an active prompt waiting on one.
        if (self.host.cfg.allowsNativeTools()) self.terminal_client.closeOwnedTerminals();
        // Every session this connection's end closes (`endsSession`): a session it left keeps its
        // kept turn, which these loops wait for. A session another member still leads is not this
        // connection's to wait for.
        for (self.memberships.items) |membership| {
            if (!endsSession(membership)) continue;
            reapSessionPrompt(membership.session, true);
        }
        // A session's subagents stop only in its close (`closeSession`), after the close began and its
        // turn was reaped. A look here is not a close: a client can join the session after it, and
        // then this end only lets go, so the session keeps its subagent host for that client. A
        // subagent inside a command uses the process host's managed executions until it stops, and
        // the process host ends them only after every session has closed. The terminals end after
        // the closes, which stop the subagents that may still run in one.
        closeAllSessions(self);
        if (self.host.cfg.allowsNativeTools()) self.terminal_client.deinit();
        self.memberships.deinit(self.alloc);
        if (self.session_listing) |*listing| listing.deinit(self.alloc);
        self.launch.deinit(self.alloc);
        if (self.api_key.len > 0) secret.zeroAndFree(self.alloc, self.api_key);
        if (self.gateway_team) |team| self.alloc.free(team);
        if (self.account_id) |account_id| self.alloc.free(account_id);
        if (self.selected_model.len > 0) self.alloc.free(self.selected_model);
        if (self.configured_model.len > 0) self.alloc.free(self.configured_model);
        self.permission_rules.deinit(self.alloc);
        self.host_tools.deinit();
        if (self.client_info) |*info| info.deinit();
        configured_providers.dropOrNull(self.providers);
    }

    /// This connection's configured providers, borrowed while it lives.
    pub fn configuredProviders(self: *const ServerState) @import("../core/config/configured_provider.zig").Registry {
        return configured_providers.registryOf(self.providers);
    }

    /// The host's providers with this connection's configured ones.
    pub fn providerSet(self: *const ServerState) provider_set.Set {
        return configured_providers.setWith(self.host.cfg.provider_set, self.providers);
    }
};

fn credentialMatchesProvider(
    source: ?types.CredentialSource,
    provider: model_provider.ProviderId,
) bool {
    return model_provider.authorizesCredential(provider, source);
}

pub fn missingCredentialMessage(provider: model_provider.ProviderId) []const u8 {
    return switch (provider) {
        .gateway => credentials.missing_credential_message,
        .codex => credentials.missing_chatgpt_credential_message,
        .grok => credentials.missing_grok_credential_message,
        .google => credentials.missing_google_credential_message,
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

/// Transfers credential storage after the caller has stopped its prior borrowers.
/// Makes `credential` the default that sessions copy when they open. Only
/// the reader thread calls it.
pub fn adoptServerCredential(state: *ServerState, credential: *credentials.Credential) void {
    if (state.api_key.len > 0) secret.zeroAndFree(state.alloc, state.api_key);
    if (state.gateway_team) |team| state.alloc.free(team);
    if (state.account_id) |account_id| state.alloc.free(account_id);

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
}

/// Takes `credential` over as `session`'s own. Every other session keeps its
/// credential, so one session's provider or refresh never changes another's.
/// It frees the credential it replaces, which a subagent's turn reads from its
/// own copy (`ModelRoute`); call it with `subagent_authority_mutex` held.
pub fn adoptSessionCredential(alloc: Allocator, session: *ActiveSessionState, credential: *credentials.Credential) void {
    var previous = takeSessionCredential(session);
    session.api_key = credential.token;
    credential.token = &.{};
    session.credential_source = credential.source;
    session.credential_refresh_after_ms = credential.refresh_after_ms;
    session.account_id = credential.account_id;
    credential.account_id = null;
    session.gateway_team = if (credential.team_id) |team| team else credential.team_slug;
    if (credential.team_id != null) {
        credential.team_id = null;
        if (credential.team_slug) |slug| alloc.free(slug);
    }
    credential.team_slug = null;
    // The web search runtime borrows the key and the team, so it points at the new ones first.
    pointWebSearchAtSession(session);
    previous.deinit(alloc);
}

/// Marks `session`'s route as authorized by the host, with no credential.
/// Call it with `subagent_authority_mutex` held.
pub fn useHostManagedCredential(alloc: Allocator, session: *ActiveSessionState) void {
    var previous = takeSessionCredential(session);
    session.credential_source = .host_managed;
    session.credential_refresh_after_ms = null;
    pointWebSearchAtSession(session);
    previous.deinit(alloc);
}

/// A session's credential, taken out of it so it can be freed once nothing
/// borrows it.
const TakenCredential = struct {
    api_key: []const u8,
    account_id: ?[]const u8,
    gateway_team: ?[]u8,

    fn deinit(self: *TakenCredential, alloc: Allocator) void {
        if (self.api_key.len > 0) secret.zeroAndFree(alloc, @constCast(self.api_key));
        if (self.account_id) |id| alloc.free(id);
        if (self.gateway_team) |team| alloc.free(team);
        self.* = .{ .api_key = &.{}, .account_id = null, .gateway_team = null };
    }
};

fn takeSessionCredential(session: *ActiveSessionState) TakenCredential {
    const taken: TakenCredential = .{ .api_key = session.api_key, .account_id = session.account_id, .gateway_team = session.gateway_team };
    session.api_key = &.{};
    session.account_id = null;
    session.gateway_team = null;
    return taken;
}

/// Points `session`'s web search runtime at the session's own credential and
/// worker model, under `subagent_authority_mutex`, when a prompt's turn ends
/// and frees the copy it pointed the runtime at.
pub fn pointWebSearchBackAtSession(session: *ActiveSessionState) void {
    const main_record = holdMain(session);
    defer main_record.drop();
    main_record.host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    const second_main_record = holdMain(session);
    defer second_main_record.drop();
    defer second_main_record.host.subagent_authority_mutex.unlock(io_mod.getIo());
    pointWebSearchAtSession(session);
}

/// Points `session`'s web search runtime at its credential and worker model
/// again. The runtime borrows them, and a switch of the model or of the
/// credential frees what it borrowed. Call with `subagent_authority_mutex`
/// held.
fn pointWebSearchAtSession(session: *ActiveSessionState) void {
    const main_record = holdMain(session);
    defer main_record.drop();
    const state = main_record;
    session.turn.web_search_runtime.configure(.{
        .api_key = session.api_key,
        .credential_source = session.credential_source,
        .gateway_team = session.gateway_team,
        .worker_model = session.model,
        .gateway_retry_count = state.host.cfg.gateway_retry_count,
        .gateway_chat_url = state.host.cfg.gateway_chat_url,
    });
}

/// Ensures `session` holds a credential authorized for its provider's
/// route, changing only that session. Returns false when that route has no
/// credential.
pub fn selectCredentialForSession(state: *Member, session: *ActiveSessionState) !bool {
    if (state.host.cfg.auth_mode == .host_managed) {
        state.host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.host.subagent_authority_mutex.unlock(io_mod.getIo());
        useHostManagedCredential(state.alloc, session);
        return true;
    }
    var prepared = prepareCredentialForProvider(state, session, session.provider) catch |err| {
        if (err == error.ProviderCredentialUnavailable) return false;
        return err;
    };
    defer if (prepared) |*credential| credential.deinit(state.alloc);
    if (prepared) |*credential| {
        state.host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.host.subagent_authority_mutex.unlock(io_mod.getIo());
        adoptSessionCredential(state.alloc, session, credential);
    }
    return true;
}

/// True when requests on the provider's route carry no credential from this
/// server because the host authorizes them at its fetch edge.
fn hostManagesRoute(cfg: Config, provider: model_provider.ProviderId) bool {
    return provider != .gateway and cfg.provider_auth_mode == .host_managed;
}

/// A tokenless credential that marks a route as authorized by the host.
fn hostManagedCredential() credentials.Credential {
    return .{ .token = &.{}, .source = .host_managed };
}

/// Stages authorization without changing any in-flight credential storage.
/// The caller owns a non-null credential; null keeps `session`'s credential,
/// or with no session the default. A session's own turn passes its session,
/// and never reads the default, which only the reader thread changes.
pub fn prepareCredentialForProvider(
    state: *Member,
    session: ?*const ActiveSessionState,
    provider: model_provider.ProviderId,
) !?credentials.Credential {
    if (state.host.cfg.auth_mode == .host_managed) return null;
    if (hostManagesRoute(state.host.cfg, provider)) return hostManagedCredential();
    const now_ms = io_mod.milliTimestamp();
    {
        // The credential in use is read under the lock a subagent's refresh publishes under.
        state.host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.host.subagent_authority_mutex.unlock(io_mod.getIo());
        if (session) |active| {
            if (provider != .configured and credentialMatchesProvider(active.credential_source, provider) and
                credentialReadyAt(
                    active.credential_source,
                    active.api_key,
                    active.credential_refresh_after_ms,
                    now_ms,
                )) return null;
        }
    }

    return if (provider == .gateway and state.host.cfg.credential_override != null)
        credentials.Credential{
            .token = try state.alloc.dupe(u8, state.host.cfg.credential_override.?),
            .source = .ai_gateway_api_key,
        }
    else blk: {
        break :blk (try auth_runtime.prepareCredential(
            state.alloc,
            state.host.cfg.gateway_provider.oauth_transport,
            state.host.cfg.secret_store,
            provider,
            if (provider == .gateway)
                state.gateway_source_preference
            else if (model_provider.authorizesCredential(provider, state.credential_source))
                state.credential_source
            else
                null,
        )) orelse return error.ProviderCredentialUnavailable;
    };
}

/// Stages the credential for a load or resume that no session holds yet. The
/// connection's own credential stays in use while it matches the provider and
/// is ready, so a stored login removed later does not refuse the load.
pub fn prepareStagingCredential(
    state: *ServerState,
    provider: model_provider.ProviderId,
) !?credentials.Credential {
    if (state.host.cfg.auth_mode != .host_managed and !hostManagesRoute(state.host.cfg, provider)) {
        const now_ms = io_mod.milliTimestamp();
        state.host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.host.subagent_authority_mutex.unlock(io_mod.getIo());
        if (provider != .configured and credentialMatchesProvider(state.credential_source, provider) and
            credentialReadyAt(state.credential_source, state.api_key, state.credential_refresh_after_ms, now_ms)) return null;
    }
    return prepareCredentialForProvider(try pendingMember(state), null, provider);
}

test "a second initialize keeps the sandbox policy the first one loaded" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    var host: Host = undefined;
    host.alloc = std.testing.allocator;
    var loaded: sandbox_policy.Policy = undefined;
    host.sandbox_policy = &loaded;
    loadSandboxPolicyOnce(&host);
    try std.testing.expect(host.sandbox_policy.? == &loaded);
}

test "ACP credential preparation preserves the existing borrowed credential" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    const Discard = struct {
        fn write(_: ?*anyopaque, _: []const u8) !void {}
    };
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(null, Discard.write),
    };
    defer state.deinit();
    test_host.subagent_authority_mutex = .init;
    state.host.cfg.auth_mode = .local;
    state.host.cfg.credential_override = "next-token";
    state.credential_source = .configured;
    state.api_key = try alloc.dupe(u8, "active-token");
    const borrowed = state.api_key;
    var prepared = (try prepareCredentialForProvider(try pendingMember(&state), null, .gateway)).?;
    defer prepared.deinit(alloc);
    try std.testing.expectEqualStrings("next-token", prepared.token);
    try std.testing.expectEqualStrings("active-token", borrowed);
    try std.testing.expect(state.api_key.ptr == borrowed.ptr);
    try std.testing.expectEqual(types.CredentialSource.configured, state.credential_source.?);
}

test "ACP provider routes are host-managed only when configured and never leak into Gateway" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    const Discard = struct {
        fn write(_: ?*anyopaque, _: []const u8) !void {}
    };
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(null, Discard.write),
    };
    defer state.deinit();
    test_host.subagent_authority_mutex = .init;
    state.host.cfg.auth_mode = .local;
    state.host.cfg.provider_auth_mode = .host_managed;
    state.host.cfg.credential_override = "gateway-key";
    state.api_key = &.{};
    state.credential_refresh_after_ms = null;
    state.account_id = null;
    state.gateway_team = null;

    // A Codex turn leaves the process host-managed with no token.
    var codex = (try prepareCredentialForProvider(try pendingMember(&state), null, .codex)).?;
    try std.testing.expectEqual(types.CredentialSource.host_managed, codex.source);
    try std.testing.expectEqual(@as(usize, 0), codex.token.len);
    adoptServerCredential(&state, &codex);
    codex.deinit(alloc);
    try std.testing.expectEqual(types.CredentialSource.host_managed, state.credential_source.?);

    // The next Gateway turn gets its own key, not the host-managed source.
    var gateway = (try prepareCredentialForProvider(try pendingMember(&state), null, .gateway)).?;
    defer gateway.deinit(alloc);
    try std.testing.expectEqual(types.CredentialSource.ai_gateway_api_key, gateway.source);
    try std.testing.expectEqualStrings("gateway-key", gateway.token);

    // A Grok turn is host-managed the same way.
    var grok = (try prepareCredentialForProvider(try pendingMember(&state), null, .grok)).?;
    defer grok.deinit(alloc);
    try std.testing.expectEqual(types.CredentialSource.host_managed, grok.source);
    try std.testing.expectEqual(@as(usize, 0), grok.token.len);

    // So is a configured provider: the host adds its API key, if any.
    const configured = model_provider.parse("local").?;
    var custom = (try prepareCredentialForProvider(try pendingMember(&state), null, configured)).?;
    defer custom.deinit(alloc);
    try std.testing.expectEqual(types.CredentialSource.host_managed, custom.source);
    try std.testing.expectEqual(@as(usize, 0), custom.token.len);

    // Without the policy each provider needs its own credential.
    state.host.cfg.provider_auth_mode = .local;
    try std.testing.expect(!hostManagesRoute(state.host.cfg, .codex));
    try std.testing.expect(!hostManagesRoute(state.host.cfg, .grok));
    try std.testing.expect(!hostManagesRoute(state.host.cfg, configured));
    try std.testing.expect(!hostManagesRoute(state.host.cfg, .gateway));
}

pub fn streamProviderFor(
    providers: provider_set.Set,
    provider: model_provider.ProviderId,
) @import("../core/agent/stream_provider.zig").Provider {
    return providers.select(provider).agent_stream_or_unavailable();
}

pub fn catalogProviderFor(
    providers: provider_set.Set,
    provider: model_provider.ProviderId,
) ?@import("../core/gateway/model_catalog.zig").Provider {
    return providers.select(provider).model_catalog;
}

pub fn refreshModelCredential(
    raw: *anyopaque,
    expected_provider: model_provider.ProviderId,
    alloc: Allocator,
    source: types.CredentialSource,
    mode: auth_runtime.CredentialRefreshMode,
    expected_account_id: ?[]const u8,
    rejected_token: ?[]const u8,
) !?[]u8 {
    const session: *ActiveSessionState = @ptrCast(@alignCast(raw));
    const main_record = holdMain(session);
    defer main_record.drop();
    const state = main_record;
    if (mode == .if_needed and auth_runtime.requestPathCredentialVerifiedRecently(source)) {
        debug_trace.logf("auth", "credential refresh skipped source={t} reason=verified_recently", .{source});
        return null;
    }
    var refreshed = (try auth_runtime.refreshCredentialForAccount(
        state.host.cfg.gateway_provider.oauth_transport,
        state.alloc,
        source,
        mode,
        expected_account_id,
        rejected_token,
    )) orelse return null;
    defer refreshed.deinit(state.alloc);

    const worker_token = try alloc.dupe(u8, refreshed.token);
    errdefer secret.zeroAndFree(alloc, worker_token);
    try publishRefreshedCredential(
        state.alloc,
        session,
        expected_provider,
        &refreshed,
        expected_account_id,
        source == .fx_login,
    );
    return worker_token;
}

/// Gives a refreshed credential to the session whose turn refreshed it, when
/// it still names the same provider, source, account, and team. Holds the
/// session's settings lock, so a `session/set_config_option` cannot change
/// them between the checks and the adoption.
fn publishRefreshedCredential(
    alloc: Allocator,
    session: *ActiveSessionState,
    expected_provider: model_provider.ProviderId,
    refreshed: *credentials.Credential,
    expected_account_id: ?[]const u8,
    check_team: bool,
) !void {
    session.settings_mutex.lockUncancelable(io_mod.getIo());
    defer session.settings_mutex.unlock(io_mod.getIo());
    // A subagent's turn refreshes from its own thread, and a switch of the provider replaces the
    // session's credential, team and account, so the checks, the reads of the team included, and
    // the adoption are one step under both locks, in their order.
    const main_record = holdMain(session);
    defer main_record.drop();
    const state = main_record;
    state.host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    defer state.host.subagent_authority_mutex.unlock(io_mod.getIo());
    if (!session.provider.eql(expected_provider)) {
        debug_trace.logf("auth", "ACP credential publication rejected stage=session_provider: the session changed provider during the turn, so the renewed credential stays the turn's own", .{});
        return error.CredentialAuthorityChanged;
    }
    if (session.credential_source != refreshed.source) {
        debug_trace.logf("auth", "ACP credential publication rejected stage=session_source", .{});
        return error.CredentialAuthorityChanged;
    }
    if (expected_account_id) |expected| {
        const refreshed_account = refreshed.accountId() orelse {
            debug_trace.logf("auth", "ACP credential publication rejected stage=refreshed_account_missing", .{});
            return error.ChatGptAccountChanged;
        };
        const session_account = session.account_id orelse {
            debug_trace.logf("auth", "ACP credential publication rejected stage=session_account_missing", .{});
            return error.ChatGptAccountChanged;
        };
        if (!std.mem.eql(u8, expected, refreshed_account)) {
            debug_trace.logf("auth", "ACP credential publication rejected stage=refreshed_account_changed", .{});
            return error.ChatGptAccountChanged;
        }
        if (!std.mem.eql(u8, expected, session_account)) {
            debug_trace.logf("auth", "ACP credential publication rejected stage=session_account_changed", .{});
            return error.ChatGptAccountChanged;
        }
    }
    if (check_team) {
        const refreshed_team = refreshed.gatewayTeam() orelse return error.CredentialAuthorityChanged;
        const session_team = session.gateway_team orelse return error.CredentialAuthorityChanged;
        if (!std.mem.eql(u8, session_team, refreshed_team)) return error.CredentialAuthorityChanged;
    }
    adoptSessionCredential(alloc, session, refreshed);
}

/// The native session store: the one this connection shares, or the one it
/// opened. Null when it could not open (no `HOME`). The wasm host keeps sessions
/// in the JS host's snapshot store instead.
pub fn sessionsStore(host: *Host) ?*session_adapter.Store {
    return if (host.store) |*store| store else null;
}

/// The record of the session's main client: the oldest live member, or, once every member has
/// left, the record of the last one. The caller holds `audience_mutex` and takes no hold.
pub fn mainLocked(session: *ActiveSessionState) ?*Member {
    if (session.members.items.len > 0) return session.members.items[0];
    return session.last_main;
}

/// The record of the main client, with a hold that the caller drops with `Member.drop` after its
/// last read. Takes `audience_mutex`, so the caller must not hold it already.
pub fn holdMain(session: *ActiveSessionState) *Member {
    var audience = lockAudience(session);
    defer audience.unlock();
    const main = mainLocked(session).?;
    main.hold();
    return main;
}

/// The `client_writer` callback: hands one finished frame to the session's main client,
/// under `audience_mutex`, so the frame never reaches a client that has left.
pub fn forwardToMain(context: ?*anyopaque, frame: []const u8) anyerror!void {
    const session: *ActiveSessionState = @ptrCast(@alignCast(context.?));
    var audience = lockAudience(session);
    defer audience.unlock();
    const main = mainLocked(session).?;
    if (main.gone) return error.ClientGone;
    try main.writer.writeBytes(frame);
}

/// The clients one session's updates reach: its members, in join order, the main first.
/// `lockAudience` holds `audience_mutex` until `unlock`, so the members cannot change while
/// a turn sends to them.
pub const Audience = struct {
    session: *ActiveSessionState,
    next_member: usize = 0,

    /// The next member to send to. Null once every member has had its turn.
    pub fn next(self: *Audience) ?*Member {
        if (self.next_member >= self.session.members.items.len) return null;
        defer self.next_member += 1;
        return self.session.members.items[self.next_member];
    }

    /// Whether a member lists `extension`. It does not move `next`.
    pub fn anyLists(self: *const Audience, extension: sh_fx.Extension) bool {
        for (self.session.members.items) |member| {
            if (member.extensions.contains(extension)) return true;
        }
        return false;
    }

    /// Why a follower left the audience. The main client is never dropped this way.
    pub const DropReason = union(enum) {
        /// The member's write returned an error.
        write_failed: anyerror,
        /// The member's writer has stopped writing: its client closed.
        client_gone,
    };

    /// Writes one notification to `member`, with the params that `need` picks for it. A follower
    /// whose write fails, or whose writer has stopped (its client closed), is dropped from the
    /// audience: it loses this update, and the turn goes on. When the main client's write fails,
    /// the main client leaves, the oldest remaining member becomes the main, and the update is
    /// sent to it with the params that `need` picks for it. With no member left, the error
    /// reaches the turn.
    pub fn writeNotification(
        self: *Audience,
        member: *Member,
        alloc: Allocator,
        method: []const u8,
        need: Need,
        with: []const u8,
        without: ?[]const u8,
    ) !void {
        const params = if (memberTakes(member, need)) with else (without orelse return);
        member.writer.writeNotification(alloc, method, params) catch |err| {
            if (member == mainLocked(self.session).?) {
                if (removeMemberLocked(self.session, member.connection_id)) return self.writeNotification(mainLocked(self.session).?, alloc, method, need, with, without);
                return err;
            }
            self.dropMember(member, method, .{ .write_failed = err });
            return;
        };
        // A writer that has stopped after a broken pipe returns no error for a notification,
        // so it is checked after every follower's write.
        if (member != mainLocked(self.session).? and memberStopped(member)) {
            self.dropMember(member, method, .client_gone);
        }
    }

    /// Sends one notification the turn makes: `with` to each member that `need` covers,
    /// `without` to the others (none when it is null), main first. The copy keeps the entry in
    /// the same hold, so it has the order the members saw.
    pub fn deliver(
        self: *Audience,
        alloc: Allocator,
        method: []const u8,
        need: Need,
        with: []const u8,
        without: ?[]const u8,
    ) !void {
        try self.writeEach(alloc, method, need, with, without);
        self.session.turn.running_copy.add(mainLocked(self.session).?.alloc, method, need, with, without);
    }

    /// The writes of `deliver`, without the copy.
    pub fn writeEach(
        self: *Audience,
        alloc: Allocator,
        method: []const u8,
        need: Need,
        with: []const u8,
        without: ?[]const u8,
    ) !void {
        // Without `follow_supported` no follower exists, so the main client is the only member:
        // its version goes straight to its writer, and its error reaches the turn as before.
        if (comptime !follow_supported) {
            const main = mainLocked(self.session).?;
            const params = if (memberTakes(main, need)) with else (without orelse return);
            try main.writer.writeNotification(alloc, method, params);
            return;
        }
        while (self.next()) |member| {
            try self.writeNotification(member, alloc, method, need, with, without);
        }
    }

    /// Keeps the turn's latest progress for a joiner. Nothing is sent.
    pub fn keepProgress(self: *Audience, params: []const u8) void {
        self.session.turn.running_copy.setProgress(mainLocked(self.session).?.alloc, params);
    }

    /// Whether `member`'s writer has stopped writing. `writeFrame` sets
    /// `dropping` under the writer's own lock, so it is read under that lock too.
    fn memberStopped(member: *Member) bool {
        const io = io_mod.getIo();
        member.writer.mutex.lockUncancelable(io);
        defer member.writer.mutex.unlock(io);
        return member.writer.dropping;
    }

    /// Whether every member's writer has stopped, the main's included: each client closed its
    /// output, so the update just sent reached nobody. A stopped writer drops a notification
    /// without an error (`frame_writer.Writer.writeFailed`), so the turn goes on; a caller that must
    /// know, such as a tool call's pending card or a display send that traces what it dropped
    /// (R3.8), asks here.
    pub fn reachedNobody(self: *Audience) bool {
        if (!memberStopped(mainLocked(self.session).?)) return false;
        for (self.session.members.items) |member| {
            if (!memberStopped(member)) return false;
        }
        return true;
    }

    /// Removes `member` from the followers, and logs the update it lost and why.
    /// `next` has already passed `member`, so the cursor moves back one place
    /// when the removed entry sat before it.
    fn dropMember(self: *Audience, member: *Member, method: []const u8, reason: DropReason) void {
        for (self.session.members.items, 0..) |listed, index| {
            if (listed != member) continue;
            if (index < self.next_member) self.next_member -= 1;
            break;
        }
        _ = removeMemberLocked(self.session, member.connection_id);
        // The member can no longer hear the session, so its waiting input leaves with it.
        dropFollowerInputLocked(member, self.session);
        switch (reason) {
            .write_failed => |err| debug_trace.logf(
                "acp",
                "event=follower_dropped session={s} method={s} reason=write_failed err={s}",
                .{ self.session.session_id, method, @errorName(err) },
            ),
            .client_gone => debug_trace.logf(
                "acp",
                "event=follower_dropped session={s} method={s} reason=client_gone",
                .{ self.session.session_id, method },
            ),
        }
    }

    /// Sends the list of clients when a membership change is pending, then releases the audience.
    pub fn unlock(self: *Audience) void {
        flushClientsListLocked(self.session);
        self.session.audience_mutex.unlock(io_mod.getIo());
    }
};

/// Makes `state` the state that `session/status` and `session/list` give for the audience's
/// session, and sends it to each member that lists `sh.fx/sessionState`, in this hold, so the
/// state is set before its update goes out (`tests/tla/acp/AcpSessionState.tla` StatusTruthful).
/// An unchanged state without a stop sends nothing. A failed write is traced: the state update is a
/// hint, and the member's own write path drops a client that left. The caller holds
/// `audience_mutex`; the audience starts and ends at its first member.
pub fn reportStateLocked(audience: *Audience, state: sh_fx.SessionState, stop: ?sh_fx.StopInfo) void {
    const session = audience.session;
    if (session.reported_state == state and stop == null) return;
    session.reported_state = state;
    if (session.members.items.len == 0 or !audience.anyLists(.session_state)) return;
    const alloc = session.members.items[0].host.alloc;
    var params: std.Io.Writer.Allocating = .init(alloc);
    defer params.deinit();
    sh_fx.writeStateUpdateParams(&params.writer, session.session_id, state, stop) catch |err| {
        debug_trace.logf("acp", "event=state_update_not_built session={s} state={s} err={s}", .{ session.session_id, state.jsonString(), @errorName(err) });
        return;
    };
    audience.next_member = 0;
    defer audience.next_member = 0;
    audience.writeEach(alloc, sh_fx.method.session_state_update, .{ .extension = .session_state }, params.written(), null) catch |err| {
        debug_trace.logf("acp", "event=state_update_dropped session={s} state={s} err={s}", .{ session.session_id, state.jsonString(), @errorName(err) });
    };
}

/// `reportStateLocked` in its own hold of `audience_mutex`.
pub fn reportState(session: *ActiveSessionState, state: sh_fx.SessionState) void {
    var audience = lockAudience(session);
    defer audience.unlock();
    reportStateLocked(&audience, state, null);
}

/// Reports the end of `session`'s turn as idle with the turn's stop: its stop reason, by the name
/// `protocol` gives it, or the error that answers its prompt. A turn that never reported running,
/// such as one whose prompt was refused before it started, reports nothing.
/// Returns whether it reported, so the caller knows the turn ran.
fn reportTurnEnd(session: *ActiveSessionState, outcome: prompt_handler.TerminalOutcome, protocol: acp_types.PromptProtocol) bool {
    var audience = lockAudience(session);
    defer audience.unlock();
    if (session.reported_state == .idle) return false;
    const stop: sh_fx.StopInfo = switch (outcome) {
        .stop_reason => |reason| .{ .reason = protocol.stopReasonString(reason) },
        .rpc_error => |rpc_error| .{ .failure = .{ .code = rpc_error.code, .message = rpc_error.message } },
    };
    reportStateLocked(&audience, .idle, stop);
    return true;
}

/// Tells the connections that listed `session`'s folder that its list changed. The caller has
/// saved the change, and holds none of the session's locks (`ListWatchers.hint` writes to other
/// connections). A session the store doesn't keep is in no list.
pub fn hintListChanged(session: *ActiveSessionState) void {
    if (session.v2 == null) return;
    const host = session.host orelse return;
    host.list_watchers.hint(host.alloc, session_store_paths.normalizeWorkspaceRoot(session.workspace_root));
}

/// Writes `session`'s reported state to a client that opens it, through `writer`, when its
/// `extensions` list `sh.fx/sessionState`: after any replay and before the open's answer. The
/// caller holds `audience_mutex`, so no state change comes between this one and the client's listing.
pub fn writeStateToOpenerLocked(session: *ActiveSessionState, writer: *frame_writer.Writer, extensions: sh_fx.Set, alloc: Allocator) !void {
    if (!extensions.contains(.session_state)) return;
    var params: std.Io.Writer.Allocating = .init(alloc);
    defer params.deinit();
    try sh_fx.writeStateUpdateParams(&params.writer, session.session_id, session.reported_state, null);
    try writer.writeNotification(alloc, sh_fx.method.session_state_update, params.written());
}

/// The state `session_id` reports when this process holds it in memory, for any connection, or
/// null when it holds no such session.
pub fn openSessionState(state: *ServerState, session_id: []const u8) ?sh_fx.SessionState {
    if (findSession(state, session_id)) |session| return reportedState(session);
    if (comptime !follow_supported) return null;
    const shared = &state.host.shared;
    shared.mutex.lockUncancelable(io_mod.getIo());
    defer shared.mutex.unlock(io_mod.getIo());
    const session = shared.findLocked(session_id) orelse return null;
    return reportedState(session);
}

fn reportedState(session: *ActiveSessionState) sh_fx.SessionState {
    session.audience_mutex.lockUncancelable(io_mod.getIo());
    defer session.audience_mutex.unlock(io_mod.getIo());
    return session.reported_state;
}

/// Sends the list of clients to each member that lists `sh.fx/sessionClients`, while a membership
/// change is pending. A member whose write fails is dropped, and the list goes out again without
/// it. With no member left, nothing is sent. The caller holds `audience_mutex`.
pub fn flushClientsListLocked(session: *ActiveSessionState) void {
    var audience = Audience{ .session = session };
    while (session.list_dirty) {
        session.list_dirty = false;
        const listing = Audience{ .session = session };
        if (!listing.anyLists(.session_clients)) return;
        const alloc = session.members.items[0].host.alloc;
        const params = buildClientsUpdate(session, alloc) catch |err| {
            debug_trace.logf("acp", "event=clients_update_not_built session={s} err={s}", .{ session.session_id, @errorName(err) });
            return;
        };
        defer alloc.free(params);
        audience.next_member = 0;
        while (audience.next()) |member| {
            if (!member.extensions.contains(.session_clients) or member.list_held) continue;
            sendClientsUpdate(&audience, member, alloc, params);
        }
    }
}

/// Writes one list to `member`. A failed write drops the member. The main client's failure
/// makes the oldest remaining member the main, as `Audience.writeNotification` does, but this
/// list is not re-sent through that path: the pending flag sends it again to the listing members.
fn sendClientsUpdate(audience: *Audience, member: *Member, alloc: Allocator, params: []const u8) void {
    const method = sh_fx.method.session_clients_update;
    const is_main = member == audience.session.members.items[0];
    member.writer.writeNotification(alloc, method, params) catch |err| {
        if (is_main) {
            _ = removeMemberLocked(audience.session, member.connection_id);
            audience.next_member -= 1;
            debug_trace.logf("acp", "event=clients_update_main_dropped session={s} err={s}", .{ audience.session.session_id, @errorName(err) });
        } else {
            audience.dropMember(member, method, .{ .write_failed = err });
        }
        return;
    };
    if (!is_main and Audience.memberStopped(member)) audience.dropMember(member, method, .client_gone);
}

/// The params of `_sh.fx/session/clients_update`: every member of `session` in join order, the
/// first one as `main`. The caller frees the bytes.
fn buildClientsUpdate(session: *ActiveSessionState, alloc: Allocator) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeAll("{\"sessionId\":");
    try jsonrpc.writeJsonStr(session.session_id, &out.writer);
    try out.writer.writeAll(",\"clients\":[");
    for (session.members.items, 0..) |member, index| {
        if (index > 0) try out.writer.writeByte(',');
        try out.writer.print("{{\"clientId\":\"c{d}\"", .{connection.clientNumber(member.connection_id)});
        if (member.client_info) |info| try out.writer.print(",\"clientInfo\":{s}", .{info.json});
        try out.writer.print(",\"main\":{s}}}", .{if (index == 0) "true" else "false"});
    }
    try out.writer.writeAll("]}");
    return out.toOwnedSlice();
}

/// Ends the hold on the opener's list of clients, which waits for the opener's answer, and sends
/// the list. Call it right after the answer of `session/new`, and before the answer of a load.
/// The caller holds no audience.
pub fn releaseOpenerListHold(state: *ServerState, session: *ActiveSessionState) void {
    var audience = lockAudience(session);
    if (findMemberLocked(session, state.connection_id)) |member| {
        if (member.list_held) {
            member.list_held = false;
            session.list_dirty = true;
        }
    }
    audience.unlock();
}

/// The connections that left a session's audience by a drop (`dropFollowerInputLocked`), whose
/// late steers and queued prompts the line may still hold. A drop adds under the audience lock,
/// and `lockLine` takes them under the line lock, so its own lock is taken last of all. Each
/// listed member reserves its place (`reserveMemberLocked`), so a drop does not allocate.
pub const LeftWaiting = struct {
    mutex: std.Io.Mutex = .init,
    /// Whether `left` is not empty, read without the lock by each line hold.
    pending: std.atomic.Value(bool) = .init(false),
    left: std.ArrayList(Left) = .empty,

    pub const Left = struct {
        connection_id: ConnectionId,
        /// The member's allocator, which owns its waiting input.
        alloc: Allocator,
    };

    fn reserve(self: *LeftWaiting, alloc: Allocator, members: usize) Allocator.Error!void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        try self.left.ensureTotalCapacity(alloc, self.left.items.len + members + 1);
    }

    /// Lists a dropped connection. False when it has no room left, which a drop traces.
    fn add(self: *LeftWaiting, left: Left) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.left.unusedCapacitySlice().len == 0) return false;
        self.left.appendAssumeCapacity(left);
        self.pending.store(true, .release);
        return true;
    }

    /// Moves up to `out.len` listed connections into `out`, oldest first, and returns how many.
    fn take(self: *LeftWaiting, out: []Left) usize {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const count = @min(out.len, self.left.items.len);
        @memcpy(out[0..count], self.left.items[0..count]);
        self.left.replaceRangeAssumeCapacity(0, count, &.{});
        self.pending.store(self.left.items.len > 0, .release);
        return count;
    }

    fn deinit(self: *LeftWaiting, alloc: Allocator) void {
        self.left.deinit(alloc);
    }
};

/// Takes `session`'s line lock (see `session_write_mutex` for the order). The hold first takes out
/// of the line the late steers and queued prompts of the connections dropped from the audience
/// since the last hold, so no hold sees them. The caller holds none of the session's locks but
/// `settings_mutex`; it unlocks with `session.turn.waiting_prompts.unlock()`.
pub fn lockLine(session: *ActiveSessionState) void {
    session.turn.waiting_prompts.lock();
    if (comptime follow_supported) settleLeftWaitingLocked(session);
}

/// Withdraws, as `finishFollowerWithdrawal` does for a follower that `left`, the input the line holds
/// for each connection in `left_waiting`. The caller holds the line lock.
fn settleLeftWaitingLocked(session: *ActiveSessionState) void {
    if (!session.turn.left_waiting.pending.load(.acquire)) return;
    var batch: [8]LeftWaiting.Left = undefined;
    while (true) {
        const count = session.turn.left_waiting.take(&batch);
        if (count == 0) return;
        for (batch[0..count]) |left| {
            var taken = session.turn.waiting_prompts.takeFromLocked(left.alloc, left.connection_id) catch |err| {
                debug_trace.logf("acp", "event=waiting_input_kept session={s} reason=out_of_memory err={s}", .{ session.session_id, @errorName(err) });
                continue;
            };
            defer taken.deinit(left.alloc);
            withdrawLeavingInputs(session, taken.late.items, taken.queue.items);
            for (taken.late.items) |steer| traceWaitingInputDropped(session, steer.request_id, .left);
            for (taken.queue.items) |queued| traceWaitingInputDropped(session, queued.msg.id, .left);
        }
    }
}

/// Takes a session's audience. The caller sends through `next`, then `unlock`.
pub fn lockAudience(session: *ActiveSessionState) Audience {
    session.audience_mutex.lockUncancelable(io_mod.getIo());
    return .{ .session = session };
}

/// The sink a turn of `session` sends through: the session's audience. Each send walks the
/// members from the first one, as a fresh `Audience` does.
pub fn sessionSink(session: *ActiveSessionState) turn_sink.Sink {
    return .{ .context = session, .vtable = &audience_sink };
}

const audience_sink: turn_sink.Sink.VTable = .{
    .hold = AudienceSink.hold,
    .release = AudienceSink.release,
    .deliver = AudienceSink.deliver,
    .write_each = AudienceSink.writeEach,
    .deliver_user_chunk = AudienceSink.deliverChunk,
    .keep_progress = AudienceSink.keepProgress,
    .any_lists = AudienceSink.anyLists,
    .lacks = AudienceSink.lacks,
    .reached_nobody = AudienceSink.reachedNobody,
};

/// The audience's side of `turn_sink.Sink`. Every function but `hold` runs while the caller
/// holds `audience_mutex`.
const AudienceSink = struct {
    fn session(context: *anyopaque) *ActiveSessionState {
        return @ptrCast(@alignCast(context));
    }

    fn hold(context: *anyopaque) void {
        session(context).audience_mutex.lockUncancelable(io_mod.getIo());
    }

    fn release(context: *anyopaque) void {
        var audience = Audience{ .session = session(context) };
        audience.unlock();
    }

    fn deliver(context: *anyopaque, alloc: Allocator, method: []const u8, need: Need, with: []const u8, without: ?[]const u8) anyerror!void {
        var audience = Audience{ .session = session(context) };
        return audience.deliver(alloc, method, need, with, without);
    }

    fn writeEach(context: *anyopaque, alloc: Allocator, method: []const u8, need: Need, with: []const u8, without: ?[]const u8) anyerror!void {
        var audience = Audience{ .session = session(context) };
        return audience.writeEach(alloc, method, need, with, without);
    }

    fn deliverChunk(context: *anyopaque, alloc: Allocator, session_id: []const u8, chunk: UserChunk) anyerror!usize {
        var audience = Audience{ .session = session(context) };
        return deliverUserChunk(&audience, alloc, session_id, chunk);
    }

    fn keepProgress(context: *anyopaque, params: []const u8) void {
        var audience = Audience{ .session = session(context) };
        audience.keepProgress(params);
    }

    fn anyLists(context: *anyopaque, extension: sh_fx.Extension) bool {
        const audience = Audience{ .session = session(context) };
        return audience.anyLists(extension);
    }

    fn lacks(context: *anyopaque, need: Need) bool {
        return someMemberLacks(session(context), need);
    }

    fn reachedNobody(context: *anyopaque) bool {
        var audience = Audience{ .session = session(context) };
        return audience.reachedNobody();
    }
};

/// What a client that joins a running turn needs to see of it: each update the
/// turn has sent, in order, with the params each kind of client takes. It is
/// freed when the save that commits the turn to the log runs, and again when the
/// turn ends. A joining client reads the log and this copy under
/// `session_write_mutex`, so it never sees the turn in both.
pub const RunningCopy = struct {
    /// Past this many bytes the copy stops: a joiner is told that the earlier
    /// output is not shown, and no later update of the turn is kept.
    pub const limit_bytes: usize = 16 << 20;

    pub const Entry = struct {
        /// A static method name: `session/update` or an `sh.fx` method.
        method: []const u8,
        need: Need,
        /// The params a member takes when `need` covers it.
        with: []u8,
        /// The params the other members take; null when they take nothing.
        without: ?[]u8,
        /// A user chunk kept as its inputs, in place of `with` and `without`. Replay builds the
        /// version each joiner's client takes. Null for every other entry.
        chunk: ?UserChunk = null,
    };

    /// Why the copy is freed. The save that commits the turn frees it, since the
    /// log then holds every update the turn sent; the turn's end frees the rest.
    pub const Reason = enum {
        /// The save committed the turn to the log.
        turn_saved,
        /// The turn ended.
        turn_ended,
        /// The session is being destroyed.
        session_released,
    };

    entries: std.ArrayList(Entry) = .empty,
    /// The bytes the entries hold.
    bytes: usize = 0,
    /// Entries that were not kept. Once one is dropped, every later entry is
    /// dropped too, so the copy is always an exact prefix of what the turn sent.
    dropped: usize = 0,
    /// The turn's latest progress params. A joiner that lists `sh.fx/turnProgress`
    /// gets them after the entries.
    progress: ?[]u8 = null,

    /// Keeps one entry with its own copies of the bytes. Past the limit, or when
    /// an allocation fails, the entry is dropped and logged.
    fn add(
        self: *RunningCopy,
        alloc: Allocator,
        method: []const u8,
        need: Need,
        with: []const u8,
        without: ?[]const u8,
    ) void {
        // Only a joined connection reads the copy, and one exists only where
        // `follow_supported` holds, so nothing is kept without it.
        if (comptime !follow_supported) return;
        const size = with.len + (if (without) |bytes| bytes.len else 0);
        if (self.dropped > 0 or self.bytes + size > limit_bytes) return self.drop(method, "limit");
        const kept_with = alloc.dupe(u8, with) catch return self.drop(method, "out_of_memory");
        var kept_without: ?[]u8 = null;
        if (without) |bytes| {
            kept_without = alloc.dupe(u8, bytes) catch {
                alloc.free(kept_with);
                return self.drop(method, "out_of_memory");
            };
        }
        self.entries.append(alloc, .{ .method = method, .need = need, .with = kept_with, .without = kept_without }) catch {
            alloc.free(kept_with);
            if (kept_without) |bytes| alloc.free(bytes);
            return self.drop(method, "out_of_memory");
        };
        self.bytes += size;
    }

    /// Records that an entry was not kept. Only the first drop is logged; the
    /// later ones are counted in `dropped`, which `release` logs.
    fn drop(self: *RunningCopy, method: []const u8, reason: []const u8) void {
        if (self.dropped == 0) debug_trace.logf(
            "acp",
            "event=running_copy_dropped method={s} reason={s} kept_bytes={d} later_updates=dropped",
            .{ method, reason, self.bytes },
        );
        self.dropped += 1;
    }

    /// Keeps one user chunk as its inputs, with its own copies. Past the limit, or when an allocation
    /// fails, the chunk is dropped and logged, as `add` does.
    fn addChunk(self: *RunningCopy, alloc: Allocator, chunk: UserChunk) void {
        // Only a joined connection replays the copy, and one exists only where `follow_supported` holds.
        if (comptime !follow_supported) return;
        const size = chunk.size();
        if (self.dropped > 0 or self.bytes + size > limit_bytes) return self.drop("session/update", "limit");
        const kept = dupeUserChunk(alloc, chunk) catch return self.drop("session/update", "out_of_memory");
        self.entries.append(alloc, .{ .method = "session/update", .need = .none, .with = &.{}, .without = null, .chunk = kept }) catch {
            freeUserChunk(alloc, kept);
            return self.drop("session/update", "out_of_memory");
        };
        self.bytes += size;
    }
    /// Keeps `params` as the turn's latest progress, in place of an earlier one.
    fn setProgress(self: *RunningCopy, alloc: Allocator, params: []const u8) void {
        // Only a joined connection replays the progress; see `follow_supported`.
        if (comptime !follow_supported) return;
        if (self.progress) |current| if (std.mem.eql(u8, current, params)) return;
        const kept = alloc.dupe(u8, params) catch {
            debug_trace.logf(
                "acp",
                "event=running_copy_dropped method={s} reason=out_of_memory kept_bytes={d}",
                .{ sh_fx.method.session_turn_progress, self.bytes },
            );
            return;
        };
        if (self.progress) |old| alloc.free(old);
        self.progress = kept;
    }

    /// Frees every entry and the progress. A copy that is freed unsaved logs what
    /// it held: those updates reached the owner, and no joiner can see them now.
    fn release(self: *RunningCopy, alloc: Allocator, reason: Reason) void {
        // Nothing is kept without `follow_supported`, so there is nothing to free.
        if (comptime !follow_supported) return;
        if (self.entries.items.len > 0 or self.dropped > 0) {
            debug_trace.logf(
                "acp",
                "event=running_copy_released reason={s} entries={d} bytes={d} dropped={d}",
                .{ @tagName(reason), self.entries.items.len, self.bytes, self.dropped },
            );
        }
        for (self.entries.items) |entry| {
            if (entry.chunk) |chunk| {
                freeUserChunk(alloc, chunk);
                continue;
            }
            alloc.free(entry.with);
            if (entry.without) |bytes| alloc.free(bytes);
        }
        self.entries.deinit(alloc);
        self.entries = .empty;
        if (self.progress) |bytes| alloc.free(bytes);
        self.progress = null;
        self.bytes = 0;
        self.dropped = 0;
    }
};

/// Copies `chunk` into memory that the running copy owns. Free it with `freeUserChunk`.
fn dupeUserChunk(alloc: Allocator, chunk: UserChunk) !UserChunk {
    var owned = UserChunk{ .sender = chunk.sender, .message_id = &.{}, .content = .{ .text = &.{} } };
    errdefer freeUserChunk(alloc, owned);
    owned.message_id = try alloc.dupe(u8, chunk.message_id);
    switch (chunk.content) {
        .text => |text| owned.content = .{ .text = try alloc.dupe(u8, text) },
        .image => |image| {
            owned.content = .{ .image = .{ .media_type = &.{}, .bytes = &.{} } };
            owned.content.image.media_type = try alloc.dupe(u8, image.media_type);
            owned.content.image.bytes = try alloc.dupe(u8, image.bytes);
        },
        .steer => |steer| {
            owned.content = .{ .steer = .{ .text = &.{}, .request_id = null, .input_id = null } };
            owned.content.steer.text = try alloc.dupe(u8, steer.text);
            owned.content.steer.request_id = if (steer.request_id) |id| try jsonrpc.dupeRequestId(alloc, id) else null;
            owned.content.steer.input_id = if (steer.input_id) |id| try alloc.dupe(u8, id) else null;
        },
    }
    return owned;
}

/// Frees a chunk that `dupeUserChunk` made.
fn freeUserChunk(alloc: Allocator, chunk: UserChunk) void {
    alloc.free(chunk.message_id);
    switch (chunk.content) {
        .text => |text| alloc.free(text),
        .image => |image| {
            alloc.free(image.media_type);
            alloc.free(image.bytes);
        },
        .steer => |steer| {
            alloc.free(steer.text);
            if (steer.request_id) |id| jsonrpc.freeRequestId(alloc, id);
            if (steer.input_id) |id| alloc.free(id);
        },
    }
}

/// Whether a prompt from `sender` is not echoed to `member`: the sender sees its own prompt in its own client.
fn takesPromptFrom(member: *const Member, sender: ?ConnectionId) bool {
    const id = sender orelse return true;
    return !connection.sameConnection(member.connection_id, id);
}

/// Whether `member` takes `chunk` at all. A steer goes to every member; a prompt is not echoed to its sender.
fn takesUserChunk(member: *const Member, chunk: UserChunk) bool {
    if (std.meta.activeTag(chunk.content) == .steer) return true;
    return takesPromptFrom(member, chunk.sender);
}

/// The `session/update` params of `chunk` for a member that lists `sh.fx/sessionClients` as `listed`
/// and takes `sh.fx/steerInput` as `steer_input`. `sh.fx/client` names the sender when `listed`.
/// The caller frees the bytes.
fn userChunkParams(alloc: Allocator, session_id: []const u8, chunk: UserChunk, listed: bool, steer_input: bool) ![]u8 {
    const client: ?u64 = if (listed) if (chunk.sender) |sender| connection.clientNumber(sender) else null else null;
    var update: std.Io.Writer.Allocating = .init(alloc);
    defer update.deinit();
    switch (chunk.content) {
        .text => |text| try acp_types.writeUserMessageChunkFrom(&update.writer, chunk.message_id, text, client),
        .image => |image| try acp_types.writeUserImageChunkFrom(&update.writer, chunk.message_id, image.media_type, image.bytes, client),
        .steer => |steer| try acp_types.writeSteeringUserMessageChunk(&update.writer, chunk.message_id, steer.text, steer.request_id, steer.input_id, steer_input, client),
    }
    var params: std.Io.Writer.Allocating = .init(alloc);
    defer params.deinit();
    try acp_types.writeSessionUpdate(&params.writer, session_id, update.writer.buffered());
    return params.toOwnedSlice();
}

/// Whether some member of `session` is a receiver of `chunk` of the given kind.
fn hasUserChunkReceiver(session: *ActiveSessionState, chunk: UserChunk, listed: bool, steer_input: bool) bool {
    for (session.members.items) |member| {
        if (member.extensions.contains(.session_clients) != listed) continue;
        if (std.meta.activeTag(chunk.content) == .steer and member.sendsSteerInput() != steer_input) continue;
        if (takesUserChunk(member, chunk)) return true;
    }
    return false;
}

/// Sends one user chunk to the members that take it, and keeps its inputs in the running copy, so a
/// joiner's replay builds the version its client takes. A version is built only for each kind of
/// receiver that is present: listing or not, and for a steer, with or without `sh.fx/steerInput`.
/// Returns how many versions it built. The caller holds the audience.
pub fn deliverUserChunk(audience: *Audience, alloc: Allocator, session_id: []const u8, chunk: UserChunk) !usize {
    var built: usize = 0;
    for ([_]bool{ true, false }) |listed| {
        for ([_]bool{ true, false }) |steer_input| {
            if (std.meta.activeTag(chunk.content) != .steer and steer_input) continue;
            if (!hasUserChunkReceiver(audience.session, chunk, listed, steer_input)) continue;
            const params = try userChunkParams(alloc, session_id, chunk, listed, steer_input);
            defer alloc.free(params);
            const need: Need = if (std.meta.activeTag(chunk.content) == .steer)
                .{ .steer_chunk = .{ .listed = listed, .steer_input = steer_input } }
            else
                .{ .prompt_chunk = .{ .listed = listed, .sender = chunk.sender } };
            // Each kind walks the members from the first one, so a later kind reaches them all.
            audience.next_member = 0;
            try audience.writeEach(alloc, "session/update", need, params, null);
            built += 1;
        }
    }
    audience.session.turn.running_copy.addChunk(mainLocked(audience.session).?.alloc, chunk);
    return built;
}

/// Whether `member` takes the `with` params of an entry that needs `need`.
fn memberTakes(member: *const Member, need: Need) bool {
    return switch (need) {
        .none => true,
        .extension => |extension| member.extensions.contains(extension),
        .notices => member.client_notices,
        .compaction => member.client_compaction,
        .prompt_chunk => |chunk| member.extensions.contains(.session_clients) == chunk.listed and takesPromptFrom(member, chunk.sender),
        .steer_chunk => |chunk| member.extensions.contains(.session_clients) == chunk.listed and
            member.sendsSteerInput() == chunk.steer_input,
        .context_text => |text| !member.client_notices and member.extensions.contains(.context_notice) == text.listed,
        .except_sender => |sender| !connection.sameConnection(member.connection_id, sender),
    };
}

/// Whether the owner or a member of `session` does not take `need`. The caller holds the audience lock.
fn someMemberLacks(session: *ActiveSessionState, need: Need) bool {
    if (!memberTakes(mainLocked(session).?, need)) return true;
    for (session.members.items) |member| {
        if (!memberTakes(member, need)) return true;
    }
    return false;
}

/// Frees `session`'s running copy under its audience lock. The save that commits
/// the turn calls this while it holds `session_write_mutex` (lock order: session
/// write, then audience), so the copy and the log change together. The turn's end
/// calls it without that lock, since the turn has no commit to match.
pub fn releaseRunningCopy(session: *ActiveSessionState, reason: RunningCopy.Reason) void {
    // Without `follow_supported` no copy is kept, so the save takes no lock for it.
    if (comptime !follow_supported) return;
    session.audience_mutex.lockUncancelable(io_mod.getIo());
    defer session.audience_mutex.unlock(io_mod.getIo());
    session.turn.running_copy.release(mainLocked(session).?.alloc, reason);
}

/// The params of a steering chunk, with `sh.fx/steerInput` when `steer_input`
/// holds. The caller frees them.
/// The member record this connection holds in `session`. A session the connection has open always
/// has its membership, and only the connection's reader thread changes the membership list, so no lock is needed.
fn ownMember(state: *ServerState, session: *ActiveSessionState) *Member {
    for (state.memberships.items) |membership| {
        if (membership.session == session) return membership.member;
    }
    unreachable;
}

/// The open session `session_id` names, when this connection leads it, or null.
pub fn findSession(state: *ServerState, session_id: []const u8) ?*ActiveSessionState {
    const index = membershipIndex(state, session_id) orelse return null;
    const membership = state.memberships.items[index];
    if (!leadsMembership(membership)) return null;
    return membership.session;
}

/// The session at `index` among the sessions this connection leads, oldest first, or null past
/// its end. A loop that may stop leading the session it is at reads the next index after that.
pub fn sessionAt(state: *ServerState, index: usize) ?*ActiveSessionState {
    var led_index: usize = 0;
    for (state.memberships.items) |membership| {
        if (!leadsMembership(membership)) continue;
        if (led_index == index) return membership.session;
        led_index += 1;
    }
    return null;
}

/// The newest session this connection leads, or null when none is led.
pub fn lastSession(state: *ServerState) ?*ActiveSessionState {
    var index = state.memberships.items.len;
    while (index > 0) {
        index -= 1;
        const membership = state.memberships.items[index];
        if (leadsMembership(membership)) return membership.session;
    }
    return null;
}

/// How many sessions this connection leads.
pub fn sessionCount(state: *ServerState) usize {
    var count: usize = 0;
    for (state.memberships.items) |membership| {
        if (leadsMembership(membership)) count += 1;
    }
    return count;
}

/// The oldest open session: the one session of the libfx kernel and the web
/// core. Null when none is open.
pub fn firstSession(state: *ServerState) ?*ActiveSessionState {
    return sessionAt(state, 0);
}

/// Whether the connection holds one session at a time, as the libfx kernel
/// and the web core do: opening a session there closes the open one.
pub fn holdsOneSession(state: *ServerState) bool {
    return host_target.is_wasm or state.host.cfg.minimalKernel();
}

/// Takes `value` over as a newly open session, with the staged workspace
/// `binding` (null for the launch workspace), and returns it. The session
/// copies the default credential; each session then keeps its own. Opening
/// leaves every other session open (`tests/tla/acp/AcpSessions.tla`
/// OthersUntouched), except where the connection holds one session.
/// The record of this connection as a client of a session that is not open yet. The session that
/// opens next adopts it, so a legacy URL sink built before the open keeps its record.
pub fn pendingMember(state: *ServerState) !*Member {
    if (state.pending_member) |member| return member;
    state.pending_member = try newMember(state.host.alloc, state);
    return state.pending_member.?;
}

fn takePendingMember(state: *ServerState) !*Member {
    if (state.pending_member) |member| {
        state.pending_member = null;
        return member;
    }
    return newMember(state.host.alloc, state);
}

pub fn openSession(state: *ServerState, value: ActiveSessionState, binding: ?*workspace_binding.Binding) !*ActiveSessionState {
    try state.memberships.ensureUnusedCapacity(state.alloc, 1);
    const session = try state.alloc.create(ActiveSessionState);
    errdefer state.alloc.destroy(session);
    session.* = value;
    session.host = state.host;
    try reserveMemberLocked(session, state.host.alloc);
    errdefer session.turn.left_waiting.deinit(state.host.alloc);
    const opener = try takePendingMember(state);
    errdefer opener.drop();
    session.client_writer = frame_writer.Writer.initCallback(session, forwardToMain);
    // The connection defaults for new sessions are copied now, so this session keeps them when its main client changes.
    session.context_limits = state.context_limits;
    session.toolbox_behind = state.toolbox_behind;
    session.auto_compact_percent = state.auto_compact_percent;
    session.context_enabled = state.context_enabled;
    session.session_titles = state.session_titles;
    session.cache_warming = state.cache_warming;
    session.workspace_capture = state.workspace_capture;
    var hooks_enabled = state.experimental_hooks;
    // A session in its own folder takes that folder's settings, as the TUI and `fx ask` do, under
    // the same command line overrides as the connection's.
    if (binding) |staged| {
        const folder = staged.folder;
        session.agent_step_limit = folder.agent_step_limit;
        session.max_tool_result_bytes = folder.max_tool_result_bytes;
        session.context_enabled = folder.context_enabled;
        session.auto_compact_percent = folder.auto_compact_percent;
        session.context_limits = folder.context_limits;
        session.context_limits.applyCommandLine(state.host.cfg.context_limit_overrides);
        session.toolbox_behind = config_runtime.tool_placement.behindToolbox(folder.tool_placement, state.host.cfg.tool_placement_overrides);
        session.first_call_tool_choice = folder.first_call_tool_choice;
        session.session_titles = folder.session_titles;
        session.cache_warming = folder.cache_warming;
        session.workspace_capture = folder.workspace_capture;
        hooks_enabled = folder.experimental_hooks;
    }
    session.turn.capture_home = if (!session.workspace_capture)
        null
    else if (sessionsStore(state.host)) |store|
        store.home
    else
        null;
    session.turn.web_search_runtime = web_search_runtime.Runtime.init(.{ .provider = state.host.cfg.provider_set.gateway.fx_search });
    if (binding) |staged| {
        session.own_workspace = .{};
        try workspace_binding.install(state.alloc, &session.own_workspace, staged);
        session.workspace = &session.own_workspace;
        session.permission_rules = session.own_workspace.permission_rules;
    } else {
        session.workspace = &state.launch;
    }
    session.workspace_root = session.workspace.root;
    errdefer session.own_workspace.deinit(state.alloc);
    openUserHooks(state, session, hooks_enabled);
    errdefer if (comptime !host_target.is_wasm) {
        if (session.user_hooks) |*rt| rt.deinit();
    };
    session.api_key = &.{};
    session.account_id = null;
    session.gateway_team = null;
    try copyDefaultCredential(state, session);
    opener.list_held = true;
    _ = listMemberLocked(session, opener);
    addMembershipLocked(state, session, opener);
    session.providers = configured_providers.holdOrNull(state.providers);
    // Without `follow_supported` no other connection can follow the session.
    if (comptime follow_supported) {
        {
            // A session that is not listed still works on this connection; another
            // connection of the process then cannot follow it, and opens the store.
            const shared = &state.host.shared;
            shared.register(state.alloc, session) catch |err| {
                debug_trace.logf("acp", "event=shared_session_not_registered session={s} err={s}", .{ session.session_id, @errorName(err) });
            };
        }
    }
    return session;
}

/// Opens `session`'s user hooks at the session's own workspace root, so its turns run that
/// workspace's hooks, when `enabled` (its folder's `experimental.hooks`). A runtime that cannot
/// start leaves the session with no hooks.
fn openUserHooks(state: *const ServerState, session: *ActiveSessionState, enabled: bool) void {
    if (comptime host_target.is_wasm) return;
    session.user_hooks = hooks_host.Runtime.init(std.heap.c_allocator, .{
        .enabled = enabled and !state.host.cfg.minimalKernel(),
        .home = state.host.cfg.home_override orelse io_mod.homeDir(),
        .workspace_root = session.workspace_root,
    }) catch |err| blk: {
        debug_trace.logf("hooks", "could not start hooks: {s}", .{@errorName(err)});
        break :blk null;
    };
}

/// Gives `session` its own copy of the default credential.
fn copyDefaultCredential(state: *ServerState, session: *ActiveSessionState) !void {
    const api_key: []u8 = if (state.api_key.len > 0) try state.alloc.dupe(u8, state.api_key) else &.{};
    errdefer if (api_key.len > 0) secret.zeroAndFree(state.alloc, api_key);
    const account_id = if (state.account_id) |id| try state.alloc.dupe(u8, id) else null;
    errdefer if (account_id) |id| state.alloc.free(id);
    const gateway_team = if (state.gateway_team) |team| try state.alloc.dupe(u8, team) else null;
    freeSessionCredential(state.alloc, session);
    session.api_key = api_key;
    session.account_id = account_id;
    session.gateway_team = gateway_team;
    session.credential_source = state.credential_source;
    session.credential_refresh_after_ms = state.credential_refresh_after_ms;
}

fn freeSessionCredential(alloc: Allocator, session: *ActiveSessionState) void {
    if (session.api_key.len > 0) secret.zeroAndFree(alloc, @constCast(session.api_key));
    session.api_key = &.{};
    if (session.account_id) |id| alloc.free(id);
    session.account_id = null;
    if (session.gateway_team) |team| alloc.free(team);
    session.gateway_team = null;
}

/// Closes `session`: stops its turns and answers what waits for them, joins its subagents, and
/// ends every member. Its last holder frees it. Every other session runs on
/// (`tests/tla/acp/AcpSessions.tla` OthersUntouched).
pub fn closeSession(state: *ServerState, session: *ActiveSessionState) void {
    prompt_test_controls.noteSessionClose();
    startClose(state, session);
    cancelAndReapPrompt(state, session);
    clearPendingLegacyUrls(session);
    disableSubagentHost(session);
    closeMembers(session);
    removeMembershipForSession(state, session);
}

/// Ends every membership this connection holds as `fx acp` exits. A session it left while another
/// member still leads stays open: only this membership goes. A session it left with no member closes
/// only when this connection holds it last (`releaseMembershipAt`), so of two connections whose
/// members both left it, one closes it and the other lets go.
fn closeAllSessions(state: *ServerState) void {
    while (state.memberships.items.len > 0) {
        const index = state.memberships.items.len - 1;
        const membership = state.memberships.items[index];
        switch (standing(membership)) {
            .follows => detachFollowerAt(state, index, .left),
            .led => closeSession(state, membership.session),
            .left => releaseMembershipAt(state, index, .left),
        }
    }
}

/// Whether this connection's end closes the session `membership` names: it leads the session, or it
/// has left, no member remains, nobody closed it, and this connection holds it last. A follow is not
/// closed here, and neither is a session another member leads or another holder closes.
fn endsSession(membership: Membership) bool {
    return switch (standing(membership)) {
        .led => true,
        .follows => false,
        .left => lastHolderOfEmpty(membership.session),
    };
}

/// Closes every open session where the connection holds one, before it
/// opens another.
pub fn closeSessionsBeforeOpen(state: *ServerState) void {
    if (holdsOneSession(state)) {
        while (firstSession(state)) |session| {
            startClose(state, session);
            cancelAndReapPrompt(state, session);
            stopSubagentsForSwitch(session);
            closeSession(state, session);
        }
    }
}

/// What a connection that joins a running turn is told when the copy dropped
/// part of the turn's output (`RunningCopy.dropped`). The copy keeps the turn's
/// start, so the part after the limit, up to the join, is what is not shown.
const partial_copy_notice = "fx kept only the start of this turn's output, so part of it isn't shown.";

/// Replays the running turn's copy to `member`, a connection that joins the
/// session: each kept update in the version `member` takes, then the latest
/// progress when `member` lists `sh.fx/turnProgress`, then one notice when the
/// copy dropped updates. The caller holds the session's `session_write_mutex`
/// and `audience_mutex`, so the copy is not changed while it is replayed.
pub fn replayRunningCopy(member: *Member, alloc: Allocator, session: *ActiveSessionState) !void {
    // A joined connection replays the copy, and one exists only where `follow_supported` holds.
    if (comptime !follow_supported) return;
    const copy = &session.turn.running_copy;
    for (copy.entries.items) |entry| {
        if (entry.chunk) |chunk| {
            if (!takesUserChunk(member, chunk)) continue;
            const params = try userChunkParams(alloc, session.session_id, chunk, member.extensions.contains(.session_clients), member.sendsSteerInput());
            defer alloc.free(params);
            try member.writer.writeNotification(alloc, entry.method, params);
            continue;
        }
        const params = (if (memberTakes(member, entry.need)) entry.with else entry.without) orelse continue;
        try member.writer.writeNotification(alloc, entry.method, params);
    }
    if (member.extensions.contains(.turn_progress)) {
        if (copy.progress) |params| try member.writer.writeNotification(alloc, sh_fx.method.session_turn_progress, params);
    }
    if (copy.dropped > 0) try writePartialCopyNotice(member, alloc, session.session_id);
}

/// Sends a prompt that starts a turn to every client that has the session open,
/// except `sender`, the client that sent it. The update is the text, then each
/// image, under one message id, built as a load replays a saved prompt
/// (`sendUserHistoryTurn` in sessions.zig), so the bytes match. The updates also
/// go into the running copy, so a client that joins later gets them once, in its
/// replay. Nothing is sent where `follow_supported` does not hold: there the owner
/// is the only client, and it sent the prompt. The caller holds no lock.
pub fn announcePromptTurn(
    session: *ActiveSessionState,
    sender: ConnectionId,
    alloc: Allocator,
    message_id: []const u8,
    text: []const u8,
    images: []const types.ImageAttachment,
) !void {
    if (comptime !follow_supported) return;
    if (text.len == 0 and images.len == 0) return;
    var audience = lockAudience(session);
    defer audience.unlock();
    if (text.len > 0) {
        _ = try deliverUserChunk(&audience, alloc, session.session_id, .{ .sender = sender, .message_id = message_id, .content = .{ .text = text } });
    }
    for (images) |attachment| {
        var snapshot = image_attachments.loadVerifiedSnapshot(alloc, attachment, .{}) catch |err| {
            if (err == error.OutOfMemory) return err;
            debug_trace.logf("acp", "prompt image unavailable id={d} err={s}", .{ attachment.id, @errorName(err) });
            var unavailable: [96]u8 = undefined;
            const notice = try std.mem.print(&unavailable, "Image #{d} unavailable", .{attachment.id});
            _ = try deliverUserChunk(&audience, alloc, session.session_id, .{ .sender = sender, .message_id = message_id, .content = .{ .text = notice } });
            continue;
        };
        defer snapshot.deinit(alloc);
        _ = try deliverUserChunk(&audience, alloc, session.session_id, .{ .sender = sender, .message_id = message_id, .content = .{ .image = .{
            .media_type = snapshot.media_type,
            .bytes = snapshot.bytes,
        } } });
    }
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

/// Writes the partial-copy notice to `member`: an ACP notice when its client
/// shows them, otherwise an agent message.
fn writePartialCopyNotice(member: *Member, alloc: Allocator, session_id: []const u8) !void {
    var update: std.Io.Writer.Allocating = .init(alloc);
    defer update.deinit();
    if (member.client_notices) {
        try acp_types.writeNotice(&update.writer, "info", partial_copy_notice);
    } else {
        var message_id_storage: acp_types.MessageIdBuffer = undefined;
        const message_id = fx_messages.generateMessageId(&message_id_storage);
        try acp_types.writeAgentMessageChunk(&update.writer, message_id, partial_copy_notice);
    }
    var params: std.Io.Writer.Allocating = .init(alloc);
    defer params.deinit();
    try acp_types.writeSessionUpdate(&params.writer, session_id, update.writer.buffered());
    try member.writer.writeNotification(alloc, "session/update", params.writer.buffered());
}

/// Removes `follower` from `session`'s followers, and reports whether it was
/// listed. The caller holds `session.audience_mutex`.
/// Makes the record for `state` as a client of a session, with `alloc`. The values a turn
/// reads are copied now. The runtimes `state` owned move into the record, because `state`'s
/// frame may end before the session does.
pub fn newMember(alloc: Allocator, state: *ServerState) !*Member {
    const member = try alloc.create(Member);
    errdefer alloc.destroy(member);
    member.* = .{
        .connection_id = state.connection_id,
        .host = state.host,
        .writer = &state.writer,
        .initialized = state.initialized,
        .terminal_ui = state.terminal_ui,
        .client_notices = state.client_notices,
        .client_compaction = state.client_compaction,
        .client_elicitation = state.client_elicitation,
        .extensions = state.extensions,
        .host_tools = state.host_tools,
        .client_info = if (state.client_info) |info| try info.dupe(alloc) else null,
        .terminal_client = state.terminal_client,
        .credential_source = state.credential_source,
        .gateway_source_preference = state.gateway_source_preference,
        .alloc = alloc,
    };
    state.host_tools = .{};
    state.terminal_client = .{};
    return member;
}

/// Makes room for one more member of `session`. Call it before the member is listed, so that
/// listing it cannot fail.
pub fn reserveMemberLocked(session: *ActiveSessionState, alloc: Allocator) Allocator.Error!void {
    try session.members.ensureUnusedCapacity(alloc, 1);
    // Each listed member may be dropped once, so the drop has its place in `left_waiting`.
    try session.turn.left_waiting.reserve(alloc, session.members.items.len);
}

/// Lists `member` as the newest member of `session`, and takes over the list's reference to it.
/// The main client stays the oldest live member. Returns false, listing nothing, when a member for
/// the same connection is listed. Needs the room `reserveMemberLocked` made, and `audience_mutex`.
pub fn listMemberLocked(session: *ActiveSessionState, member: *Member) bool {
    for (session.members.items) |listed| {
        if (listed.connection_id == member.connection_id) return false;
    }
    if (session.last_main) |last| {
        session.last_main = null;
        last.drop();
    }
    session.members.appendAssumeCapacity(member);
    session.list_dirty = true;
    return true;
}

/// Lists `state` as a follower of a session a test builds by hand, with its membership.
pub fn joinMemberForTest(session: *ActiveSessionState, state: *ServerState) !void {
    try reserveMemberLocked(session, state.host.alloc);
    try state.memberships.ensureUnusedCapacity(state.alloc, 1);
    const member = try newMember(state.host.alloc, state);
    if (!listMemberLocked(session, member)) {
        member.destroy();
        return;
    }
    addMembershipLocked(state, session, member);
}

/// The number of sessions this connection follows, for a test.
pub fn followingCountForTest(state: *ServerState) usize {
    var count: usize = 0;
    for (state.memberships.items) |membership| {
        if (standing(membership) == .follows) count += 1;
    }
    return count;
}

/// The number of followers a test session lists: its members other than the opener.
pub fn followerCountForTest(session: *const ActiveSessionState) usize {
    return session.members.items.len -| 1;
}

/// Adds `state` as the opener of a session that a test builds by hand, with its membership. The
/// test frees the session with `freeMembers`.
pub fn attachOpenerForTest(session: *ActiveSessionState, state: *ServerState) !void {
    session.audience_mutex = .init;
    session.members = .empty;
    session.last_main = null;
    session.holders = 0;
    session.closed = false;
    session.turn.left_waiting = .{};
    try reserveMemberLocked(session, state.host.alloc);
    try state.memberships.ensureUnusedCapacity(state.alloc, 1);
    const opener = try newMember(state.host.alloc, state);
    _ = listMemberLocked(session, opener);
    addMembershipLocked(state, session, opener);
}

/// Drops the membership a test made for `session`, and its reference, so the test state stays usable.
pub fn dropMembershipForTest(state: *ServerState, session: *ActiveSessionState) void {
    for (state.memberships.items, 0..) |membership, index| {
        if (membership.session != session) continue;
        removeMembershipAt(state, index);
        return;
    }
}

/// Frees a test session's member list and each membership a test made for it, and the list
/// itself once no membership is left. A test defers it right after it attaches the session.
pub fn releaseTestSession(state: *ServerState, session: *ActiveSessionState) void {
    var index = state.memberships.items.len;
    while (index > 0) {
        index -= 1;
        if (state.memberships.items[index].session != session) continue;
        removeMembershipAt(state, index);
    }
    freeMembers(session, state.host.alloc);
    if (state.memberships.items.len == 0) {
        state.memberships.deinit(state.alloc);
        state.memberships = .empty;
    }
}

/// Drops a test state's memberships and their references, without closing the sessions a test
/// built by hand. The test frees the session's member list with `freeMembers` first.
pub fn releaseMembershipsForTest(state: *ServerState) void {
    for (state.memberships.items) |membership| membership.member.drop();
    state.memberships.deinit(state.alloc);
}

/// Takes the live member for `connection_id` out of the audience and makes its record gone.
/// The oldest remaining member becomes the main. Returns whether a member remains; with none,
/// the main stays the record of the member that left last. The caller holds `audience_mutex`.
pub fn removeMemberLocked(session: *ActiveSessionState, connection_id: ConnectionId) bool {
    for (session.members.items, 0..) |listed, index| {
        if (listed.connection_id != connection_id) continue;
        _ = session.members.orderedRemove(index);
        session.list_dirty = true;
        markMemberGone(listed);
        releaseLeftLocked(session, listed);
        break;
    }
    prompt_test_controls.noteMemberRemoved();
    markOwedRequests(session, connection_id);
    if (session.members.items.len == 0) return false;
    // Only where follow_supported holds can another member take the session.
    if (comptime !follow_supported) return false;
    clearWriterDrop(session);
    return true;
}

/// Drops the list's reference to a record that left. The last member to leave hands its reference
/// to `last_main`, so a kept turn can still read the main client. The caller holds `audience_mutex`.
fn releaseLeftLocked(session: *ActiveSessionState, left: *Member) void {
    if (session.members.items.len == 0) {
        session.last_main = left;
        return;
    }
    left.drop();
}

/// Marks `member` gone before its connection's frame ends, so nothing writes through its writer
/// after that. Takes `legacy_url_mutex`, so a completion that is being written finishes first.
fn markMemberGone(member: *Member) void {
    member.legacy_url_mutex.lockUncancelable(io_mod.getIo());
    defer member.legacy_url_mutex.unlock(io_mod.getIo());
    member.gone = true;
}

/// Whether the record of `connection_id` is the session's only live member, so that its leave
/// leaves the session with no member. Takes `audience_mutex`.
fn isOnlyMember(session: *ActiveSessionState, connection_id: ConnectionId) bool {
    var audience = lockAudience(session);
    defer audience.unlock();
    return session.members.items.len == 1 and session.members.items[0].connection_id == connection_id;
}

/// A client leaves `session`: its input ended (`leave` is `.left`), or it closed the session (`.closed`).
/// Its record leaves the audience under `audience_mutex`. Returns whether a member remains. The caller
/// removes the session from its own lists, on its own thread.
pub fn leaveMember(state: *ServerState, session: *ActiveSessionState, leave: FollowerLeave) bool {
    // The leaver's waiting input is withdrawn only when another member remains to take the turn. A close
    // answers it, because the client is still there to read the answer; an ended input has no reader. The
    // last member's close leaves it to the session's close, which ends all work.
    const member = ownMember(state, session);
    var taken: prompt_line.Drained = .{};
    defer taken.deinit(member.alloc);
    // A client that joins before the one step below is a member when the leave decides, so the leaver's
    // input is withdrawn for it (`leave_window_hook` lets a test join there).
    if (comptime builtin.is_test) if (leave_window_hook) |hook| hook(session);
    const remains = leaveWithInput(member, session, leave, .others_remain, true, leave == .closed, &taken);
    finishFollowerWithdrawal(member, session, &taken, leave);
    return remains;
}

/// Which leaves take the leaver's waiting input with it.
const LeaveInputRule = enum {
    /// Only while another member remains (`leaveMember`).
    others_remain,
    /// On a close, or while another member remains (`detachFollowerAt`).
    close_or_others_remain,
};

/// Takes `member`'s record out of `session`'s audience, and its waiting input with it when `rule` says
/// so for the members at that moment. A leaver that leaves no member behind is the last member, and the
/// last member's input end keeps its queued prompts and steers, which run (src/protocol/spec/sh-fx.md
/// "Keeping turns after a disconnect"; `tests/tla/acp/AcpSessionStaysOpen.tla` LastInputEndKeepsQueue).
/// The decision, the removal and the take are one step for every other leave and every turn: the line
/// lock is held around the audience hold that decides and removes, and the steering runtime's lock is
/// taken inside that (line, audience, steering; see `session_write_mutex`). With `mark_ended`, an ended
/// input is recorded on the record before it leaves. The withdrawn input goes to `taken`, for
/// `finishFollowerWithdrawal`. Returns whether a member remains.
fn leaveWithInput(
    member: *Member,
    session: *ActiveSessionState,
    leave: FollowerLeave,
    rule: LeaveInputRule,
    mark_ended: bool,
    /// The caller closes the session when no member remains (`handleCloseSession`), so that answer is the
    /// decision to close.
    close_when_last: bool,
    taken: *prompt_line.Drained,
) bool {
    lockLine(session);
    var line_held = true;
    defer if (line_held) session.turn.waiting_prompts.unlock();
    var audience = lockAudience(session);
    defer audience.unlock();
    const listed = findMemberLocked(session, member.connection_id);
    const others = listed != null and session.members.items.len > 1;
    const withdraws = follow_supported and listed != null and switch (rule) {
        .others_remain => others,
        .close_or_others_remain => leave == .closed or others,
    };
    if (withdraws) takeLeaverInputLocked(member, session, taken);
    // A kept turn that is left with no member reads the record that left last (`mainLocked`), so its
    // input must already say that it has ended.
    if (mark_ended and leave == .left) {
        if (listed) |record| markInputEndedLocked(record);
    }
    const remains = removeMemberLocked(session, member.connection_id);
    if (close_when_last and !remains) session.close_decided = true;
    // The line goes first: the audience's unlock may write the list of clients.
    session.turn.waiting_prompts.unlock();
    line_held = false;
    return remains;
}

/// Moves `member`'s late steers and queued prompts out of the line, and its steers that the running
/// turn has not taken out of the steering runtime, into `taken`. Both moves allocate before they remove
/// anything, so a failure leaves that part of the input where it was, and it is traced. The caller holds
/// the line lock.
fn takeLeaverInputLocked(member: *Member, session: *ActiveSessionState, taken: *prompt_line.Drained) void {
    taken.* = session.turn.waiting_prompts.takeFromLocked(member.alloc, member.connection_id) catch |err| {
        debug_trace.logf("acp", "event=waiting_input_kept session={s} reason=out_of_memory err={s}", .{ session.session_id, @errorName(err) });
        return;
    };
    session.turn.steering.takeRequestsFrom(member.alloc, member.connection_id, &taken.late) catch |err| {
        debug_trace.logf("acp", "event=waiting_input_kept session={s} reason=out_of_memory err={s}", .{ session.session_id, @errorName(err) });
    };
}

/// Answers each request that `leaver` still owes `session` and nobody has answered yet with `no_client`, and
/// drops the leaver's open copy of each permission question: the others keep the question.
fn markOwedRequests(session: *ActiveSessionState, leaver: ConnectionId) void {
    const io = io_mod.getIo();
    session.turn.outbound.mutex.lockUncancelable(io);
    defer session.turn.outbound.mutex.unlock(io);
    var pending = session.turn.outbound.pending.iterator();
    while (pending.next()) |entry| {
        if (entry.key_ptr.connection != leaver or entry.value_ptr.response != null) continue;
        if (entry.value_ptr.question != null) continue;
        entry.value_ptr.response = .{ .no_client = true };
    }
    dropOpenCopiesLocked(session, leaver);
    session.turn.outbound.cond.broadcast(io);
}

/// A new main has not failed, so the forwarding writer's drop flag, which a failed write
/// to the old main set, is cleared.
fn clearWriterDrop(session: *ActiveSessionState) void {
    const io = io_mod.getIo();
    session.client_writer.mutex.lockUncancelable(io);
    defer session.client_writer.mutex.unlock(io);
    session.client_writer.dropping = false;
}

/// How this connection stands in a session, read once under `audience_mutex`: `led` when its
/// record is the live main client, `follows` when another record is, and `left` when its record left.
const Standing = enum { led, follows, left };

fn standing(membership: Membership) Standing {
    var audience = lockAudience(membership.session);
    defer audience.unlock();
    if (membership.member.gone or membership.session.closed) return .left;
    if (mainLocked(membership.session) == membership.member) return .led;
    return .follows;
}

fn leadsMembership(membership: Membership) bool {
    return standing(membership) == .led;
}

/// The index of this connection's membership of the session `session_id` names, or null.
fn membershipIndex(state: *const ServerState, session_id: []const u8) ?usize {
    for (state.memberships.items, 0..) |membership, index| {
        if (std.mem.eql(u8, membership.session.session_id, session_id)) return index;
    }
    return null;
}

/// Whether this connection follows `session_id`: it has the session open, and another record leads it.
pub fn followsSession(state: *ServerState, session_id: []const u8) bool {
    const index = membershipIndex(state, session_id) orelse return false;
    return standing(state.memberships.items[index]) == .follows;
}

/// Adds `member` as this connection's membership of `session`, with a hold on the record. The
/// caller reserved room in `memberships`, and holds `audience_mutex` or owns a session not yet shared.
pub fn addMembershipLocked(state: *ServerState, session: *ActiveSessionState, member: *Member) void {
    member.hold();
    session.holders += 1;
    state.memberships.appendAssumeCapacity(.{ .session = session, .member = member });
}

/// Removes the membership at `index`: this connection stops having the session open. It drops the
/// membership's hold on the record, and frees the session when it is closed and this was its last
/// holder. Only this connection's reader thread calls it.
fn removeMembershipAt(state: *ServerState, index: usize) void {
    const session = state.memberships.items[index].session;
    var audience = lockAudience(session);
    const freed = lowerHoldersLocked(session);
    audience.unlock();
    finishRemovalAt(state, index, freed);
}

/// Lowers `session`'s holder count by the caller's hold, and returns whether the session is closed
/// and that was its last holder, so the caller frees it. The caller holds `audience_mutex`.
fn lowerHoldersLocked(session: *ActiveSessionState) bool {
    session.holders -= 1;
    return session.closed and session.holders == 0;
}

/// Takes the membership at `index` off this connection's list, after its hold was counted out
/// (`lowerHoldersLocked`), drops its hold on the record, and frees the session when `freed`.
fn finishRemovalAt(state: *ServerState, index: usize, freed: bool) void {
    const membership = state.memberships.orderedRemove(index);
    membership.member.drop();
    if (freed) destroySession(state, membership.session);
}

/// Removes this connection's membership of `session`, if it has one.
pub fn removeMembershipForSession(state: *ServerState, session: *ActiveSessionState) void {
    for (state.memberships.items, 0..) |membership, index| {
        if (membership.session == session) return removeMembershipAt(state, index);
    }
}

/// Forgets this connection's membership of `session_id`, if it has one.
pub fn forgetFollowing(state: *ServerState, session_id: []const u8) void {
    const index = membershipIndex(state, session_id) orelse return;
    removeMembershipAt(state, index);
}

/// Why a connection stops following a session. `closed`: it closed the session and
/// still hears its answers. `left`: its connection ended or its writes failed, so
/// it hears nothing more.
pub const FollowerLeave = enum { closed, left };

/// Ends `state`'s follow of `session_id`: its record leaves the session, and the input it still
/// has waiting is withdrawn, unless it is the last member and its input ended (`leaveWithInput`).
/// Its membership ends too.
pub fn detachFollower(state: *ServerState, session_id: []const u8, leave: FollowerLeave) void {
    // A follower can exist only where `follow_supported` holds.
    if (comptime !follow_supported) return;
    const index = membershipIndex(state, session_id) orelse return;
    detachFollowerAt(state, index, leave);
}

fn detachFollowerAt(state: *ServerState, index: usize, leave: FollowerLeave) void {
    const membership = state.memberships.items[index];
    debug_trace.logf("acp", "event=follower_detached session={s} reason={s}", .{
        membership.session.session_id,
        switch (leave) {
            .closed => "close",
            .left => "connection_end",
        },
    });
    if (leave == .closed) answerClosingTurn(state, membership.session);
    // The standing this connection read may be stale: whether its input leaves with it is decided by
    // the members at the leave. A record that a drop already took out has nothing left to withdraw.
    {
        const alloc = membership.member.alloc;
        var taken: prompt_line.Drained = .{};
        defer taken.deinit(alloc);
        _ = leaveWithInput(membership.member, membership.session, leave, .close_or_others_remain, false, false, &taken);
        finishFollowerWithdrawal(membership.member, membership.session, &taken, leave);
    }
    releaseMembershipAt(state, index, leave);
}

/// Ends this connection's membership of `session` after its record left the session's members.
pub fn releaseMembershipForSession(state: *ServerState, session: *ActiveSessionState, leave: FollowerLeave) void {
    for (state.memberships.items, 0..) |membership, index| {
        if (membership.session == session) return releaseMembershipAt(state, index, leave);
    }
}

/// Ends the membership at `index` after its record left the session's members. The last holder of a
/// session that has no member left and that nobody closed closes it, as `closeAllSessions` closes a
/// session its connection left with no member. Two clients that end at once can each see the other as
/// a member while they read their own standing, and each then only lets go of the session; the holder
/// count names one of them last, because each holder looks at it and lowers it in one step
/// (`keepIfLastHolder`). When the leaver's input ended (`left`),
/// the running turn runs to its end only when the leaver kept it or a client that keeps started it;
/// otherwise it stops. The queued prompts and steers run after it either way, and the session closes
/// when they end (src/protocol/spec/sh-fx.md "Keeping turns after a disconnect";
/// `tests/tla/acp/AcpSessionStaysOpen.tla` LastLeaveStopsUnkeptTurn and LastInputEndKeepsQueue). A
/// close stops all work, as every last close does (LastCloseEndsQueuedWork).
fn releaseMembershipAt(state: *ServerState, index: usize, leave: FollowerLeave) void {
    const membership = state.memberships.items[index];
    if (!keepIfLastHolder(state, index, .not_last, leave != .left)) return;
    debug_trace.logf("acp", "event=session_closed_by_last_holder session={s}", .{membership.session.session_id});
    if (leave == .left) {
        // Each call takes the line lock first, with no other lock of the session held. The stdio
        // connection's end loop has already decided, and traced, what its input end does with a
        // running turn, and its reap has ended the turn by the time it gets here, so only a running
        // turn is decided and traced, once for each input end.
        if (sessionPromptRunning(membership.session)) {
            const keeps = keepsTurns(membership.member) or runningTurnKeeps(membership.session);
            if (!keeps) handleCancel(membership.session, false);
            traceLastInputEnd(membership.session, membership.member.connection_id, keeps);
        }
        reapSessionPrompt(membership.session, true);
        // A client that joined during the wait keeps the session: this holder only lets go of it, and
        // that client's leave closes it later (`tests/tla/acp/AcpSessionStaysOpen.tla`
        // StaysOpenWhileMember, mutant-b-wait-no-recheck).
        if (!keepIfLastHolder(state, index, .joined_during_wait, true)) return;
    }
    prompt_test_controls.noteCloseDecided();
    closeSession(state, membership.session);
}

/// Whether the caller's hold is the last one on `session`, which nobody closed and which has no member
/// left. The caller holds `audience_mutex`.
fn lastHolderOfEmptyLocked(session: *const ActiveSessionState) bool {
    return !session.closed and session.holders == 1 and session.members.items.len == 0;
}

/// `lastHolderOfEmptyLocked` under `audience_mutex`. A look only: the answer can change once the
/// lock is let go, so a holder that closes or lets go on it decides in `keepIfLastHolder`.
fn lastHolderOfEmpty(session: *ActiveSessionState) bool {
    var audience = lockAudience(session);
    defer audience.unlock();
    return lastHolderOfEmptyLocked(session);
}

/// Why a holder looks at whether it holds a session last: as it leaves, or again after it waited
/// for the kept work, when a client may have joined meanwhile.
const HolderLook = enum { not_last, joined_during_wait };

/// Keeps this connection's hold on the session of the membership at `index`, and returns true, when
/// that hold is the last one on a session that nobody closed and that has no member left: the
/// caller then closes it. Otherwise it lets go of the membership and returns false. The look and the
/// lower holder count are one hold of `audience_mutex`, which a join also takes to list its member.
/// So of two holders that let go at once, the second sees the first one's hold gone and closes the
/// session (`tests/tla/acp/AcpSessionStaysOpen.tla` LastHolderCloses, mutant-b-stale-holders). The
/// caller holds no other lock of the session.
fn keepIfLastHolder(state: *ServerState, index: usize, look: HolderLook, decides: bool) bool {
    const session = state.memberships.items[index].session;
    var audience = lockAudience(session);
    if (lastHolderOfEmptyLocked(session)) {
        // A true answer that the caller closes on is the decision: from here no client joins.
        if (decides) session.close_decided = true;
        audience.unlock();
        return true;
    }
    if (look == .joined_during_wait) debug_trace.logf("acp", "event=session_kept_by_joiner session={s}", .{session.session_id});
    const freed = lowerHoldersLocked(session);
    audience.unlock();
    prompt_test_controls.noteHolderLetsGo();
    finishRemovalAt(state, index, freed);
    return false;
}

/// The live member record for `connection_id`, or null. The caller holds `audience_mutex`.
pub fn findMemberLocked(session: *ActiveSessionState, connection_id: ConnectionId) ?*Member {
    for (session.members.items) |listed| {
        if (listed.connection_id == connection_id) return listed;
    }
    return null;
}

/// Frees the member lists of `session` a test built by hand, and the references they keep.
pub fn freeMembers(session: *ActiveSessionState, alloc: Allocator) void {
    for (session.members.items) |member| member.drop();
    session.members.deinit(alloc);
    session.turn.left_waiting.deinit(alloc);
    session.turn.left_waiting = .{};
    if (session.last_main) |last| last.drop();
    session.last_main = null;
}

/// Ends the input that a leaving client took with it (`leaveWithInput`): its late steers, its queued
/// prompts, and its steers that the running turn had not taken. A steer a turn took stays with the
/// turn. Each withdrawn entry's record is marked withdrawn in the session log, and each is traced. For
/// a `closed` client, which is still connected, each withdrawn prompt and steer gets the cancelled
/// answer that the owner's close gives its drained input, and the answers are written before the
/// close's own answer. A client that `left` gets no write. The caller holds none of the session's
/// locks. A member dropped under the audience lock goes through `dropFollowerInputLocked`.
fn finishFollowerWithdrawal(state: *Member, session: *ActiveSessionState, taken: *const prompt_line.Drained, leave: FollowerLeave) void {
    if (comptime !follow_supported) return;
    withdrawLeavingInputs(session, taken.late.items, taken.queue.items);
    for (taken.late.items) |steer| {
        traceWaitingInputDropped(session, steer.request_id, leave);
        if (leave == .closed) writeCancelledAnswer(state, steer.request_id);
    }
    for (taken.queue.items) |queued| {
        traceWaitingInputDropped(session, queued.msg.id, leave);
        if (leave == .closed) if (queued.msg.id) |id| writeCancelledAnswer(state, id);
    }
}

/// Withdraws what a member that the audience dropped (a failed write, or a client that is gone)
/// still has waiting, as `finishFollowerWithdrawal` does for one that `left`. The caller holds the
/// audience lock, which comes after the line lock, so the member's steers in the running turn
/// leave now, and its late steers and queued prompts leave the line at the line's next hold
/// (`left_waiting`, `lockLine`), before anything can take them.
fn dropFollowerInputLocked(member: *Member, session: *ActiveSessionState) void {
    if (comptime !follow_supported) return;
    var steers: std.ArrayList(libfx_steering.Steer) = .empty;
    defer {
        libfx_steering.freeSteers(member.alloc, steers.items);
        steers.deinit(member.alloc);
    }
    session.turn.steering.takeRequestsFrom(member.alloc, member.connection_id, &steers) catch |err| {
        debug_trace.logf("acp", "event=waiting_input_kept session={s} reason=out_of_memory err={s}", .{ session.session_id, @errorName(err) });
    };
    withdrawLeavingInputs(session, steers.items, &.{});
    for (steers.items) |steer| traceWaitingInputDropped(session, steer.request_id, .left);
    if (!session.turn.left_waiting.add(.{ .connection_id = member.connection_id, .alloc = member.alloc })) {
        debug_trace.logf("acp", "event=waiting_input_kept session={s} reason=no_room", .{session.session_id});
    }
}

/// Writes the cancelled answer to `state`'s own connection, the answer the owner's
/// close gives input it drains (`answerCancelled`): `-32800`, "Request cancelled".
fn writeCancelledAnswer(state: *Member, id: jsonrpc.RequestId) void {
    const answer: Answer = .{ .rpc_error = .{
        .code = ErrorCode.request_cancelled,
        .message = "Request cancelled",
    } };
    writeAnswer(state.writer, state.alloc, id, answer) catch |err| debug_trace.logf("acp", "failed to answer withdrawn input err={s}", .{@errorName(err)});
}

/// Traces one waiting input that a follower's leave withdraws. The reason says
/// whether the follower closed the session or left.
fn traceWaitingInputDropped(session: *const ActiveSessionState, id: ?jsonrpc.RequestId, leave: FollowerLeave) void {
    var buf: [32]u8 = undefined;
    debug_trace.logf("acp", "event=waiting_input_dropped session={s} request={s} reason={s}", .{
        session.session_id,
        requestText(id, &buf),
        switch (leave) {
            .closed => "follower_closed",
            .left => "follower_left",
        },
    });
}

/// Ends the session's membership as it closes: every record leaves the audience, and the
/// session is marked closed. Its last holder frees it (`removeMembershipAt`).
fn closeMembers(session: *ActiveSessionState) void {
    var audience = lockAudience(session);
    defer audience.unlock();
    session.closed = true;
    for (session.members.items) |member| {
        markMemberGone(member);
        debug_trace.logf("acp", "event=follower_dropped session={s} reason=session_closed", .{session.session_id});
        member.drop();
    }
    session.members.clearRetainingCapacity();
    if (session.last_main) |last| {
        session.last_main = null;
        last.drop();
    }
}

/// The client closes `session`, or opens another where the connection holds
/// one: its subagents stop as cancelled and owe no report, and nothing they
/// posted for it stays (D41, D97; the app does the same in `stopSet`). The
/// tree closes first, so no work the stop ends owes a report, and the host is
/// joined before the queue is dropped, so nothing posts after it. A quit
/// leaves reports owed and loses no queue it could keep, so it does not call
/// this, and neither does opening another session where the connection holds
/// many: every other session keeps its subagents. Call this before
/// `closeSession`.
pub fn stopSubagentsForSwitch(session: *ActiveSessionState) void {
    stopSubagentHost(session, .close_tree);
    dropQueuedMail(session, "session_switch");
}

/// Drops the mail `postAcpReport` queued for `session` that no prompt took,
/// and names each item in the trace with `reason`. A report that was owed
/// stays owed in the session's log, which posts it again when the session
/// opens. A message a child sent is in no log of the parent, so a drop of it
/// leaves only the child's own log and the trace line.
fn dropQueuedMail(session: *ActiveSessionState, reason: []const u8) void {
    const alloc = std.heap.c_allocator;
    session.report_mutex.lockUncancelable(io_mod.getIo());
    defer session.report_mutex.unlock(io_mod.getIo());
    const Drop = struct {
        session: *ActiveSessionState,
        reason: []const u8,

        fn decide(self: *@This(), place: usize, queued: *const worker_runtime.QueuedPrompt) bool {
            const call: ?*const ReportCall = if (place < self.session.report_calls.items.len) &self.session.report_calls.items[place] else null;
            debug_trace.logf("acp", "event=subagent_mail_dropped session={s} kind={s} child={s} work={s} reason={s}", .{
                self.session.session_id,
                @tagName(queued.mail),
                if (call) |value| value.child_id else "",
                if (call) |value| value.work_id else "",
                self.reason,
            });
            return true;
        }
    };
    var drop: Drop = .{ .session = session, .reason = reason };
    _ = session.worker.discardQueuedWhere(alloc, &drop, Drop.decide);
    for (session.report_calls.items) |*call| call.deinit(alloc);
    session.report_calls.shrinkRetainingCapacity(0);
}

/// Loads the process's sandbox policy once. A second `initialize`, on this connection or another,
/// keeps the policy the first one loaded: open sessions hold its pointer, and loading again would
/// leave the first policy unreleased. `Host.deinit` frees it.
fn loadSandboxPolicyOnce(host: *Host) void {
    if (comptime host_target.is_wasm) return;
    if (host.sandbox_policy != null) return;
    host.sandbox_policy = sandbox_policy.loadForProcess(host.alloc);
}

fn destroySession(state: *ServerState, active: *ActiveSessionState) void {
    // Every ACP session end comes here, including a session that a new one replaces. The user's
    // SessionEnd hooks see it while its id is still alive, and so does the sandbox.
    if (comptime !host_target.is_wasm) {
        if (active.hooksRuntime()) |rt| rt.endSession(active.session_id, if (state.ending) "exit" else "other");
        if (state.host.sandbox_policy) |policy| policy.remote.forgetSession(active.session_id);
    }
    // The session's requests end with it. Each answer that nobody took is freed here.
    var pending = active.turn.outbound.pending.valueIterator();
    while (pending.next()) |entry| {
        if (entry.response) |*response| response.deinit(state.alloc);
    }
    active.turn.outbound.pending.deinit(state.alloc);
    if (active.title_task) |task| {
        debug_trace.logf("session", "event=title_generation_dropped reason=session_release", .{});
        task.destroy();
    }
    state.alloc.free(active.session_id);
    state.alloc.free(active.model);
    if (active.client_system_prompt.len > 0) state.alloc.free(active.client_system_prompt);
    active.tool_identities.deinit(state.alloc);
    active.turn.steering.deinit(state.alloc);
    {
        // Closing answers what waits first, so anything left here is lost.
        active.turn.waiting_prompts.lock();
        const late = active.turn.waiting_prompts.late.items.len;
        const queued = active.turn.waiting_prompts.queue.items.len;
        active.turn.waiting_prompts.unlock();
        if (late + queued > 0) {
            debug_trace.logf("acp", "dropped waiting prompts steers={d} queued={d} reason=session_release", .{ late, queued });
        }
    }
    active.turn.waiting_prompts.deinit(state.alloc);
    active.turn.left_waiting.deinit(state.host.alloc);
    if (active.journal) |*journal| journal.deinit(state.alloc);
    active.staged_images.deinit(state.alloc);
    types.freePermissionGrantSlice(state.alloc, active.session_grants);
    if (comptime !host_target.is_wasm) {
        // Its servers stop on a thread of their own, so closing one session
        // never holds up another's requests; `deinit` waits for them.
        if (state.host.cfg.allowsAcpMcp()) if (active.mcp_host) |h| h.stop();
    }
    active.session_rt.deinit(state.alloc);
    // Before the session closes: a start capture still running uses it.
    active.turn.turn_capture.deinit();
    if (comptime has_v2_session_store) {
        if (active.v2) |v2| v2.close();
    }
    if (active.wasm_state) |*wasm_state| wasm_state.deinit(state.alloc);
    if (active.wasm_revision) |revision| state.alloc.free(revision);
    active.worker.deinit(std.heap.c_allocator);
    for (active.report_calls.items) |*call| call.deinit(std.heap.c_allocator);
    active.report_calls.deinit(std.heap.c_allocator);
    active.turn.web_search_runtime.deinit();
    freeSessionCredential(state.alloc, active);
    configured_providers.dropOrNull(active.providers);
    // The copy goes before the store is freed; a turn's copy is never kept past its session.
    active.turn.running_copy.release(state.alloc, .session_released);
    // Each follower is owned by its own connection; only the list is freed here.
    active.members.deinit(state.host.alloc);
    if (comptime !host_target.is_wasm) {
        if (active.user_hooks) |*rt| rt.deinit();
    }
    active.own_workspace.deinit(state.alloc);
    state.alloc.destroy(active);
}

pub fn enableSubagentHost(session: *ActiveSessionState) void {
    disableSubagentHost(session);
    const v2 = session.v2 orelse return;
    if (!sessionHost(session).cfg.allowsNativeTools()) return;
    enableSubagentHostV2(session, v2);
}

/// The process host of `session`, read through its main client's record. The host outlives
/// every record, so the pointer stays valid after the hold ends.
fn sessionHost(session: *ActiveSessionState) *Host {
    const main_record = holdMain(session);
    defer main_record.drop();
    return main_record.host;
}

/// Subagents on v2 keep their state in the session's log (D22). A host that
/// cannot start leaves them off and says why, as on v1.
fn enableSubagentHostV2(active: *ActiveSessionState, v2: *session_adapter.Session) void {
    const main_record = holdMain(active);
    defer main_record.drop();
    const alloc = main_record.alloc;
    const children = alloc.create(subagent_child_state.V2Children) catch |err| {
        debug_trace.logf("acp", "subagent host unavailable session={s} err={s}", .{ active.session_id, @errorName(err) });
        return;
    };
    children.* = subagent_child_state.V2Children.init(alloc, v2, active.workspace_root);
    active.subagent_host = subagent_tool_host.Runtime.create(
        alloc,
        children,
        .{ .context = active, .resolve_fn = resolveSubagentAuthority, .parent_permission_mode_fn = acpParentPermissionMode },
        .{ .context = active, .run_fn = prompt_handler.runSubagentChild },
    ) catch |err| {
        debug_trace.logf("acp", "subagent host unavailable session={s} err={s}", .{ active.session_id, @errorName(err) });
        children.deinit();
        alloc.destroy(children);
        return;
    };
    // A child whose profile lists a tool kept behind toolbox keeps toolbox.
    active.subagent_host.?.authority_resolver.toolbox_behind = &active.toolbox_behind;
    active.subagent_host.?.report_sink = .{ .context = active, .post_fn = postAcpReport };
    active.subagent_v2_children = children;
    // What a restart left owed reaches the session as its next turns.
    active.subagent_host.?.resumeReports(v2);
}

/// The host's report sink: queues the report or message for the prompt,
/// which runs it as the session's next turn once its own turn ends.
fn postAcpReport(
    raw: ?*anyopaque,
    _: *subagent_tool_host.Runtime,
    delivery: subagent_tool_host.Delivery,
) subagent_tool_host.PostReportError!void {
    const session: *ActiveSessionState = @ptrCast(@alignCast(raw.?));
    const alloc = std.heap.c_allocator;
    const text = switch (delivery) {
        .report => |report| try subagent_reports.message(alloc, report, session.max_tool_result_bytes),
        .message => |message| try subagent_reports.messageText(alloc, message.agent, message.child_id, message.text, session.max_tool_result_bytes, null, message.user_typed),
    };
    var owns_text = true;
    defer if (owns_text) alloc.free(text);
    var call = try ReportCall.init(alloc, delivery);
    var owns_call = true;
    defer if (owns_call) call.deinit(alloc);
    session.report_mutex.lockUncancelable(io_mod.getIo());
    defer session.report_mutex.unlock(io_mod.getIo());
    try session.report_calls.append(alloc, call);
    owns_call = false;
    session.worker.postMail(alloc, .{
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
        var dropped = session.report_calls.pop().?;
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
pub const ReportCall = struct {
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

/// What the oldest queued report answers, owned by the caller. Null when
/// the queue holds none.
pub fn takeReportCall(session: *ActiveSessionState) ?ReportCall {
    session.report_mutex.lockUncancelable(io_mod.getIo());
    defer session.report_mutex.unlock(io_mod.getIo());
    if (session.report_calls.items.len == 0) return null;
    return session.report_calls.orderedRemove(0);
}

/// The permission mode `session` works in now. `applySessionMode` writes it under `subagent_authority_mutex`,
/// so this read takes that lock and holds nothing else.
pub fn liveSessionPermissionMode(host: *Host, session: *ActiveSessionState) types.PermissionMode {
    host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    defer host.subagent_authority_mutex.unlock(io_mod.getIo());
    return session.permission_mode;
}

/// The mode id `session` works in now, read under the same lock. The ids are string literals in the built-in
/// mode table, so the slice stays valid after the lock is released.
pub fn liveSessionModeId(host: *Host, session: *ActiveSessionState) []const u8 {
    host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    defer host.subagent_authority_mutex.unlock(io_mod.getIo());
    return session.mode;
}

/// The mode `session` works in now and the permission mode it enforces, read in one hold of the lock
/// `session/set_mode` writes them under, so both come from the same mode. The caller holds no lock after
/// the line in the session's order (see `ActiveSessionState.session_write_mutex`).
fn liveSessionMode(host: *Host, session: *ActiveSessionState) StartingMode {
    host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    defer host.subagent_authority_mutex.unlock(io_mod.getIo());
    return .{ .id = session.mode, .permission_mode = session.permission_mode };
}

/// The authority resolver's parent mode for `parent_id`: the root session's live mode. A child with no mode of
/// its own or from its profile follows it on each tool call, as a TUI child follows its root
/// (`src/core/app/app_session_runtime.zig` subagentParentPermissionMode).
fn acpParentPermissionMode(raw: ?*anyopaque, _: Allocator, parent_id: []const u8) ?types.PermissionMode {
    const active: *ActiveSessionState = @ptrCast(@alignCast(raw.?));
    if (!std.mem.eql(u8, active.session_id, parent_id)) return null;
    return liveSessionPermissionMode(sessionHost(active), active);
}

fn resolveSubagentAuthority(
    raw: ?*anyopaque,
    alloc: Allocator,
    root_id: []const u8,
) subagent_authority.HostResolveError!subagent_authority.HostAuthority {
    const active: *ActiveSessionState = @ptrCast(@alignCast(raw.?));
    const main_record = holdMain(active);
    defer main_record.drop();
    const state = main_record;
    if (!std.mem.eql(u8, active.session_id, root_id)) {
        return error.HostAuthorityUnavailable;
    }
    state.host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    defer state.host.subagent_authority_mutex.unlock(io_mod.getIo());
    const mcp = if (state.host.cfg.allowsAcpMcp()) active.mcp_host else null;
    const integrations = if (mcp) |h|
        h.catalog.snapshotToolNames(alloc)
    else
        alloc.alloc([]u8, 0);
    const owned_integrations = integrations catch return error.OutOfMemory;
    defer {
        for (owned_integrations) |name| alloc.free(name);
        alloc.free(owned_integrations);
    }
    var mcp_view: ?mcp_access_policy.View = if (mcp) |h|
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
                    .registry = state.host.cfg.mode_registry,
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
/// (`tests/tla/session_manager/Wiring.tla` ParentOutlivesChildren). Two callers can
/// stop one session's host at once, such as the last holder's end and a session/close
/// from a client that joined after that end looked at the session. The host and its
/// children leave the session in one hold of `audience_mutex`, taken alone, so only
/// the first caller stops them, outside the lock, and the other finds none.
pub fn disableSubagentHost(session: *ActiveSessionState) void {
    stopSubagentHost(session, .keep_tree);
}

/// Whether a stop closes the subagent tree before it joins the host: a close or a switch ends the
/// children's work as cancelled (`stopSubagentsForSwitch`).
const TreeStop = enum { keep_tree, close_tree };

/// Takes the host and its children from the session in one hold of `audience_mutex`, then stops what it
/// took outside the lock. Every caller that stops a session's host comes here, so no caller holds the
/// host outside that hold, and the one that takes it is the only one that uses it after.
fn stopSubagentHost(session: *ActiveSessionState, tree: TreeStop) void {
    // The host is never created when native tools are off, so libfx's kernel has nothing to free.
    if (comptime build_options.libfx_kernel) return;
    const host, const children = taken: {
        var audience = lockAudience(session);
        defer audience.unlock();
        const host = session.subagent_host;
        const children = session.subagent_v2_children;
        session.subagent_host = null;
        session.subagent_v2_children = null;
        break :taken .{ host, children };
    };
    if (host) |stopped| {
        prompt_test_controls.noteSubagentHostTaken(stopped, if (comptime builtin.is_test) closeBegun(session) else true);
        if (tree == .close_tree) stopped.closeTree();
        stopped.deinit();
    }
    if (children) |owned| {
        owned.deinit();
        const main_record = holdMain(session);
        defer main_record.drop();
        main_record.alloc.destroy(owned);
    }
}

/// What one run does beyond its transport. `run`, the stdio entry, sets `lead`.
/// A socket connection sets `leader_info`. `runWithTransport`, the SDK's
/// in-process transport, sets none.
const RunOptions = struct {
    /// Serve the leader socket and record it in each session lock, so another
    /// process can find this one. Native hosts only (see `leader_supported`).
    lead: bool = false,
    /// The process's shared parts. Every connection of one process uses one host.
    host: *Host,
    /// Set on a socket connection, which answers `initialize` with its pid and sessions.
    leader_info: ?LeaderInfo = null,
};

const leader_supported = process_host.leader_supported;

/// Whether a second connection can open a session of this process, so whether the
/// follow code is compiled. Defined in `connection.zig`; each follow-only entry
/// returns at comptime when it is false, and the compiler drops its code.
pub const follow_supported = connection.follow_supported;

comptime {
    // A second connection exists only through the leader socket, so the two gates agree.
    std.debug.assert(follow_supported == leader_supported);
}

pub const ConnectionId = connection.ConnectionId;
const no_connection = connection.no_connection;
const newConnectionId = connection.newConnectionId;
const sameConnection = connection.sameConnection;

/// The trace file belongs to the process, so the stdio entries configure it
/// before their host opens its store, which traces through it.
fn configureProcessTrace(cfg: Config) !void {
    if (cfg.log_file) |path| {
        try debug_trace.configure(.{ .file_path = path });
    }
}

pub fn run(alloc: Allocator, cfg: Config) !void {
    try configureProcessTrace(cfg);
    // One host for every connection this process serves. `runServer` closes its
    // sessions before it returns. The host's `deinit` then stops the leader, which
    // awaits its accept task and cancels its connections, and frees the store and
    // the table, so nothing a connection uses is freed while it still runs.
    // A command sign-in's helpers end with the process, after the host's last turn (R3.9).
    defer if (comptime !build_options.libfx) command_auth.shutdown();
    var host = Host.open(alloc, cfg);
    defer host.deinit();
    const served = runServer(alloc, cfg, transport.Reader.init(), frame_writer.Writer.init(), .{ .lead = true, .host = &host });
    waitForSessionsToEnd(&host);
    return served;
}

/// The exit rule: once the stdio connection has ended, fx exits when no session has a
/// member and no turn runs. A session a follower took over stays open until that follower
/// leaves, and the leader keeps serving it until then.
fn waitForSessionsToEnd(host: *Host) void {
    if (comptime follow_supported) host.shared.waitUntilEmpty();
}

pub fn runWithTransport(
    alloc: Allocator,
    cfg: Config,
    reader_value: transport.Reader,
    writer_value: frame_writer.Writer,
) !void {
    try configureProcessTrace(cfg);
    defer if (comptime !build_options.libfx) command_auth.shutdown();
    var host = Host.open(alloc, cfg);
    defer host.deinit();
    return runServer(alloc, cfg, reader_value, writer_value, .{ .host = &host });
}

fn runServer(
    alloc: Allocator,
    cfg: Config,
    reader_value: transport.Reader,
    writer_value: frame_writer.Writer,
    options: RunOptions,
) !void {
    var state = ServerState{
        .alloc = alloc,
        .host = options.host,
        .writer = writer_value,
        .connection_id = newConnectionId(),
        .leader_info = options.leader_info,
        .terminal_client = terminal_client_runtime.Runtime.init(
            cfg.process_provider,
        ),
    };
    defer state.deinit();

    if (comptime leader_supported) {
        if (options.lead) startLeader(&state);
    }

    var reader = reader_value;
    while (!state.terminate_connection) {
        reapPrompts(&state);
        const line_result = reader.readLine(alloc) catch break;
        if (line_result == null) break;
        const line = switch (line_result.?) {
            // `tests/tla/acp/AcpSessionTarget.tla` OversizeIs32600 and NeverAuthCode.
            .overflow => {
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
            dispatchNotification(&state, alloc, &msg) catch {};
            if (state.terminate_connection) break;
            continue;
        }

        dispatch(&state, alloc, &msg) catch |err| {
            const auth_notice = auth_runtime.preparationFailureNotice(err);
            state.writer.writeError(alloc, msg.id, .{
                .code = if (auth_notice != null) ErrorCode.invalid_request else ErrorCode.internal_error,
                .message = auth_notice orelse @errorName(err),
            }) catch break;
        };
        if (state.terminate_connection) break;
    }
    // A client that listed sh.fx/keepTurnOnDisconnect keeps its running
    // turns: they finish and are saved, and state.deinit() joins them and the
    // queued prompts. Any other client's turns stop first, as before, so their
    // waiting requests end as cancels. Then the client can't answer any more,
    // so end what fx still waits on and refuse new requests.
    // A session that a follower still has open goes on with that follower as its main, so
    // its turn is not cancelled here (the leave rule). Other sessions stop as before.
    // Once this connection's record leaves a session, it no longer leads it, so the next led
    // session is always at index 0. A turn that stops because its last client leaves is
    // cancelled and ends before that client's record leaves, so the client still hears the turn's end.
    while (sessionAt(&state, 0)) |session| {
        const own_member = ownMember(&state, session);
        if (isOnlyMember(session, own_member.connection_id)) {
            const keeps = keepsTurns(own_member) or runningTurnKeeps(session);
            const running = sessionPromptRunning(session);
            if (!keeps) handleCancel(session, false);
            if (running) traceLastInputEnd(session, own_member.connection_id, keeps);
            if (!keeps) {
                // The client can't answer any more, so what the turn waits on ends before the turn is awaited.
                endClientInput(&state);
                reapSessionPrompt(session, true);
            }
        }
        if (leaveMember(&state, session, .left)) releaseMembershipForSession(&state, session, .left);
    }
    endClientInput(&state);
}

/// Whether `member`'s client listed `sh.fx/keepTurnOnDisconnect`. Its prompts and steers record
/// this as they arrive, so a turn they start keeps by it after the client has left.
fn keepsTurns(member: *const Member) bool {
    return member.extensions.contains(.keep_turn_on_disconnect);
}

/// Traces what the last member's input end did with the session's running turn: `keep=true` lets it
/// finish, and `keep=false` has stopped it, to be saved as interrupted. The line comes after the stop,
/// once for each input end that finds a running turn, with the connection whose input ended.
fn traceLastInputEnd(session: *const ActiveSessionState, connection_id: ConnectionId, keeps: bool) void {
    debug_trace.logf("acp", "event=last_input_end session={s} connection={any} keep={s}", .{ session.session_id, connection_id, if (keeps) "true" else "false" });
}

/// Whether the session's running turn was started by a client that listed
/// `sh.fx/keepTurnOnDisconnect`. The last client to leave does not stop such a
/// turn, because the turn belongs to its sender, not to the client leaving.
fn runningTurnKeeps(session: *const ActiveSessionState) bool {
    const active = session.turn.prompt orelse return false;
    return active.keep_turn;
}

/// Starts this process's leader socket and records it in every session lock
/// this process holds. If the leader cannot start, or cannot record itself,
/// fx acp runs without one, and the reason is traced.
fn startLeader(state: *ServerState) void {
    const store = sessionsStore(state.host) orelse return;
    const io = io_mod.getIo();
    const host = state.host;
    // Set before the leader starts, since a client may connect at once.
    host.leader_info = .{
        .pid = @intCast(std.c.getpid()),
        .sessions = .{ .context = store, .copy_ids = copyLeadingIds },
    };
    // Set before the leader accepts, so a session that a client opens at once
    // has its takeover hook. The manager reads the hook without a lock.
    store.manager.setLockWon(takeover_mod.takeOverDeadLeader, takeover_mod.max_record_bytes);
    const leader = leader_mod.Leader.start(host.alloc, io, io_mod.getenv("TMPDIR"), .{
        .context = host,
        .run = runSocketConnection,
    }) catch |err| {
        debug_trace.logf("acp", "event=leader_not_started err={s}", .{@errorName(err)});
        return;
    };
    store.manager.setLeaderRecord(leader.record) catch |err| {
        debug_trace.logf("acp", "event=leader_not_started err={s}", .{@errorName(err)});
        leader.stop(io);
        return;
    };
    host.leader = leader;
}

/// The leader's session list: the ids the store's manager leads, copied under
/// the manager's own short lock. The caller frees each id and the slice.
fn copyLeadingIds(context: ?*anyopaque, alloc: Allocator) error{OutOfMemory}![][]u8 {
    const store: *session_adapter.Store = @ptrCast(@alignCast(context.?));
    return store.manager.leadingIds(alloc);
}

/// Runs one socket connection as a full ACP connection of this process: the same
/// `runServer` the stdio connection runs, with the process's host, and the socket's
/// reader and writer. It never leads, so it starts no leader. It returns after its
/// own `deinit`, which the leader waits for.
fn runSocketConnection(context: ?*anyopaque, reader: transport.Reader, writer: frame_writer.Writer) void {
    const host: *Host = @ptrCast(@alignCast(context.?));
    runServer(host.alloc, host.cfg, reader, writer, .{
        .host = host,
        .leader_info = host.leader_info,
    }) catch |err| {
        debug_trace.logf("acp", "event=leader_connection_failed err={s}", .{@errorName(err)});
    };
}

fn shouldRespondToMessage(msg: *const jsonrpc.Message) bool {
    return !msg.isResponse() and msg.id != null;
}

/// Stores a client's answer in the request it answers. Every session this connection has open can
/// hold its requests, so each is searched. An answer that is refused, or that answers no request,
/// frees its copies.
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
    const chosen = answerDecision(alloc, msg);

    for (state.memberships.items) |membership| {
        const request: OutboundRequest = .{ .connection = membership.member.connection_id, .id = numeric_id };
        switch (storeAnswer(membership.session, request, chosen, result_copy, error_copy)) {
            .not_found => continue,
            .stored => return,
            .refused => break,
        }
    }
    if (result_copy) |value| alloc.free(value);
    if (error_copy) |value| alloc.free(value);
}

const AnswerOutcome = enum { stored, refused, not_found };

/// The decision a client's answer names. An error answer refuses to answer, which denies. Null when
/// the answer names no option that fx knows.
fn answerDecision(alloc: Allocator, msg: *const jsonrpc.Message) ?types.ToolPermissionDecision {
    if (msg.error_raw != null) return .deny;
    const raw = msg.result_raw orelse return null;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch return null;
    defer parsed.deinit();
    return parsePermissionDecision(parsed.value);
}

/// Stores `result_copy` or `error_copy` as the answer to `request` in `session`, unless a rule refuses
/// it. The session's pending requests are locked while it is checked.
fn storeAnswer(
    session: *ActiveSessionState,
    request: OutboundRequest,
    chosen: ?types.ToolPermissionDecision,
    result_copy: ?[]u8,
    error_copy: ?[]u8,
) AnswerOutcome {
    const io = io_mod.getIo();
    session.turn.outbound.mutex.lockUncancelable(io);
    defer session.turn.outbound.mutex.unlock(io);
    const pending = session.turn.outbound.pending.getPtr(request) orelse return .not_found;
    if (answerRefusal(session, pending, chosen)) |reason| {
        debug_trace.logf("acp", "event=permission_answer_refused reason={s}", .{reason});
        return .refused;
    }
    pending.response = .{
        .result_json = result_copy,
        .error_json = error_copy,
    };
    session.turn.outbound.cond.broadcast(io);
    return .stored;
}

/// Why an answer to `pending` is refused, or null when it may be stored. A question's answer must name
/// an option its client was offered, and only the first answer that decides the question counts.
/// The caller holds the session's `mutex`.
fn answerRefusal(session: *ActiveSessionState, pending: *const PendingOutbound, chosen: ?types.ToolPermissionDecision) ?[]const u8 {
    if (pending.response != null) return "already_answered";
    const question_id = pending.question orelse return null;
    const decision = chosen orelse return "invalid_option";
    if (decision == .always and !pending.may_always) return "option_not_offered";
    if (questionDecidedLocked(session, question_id)) return "already_decided";
    return null;
}

pub fn parsePermissionDecision(root: std.json.Value) ?types.ToolPermissionDecision {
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

/// Starts a request to the client that `session`'s turn waits for. Null when that
/// client's input has ended, or when the session already waits for
/// `max_pending_outbound` of them. The connection's lock is taken before the
/// session's, the same order `endClientInput` uses.
pub fn beginOutboundRequest(session: *ActiveSessionState, kind: OutboundKind) !?OutboundRequest {
    const main_record = holdMain(session);
    defer main_record.drop();
    const request = (try putOutboundRequest(session, main_record, .{ .kind = kind })) orelse return null;
    answerIfMemberGone(session, main_record, request);
    return request;
}

/// Adds a pending request to `session` for the record `state`, or returns null when that
/// client's input has ended or the session's pending requests are full.
fn putOutboundRequest(session: *ActiveSessionState, state: *Member, pending: PendingOutbound) !?OutboundRequest {
    const io = io_mod.getIo();
    state.outbound_mutex.lockUncancelable(io);
    defer state.outbound_mutex.unlock(io);
    // The client's input has ended, so no answer can arrive.
    if (state.input_ended) return null;
    // A request that starts after its session was cancelled or closed is refused too, so
    // session/close and session/load never wait on it. The next prompt clears the flag.
    if (session.turn.cancel_flag.load(.seq_cst)) return null;
    if (state.next_outbound_request_id > @as(u64, @intCast(std.math.maxInt(i64)))) return null;
    session.turn.outbound.mutex.lockUncancelable(io);
    defer session.turn.outbound.mutex.unlock(io);
    if (session.turn.outbound.pending.count() >= max_pending_outbound) return null;
    const request: OutboundRequest = .{
        .connection = state.connection_id,
        .id = state.next_outbound_request_id,
    };
    state.next_outbound_request_id += 1;
    try session.turn.outbound.pending.put(state.alloc, request, pending);
    return request;
}

/// Answers `request` `no_client` when its target record has already left. A leave answers only the
/// requests pending at that moment, so a request put after the leave would wait forever. The check
/// runs after the put, so a leave that comes later finds the request pending and answers it.
fn answerIfMemberGone(session: *ActiveSessionState, member: *Member, request: OutboundRequest) void {
    const io = io_mod.getIo();
    {
        var audience = lockAudience(session);
        defer audience.unlock();
        if (!member.gone) return;
    }
    session.turn.outbound.mutex.lockUncancelable(io);
    defer session.turn.outbound.mutex.unlock(io);
    if (session.turn.outbound.pending.getPtr(request)) |entry| {
        if (entry.response == null) entry.response = .{ .no_client = true };
    }
    session.turn.outbound.cond.broadcast(io);
}

/// Whether no client can answer a request to the session, so the request can't get an answer: the session has
/// no member left, or its main client's input has ended. Every caller that asks whether a request can be
/// answered uses this one check. With no member left, `mainLocked` returns the record that left last. A client
/// whose input ended is marked on that record as it leaves, but a client whose session was closed still has
/// its input open, so the member count is the check for that case.
pub fn noClientCanAnswer(session: *ActiveSessionState) bool {
    var audience = lockAudience(session);
    defer audience.unlock();
    if (session.members.items.len == 0) return true;
    const main = mainLocked(session).?;
    const io = io_mod.getIo();
    main.outbound_mutex.lockUncancelable(io);
    defer main.outbound_mutex.unlock(io);
    return main.input_ended;
}

/// Waits for the answer to `request`, or for a cancel, or for the client's input to end.
/// The wait has no deadline of its own (R2.3): a cancel, the input ending, or the
/// session's close each end it, and each one answers the request.
pub fn awaitOutboundResponse(session: *ActiveSessionState, request: OutboundRequest, kind: OutboundKind) ?OutboundResponse {
    const io = io_mod.getIo();
    session.turn.outbound.mutex.lockUncancelable(io);
    defer session.turn.outbound.mutex.unlock(io);
    while (true) {
        const pending = session.turn.outbound.pending.getPtr(request) orelse return null;
        if (pending.kind != kind) return null;
        if (pending.response) |response| {
            _ = session.turn.outbound.pending.remove(request);
            return response;
        }
        prompt_test_controls.noteOutboundWaiting();
        session.turn.outbound.cond.wait(io, &session.turn.outbound.mutex) catch {
            _ = cancelOutboundRequestLocked(session, request);
        };
    }
}

/// Takes the event of an `awaitOutboundResponse` task in `select` after
/// `cancelOutboundRequest` made it return, and frees any response. Call when
/// that event is the only one outstanding; `select` then has nothing left to
/// cancel. `select` must hold a `response: ?OutboundResponse` event.
pub fn takeCancelledResponse(session: *ActiveSessionState, select: anytype) void {
    const main_record = holdMain(session);
    defer main_record.drop();
    const alloc = main_record.alloc;
    const item = select.queue.getOneUncancelable(select.io) catch |err| switch (err) {
        // Only Select.cancel and cancelDiscard close the queue, and they leave
        // nothing outstanding.
        error.Closed => return,
    };
    switch (item) {
        .response => |maybe_response| if (maybe_response) |owned| {
            var response = owned;
            response.deinit(alloc);
        },
        else => {},
    }
    std.debug.assert(select.cancel() == null);
}

pub fn cancelOutboundRequest(session: *ActiveSessionState, request: OutboundRequest) void {
    session.turn.outbound.mutex.lockUncancelable(io_mod.getIo());
    const changed = cancelOutboundRequestLocked(session, request);
    session.turn.outbound.mutex.unlock(io_mod.getIo());
    if (changed) publishRequestCancellation(session, request);
}

fn cancelOutboundRequestLocked(session: *ActiveSessionState, request: OutboundRequest) bool {
    const pending = session.turn.outbound.pending.getPtr(request) orelse return false;
    if (pending.response != null) return false;
    pending.response = .{ .cancelled = true };
    session.turn.outbound.cond.broadcast(io_mod.getIo());
    return true;
}

/// Cancels every request that `session`'s turns wait for from the client, and
/// tells the client about each one when `notify_client` is set.
fn cancelSessionPending(session: *ActiveSessionState, notify_client: bool) void {
    const io = io_mod.getIo();
    var cancelled_requests: [max_pending_outbound]OutboundRequest = undefined;
    var cancelled_count: usize = 0;
    session.turn.outbound.mutex.lockUncancelable(io);
    var pending = session.turn.outbound.pending.iterator();
    while (pending.next()) |entry| {
        if (entry.value_ptr.response != null) continue;
        entry.value_ptr.response = .{ .cancelled = true };
        if (entry.value_ptr.question != null and !entry.value_ptr.written) continue;
        if (cancelled_count < cancelled_requests.len) {
            cancelled_requests[cancelled_count] = entry.key_ptr.*;
            cancelled_count += 1;
        } else if (notify_client) {
            debug_trace.logf("acp", "cancelled a client request without telling the client id={d} reason=too_many", .{entry.key_ptr.id});
        }
    }
    session.turn.outbound.cond.broadcast(io);
    session.turn.outbound.mutex.unlock(io);

    if (!notify_client) return;
    for (cancelled_requests[0..cancelled_count]) |request| publishRequestCancellation(session, request);
}

/// Ends the client's input: every request fx waits on gets the `no_client`
/// result, and later requests are refused, so no turn waits for an answer
/// that can't arrive. The sessions this connection leads hold its requests.
pub fn endClientInput(state: *ServerState) void {
    const io = io_mod.getIo();
    markMembersInputEnded(state);
    var index: usize = 0;
    while (sessionAt(state, index)) |session| : (index += 1) {
        session.turn.outbound.mutex.lockUncancelable(io);
        const own_connection = ownMember(state, session).connection_id;
        var pending = session.turn.outbound.pending.iterator();
        while (pending.next()) |entry| {
            if (entry.key_ptr.connection != own_connection) continue;
            if (entry.value_ptr.response != null or entry.value_ptr.question != null) continue;
            entry.value_ptr.response = .{ .no_client = true };
        }
        dropOpenCopiesLocked(session, own_connection);
        session.turn.outbound.cond.broadcast(io);
        session.turn.outbound.mutex.unlock(io);
    }
}

/// Records that this connection's input ended on each member record it holds, so a turn never
/// asks it a question once it is the main client. Covers the sessions it leads and follows.
fn markMembersInputEnded(state: *ServerState) void {
    for (state.memberships.items) |membership| markMemberInputEnded(membership.session, membership.member.connection_id);
}

fn markMemberInputEnded(session: *ActiveSessionState, connection_id: ConnectionId) void {
    var audience = lockAudience(session);
    defer audience.unlock();
    const member = findMemberLocked(session, connection_id) orelse return;
    markInputEndedLocked(member);
}

/// Records on `member` that its input has ended. The caller holds `audience_mutex`.
fn markInputEndedLocked(member: *Member) void {
    const io = io_mod.getIo();
    member.outbound_mutex.lockUncancelable(io);
    defer member.outbound_mutex.unlock(io);
    member.input_ended = true;
}

fn publishRequestCancellation(session: *ActiveSessionState, request: OutboundRequest) void {
    var audience = lockAudience(session);
    defer audience.unlock();
    publishRequestCancellationLocked(session, &audience, request);
}

/// Tells the client that `request` was sent to to stop it, on that client's writer, with the audience lock
/// already held. Nothing is sent when that client is no longer a member. A follower whose write fails or passes
/// the write limit is dropped, as it is for a notification; the main client's failure is only traced.
fn publishRequestCancellationLocked(session: *ActiveSessionState, audience: *Audience, request: OutboundRequest) void {
    const state = findMemberLocked(session, request.connection) orelse return;
    if (state.gone) return;
    var params: std.Io.Writer.Allocating = .init(state.alloc);
    defer params.deinit();
    params.writer.print("{{\"requestId\":{d}}}", .{request.id}) catch |err| {
        debug_trace.logf("acp", "request cancellation serialization failed id={d} err={s}", .{ request.id, @errorName(err) });
        return;
    };
    state.writer.writeNotification(
        state.alloc,
        "$/cancel_request",
        params.writer.buffered(),
    ) catch |err| {
        debug_trace.logf("acp", "request cancellation publication failed id={d} err={s}", .{ request.id, @errorName(err) });
        if (state != mainLocked(session).?) audience.dropMember(state, "$/cancel_request", .{ .write_failed = err });
    };
}

pub fn reserveLegacyUrl(
    state: *Member,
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
    state: *Member,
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

pub fn acceptLegacyUrl(
    state: *Member,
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

/// Forgets the URL completions that the members of `session` still owe for it. The completions
/// live in each member's record, so the session's closing clears them there.
fn clearPendingLegacyUrls(session: *ActiveSessionState) void {
    var audience = lockAudience(session);
    defer audience.unlock();
    for (session.members.items) |member| clearMemberPendingLegacyUrls(member, session.session_id);
}

fn clearMemberPendingLegacyUrls(member: *Member, session_id: []const u8) void {
    member.legacy_url_mutex.lockUncancelable(io_mod.getIo());
    defer member.legacy_url_mutex.unlock(io_mod.getIo());
    var index: usize = 0;
    while (index < member.pending_legacy_urls.items.len) {
        const pending = &member.pending_legacy_urls.items[index];
        if (!std.mem.eql(u8, pending.session_id, session_id)) {
            index += 1;
            continue;
        }
        pending.deinit(member.alloc);
        _ = member.pending_legacy_urls.orderedRemove(index);
    }
}

pub fn legacyUrlCompletionSink(state: *Member) tool_mcp_runtime.LegacyUrlCompletionSink {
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
    const state: *Member = @ptrCast(@alignCast(raw_context));
    return acceptLegacyUrl(state, origin, acp_id);
}

fn consumeLegacyUrlCompletion(
    raw_context: *anyopaque,
    completion: tool_mcp_runtime.LegacyUrlCompletion,
) tool_mcp_runtime.LegacyUrlConsumeTransition {
    const state: *Member = @ptrCast(@alignCast(raw_context));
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
    const member: *Member = @ptrCast(@alignCast(raw_context));
    publishLegacyUrlCompletion(member, id);
}

/// Writes the completion to the record's client. The write holds `legacy_url_mutex` and checks
/// `gone` there, so the connection's frame cannot end under it (`markMemberGone`).
fn publishLegacyUrlCompletion(member: *Member, id: []u8) void {
    defer member.alloc.free(id);
    var params: std.Io.Writer.Allocating = .init(member.alloc);
    defer params.deinit();
    params.writer.writeAll("{\"elicitationId\":") catch return;
    std.json.Stringify.value(id, .{}, &params.writer) catch return;
    params.writer.writeByte('}') catch return;
    member.legacy_url_mutex.lockUncancelable(io_mod.getIo());
    defer member.legacy_url_mutex.unlock(io_mod.getIo());
    if (member.gone) return;
    member.writer.writeNotification(
        member.alloc,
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

/// One permission question on a session: a request to each of its clients. Every request of the question
/// names `id` in its entry.
pub const PermissionQuestion = struct {
    id: u64,
};

/// Opens a permission question on `session`, with a request to each client in join order. Each request has
/// that client's own id from its own counter. Only the client that sent the prompt may be offered "allow for
/// this session". Returns null when the main client's input has ended or the session's pending
/// requests are full. A follower that cannot take a request is left out.
pub fn beginPermissionQuestion(session: *ActiveSessionState) ?PermissionQuestion {
    var audience = lockAudience(session);
    defer audience.unlock();
    if (session.members.items.len == 0) return null;
    const sender = promptSender(session);
    const question: PermissionQuestion = .{ .id = reserveQuestionId(session) };
    const main = session.members.items[0];
    if ((putQuestionRequest(session, main, question, sender) catch null) == null) return null;
    for (session.members.items[1..]) |follower| {
        _ = putQuestionRequest(session, follower, question, sender) catch null;
    }
    return question;
}

/// The connection that sent the prompt that the running turn answers. A web host records no prompt, and
/// it has one client, which sent the prompt.
fn promptSender(session: *ActiveSessionState) ConnectionId {
    if (session.turn.prompt) |active| return active.from;
    return mainLocked(session).?.connection_id;
}

fn reserveQuestionId(session: *ActiveSessionState) u64 {
    const io = io_mod.getIo();
    session.turn.outbound.mutex.lockUncancelable(io);
    defer session.turn.outbound.mutex.unlock(io);
    const id = session.turn.outbound.next_question;
    session.turn.outbound.next_question += 1;
    return id;
}

fn putQuestionRequest(session: *ActiveSessionState, member: *Member, question: PermissionQuestion, sender: ConnectionId) !?OutboundRequest {
    return putOutboundRequest(session, member, .{
        .kind = .permission,
        .question = question.id,
        .may_always = member.connection_id == sender,
    });
}

/// Writes `question` to each client of `session`, in join order: `sender_params` to the client that sent the
/// prompt, `other_params` to the rest. A client that joined after the question began gets its request here.
/// The writes run under the audience lock, as the turn's notifications do, because a writer is used only under
/// that lock. A follower whose write fails, or passes the write limit, is dropped; the main client's failure
/// removes it, and the next client becomes main.
pub fn writePermissionQuestion(
    session: *ActiveSessionState,
    question: PermissionQuestion,
    alloc: Allocator,
    sender_params: []const u8,
    other_params: []const u8,
) !void {
    var audience = lockAudience(session);
    defer audience.unlock();
    try storeOpenQuestion(session, question, sender_params, other_params);
    // The turn waits for this answer: the state says so before the requests go out.
    reportStateLocked(&audience, .requires_action, null);
    const sender = promptSender(session);
    for (session.members.items) |member| {
        if (hasQuestionEntry(session, question.id, member.connection_id)) continue;
        _ = putQuestionRequest(session, member, question, sender) catch null;
    }
    while (audience.next()) |member| {
        const target = questionTarget(session, question.id, member.connection_id) orelse continue;
        const params = if (target.may_always) sender_params else other_params;
        member.writer.writeRequest(alloc, .{ .integer = @intCast(target.request.id) }, "session/request_permission", params) catch |err| {
            debug_trace.logf("acp", "event=permission_question_write_failed session={s} err={s}", .{ session.session_id, @errorName(err) });
            if (member == mainLocked(session).?) {
                _ = removeMemberLocked(session, member.connection_id);
                // The main sits first in the list, so the cursor moves back over its removal.
                audience.next_member -= 1;
            } else {
                audience.dropMember(member, "session/request_permission", .{ .write_failed = err });
            }
            continue;
        };
        markWritten(session, target.request);
    }
}

fn storeOpenQuestion(session: *ActiveSessionState, question: PermissionQuestion, sender_params: []const u8, other_params: []const u8) !void {
    const alloc = mainLocked(session).?.alloc;
    const sender_copy = try alloc.dupe(u8, sender_params);
    errdefer alloc.free(sender_copy);
    const other_copy = try alloc.dupe(u8, other_params);
    errdefer alloc.free(other_copy);
    const io = io_mod.getIo();
    session.turn.outbound.mutex.lockUncancelable(io);
    defer session.turn.outbound.mutex.unlock(io);
    session.turn.outbound.open_question = .{ .id = question.id, .sender_params = sender_copy, .other_params = other_copy };
}

/// Frees the open question's copies when it is `question_id`. The caller holds `audience_mutex` and `mutex`.
fn clearOpenQuestionLocked(session: *ActiveSessionState, alloc: Allocator, question_id: u64) void {
    const open = session.turn.outbound.open_question orelse return;
    if (open.id != question_id) return;
    alloc.free(open.sender_params);
    alloc.free(open.other_params);
    session.turn.outbound.open_question = null;
}

fn markWritten(session: *ActiveSessionState, request: OutboundRequest) void {
    const io = io_mod.getIo();
    session.turn.outbound.mutex.lockUncancelable(io);
    defer session.turn.outbound.mutex.unlock(io);
    if (session.turn.outbound.pending.getPtr(request)) |entry| entry.written = true;
}

fn hasQuestionEntry(session: *ActiveSessionState, question_id: u64, owner: ConnectionId) bool {
    return questionTarget(session, question_id, owner) != null;
}

/// Gives a client that joins while a question waits its own copy of that question. The caller holds
/// `audience_mutex` and lists the client after this call; the audience lock keeps the question from changing
/// until then. A join calls this after the replay and before the load answer.
pub fn offerOpenPermissionQuestion(session: *ActiveSessionState, joiner: *Member, alloc: Allocator) !void {
    const io = io_mod.getIo();
    session.turn.outbound.mutex.lockUncancelable(io);
    const open = session.turn.outbound.open_question;
    session.turn.outbound.mutex.unlock(io);
    const copy = open orelse return;
    const sender = promptSender(session);
    const question: PermissionQuestion = .{ .id = copy.id };
    const request = (try putQuestionRequest(session, joiner, question, sender)) orelse return;
    const params = if (joiner.connection_id == sender) copy.sender_params else copy.other_params;
    joiner.writer.writeRequest(alloc, .{ .integer = @intCast(request.id) }, "session/request_permission", params) catch |err| {
        forgetRequest(session, request);
        return err;
    };
    markWritten(session, request);
}

/// Drops the open question's copies held by `connection`, when its join fails before it is listed.
pub fn dropOpenPermissionCopies(session: *ActiveSessionState, owner: ConnectionId) void {
    const io = io_mod.getIo();
    session.turn.outbound.mutex.lockUncancelable(io);
    defer session.turn.outbound.mutex.unlock(io);
    dropOpenCopiesLocked(session, owner);
    session.turn.outbound.cond.broadcast(io);
}

fn forgetRequest(session: *ActiveSessionState, request: OutboundRequest) void {
    const io = io_mod.getIo();
    session.turn.outbound.mutex.lockUncancelable(io);
    defer session.turn.outbound.mutex.unlock(io);
    _ = session.turn.outbound.pending.fetchRemove(request);
}

const QuestionTarget = struct {
    request: OutboundRequest,
    may_always: bool,
};

/// The open request of `question_id` that `owner` holds, if any.
fn questionTarget(session: *ActiveSessionState, question_id: u64, owner: ConnectionId) ?QuestionTarget {
    const io = io_mod.getIo();
    session.turn.outbound.mutex.lockUncancelable(io);
    defer session.turn.outbound.mutex.unlock(io);
    var pending = session.turn.outbound.pending.iterator();
    while (pending.next()) |entry| {
        if (entry.key_ptr.connection != owner) continue;
        if (entry.value_ptr.question != question_id) continue;
        if (entry.value_ptr.response != null) continue;
        return .{ .request = entry.key_ptr.*, .may_always = entry.value_ptr.may_always };
    }
    return null;
}

/// The requests a decision cancels. Each one is an open request of the question that reached its client.
const RequestList = struct {
    items: [max_pending_outbound]OutboundRequest = undefined,
    len: usize = 0,

    fn push(self: *RequestList, request: OutboundRequest) void {
        self.items[self.len] = request;
        self.len += 1;
    }
};

/// Waits until one answer decides `question`, then takes that decision and ends the question. Each other
/// request of the question that is still open and reached its client gets `$/cancel_request` with its own id.
/// The winner gets none. An answer from a client that left does not decide the question. With no decisive
/// answer, the question is denied.
pub fn awaitPermissionQuestion(session: *ActiveSessionState, question: PermissionQuestion) types.ToolPermissionDecision {
    const main_record = holdMain(session);
    defer main_record.drop();
    const alloc = main_record.alloc;
    waitForQuestionDecision(session, question.id);
    var audience = lockAudience(session);
    defer audience.unlock();
    var cancels: RequestList = .{};
    const winner_or_null = takeQuestionWinner(session, alloc, question.id, &cancels);
    for (cancels.items[0..cancels.len]) |request| publishRequestCancellationLocked(session, &audience, request);
    // The turn goes on with the answer, or without one.
    if (session.reported_state == .requires_action) reportStateLocked(&audience, .running, null);
    var winner = winner_or_null orelse return .deny;
    defer winner.deinit(alloc);
    if (winner.cancelled or winner.error_json != null) return .deny;
    const raw = winner.result_json orelse return .deny;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch return .deny;
    defer parsed.deinit();
    return parsePermissionDecision(parsed.value) orelse .deny;
}

/// Waits until `question_id` has a decisive answer or no request of it is open. The caller holds no lock.
fn waitForQuestionDecision(session: *ActiveSessionState, question_id: u64) void {
    const io = io_mod.getIo();
    session.turn.outbound.mutex.lockUncancelable(io);
    defer session.turn.outbound.mutex.unlock(io);
    while (decisiveRequestLocked(session, question_id) == null and questionOpenLocked(session, question_id)) {
        prompt_test_controls.noteOutboundWaiting();
        session.turn.outbound.cond.wait(io, &session.turn.outbound.mutex) catch {
            cancelQuestionLocked(session, question_id);
        };
    }
}

/// Removes the question `question_id` from the session. Its decisive answer, if any, is returned; each open
/// request that reached its client is added to `cancels`. The caller holds `audience_mutex`.
fn takeQuestionWinner(session: *ActiveSessionState, alloc: Allocator, question_id: u64, cancels: *RequestList) ?OutboundResponse {
    const io = io_mod.getIo();
    session.turn.outbound.mutex.lockUncancelable(io);
    defer session.turn.outbound.mutex.unlock(io);
    var pending = session.turn.outbound.pending.iterator();
    while (pending.next()) |entry| {
        if (entry.value_ptr.question != question_id) continue;
        if (entry.value_ptr.response == null and entry.value_ptr.written) cancels.push(entry.key_ptr.*);
    }
    var winner: ?OutboundResponse = null;
    if (decisiveRequestLocked(session, question_id)) |key| {
        const removed = session.turn.outbound.pending.fetchRemove(key) orelse unreachable;
        winner = removed.value.response orelse unreachable;
    }
    forgetQuestionLocked(session, alloc, question_id);
    clearOpenQuestionLocked(session, alloc, question_id);
    return winner;
}

/// Cancels each open request of `question`, and tells each client that received its request.
pub fn cancelPermissionQuestion(session: *ActiveSessionState, question: PermissionQuestion) void {
    var audience = lockAudience(session);
    defer audience.unlock();
    const io = io_mod.getIo();
    var cancels: RequestList = .{};
    session.turn.outbound.mutex.lockUncancelable(io);
    var pending = session.turn.outbound.pending.iterator();
    while (pending.next()) |entry| {
        if (entry.value_ptr.question != question.id) continue;
        if (entry.value_ptr.response != null) continue;
        entry.value_ptr.response = .{ .cancelled = true };
        if (entry.value_ptr.written) cancels.push(entry.key_ptr.*);
    }
    session.turn.outbound.cond.broadcast(io);
    session.turn.outbound.mutex.unlock(io);
    for (cancels.items[0..cancels.len]) |request| publishRequestCancellationLocked(session, &audience, request);
}

/// Whether one request of `question_id` holds an answer. The caller holds `mutex`.
fn decisiveRequestLocked(session: *ActiveSessionState, question_id: u64) ?OutboundRequest {
    var pending = session.turn.outbound.pending.iterator();
    while (pending.next()) |entry| {
        if (entry.value_ptr.question != question_id) continue;
        if (entry.value_ptr.response == null) continue;
        return entry.key_ptr.*;
    }
    return null;
}

fn questionDecidedLocked(session: *ActiveSessionState, question_id: u64) bool {
    return decisiveRequestLocked(session, question_id) != null;
}

/// Whether one request of `question_id` is still waiting for an answer. The caller holds `mutex`.
fn questionOpenLocked(session: *ActiveSessionState, question_id: u64) bool {
    var pending = session.turn.outbound.pending.iterator();
    while (pending.next()) |entry| {
        if (entry.value_ptr.question != question_id) continue;
        if (entry.value_ptr.response == null) return true;
    }
    return false;
}

/// Cancels each open request of `question_id` without telling a client. The caller holds `mutex`.
fn cancelQuestionLocked(session: *ActiveSessionState, question_id: u64) void {
    var pending = session.turn.outbound.pending.iterator();
    while (pending.next()) |entry| {
        if (entry.value_ptr.question != question_id) continue;
        if (entry.value_ptr.response != null) continue;
        entry.value_ptr.response = .{ .cancelled = true };
    }
    session.turn.outbound.cond.broadcast(io_mod.getIo());
}

/// Removes every request of `question_id`, and frees the answers it holds. The caller holds `mutex`.
fn forgetQuestionLocked(session: *ActiveSessionState, alloc: Allocator, question_id: u64) void {
    var keys: [max_pending_outbound]OutboundRequest = undefined;
    var count: usize = 0;
    var pending = session.turn.outbound.pending.iterator();
    while (pending.next()) |entry| {
        if (entry.value_ptr.question != question_id) continue;
        keys[count] = entry.key_ptr.*;
        count += 1;
    }
    for (keys[0..count]) |key| {
        const removed = session.turn.outbound.pending.fetchRemove(key) orelse continue;
        if (removed.value.response) |response| {
            var owned = response;
            owned.deinit(alloc);
        }
    }
}

/// Removes the open requests of `connection` that belong to a question. An answer it already gave stays, so the
/// decision it made is still taken. The caller holds `mutex`.
fn dropOpenCopiesLocked(session: *ActiveSessionState, owner: ConnectionId) void {
    var keys: [max_pending_outbound]OutboundRequest = undefined;
    var count: usize = 0;
    var pending = session.turn.outbound.pending.iterator();
    while (pending.next()) |entry| {
        if (entry.key_ptr.connection != owner) continue;
        if (entry.value_ptr.question == null or entry.value_ptr.response != null) continue;
        keys[count] = entry.key_ptr.*;
        count += 1;
    }
    for (keys[0..count]) |key| _ = session.turn.outbound.pending.fetchRemove(key);
}

fn dispatchNotification(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    reapPrompts(state);
    if (!state.initialized) return;
    switch (AcpMethod.parse(msg.method)) {
        .request_cancel => handleRequestCancellation(state, alloc, msg.params_raw),
        .session_cancel => {
            if (notificationTargetSession(state, alloc, msg.params_raw)) |session| {
                handleCancel(session, true);
            } else {
                _ = try cancelFollowedSession(state, alloc, false, null, msg.params_raw);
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

/// Routes one request. Public so the tests can send a follower its requests the way the reader does.
pub fn dispatch(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    reapPrompts(state);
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
        if (try cancelFollowedSession(state, alloc, true, msg.id, msg.params_raw)) return;
        const session = (try requireSessionTarget(state, alloc, msg)) orelse return;
        handleCancel(session, true);
        return state.writer.writeResponse(alloc, msg.id, "null");
    }

    if (method.isLibfx() and !state.host.cfg.minimalKernel()) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.method_not_found,
            .message = "Method not found",
        });
    }

    if (method == .session_prompt) {
        if (try promptFromFollower(state, alloc, msg)) return;
        const session = (try requireSessionTarget(state, alloc, msg)) orelse return;
        // AcpSessionReaders BeginRequest: the decision is made under the line lock.
        return handleSessionPrompt(state, alloc, msg, session);
    }

    if (method.waitsForActivePrompt() and promptBusy(state, alloc, msg)) {
        return writePromptInProgress(state, alloc, msg.id);
    }

    if (comptime host_target.is_wasm) {
        return switch (method) {
            .session_new => sessions.handleNewWasmSession(state, alloc, msg),
            .session_load => sessions.handleLoadWasmSession(state, alloc, msg),
            .session_list => sessions.handleListWasmSessions(state, alloc, msg),
            .session_delete => sessions.handleDeleteWasmSession(state, alloc, msg),
            .session_set_config_option => handleSetConfigOption(state, alloc, msg),
            .session_set_mode => handleSetMode(state, alloc, msg),
            .libfx_checkpoint => handleKernelCheckpoint(state, alloc, msg),
            .libfx_restore => handleKernelRestore(state, alloc, msg),
            .libfx_new => sessions.handleNewLibfxSession(state, alloc, msg),
            .libfx_steer => handleKernelSteer(state, alloc, msg),
            .libfx_withdraw => handleKernelWithdraw(state, alloc, msg),
            .libfx_handoff => handleKernelHandoff(state, alloc, msg),
            .libfx_yield => handleKernelYield(state, alloc, msg),
            .libfx_follow_up => handleKernelFollowUp(state, alloc, msg),
            .libfx_snapshot => handleKernelSnapshot(state, alloc, msg),
            .libfx_journal_open => handleKernelJournalOpen(state, alloc, msg),
            .libfx_journal_images => handleKernelJournalImages(state, alloc, msg),
            else => state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.method_not_found,
                .message = "Method not available in the web core yet",
            }),
        };
    }

    return switch (method) {
        .session_new => sessions.handleNewSession(state, alloc, msg),
        .session_load => sessions.handleLoadSession(state, alloc, msg),
        .session_resume => sessions.handleResumeSession(state, alloc, msg),
        .session_close => handleCloseSession(state, alloc, msg),
        .session_list => sessions.handleListSessions(state, alloc, msg),
        .session_status => sessions.handleSessionStatus(state, alloc, msg),
        .session_set_config_option => handleSetConfigOption(state, alloc, msg),
        .session_set_mode => handleSetMode(state, alloc, msg),
        .libfx_checkpoint => handleKernelCheckpoint(state, alloc, msg),
        .libfx_restore => handleKernelRestore(state, alloc, msg),
        .libfx_new => sessions.handleNewLibfxSession(state, alloc, msg),
        .libfx_steer => handleKernelSteer(state, alloc, msg),
        .libfx_withdraw => handleKernelWithdraw(state, alloc, msg),
        .libfx_handoff => handleKernelHandoff(state, alloc, msg),
        .libfx_yield => handleKernelYield(state, alloc, msg),
        .libfx_follow_up => handleKernelFollowUp(state, alloc, msg),
        .libfx_snapshot => handleKernelSnapshot(state, alloc, msg),
        .libfx_journal_open => handleKernelJournalOpen(state, alloc, msg),
        .libfx_journal_images => handleKernelJournalImages(state, alloc, msg),
        .initialize,
        .request_cancel,
        .session_cancel,
        .session_prompt,
        .session_delete,
        .mcp_message,
        .unknown,
        => state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.method_not_found,
            .message = "Method not found",
        }),
    };
}

const requestIdsEqual = jsonrpc.requestIdsEqual;

fn requestIdFromValue(value: std.json.Value) ?jsonrpc.RequestId {
    return switch (value) {
        .integer => |id| .{ .integer = id },
        .string => |id| .{ .string = id },
        .null => .null,
        else => null,
    };
}

fn handleRequestCancellation(
    state: *ServerState,
    alloc: Allocator,
    params: ?[]const u8,
) void {
    const raw = params orelse return;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const value = parsed.value.object.get("requestId") orelse return;
    const requested = requestIdFromValue(value) orelse return;
    // The request may belong to any open session's turns.
    var open_index: usize = 0;
    while (sessionAt(state, open_index)) |session| : (open_index += 1) {
        if (withdrawSessionRequest(state, alloc, session, requested)) return;
    }
    // A follower's own waiting input and its own running prompt are in the sessions it
    // follows. Each one is held while it is checked, and only this connection's
    // entries match, so a follower stops only a turn that its own prompt started.
    if (comptime follow_supported) {
        for (state.memberships.items) |membership| {
            if (standing(membership) != .follows) continue;
            if (withdrawSessionRequest(state, alloc, membership.session, requested)) return;
        }
    }
    debug_trace.logf("acp", "event=cancel_steering_not_queued", .{});
}

/// Handles `$/cancel_request` for `session`: its running turn's own prompt
/// stops the turn, and a steer or queued prompt that hasn't run is withdrawn;
/// one a turn took stays. Returns whether the request was this session's.
fn withdrawSessionRequest(
    state: *ServerState,
    alloc: Allocator,
    session: *ActiveSessionState,
    requested: jsonrpc.RequestId,
) bool {
    const own_member = ownMember(state, session);
    const outcome: enum { stop_turn, withdrawn, none } = outcome: {
        // AcpSessionReaders WithdrawLocked: the slot and the turn it holds are read
        // under the line lock, so a reap cannot free the turn while this reads it.
        lockLine(session);
        defer session.turn.waiting_prompts.unlock();
        const active = session.turn.prompt orelse break :outcome .none;
        if (active.group_ids.len == 0) {
            if (active.msg.id) |active_id| {
                const same_connection = sameConnection(active.from, own_member.connection_id);
                if (same_connection and requestIdsEqual(active_id, requested)) break :outcome .stop_turn;
            }
        }
        if (withdrawQueuedSteer(state, session, own_member.connection_id, requested) or
            withdrawWaitingLocked(state, session, own_member.connection_id, requested)) break :outcome .withdrawn;
        break :outcome .none;
    };
    switch (outcome) {
        .stop_turn => {
            handleCancel(session, true);
        },
        .withdrawn => {
            debug_trace.logf("acp", "withdrew a prompt that hadn't run", .{});
            const answer: Answer = .{ .rpc_error = .{
                .code = ErrorCode.request_cancelled,
                .message = "Request cancelled",
            } };
            answerSender(session, alloc, own_member.connection_id, requested, .none, answer, answer) catch |err| debug_trace.logf("acp", "failed to answer a withdrawn prompt err={s}", .{@errorName(err)});
        },
        .none => return false,
    }
    return true;
}

/// Withdraws the steer that `from` queued as `requested`, and first marks the input the session log
/// accepted for it withdrawn, so a resume does not offer it again. A log write that fails keeps the
/// steer queued, because the log still holds it. The lookup, the write, and the withdraw hold
/// `session_write_mutex`, as a turn's take of the steers does. The caller holds the line lock.
fn withdrawQueuedSteer(state: *ServerState, session: *ActiveSessionState, from: ConnectionId, requested: jsonrpc.RequestId) bool {
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    if (comptime has_v2_session_store) {
        const queued = session.turn.steering.findQueuedRequest(from, requested) orelse return false;
        if (queued.v2_input_id) |input_id| {
            if (session.v2) |v2| {
                v2.recordInputWithdrawn(input_id) catch |err| {
                    debug_trace.logf("session", "event=input_withdrawn_write_failed surface=acp id={d} err={s}", .{ input_id, @errorName(err) });
                    return false;
                };
            }
        }
    }
    return session.turn.steering.withdrawRequest(state.alloc, from, requested);
}

/// Withdraws the late steer or queued prompt that `from` sent as `requested` from the line, and
/// first marks its session log record withdrawn, as `withdrawQueuedSteer` does: a log write that
/// fails keeps it waiting. The caller holds the line lock, which keeps the input from the next
/// turn while the record is written, so no other lock is taken.
fn withdrawWaitingLocked(state: *ServerState, session: *ActiveSessionState, from: ConnectionId, requested: jsonrpc.RequestId) bool {
    if (comptime has_v2_session_store) {
        if (session.turn.waiting_prompts.waitingInputIdLocked(from, requested)) |input_id| {
            if (session.v2) |v2| {
                v2.recordInputWithdrawn(input_id) catch |err| {
                    debug_trace.logf("session", "event=input_withdrawn_write_failed surface=acp id={d} err={s}", .{ input_id, @errorName(err) });
                    return false;
                };
            }
        }
    }
    return session.turn.waiting_prompts.withdrawLocked(state.alloc, from, requested);
}

fn libfxSessionId(alloc: Allocator, msg: *const jsonrpc.Message) !std.json.Parsed(std.json.Value) {
    const raw = msg.params_raw orelse return error.InvalidLibfxParams;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch
        return error.InvalidLibfxParams;
    if (parsed.value != .object) {
        parsed.deinit();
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
    return findSession(state, session_id.string);
}

/// Queues libfx steering. A journaled input is recorded as accepted under
/// the session write mutex, which every progress that places an input also
/// takes, so its acceptance always reaches the host first.
fn queueLibfxSteering(
    state: *ServerState,
    alloc: Allocator,
    active: *ActiveSessionState,
    text: []const u8,
    input_id: ?[]const u8,
) !void {
    const id = input_id orelse return active.turn.steering.enqueue(state.alloc, text);
    active.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer active.session_write_mutex.unlock(io_mod.getIo());
    try active.turn.steering.enqueueInput(state.alloc, text, id);
    const journal = if (active.journal) |*value| value else return;
    journal.append(alloc, active.session_id, .{ .input_accepted = .{ .id = id, .text = text } }) catch |err| {
        _ = active.turn.steering.withdraw(state.alloc, id);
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
    var parsed = libfxSessionId(alloc, msg) catch return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid withdraw params",
    });
    defer parsed.deinit();
    const active = activeLibfxSession(state, parsed.value) orelse
        return state.writer.writeError(alloc, msg.id, unknownLibfxSession(parsed.value));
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
        // The journal records the withdraw before the steer leaves memory, so a failed append keeps it queued.
        if (!active.turn.steering.hasInput(id.string)) break :withdrawn false;
        if (active.journal) |*journal| try journal.append(alloc, active.session_id, .{ .input_withdrawn = id.string });
        break :withdrawn active.turn.steering.withdraw(state.alloc, id.string);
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
    var parsed = libfxSessionId(alloc, msg) catch return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid handoff params",
    });
    defer parsed.deinit();
    const active = activeLibfxSession(state, parsed.value) orelse
        return state.writer.writeError(alloc, msg.id, unknownLibfxSession(parsed.value));
    if (active.turn.steering.requestHandoff(&active.turn.cancel_flag)) {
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
    var parsed = libfxSessionId(alloc, msg) catch return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid yield params",
    });
    defer parsed.deinit();
    const active = activeLibfxSession(state, parsed.value) orelse
        return state.writer.writeError(alloc, msg.id, unknownLibfxSession(parsed.value));
    const journaled = journaled: {
        active.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer active.session_write_mutex.unlock(io_mod.getIo());
        break :journaled active.journal != null;
    };
    if (!journaled) return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = sh_fx.method.session_yield ++ " needs a journal to keep the turn in",
    });
    active.turn.yield_requested.store(true, .seq_cst);
    debug_trace.logf("acp", "libfx yield requested", .{});
    try state.writer.writeResponse(alloc, msg.id, "null");
}

pub fn takeSteering(
    session: *ActiveSessionState,
    result_alloc: Allocator,
    close_if_empty: bool,
) Allocator.Error!libfx_steering.Drained {
    const main_record = holdMain(session);
    defer main_record.drop();
    // Under the session's write lock, as a withdraw is, so a steer is taken or withdrawn, never both.
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    return session.turn.steering.takeAll(main_record.alloc, result_alloc, close_if_empty);
}

fn writePromptInProgress(state: *ServerState, alloc: Allocator, id: ?jsonrpc.RequestId) !void {
    return state.writer.writeError(alloc, id, .{
        .code = ErrorCode.invalid_request,
        .message = "Prompt already in progress",
    });
}

/// What a `session/prompt` that arrives while a turn runs asks for, from its
/// `sh.fx/delivery`.
const Delivery = enum { none, steer, queue };

/// What a running turn did with a `session/prompt` delivered into it.
const DeliveryOutcome = union(enum) {
    in_progress,
    /// A steer that joined the running turn: its text length, and whether it
    /// cut a streaming reply short.
    steered: struct { bytes: usize, interrupts_reply: bool },
    /// A steer that waits for the next turn, with its text length.
    late: usize,
    queued,
    failed: jsonrpc.RpcError,
};

/// What `decideSessionPrompt` decided for one `session/prompt`.
const PromptDecision = union(enum) {
    /// The session is closing, so the prompt starts no turn.
    refused,
    /// The prompt claimed the session's turn. The caller starts its thread.
    claimed: *ActivePrompt,
    /// A running turn took the prompt. The caller answers it.
    delivered: DeliveryOutcome,
};

/// Handles a `session/prompt`. A prompt that arrives while a turn runs
/// (src/protocol/spec/sh-fx.md, "Steering and queued prompts") joins it: a steer
/// joins the running turn, or the next one once that turn stops taking input; a
/// queued prompt waits for a turn of its own; and a prompt with no delivery
/// fails with `-32600`. A prompt that arrives once the worker has found
/// nothing waiting starts its own turn. Answers come when their turns end.
/// `decideSessionPrompt` makes the decision under the line lock. The answer and
/// the thread start come after the unlock.
fn handleSessionPrompt(state: *ServerState, alloc: Allocator, msg: *const jsonrpc.Message, session: *ActiveSessionState) !void {
    switch (try decideSessionPrompt(state, alloc, msg, session)) {
        .refused => return answerSessionRefused(state, alloc, msg.id, session.session_id),
        .claimed => |active| return startClaimedTurn(session, active),
        .delivered => |outcome| return answerDelivery(state, alloc, msg, outcome),
    }
}

/// A `session/prompt` on a session this connection follows. The session is
/// kept for the request (`SharedSessions.retain`, released after it), so a close waits for
/// the request. The prompt then takes the owner's path with this connection as its sender.
/// Returns false when the session is not followed here, so the owner's path applies.
fn promptFromFollower(state: *ServerState, alloc: Allocator, msg: *const jsonrpc.Message) !bool {
    if (comptime !follow_supported) return false;
    const raw = msg.params_raw orelse return false;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch return false;
    defer parsed.deinit();
    const session_id = requestedSessionId(parsed.value) orelse return false;
    if (!followsSession(state, session_id)) return false;
    const shared = &state.host.shared;
    const session = shared.retain(session_id) orelse {
        // The owner has closed the session, or is closing it: this follow is over.
        forgetFollowing(state, session_id);
        try answerSessionRefused(state, alloc, msg.id, session_id);
        return true;
    };
    defer shared.release(session);
    try handleSessionPrompt(state, alloc, msg, session);
    return true;
}

/// A `session/cancel` on a session this connection follows. Any client that has the
/// session open may stop its running turn, whichever client sent the prompt (sh-fx.md,
/// "Stopping a turn"). The cancel runs in the owner's state, because the requests the
/// turn waits for live on the owner's connection, so the owner's client gets
/// `$/cancel_request` for them, as its own cancel gives. The session is kept for the
/// cancel (`SharedSessions.retain`, released after it). A request (`reply`) gets the
/// answer the owner's cancel gets, or `-32002` when the owner has closed the session.
/// Returns false when the session is not followed here, so the owner's path applies.
fn cancelFollowedSession(
    state: *ServerState,
    alloc: Allocator,
    reply: bool,
    request_id: ?jsonrpc.RequestId,
    params: ?[]const u8,
) !bool {
    if (comptime !follow_supported) return false;
    const raw = params orelse return false;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch return false;
    defer parsed.deinit();
    const session_id = requestedSessionId(parsed.value) orelse return false;
    if (!followsSession(state, session_id)) return false;
    const shared = &state.host.shared;
    if (shared.retain(session_id)) |session| {
        defer shared.release(session);
        handleCancel(session, true);
        if (reply) try state.writer.writeResponse(alloc, request_id, "null");
        return true;
    }
    // The owner has closed the session, or is closing it: this follow is over.
    forgetFollowing(state, session_id);
    if (reply) try answerSessionRefused(state, alloc, request_id, session_id);
    return true;
}

/// Answers a `session/prompt` that reached a closing or closed session. No turn starts, and
/// the request gets the same not-found answer as a session that is not open
/// (`writeSessionTargetError`).
fn answerSessionRefused(state: *ServerState, alloc: Allocator, id: ?jsonrpc.RequestId, session_id: []const u8) !void {
    return state.writer.writeError(alloc, id, jsonrpc.sessionNotFound("No active session", session_id));
}

/// Decides one `session/prompt` for the session's line. Each decision is made in
/// one hold of the line lock. A finished turn in the slot is reaped first, and
/// then the decision is made again.
fn decideSessionPrompt(state: *ServerState, alloc: Allocator, msg: *const jsonrpc.Message, session: *ActiveSessionState) !PromptDecision {
    while (true) {
        const line = &session.turn.waiting_prompts;
        prompt_test_controls.noteDecisionCheck();
        lockLine(session);
        const decided = decideLocked(state, alloc, msg, session) catch |err| {
            line.unlock();
            return err;
        };
        line.unlock();
        if (decided) |decision| return decision;
        debug_trace.logf("acp", "prompt arrived after the worker found nothing waiting; starting a turn", .{});
        reapSessionPrompt(session, true);
    }
}

/// The decision of `decideSessionPrompt`, made with the line lock held. Null when
/// the slot holds a finished turn: the caller reaps it and decides again.
fn decideLocked(state: *ServerState, alloc: Allocator, msg: *const jsonrpc.Message, session: *ActiveSessionState) !?PromptDecision {
    const line = &session.turn.waiting_prompts;
    // A claim, a delivery and a reap wait while a taken turn is being joined. A
    // closing session stops waiting, and refuses.
    const was_joining = line.joining;
    line.waitWhileJoiningLocked(true);
    if (was_joining) prompt_test_controls.noteJoinPassed();
    // AcpSessionReaders ClaimRefuse: a closing session starts nothing.
    if (line.closing) return .refused;
    // AcpSessionReaders ClaimNew: the slot is empty, so this prompt starts the turn.
    if (session.turn.prompt == null) return .{ .claimed = try claimTurnLocked(state, alloc, msg, session) };
    // The prompt finds a turn in the slot, so it is read as a delivery. The reads
    // below answer a bad delivery even when the turn has already ended, as before.
    // libfx kernel hosts steer through `_sh.fx/session/steer`.
    if (state.host.cfg.minimalKernel()) return deliveredDecision(.in_progress);
    const params = msg.params_raw orelse return deliveredDecision(.in_progress);
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params, .{}) catch return deliveredDecision(.in_progress);
    defer parsed.deinit();
    if (parsed.value != .object) return deliveredDecision(.in_progress);
    const delivery: Delivery = if (acp_types.metaField(parsed.value.object, "sh.fx/delivery")) |value| delivery: {
        if (value == .string and std.mem.eql(u8, value.string, "steer")) break :delivery .steer;
        if (value == .string and std.mem.eql(u8, value.string, "queue")) break :delivery .queue;
        return deliveredDecision(.{ .failed = .{
            .code = ErrorCode.invalid_params,
            .message = "sh.fx/delivery must be \"steer\" or \"queue\"",
        } });
    } else .none;
    const text: []u8 = if (delivery == .steer) steeringPromptText(alloc, parsed.value.object) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnsupportedSteeringContent => return deliveredDecision(.{ .failed = .{
            .code = ErrorCode.invalid_params,
            .message = "Steering prompts accept text content blocks only",
        } }),
    } else &.{};
    defer if (delivery == .steer) alloc.free(text);
    var queued: ?jsonrpc.Message = if (delivery == .queue) try cloneMessage(state.alloc, msg) else null;
    defer if (queued) |*copy| jsonrpc.freeMessage(state.alloc, copy);
    const queued_text: []u8 = if (delivery == .queue) try prompt_handler.queuedPromptText(alloc, parsed.value.object) else &.{};
    defer if (delivery == .queue) alloc.free(queued_text);
    // AcpSessionReaders ClaimReap: a finished turn is reaped first, then the prompt is decided again.
    if (!line.worker_running) return null;
    // AcpSessionReaders ClaimDeliver: a running turn takes the prompt.
    const outcome: DeliveryOutcome = switch (delivery) {
        .none => .in_progress,
        .steer => try deliverSteerLocked(state, session, msg.id, text),
        .queue => try deliverQueueLocked(state, session, &queued, queued_text),
    };
    return deliveredDecision(outcome);
}

fn deliveredDecision(outcome: DeliveryOutcome) ?PromptDecision {
    return .{ .delivered = outcome };
}

/// Makes the session's turn for a claimed prompt (AcpSessionReaders ClaimNew).
/// The turn runs on the owner (`sessionMain(session)`), and its answers go to the sender's
/// connection. The caller holds the line lock. The turn goes into the slot, and
/// `worker_running` is set in the same hold, so no other prompt can see an empty
/// slot with no turn. The thread starts later, outside the lock
/// (`startClaimedTurn`).
fn claimTurnLocked(state: *ServerState, alloc: Allocator, msg: *const jsonrpc.Message, session: *ActiveSessionState) !*ActivePrompt {
    const own_member = ownMember(state, session);
    // The mode the turn starts with (`ActivePrompt.mode`).
    const mode = liveSessionMode(state.host, session);
    const active = try alloc.create(ActivePrompt);
    errdefer alloc.destroy(active);
    active.* = .{
        .host = state.host,
        .session = session,
        .alloc = alloc,
        .msg = try cloneMessage(alloc, msg),
        .from = own_member.connection_id,
        .mode = mode.id,
        .permission_mode = mode.permission_mode,
        .usage_shown = own_member.extensions.contains(.usage),
        .delivery_shown = own_member.extensions.contains(.prompt_delivery),
        .keep_turn = keepsTurns(own_member),
    };
    errdefer jsonrpc.freeMessage(alloc, &active.msg);
    session.turn.turn_cancel.store(false, .seq_cst);
    session.turn.cancel_flag.store(false, .seq_cst);
    clearYieldRequest(session);
    session.turn.steering.open(state.alloc);
    session.turn.waiting_prompts.worker_running = true;
    // WebAssembly has no thread: `startClaimedTurn` runs the turn inline, and the
    // slot stays empty there.
    if (comptime !host_target.is_wasm) session.turn.prompt = active;
    return active;
}

/// Starts the thread of a claimed turn, outside the line lock. A failed spawn
/// gives the claim back under the lock, so the session holds no turn and no
/// worker.
fn startClaimedTurn(session: *ActiveSessionState, active: *ActivePrompt) !void {
    if (comptime host_target.is_wasm) {
        promptWorkerMain(active);
        freeActivePrompt(active);
        return;
    }
    // AcpSessionReaders Spawn: the worker runs outside the lock.
    const spawned = if (prompt_test_controls.takeSpawnFailure()) error.SystemResources else std.Thread.spawn(.{}, promptWorkerMain, .{active});
    active.thread = spawned catch |err| {
        // AcpSessionReaders SpawnFail: the claim is given back under the lock. The steers the
        // runtime took between the claim and this spawn belong to the turn that never starts,
        // so they leave with it, and each is answered once the line is unlocked.
        const alloc = active.alloc;
        const collected: ?libfx_steering.Finished = collected: {
            lockLine(session);
            defer session.turn.waiting_prompts.unlock();
            session.turn.prompt = null;
            session.turn.waiting_prompts.worker_running = false;
            session.turn.waiting_prompts.wakeWaitersLocked();
            break :collected session.turn.steering.finishTurn(alloc, alloc, "spawn_failed") catch |finish_err| {
                // The steers stay in the runtime when collection fails, so this failure is traced.
                debug_trace.logf("acp", "failed to collect the steers of a turn that did not start err={s}", .{@errorName(finish_err)});
                break :collected null;
            };
        };
        freeActivePrompt(active);
        if (collected) |finished| {
            defer finished.deinit(alloc);
            withdrawLeavingInputs(session, finished.untaken, &.{});
            answerSpawnFailedSteers(session, alloc, finished.untaken, err);
        }
        return err;
    };
}

/// Answers the steers that a claimed turn left in the runtime when its worker did not start.
/// Each goes to the connection that sent it, with `-32603` and the spawn error's name: the
/// answer `answerDroppedWaiting` gives input of a turn that could not start. Each one is
/// traced. Answering takes the audience lock, so the caller holds no line lock.
fn answerSpawnFailedSteers(session: *ActiveSessionState, alloc: Allocator, steers: []const libfx_steering.Steer, err: anyerror) void {
    for (steers) |steer| {
        var buf: [32]u8 = undefined;
        debug_trace.logf("acp", "event=waiting_input_dropped session={s} request={s} reason=spawn_failed", .{ session.session_id, requestText(steer.request_id, &buf) });
        const answer: Answer = .{ .rpc_error = .{
            .code = ErrorCode.internal_error,
            .message = @errorName(err),
        } };
        answerSender(session, alloc, steer.from, steer.request_id, .none, answer, answer) catch |write_err| debug_trace.logf("acp", "failed to answer waiting input err={s}", .{@errorName(write_err)});
    }
}

/// Answers a `session/prompt` that a running turn took, and logs what happened.
fn answerDelivery(state: *ServerState, alloc: Allocator, msg: *const jsonrpc.Message, outcome: DeliveryOutcome) !void {
    switch (outcome) {
        .in_progress => return writePromptInProgress(state, alloc, msg.id),
        .steered => |steered| debug_trace.logf(
            "acp",
            "queued steering prompt bytes={d} interrupts_reply={}",
            .{ steered.bytes, steered.interrupts_reply },
        ),
        .late => |bytes| debug_trace.logf("acp", "steering prompt waits for the next turn bytes={d}", .{bytes}),
        .queued => debug_trace.logf("acp", "queued prompt for a turn of its own", .{}),
        .failed => |rpc_error| return state.writer.writeError(alloc, msg.id, rpc_error),
    }
}

/// Joins a steer to the running turn, or to the next one once that turn stops
/// taking input. The caller holds the line lock.
fn deliverSteerLocked(state: *ServerState, session: *ActiveSessionState, id: ?jsonrpc.RequestId, text: []const u8) !DeliveryOutcome {
    const own_member = ownMember(state, session);
    // AcpSessionReaders Deliver: the steer touches the session, not a turn it holds.
    session.turn.steering.validateEnqueue(text.len) catch |err| switch (err) {
        error.SteeringNotActive => return deliverLateSteerLocked(state, session, id, text),
        else => return steeringEnqueueFailure(err),
    };
    // The session log keeps the accepted steer, so a stop before the turn takes it loses
    // nothing. A failed write is traced, and the steer still runs from memory.
    const enqueued: libfx_steering.EnqueueError!void = enqueued: {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        const accepted_id = recordSteerAcceptedLocked(session, text);
        session.turn.steering.enqueueRequestWithV2Id(state.alloc, text, id, own_member.connection_id, keepsTurns(own_member), accepted_id) catch |err| {
            if (accepted_id) |input_id| recordInputWithdrawnLocked(session, input_id);
            break :enqueued err;
        };
        break :enqueued {};
    };
    enqueued catch |err| switch (err) {
        error.SteeringNotActive => return deliverLateSteerLocked(state, session, id, text),
        else => return steeringEnqueueFailure(err),
    };
    // A steer cuts a streaming reply short, as in the fx CLI.
    return .{ .steered = .{
        .bytes = text.len,
        .interrupts_reply = session.turn.steering.claimInterrupt(&session.turn.cancel_flag),
    } };
}

/// Puts a steer that arrived after the running turn stopped taking input on the line: it runs
/// next. The session log accepts it first, so a crash before its turn is saved loses nothing
/// (`tests/tla/session/AcceptedInput.tla` Submit). The caller holds the line lock.
fn deliverLateSteerLocked(state: *ServerState, session: *ActiveSessionState, id: ?jsonrpc.RequestId, text: []const u8) !DeliveryOutcome {
    const own_member = ownMember(state, session);
    const accepted_id = recordWaitingAcceptedLocked(session, "late_steer", text);
    session.turn.waiting_prompts.addLateLocked(state.alloc, text, id.?, own_member.connection_id, keepsTurns(own_member), accepted_id) catch |late_err| {
        if (accepted_id) |input_id| recordInputWithdrawnLocked(session, input_id);
        switch (late_err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SteeringQueueFull => return .{ .failed = .{
                .code = ErrorCode.invalid_request,
                .message = "Steering queue is full",
            } },
        }
    };
    return .{ .late = text.len };
}

/// Whether the session's journal keeps its accepted inputs, so its v2 log needs no copy.
fn sessionInputsDurable(session: *const ActiveSessionState) bool {
    const journal = session.journal orelse return false;
    return journal.inputs_durable;
}

/// Writes `text` to the session log as an accepted input and returns its id, or null when the
/// session has no log, its journal keeps the inputs, or the write fails (traced). The caller
/// holds `session_write_mutex`.
fn recordSteerAcceptedLocked(session: *ActiveSessionState, text: []const u8) ?u64 {
    return recordAcceptedInput(session, "steer", text);
}

/// As `recordSteerAcceptedLocked`, for a late steer or a queued prompt that waits on the line.
/// The caller holds the line lock, and the input joins the line in the same hold, so no turn
/// takes it before its record exists. No other lock is taken, only the log's own.
fn recordWaitingAcceptedLocked(session: *ActiveSessionState, kind: []const u8, text: []const u8) ?u64 {
    return recordAcceptedInput(session, kind, text);
}

fn recordAcceptedInput(session: *ActiveSessionState, kind: []const u8, text: []const u8) ?u64 {
    if (comptime !has_v2_session_store) return null;
    if (sessionInputsDurable(session)) return null;
    const v2 = session.v2 orelse return null;
    return v2.recordInputAccepted(text) catch |err| {
        debug_trace.logf("session", "event=input_accepted_write_failed surface=acp kind={s} bytes={d} err={s}", .{ kind, text.len, @errorName(err) });
        return null;
    };
}

/// Marks the accepted input `input_id` withdrawn in the session log. A failed write is traced.
/// The caller holds `session_write_mutex` or the line lock, whichever kept the input from a turn;
/// the write takes only the log's own locks.
fn recordInputWithdrawnLocked(session: *ActiveSessionState, input_id: u64) void {
    if (comptime !has_v2_session_store) return;
    const v2 = session.v2 orelse return;
    v2.recordInputWithdrawn(input_id) catch |err| {
        debug_trace.logf("session", "event=input_withdrawn_write_failed surface=acp id={d} err={s}", .{ input_id, @errorName(err) });
    };
}

/// The answer to a steer the running turn refused for its size, its emptiness, or a full queue.
fn steeringEnqueueFailure(err: libfx_steering.EnqueueError) !DeliveryOutcome {
    switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Its callers route a turn that stopped taking input to the line first.
        error.SteeringNotActive => unreachable,
        error.EmptySteeringMessage => return .{ .failed = .{
            .code = ErrorCode.invalid_params,
            .message = "Steering prompt text cannot be empty",
        } },
        error.SteeringMessageTooLarge => return .{ .failed = .{
            .code = ErrorCode.invalid_params,
            .message = "Steering prompt text exceeds the 64 KiB limit",
        } },
        error.SteeringQueueFull => return .{ .failed = .{
            .code = ErrorCode.invalid_request,
            .message = "Steering queue is full",
        } },
    }
}

/// Queues a prompt for a turn of its own. The session log accepts its `text` first, so a crash
/// before its turn is saved loses nothing (`tests/tla/session/AcceptedInput.tla` Submit). The
/// caller holds the line lock. The line takes the copy, and `queued` is cleared once it does.
fn deliverQueueLocked(state: *ServerState, session: *ActiveSessionState, queued: *?jsonrpc.Message, text: []const u8) !DeliveryOutcome {
    // AcpSessionReaders Deliver: the queued prompt touches the session, not a turn it holds.
    const own_member = ownMember(state, session);
    const accepted_id = recordWaitingAcceptedLocked(session, "queued_prompt", text);
    session.turn.waiting_prompts.addQueuedLocked(state.alloc, queued.*.?, own_member.connection_id, keepsTurns(own_member), accepted_id) catch |err| {
        if (accepted_id) |input_id| recordInputWithdrawnLocked(session, input_id);
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.PromptQueueFull => return .{ .failed = .{
                .code = ErrorCode.invalid_request,
                .message = "Prompt queue is full",
            } },
        }
    };
    queued.* = null;
    return .queued;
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

/// `_sh.fx/session/checkpoint` (`libfx_checkpoint.checkpoint`).
fn handleKernelCheckpoint(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !void {
    return answerJournalMethod(state, alloc, msg, "Invalid checkpoint params", libfx_checkpoint.checkpoint);
}

/// `_sh.fx/session/restore` (`libfx_checkpoint.restore`).
fn handleKernelRestore(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !void {
    return answerJournalMethod(state, alloc, msg, "Invalid restore params", libfx_checkpoint.restore);
}

/// Parses a checkpoint, restore or snapshot request, finds its session, and
/// writes what `method` answers for it. `invalid_params` names the request
/// whose params do not parse.
fn answerJournalMethod(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
    comptime invalid_params: []const u8,
    comptime method: anytype,
) !void {
    var parsed = libfxSessionId(alloc, msg) catch return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = invalid_params,
    });
    defer parsed.deinit();
    const active = activeLibfxSession(state, parsed.value) orelse
        return state.writer.writeError(alloc, msg.id, unknownLibfxSession(parsed.value));
    const answer = try method(alloc, .{
        .agent = &active.session_rt.agent,
        .journal = &active.journal,
        .write_mutex = &active.session_write_mutex,
        .attachments = state.host.cfg.host_attachments,
    }, parsed.value);
    defer answer.deinit(alloc);
    switch (answer) {
        .result => |body| try state.writer.writeResponse(alloc, msg.id, body),
        .failed => |err| try state.writer.writeError(alloc, msg.id, err),
    }
}

/// Opens a new libfx session's journal from the events its host stored,
/// passed as one JSON array attachment. No attachment is an empty journal.
fn handleKernelJournalOpen(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !void {
    // An open journal sends `_sh.fx/journal/append` and `flush`, which go
    // only to a client that lists `sh.fx/journal`.
    if (!state.extensions.contains(.journal)) return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "The journal needs the sh.fx/journal capability in clientCapabilities._meta",
    });
    var parsed = libfxSessionId(alloc, msg) catch return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid journal params",
    });
    defer parsed.deinit();
    const active = activeLibfxSession(state, parsed.value) orelse
        return state.writer.writeError(alloc, msg.id, unknownLibfxSession(parsed.value));
    const invalid: jsonrpc.RpcError = .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid journal",
    };
    const too_large: jsonrpc.RpcError = .{
        .code = ErrorCode.invalid_params,
        .message = "Journal is too large",
    };
    var events: ?[]u8 = null;
    defer if (events) |bytes| alloc.free(bytes);
    if (parsed.value.object.get("journalAttachment")) |reference| {
        const attachment = host_attachments.idFromJson(reference) orelse
            return state.writer.writeError(alloc, msg.id, invalid);
        const store = state.host.cfg.host_attachments orelse return state.writer.writeError(alloc, msg.id, invalid);
        events = store.take(alloc, attachment, libfx_journal.max_load_bytes) catch |err| switch (err) {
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
        const store = state.host.cfg.host_attachments orelse return state.writer.writeError(alloc, msg.id, invalid);
        snapshot = store.take(alloc, attachment, journal_events.max_snapshot_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.AttachmentUnavailable => return state.writer.writeError(alloc, msg.id, invalid),
            error.AttachmentTooLarge => return state.writer.writeError(alloc, msg.id, too_large),
        };
    }

    active.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer active.session_write_mutex.unlock(io_mod.getIo());
    if (active.journal != null) return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_request,
        .message = "Journal is already open",
    });
    // A host that stores every input before handing it in, as libfx's
    // session executor does, needs no wait before a request carries one.
    const inputs_durable = if (parsed.value.object.get("inputsDurable")) |value| switch (value) {
        .bool => |durable| durable,
        else => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid journal params",
        }),
    } else false;
    // A host with an image store stores each prompt image before it sends
    // it, so the journal names stored images instead of holding their bytes.
    const image_store = if (parsed.value.object.get("imageStore")) |value| switch (value) {
        .bool => |enabled| enabled,
        else => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid journal params",
        }),
    } else false;
    const window = imageWindowParam(parsed.value.object.get("imageWindow")) orelse return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid journal params",
    });
    var images: session_codec.ImageResolver = .{ .alloc = alloc, .staged = &active.staged_images };
    defer images.deinit();
    const journal, const opened = libfx_journal.open(
        alloc,
        state.alloc,
        &state.writer,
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
            var needed: StagedTotals = .{ .images = active.staged_images.images.count(), .bytes = active.staged_images.bytes };
            for (images.missing.values()) |size| {
                needed.images +|= 1;
                needed.bytes +|= size;
            }
            active.staging_needed = needed;
            return writeImagesNeeded(state, alloc, msg.id, images.missing.keys());
        },
        error.AgentNotFresh => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "A journal opens only on a new session",
        }),
        error.UnsupportedJournalVersion => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Journal was written by a newer fx",
        }),
        error.OutOfOrderJournalEvent => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Journal events are out of order",
        }),
        error.JournalTooLarge => return state.writer.writeError(alloc, msg.id, too_large),
        error.JournalTooManyTurns => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = std.fmt.comptimePrint("Journal holds more than {d} turns", .{journal_events.max_history_turns}),
        }),
        error.InvalidJournal => return state.writer.writeError(alloc, msg.id, invalid),
    };
    defer opened.checkpoint_meta.free(alloc);
    active.journal = journal;
    // The history holds its own copies of every staged image it named.
    active.staged_images.clear(state.alloc);
    active.staging_needed = .{};
    // The host runs the follow-ups the journal held, after any resume.
    const follow_ups = active.journal.?.takeFollowUps();
    defer journal_events.freePendingInputs(state.alloc, follow_ups);
    var response: std.Io.Writer.Allocating = .init(alloc);
    defer response.deinit();
    try response.writer.print("{{\"turns\":{d},\"resumable\":{s}", .{
        opened.turns,
        if (opened.resumable) "true" else "false",
    });
    // The open turn stopped at the host's time, not in a crash.
    if (opened.yielded) try response.writer.writeAll(",\"yielded\":true");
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
    // resume run again instead of leaving them to the model.
    const running = active.journal.?.ambiguousCalls();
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
    defer response.deinit();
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
/// beyond one prompt's, may stage what it reported missing
/// (`ActiveSessionState.staging_needed`).
const max_staged_images = (session_codec.ImageWindow{}).max_images + image_attachments.max_libfx_prompt_images;
const max_staged_image_bytes = (session_codec.ImageWindow{}).max_bytes + image_attachments.max_libfx_prompt_images_bytes;

const StagedTotals = struct { images: usize = 0, bytes: usize = 0 };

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
        .message = "Invalid journal images",
    };
    const too_large: jsonrpc.RpcError = .{
        .code = ErrorCode.invalid_params,
        .message = "Journal images are too large",
    };
    var parsed = libfxSessionId(alloc, msg) catch return state.writer.writeError(alloc, msg.id, invalid);
    defer parsed.deinit();
    const active = activeLibfxSession(state, parsed.value) orelse
        return state.writer.writeError(alloc, msg.id, unknownLibfxSession(parsed.value));
    const store = state.host.cfg.host_attachments orelse return state.writer.writeError(alloc, msg.id, invalid);
    const list = parsed.value.object.get("images") orelse return state.writer.writeError(alloc, msg.id, invalid);
    if (list != .array or list.array.items.len == 0) return state.writer.writeError(alloc, msg.id, invalid);

    active.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer active.session_write_mutex.unlock(io_mod.getIo());
    if (active.journal != null) return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_request,
        .message = "Journal is already open",
    });
    for (list.array.items) |item| {
        if (item != .object) return state.writer.writeError(alloc, msg.id, invalid);
        const name_value = item.object.get("name") orelse return state.writer.writeError(alloc, msg.id, invalid);
        if (name_value != .string) return state.writer.writeError(alloc, msg.id, invalid);
        const name = session_codec.imageName(name_value.string) orelse return state.writer.writeError(alloc, msg.id, invalid);
        const reference = item.object.get("attachment") orelse return state.writer.writeError(alloc, msg.id, invalid);
        const attachment = host_attachments.idFromJson(reference) orelse return state.writer.writeError(alloc, msg.id, invalid);
        if (active.staged_images.images.count() >= @max(max_staged_images, active.staging_needed.images)) return state.writer.writeError(alloc, msg.id, too_large);
        const bytes = store.take(state.alloc, attachment, image_attachments.max_image_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.AttachmentUnavailable => return state.writer.writeError(alloc, msg.id, invalid),
            error.AttachmentTooLarge => return state.writer.writeError(alloc, msg.id, too_large),
        };
        if (bytes.len > @max(max_staged_image_bytes, active.staging_needed.bytes) -| active.staged_images.bytes) {
            state.alloc.free(bytes);
            return state.writer.writeError(alloc, msg.id, too_large);
        }
        active.staged_images.add(state.alloc, name, bytes) catch |err| {
            state.alloc.free(bytes);
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.ImageNameMismatch => state.writer.writeError(alloc, msg.id, .{
                    .code = ErrorCode.invalid_params,
                    .message = "Image does not match its name",
                }),
            };
        };
    }
    const written = try alloc.print("{{\"staged\":{d}}}", .{active.staged_images.images.count()});
    defer alloc.free(written);
    try state.writer.writeResponse(alloc, msg.id, written);
}

/// `_sh.fx/journal/snapshot` (`libfx_checkpoint.snapshot`).
fn handleKernelSnapshot(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !void {
    return answerJournalMethod(state, alloc, msg, "Invalid snapshot params", libfx_checkpoint.snapshot);
}

/// Records a follow-up the host queued behind the running turn, so a journal
/// keeps it across a crash. The host runs it; its turn places it.
fn handleKernelFollowUp(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !void {
    var parsed = libfxSessionId(alloc, msg) catch return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid follow-up params",
    });
    defer parsed.deinit();
    const active = activeLibfxSession(state, parsed.value) orelse
        return state.writer.writeError(alloc, msg.id, unknownLibfxSession(parsed.value));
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
        if (active.journal) |*journal| try journal.append(alloc, active.session_id, .{ .input_accepted = .{
            .id = id.?.string,
            .text = text.?.string,
            .kind = .follow_up,
        } });
    }
    try state.writer.writeResponse(alloc, msg.id, "null");
}

/// `_sh.fx/session/steer`: adds a host's text to the running turn, under
/// the limits of a steer. The optional input id is the host's, and the
/// steer's `user_message_chunk` carries it in `sh.fx/steerInput`.
fn handleKernelSteer(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !void {
    var parsed = libfxSessionId(alloc, msg) catch return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid steer params",
    });
    defer parsed.deinit();
    const active = activeLibfxSession(state, parsed.value) orelse
        return state.writer.writeError(alloc, msg.id, unknownLibfxSession(parsed.value));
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
    queueLibfxSteering(state, alloc, active, text.string, input_id) catch |err| {
        return state.writer.writeError(alloc, msg.id, .{
            .code = switch (err) {
                error.SteeringQueueFull, error.SteeringNotActive => ErrorCode.invalid_request,
                error.EmptySteeringMessage, error.SteeringMessageTooLarge, error.InvalidInputId => ErrorCode.invalid_params,
                else => ErrorCode.internal_error,
            },
            .message = switch (err) {
                error.EmptySteeringMessage => "Steering text cannot be empty",
                error.SteeringMessageTooLarge => "Steering text exceeds the 64 KiB limit",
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
    if (active.turn.steering.claimInterrupt(&active.turn.cancel_flag)) {
        debug_trace.logf("acp", "libfx steer interrupts the streaming reply bytes={d}", .{text.string.len});
    }
    try state.writer.writeResponse(alloc, msg.id, "null");
}

fn parsedSessionTargetDecision(state: *ServerState, root: std.json.Value) SessionTargetDecision {
    const supplied = if (root == .object) root.object.get("sessionId") else null;
    return decideSessionTarget(sessionCount(state), parsedSessionTarget(state, root) != null, supplied);
}

/// The open session a request's params name, or null.
fn parsedSessionTarget(state: *ServerState, root: std.json.Value) ?*ActiveSessionState {
    const requested = requestedSessionId(root) orelse return null;
    return findSession(state, requested);
}

/// Whether the session's prompt slot holds a turn: one that runs, or one that has
/// ended and is not yet reaped. Another reader can reap the turn that the slot
/// names, so the slot is read under the line lock. A caller that acts on the answer
/// more than once checks again under the lock.
pub fn sessionPromptRunning(session: *ActiveSessionState) bool {
    lockLine(session);
    defer session.turn.waiting_prompts.unlock();
    return session.turn.prompt != null;
}

/// Copies the session's client system prompt for a turn. The caller holds
/// `settings_mutex`. A turn takes this copy when it starts, so a prompt that a load
/// changes while the turn runs does not reach that turn (`TurnSettings.capture`).
pub fn dupClientSystemPromptLocked(alloc: Allocator, session: *const ActiveSessionState) ![]u8 {
    return alloc.dupe(u8, session.client_system_prompt);
}

/// Test only: claims the session's slot for a prompt, as a prompt that starts a turn
/// does, without starting its worker. `releaseTurnForTest` gives the claim back.
pub fn claimTurnForTest(state: *ServerState, alloc: Allocator, session: *ActiveSessionState) !void {
    if (comptime !builtin.is_test) return error.TestOnly;
    const msg = jsonrpc.Message{ .id = .{ .integer = 1 }, .method = "session/prompt" };
    switch (try decideSessionPrompt(state, alloc, &msg, session)) {
        .claimed => {},
        else => return error.TestUnexpectedResult,
    }
}

/// Test only: gives back the claim that `claimTurnForTest` made.
pub fn releaseTurnForTest(session: *ActiveSessionState) void {
    if (comptime !builtin.is_test) return;
    session.turn.waiting_prompts.lock();
    const turn = session.turn.prompt orelse {
        session.turn.waiting_prompts.unlock();
        return;
    };
    session.turn.prompt = null;
    session.turn.waiting_prompts.worker_running = false;
    session.turn.waiting_prompts.wakeWaitersLocked();
    session.turn.waiting_prompts.unlock();
    freeActivePrompt(turn);
}

/// Whether a request that waits for a prompt arrives while one runs: the
/// prompt of the session it names, or, where the connection holds one
/// session, any prompt. A request for another session, or one that names
/// none on `fx acp`, goes on (`tests/tla/acp/AcpSessions.tla` OthersUntouched).
fn promptBusy(state: *ServerState, alloc: Allocator, msg: *const jsonrpc.Message) bool {
    if (holdsOneSession(state)) {
        // A stale answer only refuses the request as busy.
        var running_index: usize = 0;
        while (sessionAt(state, running_index)) |session| : (running_index += 1) if (sessionPromptRunning(session)) return true;
        return false;
    }
    const raw = msg.params_raw orelse return false;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch return false;
    defer parsed.deinit();
    const session = parsedSessionTarget(state, parsed.value) orelse return false;
    return sessionPromptRunning(session);
}

/// Answers a request whose `sessionId` is not the open session. A missing or malformed id is
/// invalid params; an id that names no open session gets ACP's `-32002` with `data.sessionId`.
fn writeSessionTargetError(
    state: *ServerState,
    alloc: Allocator,
    id: ?jsonrpc.RequestId,
    decision: SessionTargetDecision,
    root: std.json.Value,
) !void {
    const message: []const u8 = switch (decision) {
        .exact => return,
        .missing => return state.writer.writeError(alloc, id, .{
            .code = ErrorCode.invalid_params,
            .message = "Missing sessionId",
        }),
        .inactive => "No active session",
        .mismatch => "Session is not active",
    };
    // With no open session, `decideSessionTarget` answers `.inactive` before it looks at the id.
    const requested = requestedSessionId(root) orelse return state.writer.writeError(alloc, id, .{
        .code = ErrorCode.invalid_params,
        .message = message,
    });
    try state.writer.writeError(alloc, id, jsonrpc.sessionNotFound(message, requested));
}

/// Returns the non-empty string `sessionId` of request params, or null.
fn requestedSessionId(root: std.json.Value) ?[]const u8 {
    if (root != .object) return null;
    const value = root.object.get("sessionId") orelse return null;
    return if (value == .string and value.string.len > 0) value.string else null;
}

/// The answer to a libfx request whose session is not the open one: ACP's `-32002` with
/// `data.sessionId` when the request names an id, and invalid params when it names none.
fn unknownLibfxSession(params: std.json.Value) jsonrpc.RpcError {
    const requested = requestedSessionId(params) orelse return .{
        .code = ErrorCode.invalid_params,
        .message = "Unknown session",
    };
    return jsonrpc.sessionNotFound("Unknown session", requested);
}

test "a libfx request for a session that isn't open names it, and one without an id is invalid" {
    const alloc = std.testing.allocator;
    const named = try std.json.parseFromSlice(std.json.Value, alloc, "{\"sessionId\":\"s1\"}", .{});
    defer named.deinit();
    const not_found = unknownLibfxSession(named.value);
    try std.testing.expectEqual(ErrorCode.resource_not_found, not_found.code);
    try std.testing.expectEqualStrings("s1", not_found.data.?.session.session_id);

    for ([_][]const u8{ "{}", "{\"sessionId\":\"\"}", "{\"sessionId\":3}", "[]" }) |params| {
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, params, .{});
        defer parsed.deinit();
        const invalid = unknownLibfxSession(parsed.value);
        try std.testing.expectEqual(ErrorCode.invalid_params, invalid.code);
        try std.testing.expectEqualStrings("Unknown session", invalid.message);
        try std.testing.expect(invalid.data == null);
    }
}

/// The open session a request names, or null once it has answered the
/// request's error.
fn requireParsedSessionTarget(
    state: *ServerState,
    alloc: Allocator,
    id: ?jsonrpc.RequestId,
    root: std.json.Value,
) !?*ActiveSessionState {
    var decision = parsedSessionTargetDecision(state, root);
    if (decision == .exact) return parsedSessionTarget(state, root).?;
    // A follower changes nothing: the connection that owns the session does. A follower's prompt
    // and cancel never reach this lookup (promptFromFollower and cancelFollowedSession handle
    // them). The lookup refuses the other session-scoped requests a follower can send: set_mode
    // and set_config_option.
    if (comptime follow_supported) {
        if (requestedSessionId(root)) |requested| {
            // The main client can change between the two reads (a leave on another connection's
            // thread). A connection that became the main then leads the session, so the decision is read again.
            prompt_test_controls.noteTargetDecided();
            if (followedElsewhere(state, requested)) {
                try state.writer.writeError(alloc, id, .{ .code = ErrorCode.invalid_request, .message = follower_refusal });
                return null;
            }
            decision = parsedSessionTargetDecision(state, root);
            if (decision == .exact) {
                if (parsedSessionTarget(state, root)) |session| return session;
            }
        }
    }
    try writeSessionTargetError(state, alloc, id, decision, root);
    return null;
}

/// The answer to a change request from a connection that only follows the session. Still
/// refused: `session/set_mode` and `session/set_config_option`, because a follower's mode and
/// config changes are not allowed yet. A follower's `session/prompt` and `session/cancel` are
/// accepted.
const follower_refusal = "This session is open on another connection; only that connection can change it.";

/// Whether `session_id` is a session this connection follows and another
/// connection still has open. A follow whose owner has closed the session is
/// forgotten here, so the request gets the same not-found answer as any id that
/// is not open.
fn followedElsewhere(state: *ServerState, session_id: []const u8) bool {
    // A follow exists only where `follow_supported` holds.
    if (comptime !follow_supported) return false;
    if (!followsSession(state, session_id)) return false;
    const shared = &state.host.shared;
    shared.mutex.lockUncancelable(io_mod.getIo());
    defer shared.mutex.unlock(io_mod.getIo());
    if (shared.findLocked(session_id) != null) return true;
    forgetFollowing(state, session_id);
    return false;
}

fn requireSessionTarget(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !?*ActiveSessionState {
    const params = msg.params_raw orelse {
        try state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Missing params",
        });
        return null;
    };
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params, .{}) catch {
        try state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid params",
        });
        return null;
    };
    defer parsed.deinit();
    return requireParsedSessionTarget(state, alloc, msg.id, parsed.value);
}

/// The open session a notification names, or null when it names none.
fn notificationTargetSession(
    state: *ServerState,
    alloc: Allocator,
    params: ?[]const u8,
) ?*ActiveSessionState {
    const raw = params orelse return null;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch return null;
    defer parsed.deinit();
    const decision = parsedSessionTargetDecision(state, parsed.value);
    if (decision != .exact) {
        debug_trace.logf("acp", "ignored session notification target reason={s}", .{@tagName(decision)});
        return null;
    }
    return parsedSessionTarget(state, parsed.value);
}

/// What the line hold at a turn's end gives back: the steers the line could not keep, which the caller
/// answers as cancelled once the line unlocks, and the next waiting input, which runs as the next turn.
const TurnEndHold = struct {
    cancelled_steers: []const libfx_steering.Steer,
    taken: ?prompt_line.Next,
};

/// Hands the turn's untaken steers back to the line, then settles the dropped followers, then takes the
/// next waiting input. The order is the rule: a follower dropped since the turn ended must lose its steer
/// here, so its steer never runs as the next turn. The caller holds the line lock. A steer the line takes
/// back is owned by the line, which clears `finished.untaken`.
fn handBackAndTakeNextLocked(alloc: Allocator, session: *ActiveSessionState, finished: *?libfx_steering.Finished) TurnEndHold {
    const line = &session.turn.waiting_prompts;
    var cancelled_steers: []const libfx_steering.Steer = &.{};
    if (finished.*) |*value| handBack: {
        if (line.closing) {
            cancelled_steers = value.untaken;
            break :handBack;
        }
        line.handBackLocked(alloc, value.untaken) catch {
            debug_trace.logf("acp", "dropped steers the turn never took count={d} reason=out_of_memory", .{value.untaken.len});
            cancelled_steers = value.untaken;
            break :handBack;
        };
        // The line owns the steers now.
        alloc.free(value.untaken);
        value.untaken = &.{};
    }
    if (comptime follow_supported) settleLeftWaitingLocked(session);
    const taken = if (line.closing) null else line.takeNextLocked();
    return .{ .cancelled_steers = cancelled_steers, .taken = taken };
}

/// Runs the session's turns: the prompt it started with, then, each time a
/// turn ends, what waits for it (`prompt_line.zig`): every late steer together
/// as one turn, else the first queued prompt. Once nothing waits, it marks
/// itself reapable before it sends the last answers, so a prompt the client
/// sends after them starts its own turn.
fn promptWorkerMain(active: *ActivePrompt) void {
    const host = active.host;
    const session = active.session;
    var mode = active.mode;
    var permission_mode = active.permission_mode;
    while (true) {
        awaitTokenPassForPrompt(host, &session.turn.cancel_flag);
        // The turn takes over the input's log record, delivering it or, if it fails before it
        // starts, withdrawing it.
        const input_id = active.input_id;
        active.input_id = null;
        const outcome: prompt_handler.TerminalOutcome = prompt_handler.handlePromptWithInputId(
            host,
            session,
            active.alloc,
            &active.msg,
            if (active.group_ids.len == 0) active.from else null,
            mode,
            permission_mode,
            &active.usage,
            input_id,
        ) catch |err| if (err == error.Cancelled) .{ .stop_reason = .cancelled } else .{
            .rpc_error = .{
                .code = ErrorCode.internal_error,
                // A storage fault is named (D29); the wasm host keeps the error name.
                .message = if (sessionsStore(host) != null)
                    sessions.v2StorageFaultMessage("Session could not be saved", err) orelse @errorName(err)
                else
                    @errorName(err),
            },
        };
        // The turn is over and its updates are either saved or lost with it, so its copy goes.
        releaseRunningCopy(session, .turn_ended);
        var finished: ?libfx_steering.Finished = finished: {
            // Under the write lock that an enqueue holds, so no steer is accepted between the two.
            // The steers it never took keep their accepted records: they run next, and that
            // turn's save delivers them (`tests/tla/session/AcceptedInput.tla` HandBack).
            session.session_write_mutex.lockUncancelable(io_mod.getIo());
            defer session.session_write_mutex.unlock(io_mod.getIo());
            break :finished session.turn.steering.finishTurn(host.alloc, host.alloc, "turn_finished") catch |err| {
                debug_trace.logf("acp", "failed to collect steering prompts at turn end err={s}", .{@errorName(err)});
                break :finished null;
            };
        };
        defer if (finished) |value| value.deinit(host.alloc);

        // The turn that just ended, answered below once the next one is chosen.
        var ended_msg = active.msg;
        const ended_from = active.from;
        const ended_group = active.group_ids;
        defer {
            jsonrpc.freeMessage(active.alloc, &ended_msg);
            freeSenderGroup(active.alloc, ended_group);
        }
        var cancelled_steers: []const libfx_steering.Steer = &.{};
        var dropped_waiting: ?DroppedWaiting = null;
        const next = next: {
            const line = &session.turn.waiting_prompts;
            // Not `lockLine`: that settles the dropped followers before the turn's untaken steers are
            // handed back. `handBackAndTakeNextLocked` does the hand-back first.
            line.lock();
            defer line.unlock();
            const hold = handBackAndTakeNextLocked(host.alloc, session, &finished);
            cancelled_steers = hold.cancelled_steers;
            if (hold.taken) |taken| {
                var waiting = taken;
                if (startNextTurn(active, session, &waiting)) {
                    session.turn.turn_cancel.store(false, .seq_cst);
                    session.turn.cancel_flag.store(false, .seq_cst);
                    clearYieldRequest(session);
                    session.turn.steering.open(host.alloc);
                    const live = liveSessionMode(host, session);
                    mode = live.id;
                    permission_mode = live.permission_mode;
                    break :next waiting;
                } else |err| {
                    debug_trace.logf("acp", "failed to start the next waiting turn err={s}", .{@errorName(err)});
                    // Answered after the line unlocks: answering takes the audience lock.
                    dropped_waiting = .{ .input = waiting, .err = err };
                }
            }
            // The turn that ended owned `active.msg`; a withdrawal reads it
            // under this mutex.
            active.msg = .{};
            active.group_ids = &.{};
            line.worker_running = false;
            // AcpSessionReaders WorkerEnd: the worker is reapable here. Its last answers
            // follow in publishTurnOutcome, so a second turn waits for the join. A reap that
            // waits for this turn to end wakes.
            active.reapable.store(true, .seq_cst);
            line.wakeWaitersLocked();
            break :next null;
        };

        // The turn's last update went out; its idle comes before its answer. Its save, and a title
        // the turn installed, changed the session's list: the hint follows, before the answer.
        if (reportTurnEnd(session, outcome, .of(host.cfg.minimalKernel()))) hintListChanged(session);
        publishTurnOutcome(active, ended_from, ended_msg.id, ended_group, outcome, finished);
        withdrawLeavingInputs(session, cancelled_steers, &.{});
        for (cancelled_steers) |steer| answerCancelled(host, session, steer.from, steer.request_id);
        if (dropped_waiting) |*dropped| {
            switch (dropped.input) {
                .steers => |steers| withdrawLeavingInputs(session, steers.items, &.{}),
                .prompt => |queued| withdrawLeavingInputs(session, &.{}, &.{queued}),
            }
            answerDroppedWaiting(session, host.alloc, dropped);
            dropped.input.deinit(host.alloc);
        }
        if (next) |taken| {
            // The turn that ended was answered above. The next prompt that this record runs is
            // not answered yet, so its close, or its own answer, may write one.
            {
                var audience = lockAudience(session);
                defer audience.unlock();
                active.answered = false;
            }
            var waiting = taken;
            defer waiting.deinit(host.alloc);
            // The next turn runs from here: its state comes before the steers it starts with.
            reportState(session, .running);
            switch (waiting) {
                .steers => |steers| {
                    active.input_id = acceptedInputForNextTurn(active.alloc, session, steers.items);
                    publishStartingSteers(session, active.alloc, steers.items);
                },
                // The queued prompt runs with the record it got as it arrived, which its save delivers.
                .prompt => |queued| active.input_id = queued.v2_input_id,
            }
            // The ended turn's answer carried its usage; the next one sums its own.
            active.usage = .{};
            continue;
        }
        break;
    }
    prompt_test_controls.pauseAfterTerminalWrite();
}

/// A new prompt clears a libfx yield request that the turn before it never reached.
fn clearYieldRequest(session: *ActiveSessionState) void {
    if (session.turn.yield_requested.swap(false, .seq_cst)) {
        debug_trace.logf("session", "event=libfx_yield_request_cleared session={s} reason=new_prompt", .{session.session_id});
    }
}

/// Marks withdrawn, in the session log, the accepted records of `steers` and `queued`, which
/// leave without running: a closing session's, ones dropped for lack of memory, and ones whose
/// turn could not start or whose sender left. A failed write is traced; the input's answer still
/// says it never ran, and a later load at worst reports it again. Writes in chunks, so it
/// allocates nothing.
///
/// It takes no lock of the session's own, only the log's (`session_adapter.Session` orders its
/// writes). Each input has already left the steering runtime or the line under their locks, so no
/// turn can deliver it. A follower's leave calls this under the audience lock, which is taken after
/// `session_write_mutex` (a load's replay holds both), so taking `session_write_mutex` here could
/// wait on itself.
fn withdrawLeavingInputs(session: *ActiveSessionState, steers: []const libfx_steering.Steer, queued: []const prompt_line.Queued) void {
    if (comptime !has_v2_session_store) return;
    var chunk: WithdrawChunk = .{ .v2 = session.v2 orelse return };
    for (steers) |steer| if (steer.v2_input_id) |id| chunk.add(id);
    for (queued) |prompt| if (prompt.v2_input_id) |id| chunk.add(id);
    chunk.flush();
}

/// Up to 32 accepted ids that leave together, written as one `input_withdrawn` batch when full
/// and at the end.
const WithdrawChunk = struct {
    v2: *session_adapter.Session,
    ids: [32]u64 = undefined,
    count: usize = 0,

    fn add(self: *WithdrawChunk, id: u64) void {
        self.ids[self.count] = id;
        self.count += 1;
        if (self.count == self.ids.len) self.flush();
    }

    fn flush(self: *WithdrawChunk) void {
        if (self.count == 0) return;
        self.v2.recordInputsWithdrawn(self.ids[0..self.count]) catch |err| {
            debug_trace.logf("session", "event=input_withdrawn_batch_failed surface=acp count={d} err={s}", .{ self.count, @errorName(err) });
        };
        self.count = 0;
    }
};

/// The session log record that the turn the waiting `steers` start runs as: one steer's own,
/// or, for several, one new record for their joined text (text blocks join with a newline, as a
/// prompt's do) that replaces theirs in one write (`session_adapter.Session.replaceAcceptedInputs`,
/// `tests/tla/session/AcceptedInput.tla` MergeGroup). Null when the log accepted none of them,
/// as for steers that arrived after the turn stopped taking input. When the replacement cannot be
/// written, the old records stay accepted and the failure is traced: a crash then reports those
/// steers, and nothing is lost.
fn acceptedInputForNextTurn(alloc: Allocator, session: *ActiveSessionState, steers: []const libfx_steering.Steer) ?u64 {
    if (comptime !has_v2_session_store) return null;
    const v2 = session.v2 orelse return null;
    if (steers.len == 1) return steers[0].v2_input_id;
    var old_ids: std.ArrayList(u64) = .empty;
    defer old_ids.deinit(alloc);
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(alloc);
    for (steers, 0..) |steer, index| {
        if (steer.v2_input_id) |id| old_ids.append(alloc, id) catch return traceNoReplacement(steers.len, error.OutOfMemory);
        if (index > 0) joined.append(alloc, '\n') catch return traceNoReplacement(steers.len, error.OutOfMemory);
        joined.appendSlice(alloc, steer.text) catch return traceNoReplacement(steers.len, error.OutOfMemory);
    }
    if (old_ids.items.len == 0) return null;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    return v2.replaceAcceptedInputs(joined.items, old_ids.items) catch |err| traceNoReplacement(steers.len, err);
}

fn traceNoReplacement(steer_count: usize, err: anyerror) ?u64 {
    debug_trace.logf("session", "event=input_replace_failed surface=acp steers={d} err={s} kept=accepted", .{ steer_count, @errorName(err) });
    return null;
}

/// Makes what waits the running prompt's next turn: a queued prompt as the
/// client sent it, or the late steers as one prompt of their text blocks,
/// answered by request id. The turn's sender is the prompt's client, or the
/// first steer's, and the turn keeps by that sender's keep, recorded as its
/// input arrived, not by the keep of the turn before it (`ActivePrompt.keep_turn`;
/// `tests/tla/acp/AcpSessionStaysOpen.tla` LastLeaveStopsUnkeptTurn and
/// LastInputEndKeepsKeptTurn). On success `waiting` keeps only the steers, which
/// the caller shows as they start the turn.
fn startNextTurn(active: *ActivePrompt, session: *ActiveSessionState, waiting: *prompt_line.Next) !void {
    switch (waiting.*) {
        .prompt => |queued| {
            active.msg = try cloneMessage(active.alloc, &queued.msg);
            active.from = queued.from;
            active.keep_turn = queued.keep_turn;
            active.group_ids = &.{};
        },
        .steers => |steers| {
            var params: std.Io.Writer.Allocating = .init(active.alloc);
            defer params.deinit();
            try params.writer.writeAll("{\"sessionId\":");
            try jsonrpc.writeJsonStr(session.session_id, &params.writer);
            try params.writer.writeAll(",\"prompt\":[");
            for (steers.items, 0..) |steer, index| {
                if (index > 0) try params.writer.writeByte(',');
                try params.writer.writeAll("{\"type\":\"text\",\"text\":");
                try jsonrpc.writeJsonStr(steer.text, &params.writer);
                try params.writer.writeByte('}');
            }
            try params.writer.writeAll("]}");
            const senders = try active.alloc.alloc(libfx_steering.Sender, steers.items.len);
            var copied: usize = 0;
            errdefer {
                for (senders[0..copied]) |sender| jsonrpc.freeRequestId(active.alloc, sender.id);
                active.alloc.free(senders);
            }
            for (steers.items, senders) |steer, *sender| {
                sender.* = .{ .id = try jsonrpc.dupeRequestId(active.alloc, steer.request_id), .from = steer.from };
                copied += 1;
            }
            var msg: jsonrpc.Message = .{ .method = try active.alloc.dupe(u8, "session/prompt") };
            errdefer jsonrpc.freeMessage(active.alloc, &msg);
            msg.id = try jsonrpc.dupeRequestId(active.alloc, steers.items[0].request_id);
            msg.params_raw = try params.toOwnedSlice();
            active.msg = msg;
            active.from = steers.items[0].from;
            active.keep_turn = steers.items[0].keep_turn;
            active.group_ids = senders;
        },
    }
}

fn freeSenderGroup(alloc: Allocator, senders: []libfx_steering.Sender) void {
    libfx_steering.freeSenders(alloc, senders);
    if (senders.len > 0) alloc.free(senders);
}

fn freeActivePrompt(active: *ActivePrompt) void {
    jsonrpc.freeMessage(active.alloc, &active.msg);
    freeSenderGroup(active.alloc, active.group_ids);
    active.alloc.destroy(active);
}

/// Shows each steer that starts a turn together with the others, as a
/// `user_message_chunk` with `sh.fx/steerInput`, as a steer a running turn
/// takes is shown.
fn publishStartingSteers(session: *ActiveSessionState, alloc: Allocator, steers: []const libfx_steering.Steer) void {
    for (steers) |steer| {
        var message_id_storage: acp_types.MessageIdBuffer = undefined;
        const message_id = fx_messages.generateMessageId(&message_id_storage);
        var audience = lockAudience(session);
        defer audience.unlock();
        _ = deliverUserChunk(&audience, alloc, session.session_id, .{ .sender = steer.from, .message_id = message_id, .content = .{ .steer = .{
            .text = steer.text,
            .request_id = steer.request_id,
            .input_id = null,
        } } }) catch |err|
            debug_trace.logf("acp", "failed to send the update for a steer that starts a turn err={s}", .{@errorName(err)});
    }
}

/// At a cancel boundary of a libfx turn: whether steering, not the user,
/// cancelled it, and why. A steer's cancel is spent so the turn goes on.
pub fn takeSteeringInterrupt(active: *ActiveSessionState) ?libfx_steering.Runtime.Interrupt {
    return active.turn.steering.takeInterrupt(&active.turn.cancel_flag);
}

/// Spends a steer's interrupt the running libfx turn no longer needs, so its
/// cancel flag reports only a user cancel.
pub fn releaseSteeringInterrupt(active: *ActiveSessionState) void {
    active.turn.steering.releaseInterrupt(&active.turn.cancel_flag);
}

/// Records that the running libfx turn's step works on an announced tool call.
pub fn noteSteeringToolsPhase(active: *ActiveSessionState) void {
    active.turn.steering.noteToolsPhase();
}

/// Whether the running libfx turn ends at this boundary for a handoff.
pub fn steeringHandoffPending(active: *ActiveSessionState) bool {
    return active.turn.steering.handoffPending();
}

/// Records what the running libfx turn's current step does, which decides
/// whether a queued steer interrupts it.
pub fn noteSteeringPhase(active: *ActiveSessionState, step: u64, phase: libfx_steering.Phase) void {
    if (active.turn.steering.notePhase(step, phase, &active.turn.cancel_flag)) {
        debug_trace.logf("acp", "queued libfx steer interrupts the streaming reply step={d}", .{step});
    }
}

/// Whether the `queued` steers a web host holds should interrupt the running
/// libfx turn's streaming reply now; if so the turn's cancel flag is set.
pub fn claimHostSteeringInterrupt(active: *ActiveSessionState, queued: usize) bool {
    return active.turn.steering.claimHostInterrupt(queued, &active.turn.cancel_flag);
}

/// A handoff a web host holds for the running libfx turn: the turn ends at its
/// next safe point, as with `_sh.fx/session/end_turn_for_steer`.
pub fn noteHostSteeringHandoff(active: *ActiveSessionState) void {
    _ = active.turn.steering.requestHandoff(&active.turn.cancel_flag);
}

/// A boundary of a libfx turn whose web host keeps the steering queue.
pub fn noteSteeringBoundary(active: *ActiveSessionState) void {
    active.turn.steering.noteBoundary();
}

/// Records a libfx turn's tool call `call_id` starting or ending.
pub fn noteSteeringTool(active: *ActiveSessionState, call_id: []const u8, started: bool) void {
    if (started) {
        const main_record = holdMain(active);
        defer main_record.drop();
        active.turn.steering.noteToolStarted(main_record.alloc, call_id);
    } else {
        const second_main_record = holdMain(active);
        defer second_main_record.drop();
        active.turn.steering.noteToolEnded(second_main_record.alloc, call_id);
    }
}

/// Writes the turn's own answer to its prompt, once. A close that leaves others
/// (`answerClosingTurn`) writes that answer first and sets `answered`, so the turn's answer
/// is dropped with a trace, and the sender never gets two answers to one request.
fn answerTurnPrompt(
    active: *ActivePrompt,
    from: ConnectionId,
    id: ?jsonrpc.RequestId,
    need: Need,
    with: Answer,
    without: Answer,
) !void {
    // Without `follow_supported` no client can close the session while the turn runs.
    if (comptime !follow_supported) return answerSender(active.session, active.alloc, from, id, need, with, without);
    var audience = lockAudience(active.session);
    defer audience.unlock();
    if (active.answered) {
        traceDroppedAnswer(active.session, id, "answered_at_close", null);
        return;
    }
    active.answered = true;
    return answerSenderLocked(active.session, &audience, active.alloc, from, id, need, with, without);
}

/// A `session/close` while another member remains. The closing client's own running prompt, and each
/// steer its running turn has taken, get `cancelled` now, before the close's own answer. A steer that
/// started the turn is that turn's running prompt, so it gets the same answer. The turn goes on for the
/// others. The taken steers leave the turn's list, and the steers that started the turn are marked, so
/// the turn's end does not answer them again. The last member's close does not come here:
/// `cancelAndReapPrompt` cancels its turn. A turn that a steer started has no prompt of its own, so its
/// prompt is left alone.
fn answerClosingTurn(state: *ServerState, session: *ActiveSessionState) void {
    if (comptime !follow_supported) return;
    // The line comes before the audience (see `session_write_mutex`). The turn and its steering
    // are read under the line lock, as the cancel path reads them. The writes run after that lock
    // is released, as the other line-lock paths do. The turn cannot finish while this holds
    // `audience_mutex`, because its own answers need that lock, so the request ids named here
    // stay valid.
    lockLine(session);
    var line_held = true;
    defer if (line_held) session.turn.waiting_prompts.unlock();
    var audience = lockAudience(session);
    defer audience.unlock();
    if (session.members.items.len <= 1) return;
    var taken: std.ArrayList(libfx_steering.Sender) = .empty;
    defer {
        libfx_steering.freeSenders(state.alloc, taken.items);
        taken.deinit(state.alloc);
    }
    var started: std.ArrayList(jsonrpc.RequestId) = .empty;
    defer started.deinit(state.alloc);
    const owed: ?jsonrpc.RequestId = blk: {
        session.turn.steering.takeAbsorbedFrom(state.alloc, state.connection_id, &taken) catch |err|
            debug_trace.logf("acp", "failed to take the closing client's taken steers err={s}", .{@errorName(err)});
        const active = session.turn.prompt orelse break :blk null;
        if (active.group_ids.len != 0) {
            libfx_steering.markAnsweredFrom(state.alloc, active.group_ids, state.connection_id, &started) catch |err|
                debug_trace.logf("acp", "failed to mark the closing client's steers that started the turn err={s}", .{@errorName(err)});
            break :blk null;
        }
        if (active.answered or active.from != state.connection_id) break :blk null;
        const request_id = active.msg.id orelse break :blk null;
        active.answered = true;
        break :blk request_id;
    };
    session.turn.waiting_prompts.unlock();
    line_held = false;
    if (owed == null and taken.items.len == 0 and started.items.len == 0) return;
    var body: std.Io.Writer.Allocating = .init(state.alloc);
    defer body.deinit();
    acp_types.writePromptResponse(&body.writer, .cancelled, .of(state.host.cfg.minimalKernel())) catch |err| {
        debug_trace.logf("acp", "failed to answer a closing prompt err={s}", .{@errorName(err)});
        return;
    };
    const answer: Answer = .{ .response = body.written() };
    if (owed) |id| answerSenderLocked(session, &audience, state.alloc, state.connection_id, id, .none, answer, answer) catch |err|
        debug_trace.logf("acp", "failed to answer a closing prompt err={s}", .{@errorName(err)});
    for (taken.items) |steer| answerSenderLocked(session, &audience, state.alloc, state.connection_id, steer.id, .none, answer, answer) catch |err|
        debug_trace.logf("acp", "failed to answer a closing steer err={s}", .{@errorName(err)});
    for (started.items) |id| answerSenderLocked(session, &audience, state.alloc, state.connection_id, id, .none, answer, answer) catch |err|
        debug_trace.logf("acp", "failed to answer a closing steer err={s}", .{@errorName(err)});
}

/// Answers a turn that ended: the prompt that started it, or each steer that
/// started it together (`next_turn`), and each steer it took (`absorbed`). Each
/// answer goes to the connection that sent its request, in the shape that
/// connection lists.
fn publishTurnOutcome(
    active: *ActivePrompt,
    from: ConnectionId,
    owner: ?jsonrpc.RequestId,
    group: []const libfx_steering.Sender,
    outcome: prompt_handler.TerminalOutcome,
    finished: ?libfx_steering.Finished,
) void {
    if (group.len == 0) {
        publishPromptOutcome(active, from, owner, outcome) catch |err|
            debug_trace.logf("acp", "failed to answer a prompt err={s}", .{@errorName(err)});
    }
    for (group) |*sender| writeGroupSteerOutcome(active, sender, outcome) catch |err|
        debug_trace.logf("acp", "failed to answer a steer err={s}", .{@errorName(err)});
    const value = finished orelse return;
    for (value.absorbed) |sender| writeSteeringOutcome(active, sender, outcome, .absorbed, null) catch |err|
        debug_trace.logf("acp", "failed to answer a steer err={s}", .{@errorName(err)});
}

fn publishPromptOutcome(active: *ActivePrompt, from: ConnectionId, id: ?jsonrpc.RequestId, outcome: prompt_handler.TerminalOutcome) !void {
    switch (outcome) {
        .stop_reason => |stop_reason| {
            // Without `follow_supported` the owner is the only member, so only its own shape is built.
            if (comptime !follow_supported) {
                const body = try stopResponse(active, stop_reason, active.usage_shown);
                defer active.alloc.free(body);
                return answerTurnPrompt(active, from, id, .none, .{ .response = body }, .{ .response = body });
            }
            const with = try stopResponse(active, stop_reason, true);
            defer active.alloc.free(with);
            const without = try stopResponse(active, stop_reason, false);
            defer active.alloc.free(without);
            try answerTurnPrompt(active, from, id, .{ .extension = .usage }, .{ .response = with }, .{ .response = without });
        },
        .rpc_error => |rpc_error| try answerTurnPrompt(active, from, id, .none, .{ .rpc_error = rpc_error }, .{ .rpc_error = rpc_error }),
    }
}

/// The response to a turn's stop. `usage` says whether the member lists `.usage`,
/// which adds the turn's timing as `_meta`. The usage reported is the prompt's sum
/// over its turns (`active.usage`). The caller frees the result.
fn stopResponse(active: *ActivePrompt, stop_reason: acp_types.StopReason, usage: bool) ![]u8 {
    var response: std.Io.Writer.Allocating = .init(active.alloc);
    defer response.deinit();
    try fx_messages.writePromptResponseWithUsage(
        &response.writer,
        stop_reason,
        active.usage,
        active.session.turn.turn_summary,
        usage,
        .of(active.host.cfg.minimalKernel()),
    );
    return response.toOwnedSlice();
}

fn writeSteeringOutcome(
    active: *ActivePrompt,
    sender: libfx_steering.Sender,
    outcome: prompt_handler.TerminalOutcome,
    delivery: acp_types.SteeringDelivery,
    audience: ?*Audience,
) !void {
    switch (outcome) {
        .stop_reason => |stop_reason| {
            // Without `follow_supported` the owner is the only member: the delivery is in its response only when it lists `.prompt_delivery`.
            if (comptime !follow_supported) {
                const delivery_shown: ?acp_types.SteeringDelivery = if (active.delivery_shown) delivery else null;
                const body = try steerResponse(active, stop_reason, delivery_shown);
                defer active.alloc.free(body);
                return answerSender(active.session, active.alloc, sender.from, sender.id, .none, .{ .response = body }, .{ .response = body });
            }
            // A member that lists `.prompt_delivery` takes the delivery; the others take the response without it.
            const with = try steerResponse(active, stop_reason, delivery);
            defer active.alloc.free(with);
            const without = try steerResponse(active, stop_reason, null);
            defer active.alloc.free(without);
            try answerSteer(active, audience, sender, .{ .extension = .prompt_delivery }, .{ .response = with }, .{ .response = without });
        },
        .rpc_error => |rpc_error| try answerSteer(active, audience, sender, .none, .{ .rpc_error = rpc_error }, .{ .rpc_error = rpc_error }),
    }
}

/// Writes one steer's answer. `audience` is given when the caller holds `audience_mutex`, and the
/// answer then goes through it; otherwise `answerSender` takes the lock.
fn answerSteer(
    active: *ActivePrompt,
    audience: ?*Audience,
    sender: libfx_steering.Sender,
    need: Need,
    with: Answer,
    without: Answer,
) !void {
    if (audience) |locked| return answerSenderLocked(active.session, locked, active.alloc, sender.from, sender.id, need, with, without);
    return answerSender(active.session, active.alloc, sender.from, sender.id, need, with, without);
}

/// Answers a steer that started the turn (`next_turn`). A close that left another member has answered
/// it already (`answerClosingTurn`), so the turn's end skips it. The check and the answer share one
/// hold of `audience_mutex`.
fn writeGroupSteerOutcome(active: *ActivePrompt, sender: *const libfx_steering.Sender, outcome: prompt_handler.TerminalOutcome) !void {
    if (comptime !follow_supported) return writeSteeringOutcome(active, sender.*, outcome, .next_turn, null);
    var audience = lockAudience(active.session);
    defer audience.unlock();
    if (sender.answered) {
        traceDroppedAnswer(active.session, sender.id, "answered_at_close", null);
        return;
    }
    return writeSteeringOutcome(active, sender.*, outcome, .next_turn, &audience);
}

/// The response to a steer's turn stop, with its delivery when given. The caller frees the result.
fn steerResponse(active: *ActivePrompt, stop_reason: acp_types.StopReason, delivery: ?acp_types.SteeringDelivery) ![]u8 {
    var response: std.Io.Writer.Allocating = .init(active.alloc);
    defer response.deinit();
    try acp_types.writeSteeringPromptResponse(&response.writer, stop_reason, delivery, .of(active.host.cfg.minimalKernel()));
    return response.toOwnedSlice();
}

/// Reaps the session's turn. Under the line lock it takes the turn out of the
/// slot and marks it joining (AcpSessionReaders ReapTake). Outside the lock it
/// joins the thread and frees the turn (JoinOwn, FreeOwn), then clears joining and
/// wakes the waiters. A reap that finds a join under way waits for it, so no turn
/// is joined twice. Only a finished turn is taken. With `wait`, a reap whose turn
/// still runs (a close, or the last holder's wait for a kept turn) waits for it to
/// end, and the turn stays in its slot meanwhile: so another client's cancel or
/// close still finds it, and no other reader waits on a join for as long as the
/// turn runs. The wait releases the line lock while it sleeps.
fn reapSessionPrompt(session: *ActiveSessionState, wait: bool) void {
    if (comptime host_target.is_wasm) return;
    const line = &session.turn.waiting_prompts;
    var reached = false;
    const active = taken: {
        lockLine(session);
        defer line.unlock();
        while (true) {
            const was_joining = line.joining;
            line.waitWhileJoiningLocked(false);
            if (was_joining) prompt_test_controls.noteJoinPassed();
            // AcpSessionReaders ReapRetry: the slot is empty, so there is nothing to reap.
            const active = session.turn.prompt orelse return;
            if (active.reapable.load(.seq_cst)) {
                // AcpSessionReaders ReapTake: the turn leaves the slot, and joining marks it taken.
                session.turn.prompt = null;
                line.joining = true;
                break :taken active;
            }
            if (!wait) return;
            if (!reached) {
                // A test's marker is written outside the line lock; then the slot is read again.
                reached = true;
                line.unlock();
                prompt_test_controls.noteReapReached();
                lockLine(session);
                continue;
            }
            prompt_test_controls.noteTurnWaiting();
            line.waitForTurnChangeLocked();
        }
    };
    if (!reached) prompt_test_controls.noteReapReached();
    prompt_test_controls.noteReapBeforeJoin();
    // AcpSessionReaders JoinOwn: the join runs outside the lock.
    active.thread.join();
    // AcpSessionReaders FreeOwn: the free runs outside the lock; then joining is
    // cleared under the lock, and the waiters wake.
    freeActivePrompt(active);
    lockLine(session);
    line.joining = false;
    line.wakeWaitersLocked();
    line.unlock();
}

/// Joins the worker of every session whose turns ended.
fn reapPrompts(state: *ServerState) void {
    var reap_index: usize = 0;
    while (sessionAt(state, reap_index)) |session| : (reap_index += 1) reapSessionPrompt(session, false);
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
    /// terminal, set through `sh.fx/terminalUi` in the params' `_meta`.
    terminal_ui: bool = true,
    client_fs_read: bool = false,
    client_fs_write: bool = false,
    client_terminal: bool = false,
    /// The client shows ACP v1 Session Notices (`session.notices`).
    client_notices: bool = false,
    /// The client takes ACP v1's compaction updates (`session.compaction`).
    client_compaction: bool = false,
    client_elicitation: elicitation.Capabilities = .{},
    host_tools: host_tool_runtime.Runtime = .{},
    /// The extensions the client lists in `clientCapabilities._meta`.
    client_extensions: sh_fx.Set = .empty,
    /// The client's `clientInfo`, or null when it sent none.
    client_info: ?client_info.Info = null,

    fn deinit(self: *InitializeRequest) void {
        self.host_tools.deinit();
        if (self.client_info) |*info| info.deinit();
        self.* = .{};
    }
};

fn parseInitializeRequest(
    alloc: Allocator,
    params: ?[]const u8,
    allow_host_tools: bool,
) !InitializeRequest {
    const raw = params orelse return error.InvalidInitializeParams;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch
        return error.InvalidInitializeParams;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidInitializeParams;

    const version = parsed.value.object.get("protocolVersion") orelse
        return error.InvalidInitializeParams;
    if (version != .integer) return error.InvalidInitializeParams;
    if (version.integer < 0 or version.integer > std.math.maxInt(u16))
        return error.InvalidInitializeParams;

    var request = InitializeRequest{
        .terminal_ui = acp_types.metaBool(parsed.value.object, "sh.fx/terminalUi") orelse true,
    };
    errdefer request.deinit();
    request.client_info = try client_info.fromValue(alloc, parsed.value.object.get("clientInfo"));
    const capabilities = parsed.value.object.get("clientCapabilities") orelse
        return request;
    if (capabilities != .object) return request;
    if (capabilities.object.get("fs")) |fs| {
        if (fs == .object) {
            if (fs.object.get("readTextFile")) |value| {
                request.client_fs_read = value == .bool and value.bool;
            }
            if (fs.object.get("writeTextFile")) |value| {
                request.client_fs_write = value == .bool and value.bool;
            }
        }
    }
    if (capabilities.object.get("session")) |session| {
        // ACP v1 advertises notices with an object, `{}`. Omitted, null,
        // and any value v1 doesn't define, such as `false`, all mean no.
        if (session == .object) if (session.object.get("notices")) |notices| {
            request.client_notices = notices == .object;
        };
        if (session == .object) if (session.object.get("compaction")) |compaction| {
            request.client_compaction = compaction == .object;
        };
    }
    if (capabilities.object.get("terminal")) |value| {
        request.client_terminal = value == .bool and value.bool;
    }
    request.client_elicitation = elicitation.parseAcpCapabilities(capabilities);
    request.client_extensions = sh_fx.clientList(capabilities.object);
    // A client lists the tools it runs for fx in its `sh.fx/hostTools` value.
    if (allow_host_tools) if (sh_fx.clientValue(capabilities.object, .host_tools)) |host_tools| {
        request.host_tools = try host_tool_runtime.Runtime.initWithProviderRegistry(
            alloc,
            host_tools.get("tools"),
            libfx_provider_tool_registry,
        );
    };
    return request;
}

test "ACP initialize gives a client id only to a client that lists sh.fx/sessionClients" {
    const id = connection.newConnectionId();
    try std.testing.expectEqual(@as(?u64, null), answerClientId(.empty, id));
    try std.testing.expectEqual(@as(?u64, null), answerClientId(.initMany(&.{.hooks}), id));
    try std.testing.expectEqual(@as(?u64, connection.clientNumber(id)), answerClientId(.initMany(&.{.session_clients}), id));
}

test "ACP initialize keeps the clientInfo the client sent, and keeps nothing when it sent none" {
    const alloc = std.testing.allocator;
    var sent = try parseInitializeRequest(
        alloc,
        "{\"protocolVersion\":1,\"clientInfo\":{\"name\":\"zed\",\"version\":\"0.190.0\"}}",
        false,
    );
    defer sent.deinit();
    try std.testing.expectEqualStrings("{\"name\":\"zed\",\"version\":\"0.190.0\"}", sent.client_info.?.json);

    var missing = try parseInitializeRequest(alloc, "{\"protocolVersion\":1}", false);
    defer missing.deinit();
    try std.testing.expect(missing.client_info == null);
}

test "ACP initialize owns the tools a host lists in sh.fx/hostTools" {
    const alloc = std.testing.allocator;
    var request = try parseInitializeRequest(
        alloc,
        \\{"protocolVersion":1,"clientCapabilities":{"_meta":{"sh.fx/hostTools":{"tools":[{"name":"lookup","description":"Lookup","inputSchema":{"type":"object"}}]},"sh.fx/journal":{}}}}
    ,
        true,
    );
    defer request.deinit();
    try std.testing.expectEqual(@as(usize, 1), request.host_tools.tools.len);
    try std.testing.expectEqualStrings("lookup", request.host_tools.tools[0].name);
    try std.testing.expect(request.client_extensions.contains(.host_tools));
    try std.testing.expect(request.client_extensions.contains(.journal));
}

test "ACP initialize accepts registered provider-executed libfx tools" {
    const alloc = std.testing.allocator;
    var request = try parseInitializeRequest(
        alloc,
        \\{"protocolVersion":1,"clientCapabilities":{"_meta":{"sh.fx/hostTools":{"tools":[{"name":"web_search","providerExecuted":true}]}}}}
    ,
        true,
    );
    defer request.deinit();
    try std.testing.expectEqual(@as(usize, 1), request.host_tools.tools.len);
    try std.testing.expectEqual(@as(usize, 0), request.host_tools.dynamic_tools.len);
    try std.testing.expect(request.host_tools.tools[0].provider_executed);
    try std.testing.expect(request.host_tools.tools[0].write_provider_advertisement_fn != null);
}

test "ordinary ACP takes no host tools and ignores the old libfx capability" {
    const alloc = std.testing.allocator;
    var request = try parseInitializeRequest(
        alloc,
        \\{"protocolVersion":1,"clientCapabilities":{"libfx":{"tools":[{"name":"lookup"}]},"_meta":{"sh.fx/hostTools":{"tools":[{"name":"lookup"}]}}}}
    ,
        false,
    );
    defer request.deinit();
    try std.testing.expectEqual(@as(usize, 0), request.host_tools.tools.len);
    try std.testing.expect(request.client_extensions.contains(.host_tools));
}

/// Asks whether the credential's team has Token Pass. A team with Token Pass
/// starts new sessions on the Token Pass default when nothing chose the
/// model. `initialize` never waits for the check; a new session and a prompt
/// do (`awaitTokenPassForNewSession`, `awaitTokenPassForPrompt`).
///
/// The check is the process's (`Host.token_pass_run`), so a turn that outlives
/// the connection that started it can still wait on it, and `Host.deinit` ends
/// it after every turn. Each connection keeps its own start model.
fn startTokenPassCheck(state: *ServerState, alloc: Allocator, model_source: config_runtime.ModelSource) void {
    _ = alloc;
    if (state.provider != .gateway) return;
    const source = state.credential_source orelse return;
    const api_key: ?[]const u8 = if (state.api_key.len > 0) state.api_key else null;
    state.token_pass_start = null;
    {
        const host = state.host;
        host.token_pass_mutex.lockUncancelable(io_mod.getIo());
        defer host.token_pass_mutex.unlock(io_mod.getIo());
        // A second connection's `initialize`, or one that comes again after a failed one, keeps
        // the check that runs: a prompt may wait on it, and the team is the profile's.
        if (host.token_pass_run == null) {
            const named = token_pass_check.name(host.alloc, source, api_key, state.account_id, state.gateway_team) orelse return;
            host.token_pass_run = .{ .named = named, .home = host.cfg.home_override orelse io_mod.homeDir() };
            host.token_pass_run.?.begin(
                host.alloc,
                host.cfg.provider_set.select(.gateway).credits orelse gateway_provider.unavailable_credits_provider,
                .{ .credential = api_key, .credential_source = source, .tenant = state.gateway_team },
            );
        }
    }
    if (model_source != .compiled_default or state.process_model_override) return;
    state.token_pass_start = .{ .fast_mode = state.fast_mode, .ultrafast_mode = state.ultrafast_mode };
    applyTokenPassStartModel(state);
}

/// The process's Token Pass check, or null when none runs. Once set it stays at
/// the same address until `Host.deinit`, so a caller may use it after the lock.
fn tokenPassCheck(host: *Host) ?*token_pass_check.Check {
    host.token_pass_mutex.lockUncancelable(io_mod.getIo());
    defer host.token_pass_mutex.unlock(io_mod.getIo());
    return if (host.token_pass_run) |*check| check else null;
}

const TokenPassNeed = enum { take, wait };

/// For every request: takes the answer if it has arrived, and never waits.
fn takeTokenPassAnswer(state: *ServerState) void {
    settleTokenPassAnswer(state, .take);
}

/// Clients read a new session's model from the `session/new` reply, so it
/// waits for the answer when nothing chose the model. Called once the
/// request is checked, so a request that fails never waits. While a prompt of
/// this connection runs, in any session it has open, it takes only an answer
/// that has arrived, so the reader stays free for that prompt's cancel and EOF.
/// A catalog with Token Pass marks answers for the team, so the catalog comes first.
pub fn awaitTokenPassForNewSession(state: *ServerState) model_capabilities.ResolveError!void {
    return awaitTokenPassForSessionStart(state, state.token_pass_start != null);
}

/// `awaitTokenPassForNewSession` for a session whose start model may follow
/// the answer when the connection's does not, such as one in a folder where
/// nothing chose the model: it waits when `start_follows_answer`.
pub fn awaitTokenPassForSessionStart(state: *ServerState, start_follows_answer: bool) model_capabilities.ResolveError!void {
    if (comptime host_target.is_wasm) return;
    try awaitFirstCatalogLoad(state);
    const wait = start_follows_answer and !connectionPromptRuns(state);
    settleTokenPassAnswer(state, if (wait) .wait else .take);
}

/// Whether the team of this connection's Gateway credential has Token Pass,
/// by the answer the process's check has taken. False before it answers.
pub fn teamHasTokenPass(state: *const ServerState) bool {
    if (state.provider != .gateway) return false;
    const check = tokenPassCheck(state.host) orelse return false;
    return check.hasPass();
}

/// The model a session on `builtin_default` that nothing chose a model for
/// starts on: the Token Pass default for a team with Token Pass, as
/// `applyTokenPassStartModel` starts the connection's.
pub fn tokenPassStartModel(builtin_default: []const u8, has_pass: bool) []const u8 {
    return token_pass.startModelFor(builtin_default, builtin_default, has_pass) orelse builtin_default;
}

/// Whether a turn runs in a session this connection has open.
fn connectionPromptRuns(state: *ServerState) bool {
    for (state.memberships.items) |membership| {
        if (sessionPromptRunning(membership.session)) return true;
    }
    return false;
}

fn settleTokenPassAnswer(state: *ServerState, need: TokenPassNeed) void {
    const check = tokenPassCheck(state.host) orelse return;
    switch (need) {
        .take => check.takeAnswer(state.host.alloc),
        .wait => check.awaitAnswer(state.host.alloc, null),
    }
    // A prompt's thread can take the answer too; new sessions follow it here.
    const profile = state.token_pass_start orelse return;
    if (check.hasPass() != profile.has_pass) applyTokenPassStartModel(state);
}

/// A prompt's side calls, such as its title, run on Token Pass models only
/// for a team with Token Pass (`token_pass_team.modelForSideCall`), so a
/// prompt waits for a check that has not answered. It waits on the prompt's
/// thread, so the reader still reads `session/cancel` and EOF, and a cancel
/// ends the wait (`handleCancel` wakes it).
fn awaitTokenPassForPrompt(host: *Host, cancel: *const std.atomic.Value(bool)) void {
    if (comptime host_target.is_wasm) return;
    const check = tokenPassCheck(host) orelse return;
    check.awaitAnswer(host.alloc, cancel);
}

/// Ends a prompt's Token Pass wait at once, so it looks at its cancel flag again.
/// Call it after setting that flag.
fn wakeTokenPassWaiter(host: *Host) void {
    if (comptime host_target.is_wasm) return;
    const check = tokenPassCheck(host) orelse return;
    check.wakeWaiter();
}

/// Puts new sessions on the team's start model, unless a client chose
/// another model since. Token Pass credit pays only for standard speed.
fn applyTokenPassStartModel(state: *ServerState) void {
    const profile = if (state.token_pass_start) |*value| value else return;
    const has_pass = if (tokenPassCheck(state.host)) |check| check.hasPass() else false;
    profile.has_pass = has_pass;
    const target = token_pass.startModelFor(state.selected_model, state.configured_model, has_pass) orelse return;
    if (!std.mem.eql(u8, state.selected_model, target)) {
        const owned = state.alloc.dupe(u8, target) catch |err| {
            debug_trace.logf("token_pass", "start model not applied err={s}", .{@errorName(err)});
            return;
        };
        if (state.selected_model.len > 0) state.alloc.free(state.selected_model);
        state.selected_model = owned;
        debug_trace.logf("token_pass", "start model={s}", .{target});
    }
    state.fast_mode = if (has_pass) false else profile.fast_mode;
    state.ultrafast_mode = if (has_pass) false else profile.ultrafast_mode;
}

const FakeAwakeClock = @import("../core/shared/awake_clock_testing.zig").FakeAwakeClock;
const HeldCredits = @import("../core/gateway/credits_lookup_testing.zig").HeldCredits;

/// A server signed in with an AI Gateway key whose team has no saved Token
/// Pass answer, on the built-in default model and, unless `clock` is
/// `.real`, the fake awake clock. Its credits endpoint says the team has
/// Token Pass once the test releases it. The check is the fixture's process
/// host's. The state points into the fixture, so it stays where `init` put it.
const TokenPassFixture = struct {
    home: std.testing.TmpDir,
    home_path: []u8,
    api_key: [11]u8,
    credits: HeldCredits,
    clock: ?FakeAwakeClock,
    host: Host,
    state: ServerState,
    session: ActiveSessionState,

    fn init(self: *TokenPassFixture, alloc: Allocator, clock: enum { fake, real }) !void {
        self.home = std.testing.tmpDir(.{});
        errdefer self.home.cleanup();
        self.home_path = try io_mod.dirRealpathAlloc(alloc, self.home.dir, ".");
        errdefer alloc.free(self.home_path);
        self.api_key = "vck_example".*;
        self.credits = .{ .has_pass = true };
        self.host = testHost(alloc);
        self.host.cfg.home_override = self.home_path;
        self.host.cfg.provider_set = @import("../core/gateway/provider_set.zig").gateway_only(.{ .credits = self.credits.provider() });
        self.state = .{
            .alloc = alloc,
            .host = &self.host,
            .writer = frame_writer.Writer.init(),
            .api_key = &self.api_key,
            .credential_source = .ai_gateway_api_key,
        };
        self.state.configured_model = try alloc.dupe(u8, "example/built-in-default");
        errdefer alloc.free(self.state.configured_model);
        self.state.selected_model = try alloc.dupe(u8, self.state.configured_model);
        self.clock = if (clock == .fake) FakeAwakeClock.install() else null;
    }

    fn deinit(self: *TokenPassFixture) void {
        const alloc = self.state.alloc;
        self.credits.release();
        if (self.host.token_pass_run) |*started| started.finish(alloc, "test_finished");
        self.host.token_pass_run = null;
        self.host.deinit();
        if (self.clock) |*fake| fake.deinit();
        alloc.free(self.state.selected_model);
        alloc.free(self.state.configured_model);
        alloc.free(self.home_path);
        self.home.cleanup();
        @import("../core/gateway/token_pass_team.zig").clear();
    }

    fn check(self: *TokenPassFixture) *token_pass_check.Check {
        return &self.host.token_pass_run.?;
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

    /// Gives the server a session, as a prompt has, with its cancel flags
    /// clear, on the fixture's host so a cancel wakes the wait.
    fn openSession(self: *TokenPassFixture) *ActiveSessionState {
        self.host.cfg.minimal_kernel = false;
        self.session = .{
            .session_id = @constCast("session"),
            .model = @constCast("model"),
            .mode = "default",
            .workspace_root = "/tmp/workspace",
            .api_key = "",
            .agent_step_limit = 0,
            .max_tool_result_bytes = 0,
            .fast_mode = false,
            .effort = .auto,
            .first_call_tool_choice = .auto,
            .permission_mode = .ask,
            .permission_rules = .{},
            .session_rt = .{ .max_history_turns = 0 },
        };
        self.session.host = &self.host;
        return &self.session;
    }
};

/// The reader's side of a prompt's Token Pass wait: once the fake clock
/// reaches the time `FakeAwakeClock.releaseAt` set inside the wait, it reads
/// `session/cancel` or the end of the client's input on its own thread, as
/// the reader does. At the end of input the reader stops each session whose
/// turn it does not keep, then ends the client's input (`runServer`).
const ReaderDuringWait = struct {
    state: *ServerState,
    session: *ActiveSessionState,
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
            .session_cancel => handleCancel(self.session, true),
            .end_of_input => {
                handleCancel(self.session, false);
                endClientInput(self.state);
            },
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
    try awaitTokenPassForNewSession(state);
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
    try awaitTokenPassForNewSession(state);

    try std.testing.expectEqual(token_pass_check.first_prompt_wait_ms, FakeAwakeClock.elapsedMs());
    try std.testing.expect(fixture.check().lookup.task != null);
    try std.testing.expectEqualStrings("example/built-in-default", state.selected_model);
    // The wait does not start again for the prompt that follows.
    var not_cancelled = std.atomic.Value(bool).init(false);
    awaitTokenPassForPrompt(state.host, &not_cancelled);
    try std.testing.expectEqual(token_pass_check.first_prompt_wait_ms, FakeAwakeClock.elapsedMs());
}

test "ACP session/new takes a Token Pass answer that arrived after initialize and starts on the Token Pass default" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture: TokenPassFixture = undefined;
    try fixture.init(std.testing.allocator, .fake);
    defer fixture.deinit();
    const state = &fixture.state;
    state.fast_mode = true;
    startTokenPassCheck(state, state.alloc, .compiled_default);

    fixture.answer();
    try awaitTokenPassForNewSession(state);

    try std.testing.expectEqual(@as(i64, 0), FakeAwakeClock.elapsedMs());
    try std.testing.expectEqualStrings(token_pass.default_model, state.selected_model);
    // Token Pass credit pays only for standard speed.
    try std.testing.expect(!state.fast_mode);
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
    try awaitTokenPassForNewSession(state);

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
    awaitTokenPassForPrompt(state.host, &cancelled);
    try std.testing.expectEqual(@as(i64, 0), FakeAwakeClock.elapsedMs());
    try std.testing.expect(fixture.check().lookup.task != null);

    // Not cancelled, the same prompt waits the check out.
    cancelled.store(false, .seq_cst);
    awaitTokenPassForPrompt(state.host, &cancelled);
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
    var reader: ReaderDuringWait = .{ .state = state, .session = session, .input = .session_cancel };
    FakeAwakeClock.releaseAt(3, &reader.due);
    const thread = try std.Thread.spawn(.{}, ReaderDuringWait.run, .{&reader});
    awaitTokenPassForPrompt(state.host, &session.turn.cancel_flag);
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
    var reader: ReaderDuringWait = .{ .state = state, .session = session, .input = .end_of_input };
    FakeAwakeClock.releaseAt(3, &reader.due);
    const thread = try std.Thread.spawn(.{}, ReaderDuringWait.run, .{&reader});
    awaitTokenPassForPrompt(state.host, &session.turn.cancel_flag);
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
    awaitTokenPassForPrompt(state.host, &not_cancelled);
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
            awaitTokenPassForPrompt(server.host, &not_cancelled);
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
    try awaitTokenPassForNewSession(state);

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
    awaitTokenPassForPrompt(state.host, &not_cancelled);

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
    try awaitTokenPassForNewSession(state);
    const waited_ms = io_mod.awakeMilliTimestamp() - started_ms;
    releaser.join();

    // The reply goes out once the new session waits on the lookup, which
    // then wakes it long before the 2 s limit.
    if (waited_ms >= @divTrunc(token_pass_check.first_prompt_wait_ms, 2)) {
        std.debug.print("session/new waited {d} ms for an answer sent once it waited\n", .{waited_ms});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqualStrings(token_pass.default_model, state.selected_model);
}

fn loadConfiguredStartupState(state: *ServerState, alloc: Allocator) !startup_state.StartupState {
    if (state.host.cfg.minimalKernel()) {
        var startup = try startup_state.loadLibfxStartupState(
            alloc,
            state.host.cfg.workspace_root_override orelse "/",
            state.host.cfg.model_override orelse state.host.cfg.default_model,
            state.host.cfg.default_agent_step_limit,
        );
        errdefer startup.deinit(alloc);
        if (state.host.cfg.configured_providers_json) |json| {
            startup.configured_providers = try @import("../core/config/configured_provider.zig").Registry.parse_json(alloc, json);
        }
        return startup;
    }
    if (state.host.cfg.home_override) |home_dir| {
        if (state.host.cfg.workspace_root_override) |workspace_root| {
            var startup = try startup_state.loadEmbeddedStartupState(
                alloc,
                home_dir,
                workspace_root,
                state.host.cfg.default_model,
                state.host.cfg.default_agent_step_limit,
                state.host.cfg.model_override,
            );
            startup.auth_mode = state.host.cfg.auth_mode;
            return startup;
        }
    }
    return startup_state.loadStartupStateForRun(
        alloc,
        state.host.cfg.gateway_provider.oauth_transport,
        state.host.cfg.secret_store,
        state.host.cfg.default_model,
        state.host.cfg.default_agent_step_limit,
        state.host.cfg.auth_mode,
        null,
        state.host.cfg.model_override,
    );
}

fn configureUltrafastStartup(state: *ServerState, startup: *const startup_state.StartupState) void {
    state.configured_ultrafast_mode = startup.configured_ultrafast_mode;
    state.process_ultrafast_override = state.host.cfg.ultrafast_override orelse startup.ultrafast_process_override;
    state.ultrafast_mode = state.process_ultrafast_override orelse state.configured_ultrafast_mode;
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
        state.host.cfg.minimalKernel(),
    ) catch {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid initialize params",
        });
    };
    defer request.deinit();

    var startup = loadConfiguredStartupState(state, alloc) catch |err| {
        const model_message = config_runtime.modelNotSelectedMessage(err);
        const settings_message = if (model_message == null) try config_runtime.configuredProviderMessage(alloc, err) else null;
        defer if (settings_message) |message| alloc.free(message);
        return state.writer.writeError(alloc, msg.id, .{
            .code = if (model_message != null or settings_message != null) ErrorCode.invalid_request else ErrorCode.internal_error,
            .message = model_message orelse settings_message orelse "Failed to load startup state",
        });
    };
    defer startup.deinit(alloc);
    if (state.host.cfg.auth_mode == .local and startup.credential == null and
        !(startup.provider == .gateway and state.host.cfg.credential_override != null))
    {
        if (startup.credential_load_failure) |failure| {
            if (auth_runtime.preparationError(auth_runtime.classifyCredentialFailure(failure.source, failure.err))) |err| return err;
        }
    }
    if (!state.host.cfg.minimalKernel()) {
        try startup_state.applyWorkspaceLaunch(
            &startup,
            alloc,
            state.host.cfg.additional_directories,
            state.host.cfg.saved_directories_suppressed,
        );
    }
    for (startup.config_diagnostics) |diagnostic| {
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

    state.launch.root = startup.takeWorkspaceRoot();
    state.launch.access = startup.takeWorkspaceAccess();

    if (state.host.cfg.model_override) |override| {
        state.selected_model = try alloc.dupe(u8, override);
        alloc.free(startup.takeSelectedModel());
        state.process_model_override = true;
    } else {
        state.selected_model = startup.takeSelectedModel();
        state.process_model_override = startup.model_source == .process_override;
    }
    if (state.host.cfg.provider_override) |override| {
        state.provider = override;
        state.process_provider_override = true;
    } else {
        state.provider = startup.provider;
        state.process_provider_override = config_runtime.providerEnvOverride() != null;
    }
    const providers = try configured_providers.List.create(alloc, startup.configured_providers);
    startup.configured_providers = .{};
    configured_providers.dropOrNull(state.providers);
    state.providers = providers;
    state.gateway_source_preference = startup.credential_source_preference;
    state.configured_model = try alloc.dupe(u8, startup.configured_model);

    if (state.host.cfg.auth_mode == .host_managed or hostManagesRoute(state.host.cfg, state.provider)) {
        state.api_key = &.{};
        state.credential_source = .host_managed;
        state.credential_refresh_after_ms = null;
        state.account_id = null;
        state.gateway_team = null;
    } else {
        var startup_credential = startup.takeCredential();
        defer if (startup_credential) |*credential| credential.deinit(alloc);
        var routed_credential: ?credentials.Credential = null;
        defer if (routed_credential) |*credential| credential.deinit(alloc);
        const startup_matches_model = if (startup_credential) |credential|
            credentialMatchesProvider(credential.source, state.provider)
        else
            false;
        const startup_credential_is_final = startup_matches_model and
            !credentials.sourceRefreshable(startup_credential.?.source);
        const credential: *credentials.Credential = if (state.provider == .gateway and state.host.cfg.credential_override != null) override: {
            routed_credential = .{
                .token = try alloc.dupe(u8, state.host.cfg.credential_override.?),
                .source = .ai_gateway_api_key,
            };
            break :override &routed_credential.?;
        } else if (startup_credential_is_final)
            &startup_credential.?
        else routed: {
            routed_credential = auth_runtime.prepareCredential(
                alloc,
                state.host.cfg.gateway_provider.oauth_transport,
                state.host.cfg.secret_store,
                state.provider,
                if (model_provider.authorizesCredential(state.provider, startup.credential_source_preference))
                    startup.credential_source_preference
                else
                    null,
            ) catch |err| switch (err) {
                error.GoogleSignInRequired => return state.writer.writeError(alloc, msg.id, .{
                    .code = ErrorCode.invalid_request,
                    .message = credentials.google_sign_in_required_message,
                }),
                error.GoogleSessionDamaged => return state.writer.writeError(alloc, msg.id, .{
                    .code = ErrorCode.invalid_request,
                    .message = credentials.google_session_damaged_message,
                }),
                else => return err,
            };
            if (routed_credential == null) {
                return state.writer.writeError(alloc, msg.id, .{
                    .code = ErrorCode.invalid_request,
                    .message = missingCredentialMessage(state.provider),
                });
            }
            break :routed &routed_credential.?;
        };
        if (credential.token.len == 0 and credential.source != .configured) {
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_request,
                .message = missingCredentialMessage(state.provider),
            });
        }
        adoptServerCredential(state, credential);
    }

    state.permission_mode = startup.permission_mode;
    state.permission_rules = startup.takePermissionRules();
    state.agent_step_limit = startup.agent_step_limit;
    state.max_tool_result_bytes = startup.max_tool_result_bytes;
    state.auto_compact_percent = startup.auto_compact_percent;
    state.context_limits = startup.context_limits;
    state.context_limits.applyCommandLine(state.host.cfg.context_limit_overrides);
    state.toolbox_behind = config_runtime.tool_placement.behindToolbox(startup.tool_placement, state.host.cfg.tool_placement_overrides);
    state.fast_mode = startup.fast_mode and
        (state.host.cfg.model_override == null or startup.fast_mode_source != .compiled_default);
    configureUltrafastStartup(state, &startup);
    if (comptime !host_target.is_wasm) {
        if (!state.host.cfg.minimalKernel()) startTokenPassCheck(state, alloc, startup.model_source);
    }
    state.effort = startup.effort;
    state.first_call_tool_choice = startup.first_call_tool_choice;
    state.context_enabled = startup.context_enabled;
    state.session_titles = startup.session_title_generation;
    state.cache_warming = startup.cache_warming;
    state.workspace_capture = startup.workspace_capture;
    // Each session opens its own hooks runtime at its own workspace (`openUserHooks`).
    state.experimental_hooks = startup.experimental_hooks;
    if (comptime !host_target.is_wasm) {
        if (startup.sandbox_execution) loadSandboxPolicyOnce(state.host);
    }

    if (comptime !host_target.is_wasm) {
        if (!state.host.cfg.minimalKernel()) {
            var loaded_skills = try skill_loading.loadSkills(alloc, state.launch.root, builtin_skills.root_policy);
            errdefer loaded_skills.deinit(alloc);
            skill_runtime.traceDiagnostics("acp_startup", loaded_skills.diagnostics);
            try state.launch.skills.replaceLoadedWithMods(alloc, loaded_skills.dir, loaded_skills.skills, loaded_skills.diagnostics, loaded_skills.mod_pins);
            loaded_skills = .{};
        }
    }

    if (!state.host.cfg.minimalKernel()) {
        const startup_catalog = catalogProviderFor(state.providerSet(), state.provider) orelse
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_request,
                .message = "Selected provider is unavailable in this host",
            });
        // Nothing in the reply needs the catalog, so its first load runs
        // while the client goes on (`awaitFirstCatalogLoad`). Other
        // connections' sessions load and read the catalog meanwhile.
        {
            lockCatalog(state.host);
            defer unlockCatalog(state.host);
            state.host.capability_resolver.startLoad(state.host.alloc, startup_catalog, serverCatalogInput(state, null));
        }
        // The checks below read the start model, which the catalog's Token
        // Pass marks can change, so a check that reads the catalog takes its
        // first load and the answer first.
        if (startupChecksReadCatalog(state)) {
            {
                lockCatalog(state.host);
                defer unlockCatalog(state.host);
                _ = try resolveSelectedModelCapabilities(state, startup_catalog);
            }
            if (comptime !host_target.is_wasm) takeTokenPassAnswer(state);
        }
    }

    if (state.host.cfg.effort_override) |raw| {
        const effort = types.ReasoningEffort.parse(raw) orelse
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = "Invalid reasoning effort",
            });
        if (!try applyEffortOverride(state, alloc, msg, effort)) return;
    }

    if (state.host.cfg.fast_override) |fast| {
        if (!try applyFastOverride(state, alloc, msg, fast)) return;
    }
    if (!try applyUltrafastOverride(state, alloc, msg, state.ultrafast_mode)) return;

    state.terminal_ui = request.terminal_ui;
    state.client_fs_read = request.client_fs_read;
    state.client_fs_write = request.client_fs_write;
    state.client_terminal = request.client_terminal;
    state.client_notices = request.client_notices;
    state.client_compaction = request.client_compaction;
    state.client_elicitation = request.client_elicitation;
    state.host_tools.deinit();
    state.host_tools = request.host_tools;
    request.host_tools = .{};
    state.client_info = request.client_info;
    request.client_info = null;
    const agent_extensions = agentExtensions(state.host.cfg.minimalKernel());
    state.extensions = agent_extensions.intersectWith(request.client_extensions);
    debug_trace.logf("acp", "initialize host_tools={d} extensions={d}", .{
        state.host_tools.tools.len,
        state.extensions.count(),
    });
    state.initialized = true;
    return writeInitializeAnswer(state, alloc, msg.id);
}

/// Writes the `initialize` answer. A socket connection adds `leader`: this
/// process's pid and the sessions it leads, copied now so the list is current. If
/// they cannot be copied, the answer is an error, not a list that may be wrong.
fn writeInitializeAnswer(state: *ServerState, alloc: Allocator, id: ?jsonrpc.RequestId) !void {
    var capabilities = agentCapabilities(state);
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    // Only a socket connection has leader info, and a socket exists only where `follow_supported` holds.
    if (comptime follow_supported) {
        if (state.leader_info) |info| {
            const ids = info.sessions.copy_ids(info.sessions.context, arena.allocator()) catch {
                debug_trace.logf("acp", "event=leader_sessions_unlisted", .{});
                return state.writer.writeError(alloc, id, .{
                    .code = ErrorCode.internal_error,
                    .message = "Could not list the sessions this process leads",
                });
            };
            const view = try arena.allocator().alloc([]const u8, ids.len);
            for (ids, view) |listed, *slot| slot.* = listed;
            capabilities.leader = .{ .pid = info.pid, .sessions = view };
        }
    }
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try acp_types.writeInitializeResponse(&out.writer, build_options.app_version, capabilities);
    try state.writer.writeResponse(alloc, id, out.writer.buffered());
}

/// The `sh.fx/clientId` that an `initialize` answer carries. Only a client that
/// lists `sh.fx/sessionClients` gets one, so a plain client's answer stays ACP v1.
fn answerClientId(extensions: sh_fx.Set, id: connection.ConnectionId) ?u64 {
    if (!extensions.contains(.session_clients)) return null;
    return connection.clientNumber(id);
}

/// The capabilities fx answers `initialize` with. A socket connection's answer
/// adds `leader` (see `writeInitializeAnswer`), and the rest is this same value,
/// so the two always agree. It reads `cfg`, and the client's listed extensions
/// for the client id, which `handleInitialize` sets before the answer.
fn agentCapabilities(state: *ServerState) acp_types.AgentCapabilities {
    return .{
        .image_prompts = !host_target.is_wasm,
        .mcp_servers = state.host.cfg.allowsAcpMcp(),
        .extensions = agentExtensions(state.host.cfg.minimalKernel()),
        .session_delete = host_target.is_wasm,
        // The web core holds one session and keeps no store, so it doesn't answer `session/status`.
        .session_status = !host_target.is_wasm,
        .system_prompt = !host_target.is_wasm and !state.host.cfg.minimalKernel(),
        // fx takes only what ACP v1 defines and fx's MCP engine speaks: stdio and
        // HTTP.
        .mcp_over_acp = false,
        .mcp_sse = false,
        .client_id = answerClientId(state.extensions, state.connection_id),
    };
}

/// The extensions fx lists at `initialize`. `fx acp` steers through
/// `session/prompt`; libfx's kernel serves its host's steering, journal, and
/// tools. Every build sends hooks, tool call identities, permission modes,
/// model recovery, and turn events to a client that lists them.
fn agentExtensions(minimal_kernel: bool) sh_fx.Set {
    var set: sh_fx.Set = .initMany(&.{ .hooks, .tool_call, .permission_mode, .model_response_recovery, .turn_progress, .model_calls, .usage, .command_result, .keep_turn_on_disconnect, .session_clients, .context_notice });
    if (minimal_kernel) {
        set.setUnion(.initMany(&.{ .host_steering, .journal, .host_tools }));
    } else if (!host_target.is_wasm) {
        set.insert(.prompt_delivery);
    }
    if (!host_target.is_wasm) set.setUnion(.initMany(&.{ .session_state, .list_changes }));
    return set;
}

/// The selected model's capabilities from `provider`'s catalog, loading it
/// first if needed. A first load whose request cannot connect gives up after
/// `gateway_provider.catalog_connect_wait_ms`, as `fx ask`'s does, so a
/// dead network doesn't hold up the reply for the 20 to 30 seconds its DNS
/// lookup or connect takes to fail (`CapabilityResolver.resolveWithin`).
/// The caller holds the catalog lock: other connections' sessions load and
/// read the catalog meanwhile.
fn resolveSelectedModelCapabilities(
    state: *ServerState,
    provider: model_catalog.Provider,
) model_capabilities.ResolveError!model_capabilities.Capabilities {
    var cancel_flag = std.atomic.Value(bool).init(false);
    return state.host.capability_resolver.resolveWithin(
        state.alloc,
        provider,
        serverCatalogInput(state, &cancel_flag),
        state.selected_model,
        state.providerSet().select(state.provider).fallbackModelCapabilities(state.selected_model),
        gateway_provider.catalog_connect_wait_ms,
    );
}

/// Whether `initialize`'s `--effort`, `--fast` or `ultrafast_mode` check
/// reads the catalog: each does only for a value other than its default.
fn startupChecksReadCatalog(state: *const ServerState) bool {
    if (state.ultrafast_mode or (state.host.cfg.fast_override orelse false)) return true;
    const raw = state.host.cfg.effort_override orelse return false;
    const effort = types.ReasoningEffort.parse(raw) orelse return false;
    return !effort.isDefault();
}

/// The catalog request for the connection's own credential.
fn serverCatalogInput(state: *const ServerState, cancel_flag: ?*std.atomic.Value(bool)) model_catalog.FetchInput {
    return .{
        .access = if (state.host.cfg.auth_mode == .host_managed)
            .host_managed
        else
            credentials.catalogAccessForCredentialAndAccount(
                state.credential_source,
                state.api_key,
                state.gateway_team,
                state.account_id,
            ),
        .endpoint = state.host.cfg.gateway_models_path,
        .cancel_flag = cancel_flag,
    };
}

/// Takes the catalog's first load once it ends, or loads the catalog when
/// none ran, for the connection's own provider and credential, as `initialize`
/// did before it stopped waiting. Bounded as
/// `resolveSelectedModelCapabilities` says. Replies that list models wait on
/// the same load through `refreshModelCatalogForOptions`. A libfx core loads
/// no catalog at start.
fn awaitFirstCatalogLoad(state: *ServerState) model_capabilities.ResolveError!void {
    if (!state.initialized or state.host.cfg.minimalKernel()) return;
    const provider = catalogProviderFor(state.providerSet(), state.provider) orelse return;
    const input = serverCatalogInput(state, null);
    lockCatalog(state.host);
    defer unlockCatalog(state.host);
    // A catalog loaded for another provider or access, such as a saved
    // chat's, does not answer for the connection's own.
    if (state.host.capability_resolver.holdsCatalogFor(provider, input.access)) return;
    try state.host.capability_resolver.refreshWithin(state.alloc, provider, input, gateway_provider.catalog_connect_wait_ms);
}

/// The selected model's capabilities for a start override's check, or null
/// when the catalog cannot say: there is no catalog for its first load, or the
/// lookup failed, and the turn-time check is the backstop. The caller holds
/// the catalog lock, and reads the borrowed effort list under it.
fn overrideCapabilitiesLocked(state: *ServerState) model_capabilities.ResolveError!?model_capabilities.Capabilities {
    var capabilities: model_capabilities.Capabilities = undefined;
    if (state.host.capability_resolver.state == .idle) {
        // `initialize` does not wait for the catalog's first load, and a
        // libfx core starts none; explicit effort and fast overrides are the
        // creation-time consumers that need it.
        const catalog_provider = catalogProviderFor(state.providerSet(), state.provider) orelse return null;
        capabilities = try resolveSelectedModelCapabilities(state, catalog_provider);
    } else {
        const fallback = state.providerSet().select(state.provider).fallbackModelCapabilities(state.selected_model);
        capabilities = state.host.capability_resolver.available(state.selected_model, fallback);
    }
    if (state.host.capability_resolver.state == .failed) return null;
    return capabilities;
}

/// Applies a host-supplied reasoning effort override to sessions created after
/// initialize. A non-default effort must be one of the selected model's
/// advertised efforts whenever the catalog resolves; a catalog outage leaves
/// the override in place, matching turn-time capability fallback. Returns
/// false after writing the rejection response.
fn applyEffortOverride(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message, effort: types.ReasoningEffort) !bool {
    state.effort = effort;
    if (effort.isDefault()) return true;

    const checked: Allocator.Error!?[]u8 = checked: {
        lockCatalog(state.host);
        defer unlockCatalog(state.host);
        // A failed catalog lookup cannot name the supported set.
        const capabilities = (try overrideCapabilitiesLocked(state)) orelse return true;
        break :checked effortOverrideRejection(alloc, capabilities, effort, state.selected_model);
    };
    const rejection = checked catch {
        try state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Failed to validate reasoning effort",
        });
        return false;
    };
    if (rejection) |message| {
        defer alloc.free(message);
        try state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = message,
            .data = .{ .model_capability = .{
                .code = "MODEL_UNSUPPORTED_EFFORT",
                .model = state.selected_model,
                .capability = "effort",
            } },
        });
        return false;
    }
    return true;
}

/// Pure decision for a host-supplied effort override: returns an owned
/// rejection message naming the model's advertised efforts, or null when the
/// effort is usable. Caller frees the returned slice.
fn effortOverrideRejection(
    alloc: Allocator,
    capabilities: model_capabilities.Capabilities,
    effort: types.ReasoningEffort,
    model: []const u8,
) Allocator.Error!?[]u8 {
    if (model_capabilities.reasoningEffortSupported(capabilities, effort)) return null;
    if (capabilities.reasoning_efforts.len == 0) {
        return try alloc.dupe(u8, "Reasoning effort is unavailable for the active model");
    }
    var set: std.ArrayList(u8) = .empty;
    defer set.deinit(alloc);
    for (capabilities.reasoning_efforts.slice(), 0..) |option, index| {
        if (index > 0) try set.appendSlice(alloc, ", ");
        try set.appendSlice(alloc, option.label());
    }
    return try alloc.print(
        "Reasoning effort \"{s}\" is not available for model \"{s}\" (available: {s})",
        .{ effort.label(), model, set.items },
    );
}

test "effortOverrideRejection accepts default and advertised efforts" {
    const alloc = std.testing.allocator;
    const capabilities = model_capabilities.Capabilities{
        .reasoning_efforts = .fromSlice(&.{
            types.ReasoningEffort.literal("low"),
            types.ReasoningEffort.literal("high"),
        }),
    };
    try std.testing.expectEqual(@as(?[]u8, null), try effortOverrideRejection(alloc, capabilities, .auto, "provider/model"));
    try std.testing.expectEqual(@as(?[]u8, null), try effortOverrideRejection(alloc, capabilities, .literal("high"), "provider/model"));
}

test "effortOverrideRejection names the advertised set" {
    const alloc = std.testing.allocator;
    const capabilities = model_capabilities.Capabilities{
        .reasoning_efforts = .fromSlice(&.{
            types.ReasoningEffort.literal("low"),
            types.ReasoningEffort.literal("high"),
        }),
    };
    const rejection = (try effortOverrideRejection(alloc, capabilities, .literal("max"), "provider/model")).?;
    defer alloc.free(rejection);
    try std.testing.expect(std.mem.find(u8, rejection, "\"max\"") != null);
    try std.testing.expect(std.mem.find(u8, rejection, "provider/model") != null);
    try std.testing.expect(std.mem.find(u8, rejection, "low, high") != null);
}

test "effortOverrideRejection reports models without advertised efforts" {
    const alloc = std.testing.allocator;
    const rejection = (try effortOverrideRejection(alloc, .{}, .literal("high"), "provider/plain")).?;
    defer alloc.free(rejection);
    try std.testing.expectEqualStrings("Reasoning effort is unavailable for the active model", rejection);
}

/// Applies a host-supplied fast-lane override to sessions created after
/// initialize. Enabling fast mode requires the selected model to offer a fast
/// path whenever the catalog resolves; a catalog outage leaves the override in
/// place, matching turn-time capability fallback. Disabling is always
/// accepted. Returns false after writing the rejection response.
fn applyFastOverride(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message, fast: bool) !bool {
    state.fast_mode = fast;
    if (!fast) return true;

    // Shares the effort override's one-shot catalog resolve: creation is
    // the only point that can reject before any turn runs.
    const capabilities = capabilities: {
        lockCatalog(state.host);
        defer unlockCatalog(state.host);
        // A failed catalog lookup cannot confirm a fast path.
        break :capabilities (try overrideCapabilitiesLocked(state)) orelse return true;
    };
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
            .data = .{ .model_capability = .{
                .code = "MODEL_UNSUPPORTED_FAST",
                .model = state.selected_model,
                .capability = "fast",
            } },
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
    return try alloc.print("Fast mode is not available for model \"{s}\"", .{model});
}

test "fastOverrideRejection accepts models with a fast path" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqual(@as(?[]u8, null), try fastOverrideRejection(alloc, .{ .supports_fast_mode = true }, "provider/model"));
    try std.testing.expectEqual(@as(?[]u8, null), try fastOverrideRejection(alloc, .{ .intrinsic_fast = true }, "provider/model-fast"));
}

test "fastOverrideRejection names models without a fast path" {
    const alloc = std.testing.allocator;
    const rejection = (try fastOverrideRejection(alloc, .{}, "provider/plain")).?;
    defer alloc.free(rejection);
    try std.testing.expectEqualStrings("Fast mode is not available for model \"provider/plain\"", rejection);
}

/// Applies a host-supplied ultrafast override before session creation. Unlike
/// fast mode, enabling it requires a verified Gateway catalog capability; a
/// catalog failure cannot silently send an unverified ultrafast request.
fn applyUltrafastOverride(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message, ultrafast: bool) !bool {
    if (!ultrafast) {
        state.ultrafast_mode = false;
        return true;
    }
    if (state.provider != .gateway) {
        return writeUltrafastOverrideFailure(state, alloc, msg, "Ultrafast mode is unavailable for the selected provider");
    }
    const catalog_provider = catalogProviderFor(state.providerSet(), state.provider) orelse
        return writeUltrafastOverrideFailure(state, alloc, msg, "Ultrafast mode is unavailable for the selected provider");
    var verified = true;
    const rejection = rejection: {
        lockCatalog(state.host);
        defer unlockCatalog(state.host);
        const capabilities = try resolveSelectedModelCapabilities(state, catalog_provider);
        verified = state.host.capability_resolver.state != .failed;
        if (!verified) break :rejection null;
        break :rejection try ultrafastOverrideRejection(alloc, state.provider, capabilities, state.selected_model);
    };
    if (!verified) {
        return writeUltrafastOverrideFailure(state, alloc, msg, "Ultrafast mode requires a verified Gateway model catalog");
    }
    if (rejection) |message| {
        defer alloc.free(message);
        return writeUltrafastOverrideFailure(state, alloc, msg, message);
    }
    state.ultrafast_mode = true;
    return true;
}

fn writeUltrafastOverrideFailure(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message, message: []const u8) !bool {
    try state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = message,
        .data = .{ .model_capability = .{
            .code = "MODEL_UNSUPPORTED_ULTRAFAST",
            .model = state.selected_model,
            .capability = "ultrafast",
        } },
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
    return try alloc.print("Ultrafast mode is not available for model \"{s}\"", .{model});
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
    var test_host = testHost(std.testing.allocator);
    defer test_host.deinit();
    // A Gateway catalog on a dead network: its request never connects, and
    // it fails only when cancelled or once a stalled DNS lookup would give up.
    const UnconnectableCatalog = struct {
        give_up_ms: i64 = 6_000,

        fn fetch(raw: ?*anyopaque, _: Allocator, input: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const started_ms = model_catalog.clockMs();
            while (model_catalog.clockMs() - started_ms < self.give_up_ms) {
                if (input.cancel_flag) |flag| if (flag.load(.seq_cst)) {
                    return .{ .failure = .{ .category = .cancellation } };
                };
                io_mod.sleep(std.time.ns_per_ms);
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
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&capture, Capture.write),
        .selected_model = &model,
    };
    state.host.cfg.auth_mode = .host_managed;
    state.host.cfg.gateway_models_path = "/v1/models";
    state.host.cfg.provider_set = @import("../core/gateway/provider_set.zig").gateway_only(.{
        .model_catalog = .{ .context = &catalog, .fetch_fn = UnconnectableCatalog.fetch, .reports_connection = true },
    });
    var msg = jsonrpc.Message{ .id = .{ .integer = 1 }, .method = "initialize" };

    const started_ms = model_catalog.clockMs();
    try std.testing.expect(!try applyUltrafastOverride(&state, std.testing.allocator, &msg, true));
    const elapsed_ms = model_catalog.clockMs() - started_ms;

    // The override fails as on any catalog outage, after the first load's wait
    // rather than after the lookup gives up.
    try std.testing.expect(elapsed_ms < 5_000);
    try std.testing.expect(capture.saw_catalog_failure);
    try std.testing.expect(!state.ultrafast_mode);
}

test "ACP keeps its model catalog when a due refresh cannot connect" {
    var test_host = testHost(std.testing.allocator);
    defer test_host.deinit();
    // A Gateway catalog that answers, then goes behind a dead network: its
    // request never connects, and it fails only when cancelled or once a
    // stalled DNS lookup would give up.
    const RefreshingCatalog = struct {
        answers: std.atomic.Value(bool) = .init(true),
        give_up_ms: i64 = 6_000,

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
            const started_ms = model_catalog.clockMs();
            while (model_catalog.clockMs() - started_ms < self.give_up_ms) {
                if (input.cancel_flag) |flag| if (flag.load(.seq_cst)) {
                    return .{ .failure = .{ .category = .cancellation } };
                };
                io_mod.sleep(std.time.ns_per_ms);
            }
            return .{ .failure = .{ .category = .transport } };
        }
    };
    var catalog = RefreshingCatalog{};
    var model = "openai/gpt-5.5".*;
    var state = ServerState{
        .alloc = std.testing.allocator,
        .host = &test_host,
        .writer = frame_writer.Writer.init(),
        .selected_model = &model,
    };
    state.host.cfg.minimal_kernel = false;
    state.host.cfg.auth_mode = .host_managed;
    state.host.cfg.gateway_models_path = "/v1/models";
    state.host.cfg.provider_set = @import("../core/gateway/provider_set.zig").gateway_only(.{
        .model_catalog = .{
            .context = &catalog,
            .fetch_fn = RefreshingCatalog.fetch,
            .reports_connection = true,
            .refresh_interval_ms = 60_000,
        },
    });
    var active: ActiveSessionState = undefined;
    active.client_writer = frame_writer.Writer.initCallback(&active, forwardToMain);
    active.provider = .gateway;
    active.providers = null;
    active.subagent_host = null;

    try refreshModelCatalogForOptions(&state, &active);
    try std.testing.expectEqual(@as(usize, 1), state.host.capability_resolver.catalogEntries().?.len);

    // The refresh interval passes while the network is down.
    state.host.capability_resolver.last_attempt_ms -= 60_000;
    catalog.answers.store(false, .seq_cst);
    const started_ms = model_catalog.clockMs();
    try refreshModelCatalogForOptions(&state, &active);
    const elapsed_ms = model_catalog.clockMs() - started_ms;

    // The refresh fails as on any catalog outage, after the wait for its
    // connection rather than after the lookup gives up, and the models the
    // catalog already listed stay in use.
    try std.testing.expect(elapsed_ms < 5_000);
    try std.testing.expectEqualStrings("openai/gpt-5.5", state.host.capability_resolver.catalogEntries().?[0].id);
}

/// Stops `session`'s running turn only, and what it waits for from the
/// client. It keeps its queued steering until it ends, which hands the steers
/// it never took to the next turn, or a libfx turn's inputs back to its host.
/// Queued prompts still run after it. Held under the waiting prompts' mutex,
/// so a stop never lands on the turn the worker starts next. Every other
/// session's turn runs on (`tests/tla/acp/AcpSessions.tla` OthersUntouched).
fn handleCancel(session: *ActiveSessionState, notify_client: bool) void {
    debug_trace.eventf("interrupt", "cancel_requested", .{}, "source=acp active_tool_known=false", .{});
    lockLine(session);
    // The flag is set under the line lock, together with the cancel. A claim
    // takes the same lock, so this cancel either lands before the claim, which
    // then clears the flag, or after it, which stops that turn. If the flag were
    // set before the lock, a claim could run in between and the cancel would
    // stop the next turn.
    session.turn.turn_cancel.store(true, .seq_cst);
    session.turn.steering.cancelForUser(&session.turn.cancel_flag);
    session.turn.waiting_prompts.unlock();
    // A prompt waiting for its subagents' reports stops waiting.
    session.worker.nudgeWaiter();
    // So does a prompt waiting for the Token Pass answer.
    if (session.host) |host| wakeTokenPassWaiter(host);
    cancelSessionPending(session, notify_client);
    clearPendingLegacyUrls(session);
}

/// The first steps of a close (AcpSessionReaders BeginClose, CloseDetach and
/// CloseWait). The session starts closing, leaves the shared table so that no
/// connection can take a use of it, and waits until the uses that other connections
/// hold end. Callers run it before they stop the turn, so no request starts work on
/// the session in between. A second call finds nothing left to do.
fn startClose(state: *ServerState, session: *ActiveSessionState) void {
    // A close that no decision above marked, such as fx acp's end of a session it leads, marks it here.
    markCloseDecided(session);
    beginClose(session);
    if (comptime follow_supported) {
        {
            const shared = &state.host.shared;
            shared.unregister(session);
            prompt_test_controls.noteCloseBeforeUseWait();
            shared.waitNoUses(session);
            prompt_test_controls.noteCloseAfterUseWait();
        }
    }
}

/// Begins a close (AcpSessionReaders BeginClose), under the line lock. From here
/// no prompt starts a turn, and a claim that waits for a join wakes and is
/// refused. `startClose` calls it first.
fn markCloseDecided(session: *ActiveSessionState) void {
    var audience = lockAudience(session);
    defer audience.unlock();
    session.close_decided = true;
}

/// Whether the session's close was decided, so a join is refused. Takes `audience_mutex`.
pub fn closeDecided(session: *ActiveSessionState) bool {
    var audience = lockAudience(session);
    defer audience.unlock();
    return session.close_decided;
}

/// The error a client gets when it joins a session whose close has begun. Once the close ends, a load
/// opens the session from its log.
pub fn closingSessionRefused(session_id: []const u8) jsonrpc.RpcError {
    return jsonrpc.sessionNotFound("Session is closing; load it again", session_id);
}

/// Whether the session's close has begun (`beginClose`). Takes the line lock.
fn closeBegun(session: *ActiveSessionState) bool {
    lockLine(session);
    defer session.turn.waiting_prompts.unlock();
    return session.turn.waiting_prompts.closing;
}

fn beginClose(session: *ActiveSessionState) void {
    lockLine(session);
    defer session.turn.waiting_prompts.unlock();
    session.turn.waiting_prompts.closing = true;
    session.turn.waiting_prompts.wakeWaitersLocked();
}

/// Stops the running turn and waits for it, answering every steer and queued
/// prompt that hasn't run with `-32800`, as `session/close` does. The caller has
/// begun the close (`startClose`), so the line takes nothing new while this runs.
pub fn cancelAndReapPrompt(state: *ServerState, session: *ActiveSessionState) void {
    {
        var drained = drained: {
            lockLine(session);
            defer session.turn.waiting_prompts.unlock();
            break :drained session.turn.waiting_prompts.drainLocked();
        };
        defer drained.deinit(state.alloc);
        withdrawLeavingInputs(session, drained.late.items, drained.queue.items);
        for (drained.late.items) |steer| answerCancelled(state.host, session, steer.from, steer.request_id);
        for (drained.queue.items) |queued| if (queued.msg.id) |id| answerCancelled(state.host, session, queued.from, id);
    }
    // AcpSessionReaders CloseCancel: the cancel stops the turn under the line lock.
    handleCancel(session, true);
    // AcpSessionReaders CloseTakeSlot, CloseJoin and CloseFreeT: the reap takes the
    // turn, joins it, and frees it.
    reapSessionPrompt(session, true);
}

/// Answers a prompt that never ran with `-32800`, to the connection that sent it.
fn answerCancelled(host: *Host, session: *ActiveSessionState, from: ConnectionId, id: jsonrpc.RequestId) void {
    const answer: Answer = .{ .rpc_error = .{
        .code = ErrorCode.request_cancelled,
        .message = "Request cancelled",
    } };
    answerSender(session, host.alloc, from, id, .none, answer, answer) catch |err| debug_trace.logf("acp", "failed to answer a prompt that never ran err={s}", .{@errorName(err)});
}

/// The answer to a client's prompt or steer: a response, or an error.
const Answer = union(enum) {
    response: []const u8,
    rpc_error: jsonrpc.RpcError,
};

/// Input a turn never ran: the queued prompt or the steers that waited when the next
/// turn failed to start, and the error that stopped it.
const DroppedWaiting = struct {
    input: prompt_line.Next,
    err: anyerror,
};

/// Writes `answer` to the connection that sent request `id`: the owner, `sessionMain(session)`,
/// or the follower in `session.followers` with that connection id. A member that takes
/// `need` gets `with`, the others get `without`. Without `follow_supported` there is one
/// connection, the owner, and the caller built the owner's body, which both `with` and
/// `without` hold: it goes straight to the owner's writer, and its error is returned.
/// Otherwise the audience lock keeps the members still during the write. An error writing
/// to a follower drops that follower, as `Audience.dropFollower` does, and is traced; the
/// answer is lost and the turn goes on. An error writing to the owner is returned. A
/// follower whose writer has stopped is dropped after its write, as `Audience.writeNotification`
/// drops it, because its answer is lost too. When no member has the sender's id, the sender
/// has left: nothing is written, and the drop is traced.
fn answerSender(
    session: *ActiveSessionState,
    alloc: Allocator,
    from: ConnectionId,
    id: ?jsonrpc.RequestId,
    need: Need,
    with: Answer,
    without: Answer,
) !void {
    // Without `follow_supported` the owner is the only member, and the caller built its
    // body into both `with` and `without`, so either one is the owner's.
    if (comptime !follow_supported) {
        const main = holdMain(session);
        defer main.drop();
        return writeAnswer(main.writer, alloc, id, if (memberTakes(main, need)) with else without);
    }
    var audience = lockAudience(session);
    defer audience.unlock();
    return answerSenderLocked(session, &audience, alloc, from, id, need, with, without);
}

/// `answerSender` for a caller that already holds `audience_mutex`, through `audience`.
fn answerSenderLocked(
    session: *ActiveSessionState,
    audience: *Audience,
    alloc: Allocator,
    from: ConnectionId,
    id: ?jsonrpc.RequestId,
    need: Need,
    with: Answer,
    without: Answer,
) !void {
    if (sameConnection(mainLocked(session).?.connection_id, from)) {
        return writeAnswer(mainLocked(session).?.writer, alloc, id, if (memberTakes(mainLocked(session).?, need)) with else without);
    }
    for (session.members.items) |member| {
        if (!sameConnection(member.connection_id, from)) continue;
        writeAnswer(member.writer, alloc, id, if (memberTakes(member, need)) with else without) catch |err| {
            traceDroppedAnswer(session, id, "write_failed", err);
            audience.dropMember(member, "session/prompt", .{ .write_failed = err });
            return;
        };
        if (Audience.memberStopped(member)) {
            traceDroppedAnswer(session, id, "client_gone", null);
            audience.dropMember(member, "session/prompt", .client_gone);
        }
        return;
    }
    traceDroppedAnswer(session, id, "sender_left", null);
}

fn writeAnswer(writer: *frame_writer.Writer, alloc: Allocator, id: ?jsonrpc.RequestId, answer: Answer) !void {
    switch (answer) {
        .response => |body| try writer.writeResponse(alloc, id, body),
        .rpc_error => |rpc_error| try writer.writeError(alloc, id, rpc_error),
    }
}

/// Answers the input a turn never ran, when the next turn failed to start: each queued
/// prompt and steer goes to the connection that sent it, with `-32603` and the error
/// name, the code a failed turn answers with. The caller frees `dropped`.
fn answerDroppedWaiting(session: *ActiveSessionState, alloc: Allocator, dropped: *const DroppedWaiting) void {
    switch (dropped.input) {
        .steers => |steers| {
            for (steers.items) |steer| answerWaitingInput(session, alloc, steer.from, steer.request_id, dropped.err);
        },
        .prompt => |queued| answerWaitingInput(session, alloc, queued.from, queued.msg.id, dropped.err),
    }
}

fn answerWaitingInput(session: *ActiveSessionState, alloc: Allocator, from: ConnectionId, id: ?jsonrpc.RequestId, err: anyerror) void {
    var buf: [32]u8 = undefined;
    debug_trace.logf("acp", "event=waiting_input_dropped session={s} request={s} reason={s}", .{ session.session_id, requestText(id, &buf), @errorName(err) });
    const answer: Answer = .{ .rpc_error = .{ .code = ErrorCode.internal_error, .message = @errorName(err) } };
    answerSender(session, alloc, from, id, .none, answer, answer) catch |write_err|
        debug_trace.logf("acp", "failed to answer waiting input err={s}", .{@errorName(write_err)});
}

/// A request id as a trace shows it: its number or text, `none` without one. `buf` holds a number.
fn requestText(id: ?jsonrpc.RequestId, buf: []u8) []const u8 {
    const request = id orelse return "none";
    return switch (request) {
        .integer => |value| std.mem.print(buf, "{d}", .{value}) catch "?",
        .string => |text| text,
        .null => "none",
    };
}

/// Traces an answer that was not written. `reason` says why; `err` is the write error, if any.
fn traceDroppedAnswer(session: *const ActiveSessionState, id: ?jsonrpc.RequestId, reason: []const u8, err: ?anyerror) void {
    var buf: [32]u8 = undefined;
    if (err) |value| {
        debug_trace.logf("acp", "event=answer_dropped session={s} request={s} reason={s} err={s}", .{ session.session_id, requestText(id, &buf), reason, @errorName(value) });
        return;
    }
    debug_trace.logf("acp", "event=answer_dropped session={s} request={s} reason={s}", .{ session.session_id, requestText(id, &buf), reason });
}

/// Handles `session/close`. Closing an open session stops its turn and closes it, and closing a
/// session that isn't open succeeds with `{}` and changes nothing (`tests/tla/acp/AcpSessionTarget.tla`
/// CloseClosesOpen and CloseIdempotent, `tests/tla/acp/AcpSessions.tla` OthersUntouched).
pub fn handleCloseSession(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    const params = msg.params_raw orelse return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Missing params",
    });
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params, .{}) catch
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid params",
        });
    defer parsed.deinit();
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
    // A session this connection follows is detached, not closed: its owner keeps it open.
    if (comptime follow_supported) {
        if (followsSession(state, session_id)) {
            detachFollower(state, session_id, .closed);
            return state.writer.writeResponse(alloc, msg.id, "{}");
        }
    }
    // Closing is idempotent in ACP v1: a session that isn't open, or doesn't exist, closes with the
    // same empty result, and every open session stays open.
    const session = findSession(state, session_id) orelse return state.writer.writeResponse(alloc, msg.id, "{}");
    // The main client closes a session a follower still has open. The follower becomes its
    // main, and the session, its turn and the follower's input stay open (the leave rule).
    answerClosingTurn(state, session);
    if (leaveMember(state, session, .closed)) {
        releaseMembershipForSession(state, session, .closed);
        return state.writer.writeResponse(alloc, msg.id, "{}");
    }
    startClose(state, session);
    cancelAndReapPrompt(state, session);
    stopSubagentsForSwitch(session);
    closeSession(state, session);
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
    defer parsed.deinit();

    const root = parsed.value;
    if (root != .object) return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Params must be object" });
    const target_session = (try requireParsedSessionTarget(state, alloc, msg.id, root)) orelse return;
    const own_member = ownMember(state, target_session);
    // Held for every branch and the response, so a turn that publishes a
    // renewed credential sees the settings either before or after this change.
    target_session.settings_mutex.lockUncancelable(io_mod.getIo());
    defer target_session.settings_mutex.unlock(io_mod.getIo());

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

    if (std.mem.eql(u8, config_id, "model")) {
        const session = target_session;
        session_codec.validateModelPreference(value) catch
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = "Invalid session model",
            });
        if (comptime !host_target.is_wasm) {
            const main = holdMain(session);
            defer main.drop();
            if (session.provider != .gateway) {
                if (session.provider != .configured) {
                    const model_available = available: {
                        lockCatalog(state.host);
                        defer unlockCatalog(state.host);
                        try refreshModelCatalogForOptionsLocked(state, session);
                        const entries = state.host.capability_resolver.catalogEntries() orelse break :available false;
                        for (entries) |entry| {
                            if (std.mem.eql(u8, entry.id, value)) break :available true;
                        }
                        break :available false;
                    };
                    if (!model_available) {
                        return state.writer.writeError(alloc, msg.id, .{
                            .code = ErrorCode.invalid_params,
                            .message = "Model is not available for the active provider",
                        });
                    }
                }
                const selected = selectCredentialForSession(main, session) catch |err| switch (err) {
                    error.GoogleSignInRequired => return state.writer.writeError(alloc, msg.id, .{
                        .code = ErrorCode.invalid_request,
                        .message = credentials.google_sign_in_required_message,
                    }),
                    error.GoogleSessionDamaged => return state.writer.writeError(alloc, msg.id, .{
                        .code = ErrorCode.invalid_request,
                        .message = credentials.google_session_damaged_message,
                    }),
                    else => return err,
                };
                if (!selected) {
                    return state.writer.writeError(alloc, msg.id, .{
                        .code = ErrorCode.invalid_request,
                        .message = missingCredentialMessage(session.provider),
                    });
                }
            }
        }
        // A model change that a PreModelSwitch hook refuses leaves the session on its current model.
        var model_arena = std.heap.ArenaAllocator.init(alloc);
        defer model_arena.deinit();
        const old_model = try model_arena.allocator().dupe(u8, session.model);
        if (!std.mem.eql(u8, old_model, value)) {
            const decision = modelSwitchDecision(state, model_arena.allocator(), alloc, session, old_model, value);
            prompt_handler.sendSettingsHookNotices(session, alloc, decision.notices);
            if (decision.refusal) |notice| {
                return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = notice });
            }
        }
        // A subagent's turn reads the session's model route under this lock, from its own copy.
        const speeds_kept: anyerror!bool = blk: {
            state.host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
            defer state.host.subagent_authority_mutex.unlock(io_mod.getIo());
            if (host_target.is_wasm) {
                const next_model = alloc.dupe(u8, value) catch
                    return state.writer.writeError(alloc, msg.id, .{
                        .code = ErrorCode.internal_error,
                        .message = "Failed to update session model",
                    });
                const previous_model = session.model;
                session.model = next_model;
                sessions.commitWasmSession(alloc, session) catch {
                    session.model = previous_model;
                    alloc.free(next_model);
                    return state.writer.writeError(alloc, msg.id, .{
                        .code = ErrorCode.internal_error,
                        .message = "Failed to persist session model",
                    });
                };
                alloc.free(previous_model);
            } else commitActiveSessionModel(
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
            pointWebSearchAtSession(session);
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
        const target = parsed_provider.bind(state.configuredProviders()) catch
            return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Unknown or changed configured provider" });
        const session = target_session;
        if (!target.eql(session.provider)) {
            if (host_target.is_wasm and !hostManagesRoute(state.host.cfg, target)) {
                return state.writer.writeError(alloc, msg.id, .{
                    .code = ErrorCode.invalid_request,
                    .message = "Subscription provider switching is unavailable in this WASM runtime",
                });
            }
            var staged_credential: ?credentials.Credential = if (state.host.cfg.auth_mode == .host_managed)
                null
            else if (hostManagesRoute(state.host.cfg, target))
                hostManagedCredential()
            else if (target == .gateway and state.host.cfg.credential_override != null)
                credentials.Credential{
                    .token = try alloc.dupe(u8, state.host.cfg.credential_override.?),
                    .source = .ai_gateway_api_key,
                }
            else credential: {
                const prepared = auth_runtime.prepareCredential(
                    alloc,
                    state.host.cfg.gateway_provider.oauth_transport,
                    state.host.cfg.secret_store,
                    target,
                    if (target == .gateway) own_member.gateway_source_preference else null,
                ) catch |err| switch (err) {
                    error.GoogleSignInRequired => return state.writer.writeError(alloc, msg.id, .{
                        .code = ErrorCode.invalid_request,
                        .message = credentials.google_sign_in_required_message,
                    }),
                    error.GoogleSessionDamaged => return state.writer.writeError(alloc, msg.id, .{
                        .code = ErrorCode.invalid_request,
                        .message = credentials.google_session_damaged_message,
                    }),
                    else => return err,
                };
                break :credential prepared orelse
                    return state.writer.writeError(alloc, msg.id, .{
                        .code = ErrorCode.invalid_request,
                        .message = missingCredentialMessage(target),
                    });
            };
            defer if (staged_credential) |*credential| credential.deinit(alloc);
            if (staged_credential) |credential| if (!model_provider.authorizesCredential(target, credential.source)) {
                return state.writer.writeError(alloc, msg.id, .{
                    .code = ErrorCode.invalid_request,
                    .message = "Credential cannot authorize the selected provider",
                });
            };
            const catalog_provider = catalogProviderFor(state.providerSet(), target) orelse
                return state.writer.writeError(alloc, msg.id, .{
                    .code = ErrorCode.invalid_request,
                    .message = "Selected provider is unavailable in this host",
                });
            const access: credentials.CatalogAccess = if (state.host.cfg.auth_mode == .host_managed)
                .host_managed
            else
                credentials.catalogAccessForCredentialAndAccount(
                    staged_credential.?.source,
                    staged_credential.?.token,
                    staged_credential.?.gatewayTeam(),
                    staged_credential.?.accountId(),
                );
            // Provider selection is independent of earlier prompt cancellation.
            var catalog_cancel_flag = std.atomic.Value(bool).init(false);
            const fetched = try catalog_provider.fetch(alloc, .{
                .access = access,
                .endpoint = state.host.cfg.gateway_models_path,
                .cancel_flag = &catalog_cancel_flag,
                .view = .picker,
            });
            var catalog = switch (fetched) {
                .catalog => |catalog| catalog,
                .failure => return state.writer.writeError(alloc, msg.id, .{
                    .code = ErrorCode.invalid_request,
                    .message = "Failed to load provider model catalog",
                }),
            };
            defer model_catalog.freeModelCatalog(alloc, &catalog);
            if (target != .configured and catalog.items.len == 0) {
                return state.writer.writeError(alloc, msg.id, .{
                    .code = ErrorCode.invalid_request,
                    .message = "Provider returned no supported models",
                });
            }
            var settings = if (state.host.cfg.home_override) |home|
                try config_runtime.loadMergedSettingsFromHome(alloc, home, session.workspace_root)
            else
                try config_runtime.loadMergedSettings(alloc, session.workspace_root);
            defer settings.deinit(alloc);
            const saved_model = settings.models.get(target);
            var selected_model = if (target == .configured)
                saved_model orelse return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_request, .message = "Configure a model for the selected provider" })
            else
                catalog.items[0].id;
            if (target != .configured) if (saved_model) |saved| {
                for (catalog.items) |entry| {
                    if (std.mem.eql(u8, entry.id, saved)) {
                        selected_model = entry.id;
                        break;
                    }
                }
            };
            // A subagent's turn copies the session's model route under this lock when it starts,
            // so what the switch frees here is nobody's but the server's.
            state.host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
            defer state.host.subagent_authority_mutex.unlock(io_mod.getIo());
            commitActiveSessionProvider(
                alloc,
                session,
                target,
                state.providers,
                selected_model,
            ) catch {
                return state.writer.writeError(alloc, msg.id, .{
                    .code = ErrorCode.internal_error,
                    .message = "Failed to persist session provider",
                });
            };
            {
                lockCatalog(state.host);
                defer unlockCatalog(state.host);
                state.host.capability_resolver.adoptOwnedCatalog(alloc, catalog_provider, access, &catalog);
            }
            if (staged_credential) |*credential| {
                adoptSessionCredential(state.alloc, session, credential);
            } else {
                useHostManagedCredential(state.alloc, session);
            }
            pointWebSearchAtSession(session);
            if (!try dropUnsupportedSpeeds(state, alloc, msg, session)) return;
        }
    } else if (std.mem.eql(u8, config_id, "mode")) {
        const session = target_session;
        if (!try selectSessionMode(state, alloc, msg, session, value)) return;
    } else if (std.mem.eql(u8, config_id, "ultrafast")) {
        const session = target_session;
        const ultrafast = parseConfigBool(value) orelse
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = "Ultrafast mode must be true or false",
            });
        if (!try speedChangeAllowed(state, alloc, msg, session, .ultrafast_mode, ultrafast)) return;
        state.host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.host.subagent_authority_mutex.unlock(io_mod.getIo());
        if (!try applyActiveSessionUltrafast(state, alloc, msg, session, ultrafast)) return;
    } else if (std.mem.eql(u8, config_id, "fast")) {
        const session = target_session;
        const fast = parseConfigBool(value) orelse
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = "Fast mode must be true or false",
            });
        if (!try speedChangeAllowed(state, alloc, msg, session, .fast_mode, fast)) return;
        state.host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.host.subagent_authority_mutex.unlock(io_mod.getIo());
        if (!try applyActiveSessionFast(state, alloc, msg, session, fast)) return;
    } else if (std.mem.eql(u8, config_id, "effort")) {
        const session = target_session;
        const effort = types.ReasoningEffort.parse(value) orelse
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = "Invalid reasoning effort",
            });
        // The catalog's effort list is borrowed, so it is read under its lock.
        const supported: ?bool = supported: {
            lockCatalog(state.host);
            defer unlockCatalog(state.host);
            const config = sessions.effortConfigState(state, session) orelse break :supported null;
            break :supported sessions.effortSupportedBy(config.efforts, effort);
        };
        if (supported == null) return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Reasoning effort is unavailable for the active model",
        });
        if (!supported.?) {
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = "Reasoning effort is not available for the active model",
            });
        }
        if (!try effortChangeAllowed(state, alloc, msg, session, effort)) return;
        state.host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.host.subagent_authority_mutex.unlock(io_mod.getIo());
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

    // Read before the catalog lock, which is below `subagent_authority_mutex` in the order.
    const mode_id = liveSessionModeId(state.host, target_session);
    lockCatalog(state.host);
    defer unlockCatalog(state.host);
    try refreshModelCatalogForOptionsLocked(state, target_session);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"configOptions\":[");
    if (comptime !host_target.is_wasm) {
        try session_info.writeProviderConfigOption(
            &out.writer,
            target_session.provider,
            state.configuredProviders().definitions,
        );
        try out.writer.writeAll(",");
    }
    try session_info.writeModelConfigOption(
        &out.writer,
        target_session.model,
        state.host.capability_resolver.catalogEntries(),
    );
    try out.writer.writeAll(",");
    try session_info.writeModeConfigOption(&out.writer, state.host.cfg.mode_registry, mode_id, own_member.extensions.contains(.permission_mode));
    if (sessions.effortConfigState(state, target_session)) |config| {
        try out.writer.writeAll(",");
        try session_info.writeEffortConfigOption(&out.writer, config.efforts, config.current);
    }
    if (sessions.fastConfigState(state, target_session)) |current| {
        try out.writer.writeAll(",");
        try session_info.writeFastConfigOption(&out.writer, current);
    }
    if (sessions.ultrafastConfigState(state, target_session)) |current| {
        try out.writer.writeAll(",");
        try session_info.writeUltrafastConfigOption(&out.writer, current);
    }
    try out.writer.writeAll("]}");
    try state.writer.writeResponse(alloc, msg.id, out.writer.buffered());
}

/// Loads the catalog when it is due, before a reply that lists its models. A
/// due load whose request cannot connect gives up after
/// `gateway_provider.catalog_connect_wait_ms` and keeps the catalog fx
/// already has (`CapabilityResolver.refreshWithin`), so a dead network does
/// not hold up the reply, or the prompt sent after it, for the 20 to 30
/// seconds its DNS lookup or connect takes to fail.
pub fn refreshModelCatalogForOptions(state: *ServerState, active: *const ActiveSessionState) !void {
    lockCatalog(state.host);
    defer unlockCatalog(state.host);
    return refreshModelCatalogForOptionsLocked(state, active);
}

/// `refreshModelCatalogForOptions` with `catalog_mutex` held.
pub fn refreshModelCatalogForOptionsLocked(state: *ServerState, active: *const ActiveSessionState) !void {
    if (comptime host_target.is_wasm) return;
    if (state.host.cfg.minimalKernel()) return;
    const provider = catalogProviderFor(active.providerSet(state.host), active.provider) orelse return;
    // A refresh replaces the catalog's entries. A working subagent reads its
    // own copy of the catalog (`ModelRoute` in prompt.zig), so a refresh frees
    // nothing it reads. The refresh is skipped while the session's subagents
    // work, so that a reload and a model option leave the catalog as it is for
    // their run. It is not run again when they end: a refresh that was due
    // stays due, and the next call that finds no subagent of its session
    // working makes it. A switch of the provider, which must replace the
    // catalog, does it under `subagent_authority_mutex` in
    // `handleSetConfigOption`.
    if (active.subagent_host) |subagents| if (!subagents.quiet()) {
        debug_trace.logf("acp", "event=model_catalog_refresh_skipped session={s} reason=subagents_working", .{active.session_id});
        return;
    };
    // Restoring the same session can leave its previous cancellation flag set.
    var cancel_flag = std.atomic.Value(bool).init(false);
    try state.host.capability_resolver.refreshWithin(state.alloc, provider, .{
        .access = if (state.host.cfg.auth_mode == .host_managed)
            .host_managed
        else
            credentials.catalogAccessForCredentialAndAccount(
                active.credential_source,
                active.api_key,
                active.gateway_team,
                active.account_id,
            ),
        .endpoint = state.host.cfg.gateway_models_path,
        .cancel_flag = &cancel_flag,
    }, gateway_provider.catalog_connect_wait_ms);
}

/// Takes `catalog_mutex`, which every use of the shared capability resolver
/// holds: the reader thread and the turns of every session use it.
pub fn lockCatalog(host: *Host) void {
    host.catalog_mutex.lockUncancelable(io_mod.getIo());
}

pub fn unlockCatalog(host: *Host) void {
    host.catalog_mutex.unlock(io_mod.getIo());
}

fn commitActiveSessionProvider(
    alloc: Allocator,
    session: *ActiveSessionState,
    provider: model_provider.ProviderId,
    providers: ?*configured_providers.List,
    model: []const u8,
) !void {
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const staged_model = try alloc.dupe(u8, model);
    errdefer alloc.free(staged_model);
    const v2 = session.v2 orelse return error.SessionPersistenceUnavailable;
    try setV2Preferences(v2, session, provider, model, session.effort);
    alloc.free(session.model);
    session.model = staged_model;
    session.provider = provider;
    // A running turn holds the list it started with.
    const previous = session.providers;
    session.providers = configured_providers.holdOrNull(providers);
    configured_providers.dropOrNull(previous);
}

/// A v2 session stores its preferences as one value, so every change
/// writes the whole set.
fn setV2Preferences(
    v2: *session_adapter.Session,
    session: *const ActiveSessionState,
    provider: model_provider.ProviderId,
    model: []const u8,
    effort: types.ReasoningEffort,
) !void {
    var durable = try v2.currentPreferences(v2.alloc);
    defer durable.deinit(v2.alloc);
    try v2.setPreferences(.{
        .provider = provider,
        .model = @constCast(model),
        .effort = effort,
        .fast_mode = session.fast_mode,
        .ultrafast_mode = durable.ultrafast_mode,
    });
}

fn commitActiveSessionModel(
    alloc: Allocator,
    session: *ActiveSessionState,
    value: []const u8,
) !void {
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    if (session.v2) |v2| {
        const staged_model = try alloc.dupe(u8, value);
        errdefer alloc.free(staged_model);
        try setV2Preferences(v2, session, session.provider, value, session.effort);
        alloc.free(session.model);
        session.model = staged_model;
        return;
    }
    return error.SessionPersistenceUnavailable;
}

fn commitActiveSessionEffort(
    alloc: Allocator,
    session: *ActiveSessionState,
    effort: types.ReasoningEffort,
) !void {
    if (host_target.is_wasm) {
        const previous = session.effort;
        session.effort = effort;
        sessions.commitWasmSession(alloc, session) catch |err| {
            session.effort = previous;
            return err;
        };
        return;
    }
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const v2 = session.v2 orelse return error.SessionPersistenceUnavailable;
    try setV2Preferences(v2, session, session.provider, session.model, effort);
    session.effort = effort;
}

fn parseConfigBool(value: []const u8) ?bool {
    if (std.mem.eql(u8, value, "true")) return true;
    if (std.mem.eql(u8, value, "false")) return false;
    return null;
}

/// Applies a strict ultrafast-mode transition to the session it names. Every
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
        if (session.fast_mode and !try storeSessionFast(state, alloc, msg, session, false)) return false;
    }
    return storeSessionUltrafast(state, alloc, msg, session, ultrafast);
}

/// Writes the model's error and returns false when the active model has no Ultrafast lane; true otherwise.
fn requireUltrafastSupport(
    state: *ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session: *ActiveSessionState,
) !bool {
    const capabilities = activeSessionCapabilities(state, session);
    const rejection = try ultrafastOverrideRejection(alloc, session.provider, capabilities, session.model);
    if (rejection) |message| {
        defer alloc.free(message);
        try state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = message,
            .data = .{ .model_capability = .{
                .code = "MODEL_UNSUPPORTED_ULTRAFAST",
                .model = session.model,
                .capability = "ultrafast",
            } },
        });
        return false;
    }
    return true;
}

/// Saves the session's ultrafast preference without admission checks.
/// Returns false after writing the error response.
fn storeSessionUltrafast(
    state: *ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session: *ActiveSessionState,
    ultrafast: bool,
) !bool {
    if (state.host.cfg.minimalKernel() and session.v2 == null and session.wasm_state == null) {
        session.ultrafast_mode = ultrafast;
        return true;
    }
    commitActiveSessionUltrafast(alloc, session, ultrafast) catch {
        try state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Failed to persist session ultrafast preference",
        });
        return false;
    };
    return true;
}

/// Applies a Fast-mode transition to the session it names, mirroring the CLI's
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
        if (session.ultrafast_mode and !try storeSessionUltrafast(state, alloc, msg, session, false)) return false;
    }
    return storeSessionFast(state, alloc, msg, session, fast);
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
        .data = .{ .model_capability = .{
            .code = "MODEL_UNSUPPORTED_FAST",
            .model = session.model,
            .capability = "fast",
        } },
    });
    return false;
}

/// Saves the session's fast preference without admission checks.
/// Returns false after writing the error response.
fn storeSessionFast(
    state: *ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session: *ActiveSessionState,
    fast: bool,
) !bool {
    if (state.host.cfg.minimalKernel() and session.v2 == null and session.wasm_state == null) {
        session.fast_mode = fast;
        return true;
    }
    commitActiveSessionFast(alloc, session, fast) catch {
        try state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Failed to persist session fast preference",
        });
        return false;
    };
    return true;
}

fn commitActiveSessionFast(alloc: Allocator, session: *ActiveSessionState, fast: bool) !void {
    if (host_target.is_wasm) {
        const previous = session.fast_mode;
        session.fast_mode = fast;
        sessions.commitWasmSession(alloc, session) catch |err| {
            session.fast_mode = previous;
            return err;
        };
        return;
    }
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const v2 = session.v2 orelse return error.SessionPersistenceUnavailable;
    var preferences = try v2.currentPreferences(alloc);
    defer preferences.deinit(alloc);
    preferences.fast_mode = fast;
    try v2.setPreferences(preferences);
    session.fast_mode = fast;
}

fn activeSessionCapabilities(state: *ServerState, session: *const ActiveSessionState) model_capabilities.Capabilities {
    const bundle = session.providerSet(state.host).select(session.provider);
    lockCatalog(state.host);
    defer unlockCatalog(state.host);
    return state.host.capability_resolver.available(session.model, bundle.fallbackModelCapabilities(session.model));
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
        .{ .fast = session.fast_mode, .ultrafast = session.ultrafast_mode },
        session.provider,
        session.model,
        activeSessionCapabilities(state, session),
    );
    if (session.ultrafast_mode and !kept.ultrafast) {
        debug_trace.logf("acp", "ultrafast mode turned off: model={s} does not offer it", .{session.model});
        if (!try storeSessionUltrafast(state, alloc, msg, session, false)) return false;
    }
    if (session.fast_mode and !kept.fast) {
        debug_trace.logf("acp", "fast mode turned off: model={s} does not offer it", .{session.model});
        if (!try storeSessionFast(state, alloc, msg, session, false)) return false;
    }
    return true;
}

test "ACP ultrafast disable applies to volatile SDK sessions without a durable store" {
    var test_host = testHost(std.testing.allocator);
    defer test_host.deinit();
    var state = ServerState{
        .alloc = std.testing.allocator,
        .host = &test_host,
        .writer = frame_writer.Writer.init(),
        .configured_ultrafast_mode = true,
        .process_ultrafast_override = true,
    };
    state.host.cfg.minimal_kernel = true;
    var active: ActiveSessionState = undefined;
    active.client_writer = frame_writer.Writer.initCallback(&active, forwardToMain);
    active.v2 = null;
    active.wasm_state = null;
    active.ultrafast_mode = true;
    var msg = jsonrpc.Message{ .id = .{ .integer = 1 }, .method = "session/set_config_option" };
    try std.testing.expect(try applyActiveSessionUltrafast(&state, std.testing.allocator, &msg, &active, false));
    try std.testing.expect(!active.ultrafast_mode);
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

fn commitActiveSessionUltrafast(
    alloc: Allocator,
    session: *ActiveSessionState,
    ultrafast: bool,
) !void {
    if (comptime host_target.is_wasm) {
        return sessions.commitWasmUltrafastPreference(alloc, session, ultrafast);
    }
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const v2 = session.v2 orelse return error.SessionPersistenceUnavailable;
    var preferences = try v2.currentPreferences(alloc);
    defer preferences.deinit(alloc);
    preferences.ultrafast_mode = ultrafast;
    try v2.setPreferences(preferences);
    session.ultrafast_mode = ultrafast;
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
    defer parsed.deinit();

    const target = (try requireParsedSessionTarget(state, alloc, msg.id, parsed.value)) orelse return;

    const mode_id = modeId: {
        if (parsed.value != .object) break :modeId null;
        const value = parsed.value.object.get("modeId") orelse break :modeId null;
        break :modeId if (value == .string) value.string else null;
    } orelse return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Missing modeId",
    });
    if (!try selectSessionMode(state, alloc, msg, target, mode_id)) return;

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

/// The lifecycle for a setting or model change on `session`, built the way a turn builds its own,
/// with the session's own hooks.
pub fn connectionLifecycle(host: *Host, session: *ActiveSessionState, alloc: Allocator) runtime_lifecycle.LifecycleContext {
    return .{
        .view = host.lifecycle_view,
        .scope = .{
            .kind = .acp,
            .workspace_root = session.workspace_root,
            .session_id = session.session_id,
        },
        .outcome_allocator = alloc,
        .user_hooks = session.hooksRuntime(),
        .trust_required = true,
        .libfx = host.cfg.minimalKernel(),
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
    return runtime_user_hooks.preModelSwitch(connectionLifecycle(state.host, session, alloc), arena, old_model, new_model);
}

/// Tells the PostModelSwitch hooks that a model change on this connection was made.
fn announceModelSwitch(state: *ServerState, alloc: Allocator, session: *ActiveSessionState, old_model: []const u8, new_model: []const u8) void {
    if (comptime host_target.is_wasm) return;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const notices = runtime_user_hooks.postModelSwitch(connectionLifecycle(state.host, session, alloc), arena_state.allocator(), old_model, new_model);
    prompt_handler.sendSettingsHookNotices(session, alloc, notices);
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
        connectionLifecycle(state.host, session, alloc),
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
        connectionLifecycle(state.host, session, alloc),
        arena,
        fields.source,
        fields.key,
        fields.old_value,
        fields.new_value,
    );
}

fn speedValue(session: *const ActiveSessionState, setting: settings_catalog.SettingId) bool {
    return switch (setting) {
        .fast_mode => session.fast_mode,
        .ultrafast_mode => session.ultrafast_mode,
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
        state.host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.host.subagent_authority_mutex.unlock(io_mod.getIo());
        break :blk speedValue(session, setting);
    };
    if (enabled == current) return true;
    if (enabled and !try speedSupported(state, alloc, msg, session, setting)) return false;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const decision = settingChangeDecision(state, arena_state.allocator(), alloc, session, speedHookFields(setting, enabled));
    prompt_handler.sendSettingsHookNotices(session, alloc, decision.notices);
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
        state.host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.host.subagent_authority_mutex.unlock(io_mod.getIo());
        break :blk session.effort;
    };
    if (std.mem.eql(u8, effort.label(), current.label())) return true;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const decision = settingChangeDecision(
        state,
        arena_state.allocator(),
        alloc,
        session,
        effortHookFields(current.label(), effort.label()),
    );
    prompt_handler.sendSettingsHookNotices(session, alloc, decision.notices);
    if (decision.refusal) |notice| {
        try state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = notice });
        return false;
    }
    return true;
}

/// Applies a client's mode choice to the session it names and saves it as the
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
    const spec = state.host.cfg.mode_registry.lookup(id) orelse {
        try state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Unknown mode" });
        return false;
    };
    // The hook runs outside the authority mutex, so a slow hook never holds it.
    const current = blk: {
        state.host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.host.subagent_authority_mutex.unlock(io_mod.getIo());
        break :blk session.permission_mode;
    };
    if (spec.permission_mode != current) {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const decision = permissionModeDecision(state, arena_state.allocator(), alloc, session, current, spec.permission_mode);
        prompt_handler.sendSettingsHookNotices(session, alloc, decision.notices);
        if (decision.refusal) |notice| {
            try state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = notice });
            return false;
        }
    }
    const applied = blk: {
        state.host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.host.subagent_authority_mutex.unlock(io_mod.getIo());
        break :blk applySessionMode(state.host.cfg.mode_registry, session, id);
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
        if (state.host.cfg.minimalKernel()) return;
        const label = permissions.permissionModeLabel(mode);
        const home = state.host.cfg.home_override orelse io_mod.homeDir() orelse {
            debug_trace.logf("acp", "permission_mode_save_failed mode={s} err=HomeNotSet", .{label});
            return;
        };
        var attempt = config_runtime.attemptUserPreferencesInHome(alloc, home, .{ .permission_mode = mode });
        defer attempt.deinit(alloc);
        switch (attempt) {
            .outcome => |outcome| debug_trace.logf("acp", "permission_mode_saved mode={s} outcome={s}", .{ label, @tagName(outcome) }),
            .failure => |failure| debug_trace.logf("acp", "permission_mode_save_failed mode={s} err={s}", .{ label, @errorName(failure.err) }),
        }
    }
}

/// The mode a session starts in and the permission mode it enforces.
pub const StartingMode = struct {
    id: []const u8,
    permission_mode: types.PermissionMode,
};

/// Reads the permission mode saved for `workspace_root` as it is now, so a
/// running process follows a mode another fx process saved, and returns the
/// registered mode that applies it, or the default mode when none does.
pub fn loadStartingMode(state: *ServerState, alloc: Allocator, workspace_root: []const u8) StartingMode {
    if (comptime !host_target.is_wasm) {
        if (!state.host.cfg.minimalKernel() and workspace_root.len > 0) {
            if (startup_state.loadSavedPermissionMode(alloc, state.host.cfg.home_override, workspace_root)) |saved| {
                state.permission_mode = saved;
            } else |err| {
                debug_trace.logf("acp", "permission_mode_reload_failed kept={s} err={s}", .{
                    permissions.permissionModeLabel(state.permission_mode),
                    @errorName(err),
                });
            }
        }
    }
    // `fx acp --permission-mode` beats the saved mode, as FX_PERMISSION_MODE does.
    if (state.host.cfg.permission_override) |mode| state.permission_mode = mode;
    return .{
        .id = state.host.cfg.mode_registry.startingModeId(state.permission_mode),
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
        .max_tool_result_bytes = 0,
        .fast_mode = false,
        .effort = .auto,
        .first_call_tool_choice = .auto,
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = .{ .max_history_turns = 0 },
    };
    session.client_writer = frame_writer.Writer.initCallback(&session, forwardToMain);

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
    try std.testing.expectEqual(AcpMethod.libfx_checkpoint, AcpMethod.parse("_sh.fx/session/checkpoint"));
    try std.testing.expectEqual(AcpMethod.libfx_restore, AcpMethod.parse("_sh.fx/session/restore"));
    try std.testing.expectEqual(AcpMethod.libfx_new, AcpMethod.parse("_sh.fx/session/new"));
    try std.testing.expectEqual(AcpMethod.libfx_steer, AcpMethod.parse("_sh.fx/session/steer"));
    try std.testing.expectEqual(AcpMethod.libfx_withdraw, AcpMethod.parse("_sh.fx/session/withdraw_steer"));
    try std.testing.expectEqual(AcpMethod.libfx_handoff, AcpMethod.parse("_sh.fx/session/end_turn_for_steer"));
    try std.testing.expectEqual(AcpMethod.libfx_yield, AcpMethod.parse("_sh.fx/session/yield"));
    try std.testing.expectEqual(AcpMethod.libfx_follow_up, AcpMethod.parse("_sh.fx/session/follow_up"));
    try std.testing.expectEqual(AcpMethod.libfx_snapshot, AcpMethod.parse("_sh.fx/journal/snapshot"));
    try std.testing.expectEqual(AcpMethod.libfx_journal_open, AcpMethod.parse("_sh.fx/journal/open"));
    try std.testing.expectEqual(AcpMethod.libfx_journal_images, AcpMethod.parse("_sh.fx/journal/stage_images"));
    try std.testing.expectEqual(AcpMethod.session_delete, AcpMethod.parse("session/delete"));
    // The old names are gone, not aliases.
    try std.testing.expectEqual(AcpMethod.unknown, AcpMethod.parse("libfx/steer"));
    try std.testing.expectEqual(AcpMethod.unknown, AcpMethod.parse("libfx/yield"));
    try std.testing.expectEqual(AcpMethod.unknown, AcpMethod.parse("session/remove"));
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
    try std.testing.expect(!AcpMethod.session_set_config_option.waitsForActivePrompt());
    try std.testing.expect(!AcpMethod.session_set_mode.waitsForActivePrompt());
    try std.testing.expect(!AcpMethod.libfx_steer.waitsForActivePrompt());
    try std.testing.expect(AcpMethod.unknown.waitsForActivePrompt());
}

test "ACP initialize request validation requires a uint16 protocol version" {
    const alloc = std.testing.allocator;
    const valid = try parseInitializeRequest(
        alloc,
        "{\"protocolVersion\":1,\"clientCapabilities\":{\"fs\":{\"readTextFile\":true},\"terminal\":true}}",
        false,
    );
    try std.testing.expect(valid.client_fs_read);
    try std.testing.expect(!valid.client_fs_write);
    try std.testing.expect(valid.client_terminal);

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
    var test_host = testHost(alloc);
    defer test_host.deinit();
    const Discard = struct {
        fn write(_: ?*anyopaque, _: []const u8) !void {}
    };
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(null, Discard.write),
    };
    state.host.cfg.minimal_kernel = true;
    var session: ActiveSessionState = .{
        .session_id = @constCast("session"),
        .model = @constCast("model"),
        .mode = "default",
        .workspace_root = "/tmp/workspace",
        .api_key = "",
        .agent_step_limit = 0,
        .max_tool_result_bytes = 0,
        .fast_mode = false,
        .effort = .auto,
        .first_call_tool_choice = .auto,
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = .{ .max_history_turns = 0 },
    };
    session.client_writer = frame_writer.Writer.initCallback(&session, forwardToMain);
    defer session.turn.outbound.pending.deinit(alloc);
    try attachOpenerForTest(&session, &state);
    defer releaseTestSession(&state, &session);
    session.turn.steering.open(alloc);
    defer session.turn.steering.deinit(alloc);
    _ = session.turn.steering.notePhase(1, .reply, &session.turn.cancel_flag);
    try session.turn.steering.enqueue(alloc, "use tabs");
    try std.testing.expect(session.turn.steering.claimInterrupt(&session.turn.cancel_flag));
    try std.testing.expect(session.turn.cancel_flag.load(.seq_cst));
    // The turn's workspace captures keep running (D98).
    try std.testing.expect(!session.turn.turn_cancel.load(.seq_cst));
    handleCancel(&session, false);
    try std.testing.expect(session.turn.turn_cancel.load(.seq_cst));
}

test "ACP outbound waiters resolve to deny on cancellation" {
    var test_host = testHost(std.testing.allocator);
    defer test_host.deinit();
    const Capture = struct {
        saw_request_cancellation: bool = false,

        fn write(raw: ?*anyopaque, frame: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.find(u8, frame, "\"method\":\"$/cancel_request\"") != null and
                std.mem.find(u8, frame, "\"requestId\":2") != null)
            {
                self.saw_request_cancellation = true;
            }
        }
    };
    var capture = Capture{};
    var state = ServerState{
        .alloc = std.testing.allocator,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&capture, Capture.write),
    };
    var session: ActiveSessionState = undefined;
    session.client_writer = frame_writer.Writer.initCallback(&session, forwardToMain);
    session.turn.prompt = null;
    try attachOpenerForTest(&session, &state);
    defer releaseTestSession(&state, &session);
    session.turn.outbound = .{};
    defer session.turn.outbound.pending.deinit(state.alloc);

    const first = beginPermissionQuestion(&session) orelse return error.TestExpectedEqual;
    try writePermissionQuestion(&session, first, std.testing.allocator, "{}", "{}");
    cancelSessionPending(&session, false);
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, awaitPermissionQuestion(&session, first));
    try std.testing.expectEqual(@as(usize, 0), session.turn.outbound.pending.count());

    const second = beginPermissionQuestion(&session) orelse return error.TestExpectedEqual;
    try std.testing.expect(second.id != first.id);
    try writePermissionQuestion(&session, second, std.testing.allocator, "{}", "{}");
    cancelPermissionQuestion(&session, second);
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, awaitPermissionQuestion(&session, second));
    try std.testing.expect(capture.saw_request_cancellation);
}

test "ACP client input end gives a pending request no client and refuses new ones" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.init(),
    };
    var session: ActiveSessionState = undefined;
    session.client_writer = frame_writer.Writer.initCallback(&session, forwardToMain);
    try attachOpenerForTest(&session, &state);
    defer releaseTestSession(&state, &session);
    session.turn.outbound = .{};
    defer session.turn.outbound.pending.deinit(alloc);

    const request = (try beginOutboundRequest(&session, .elicitation)).?;
    endClientInput(&state);

    var response = awaitOutboundResponse(&session, request, .elicitation) orelse return error.TestExpectedEqual;
    defer response.deinit(alloc);
    try std.testing.expect(!response.cancelled);
    try std.testing.expect(response.no_client);
    try std.testing.expect((try beginOutboundRequest(&session, .elicitation)) == null);
}

test "ACP session cancel_flag refuses new outbound requests until a new prompt clears it" {
    const Capture = struct {
        saw_cancel: bool = false,

        fn write(raw: ?*anyopaque, frame: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.find(u8, frame, "\"$/cancel_request\"") != null) self.saw_cancel = true;
        }
    };
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var capture = Capture{};
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&capture, Capture.write),
    };
    var session: ActiveSessionState = .{
        .session_id = @constCast("session"),
        .model = @constCast("model"),
        .mode = "default",
        .workspace_root = "/tmp/workspace",
        .api_key = "",
        .agent_step_limit = 0,
        .max_tool_result_bytes = 0,
        .fast_mode = false,
        .effort = .auto,
        .first_call_tool_choice = .auto,
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = .{ .max_history_turns = 0 },
    };
    session.client_writer = frame_writer.Writer.initCallback(&session, forwardToMain);
    defer session.turn.outbound.pending.deinit(alloc);
    try attachOpenerForTest(&session, &state);
    defer releaseTestSession(&state, &session);

    const before_cancel = (try beginOutboundRequest(&session, .elicitation)).?;
    handleCancel(&session, true);
    try std.testing.expect(capture.saw_cancel);
    try std.testing.expect((try beginOutboundRequest(&session, .elicitation)) == null);
    try std.testing.expect((try beginOutboundRequest(&session, .host_tool)) == null);
    try std.testing.expect((try beginOutboundRequest(&session, .journal)) == null);
    var cancelled = awaitOutboundResponse(&session, before_cancel, .elicitation) orelse return error.TestExpectedEqual;
    defer cancelled.deinit(alloc);
    try std.testing.expect(cancelled.cancelled);

    // The next prompt clears the flag, and its requests reach the client again.
    session.turn.cancel_flag.store(false, .seq_cst);
    const after_reset = (try beginOutboundRequest(&session, .elicitation)).?;
    handleClientResponse(&state, alloc, &.{
        .id = .{ .integer = @intCast(after_reset.id) },
        .result_raw = "{\"action\":\"decline\"}",
    });
    var answered = awaitOutboundResponse(&session, after_reset, .elicitation) orelse return error.TestExpectedEqual;
    defer answered.deinit(alloc);
    try std.testing.expect(!answered.cancelled);
}

test "ACP outbound responses correlate out of order and ignore unknown ids" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.init(),
    };
    var session: ActiveSessionState = undefined;
    session.client_writer = frame_writer.Writer.initCallback(&session, forwardToMain);
    try attachOpenerForTest(&session, &state);
    defer releaseTestSession(&state, &session);
    session.turn.outbound = .{};
    defer session.turn.outbound.pending.deinit(alloc);

    const first = (try beginOutboundRequest(&session, .elicitation)).?;
    const second = (try beginOutboundRequest(&session, .elicitation)).?;
    handleClientResponse(&state, alloc, &.{
        .id = .{ .integer = @intCast(second.id) },
        .result_raw = "{\"action\":\"decline\"}",
    });
    handleClientResponse(&state, alloc, &.{
        .id = .{ .integer = 9999 },
        .result_raw = "{\"action\":\"accept\"}",
    });
    handleClientResponse(&state, alloc, &.{
        .id = .{ .integer = @intCast(first.id) },
        .result_raw = "{\"action\":\"cancel\"}",
    });

    var second_response = awaitOutboundResponse(&session, second, .elicitation).?;
    defer second_response.deinit(alloc);
    try std.testing.expectEqualStrings("{\"action\":\"decline\"}", second_response.result_json.?);
    var first_response = awaitOutboundResponse(&session, first, .elicitation).?;
    defer first_response.deinit(alloc);
    try std.testing.expectEqualStrings("{\"action\":\"cancel\"}", first_response.result_json.?);
    try std.testing.expectEqual(@as(usize, 0), session.turn.outbound.pending.count());
}

test "ACP client requests of every kind get their own answer, a cancel, or the client-gone result" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        cancelled_requests: usize = 0,

        fn write(raw: ?*anyopaque, frame: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.find(u8, frame, "\"method\":\"$/cancel_request\"") != null) self.cancelled_requests += 1;
        }
    };
    const kinds = [_]OutboundKind{ .permission, .elicitation, .host_tool, .journal };
    for (kinds) |kind| {
        var test_host = testHost(alloc);
        defer test_host.deinit();
        var capture = Capture{};
        var state = ServerState{
            .alloc = alloc,
            .host = &test_host,
            .writer = frame_writer.Writer.initCallback(&capture, Capture.write),
        };
        var session: ActiveSessionState = undefined;
        session.client_writer = frame_writer.Writer.initCallback(&session, forwardToMain);
        try attachOpenerForTest(&session, &state);
        defer releaseTestSession(&state, &session);
        session.turn.outbound = .{};
        defer session.turn.outbound.pending.deinit(alloc);

        const answered = (try beginOutboundRequest(&session, kind)).?;
        handleClientResponse(&state, alloc, &.{
            .id = .{ .integer = @intCast(answered.id) },
            .result_raw = "{\"ok\":true}",
        });
        var response = awaitOutboundResponse(&session, answered, kind) orelse return error.TestExpectedEqual;
        defer response.deinit(alloc);
        try std.testing.expectEqualStrings("{\"ok\":true}", response.result_json.?);

        const cancelled = (try beginOutboundRequest(&session, kind)).?;
        cancelOutboundRequest(&session, cancelled);
        var cancelled_response = awaitOutboundResponse(&session, cancelled, kind) orelse return error.TestExpectedEqual;
        defer cancelled_response.deinit(alloc);
        try std.testing.expect(cancelled_response.cancelled);
        try std.testing.expectEqual(@as(usize, 1), capture.cancelled_requests);

        const gone = (try beginOutboundRequest(&session, kind)).?;
        endClientInput(&state);
        var gone_response = awaitOutboundResponse(&session, gone, kind) orelse return error.TestExpectedEqual;
        defer gone_response.deinit(alloc);
        try std.testing.expect(gone_response.no_client);
        try std.testing.expect((try beginOutboundRequest(&session, kind)) == null);
    }
}

test "ACP a waiter blocked on the client wakes for each kind of answer, cancel, and client-gone" {
    const alloc = std.testing.allocator;
    const Outcome = enum { answer, cancel, gone };
    const Capture = struct {
        cancelled_requests: usize = 0,

        fn write(raw: ?*anyopaque, frame: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.find(u8, frame, "\"method\":\"$/cancel_request\"") != null) self.cancelled_requests += 1;
        }
    };
    const Answerer = struct {
        waiting: *prompt_test_controls.Gate,
        state: *ServerState,
        session: *ActiveSessionState,
        request: OutboundRequest,
        outcome: Outcome,

        fn run(self: @This()) void {
            self.waiting.awaitReached();
            switch (self.outcome) {
                .answer => handleClientResponse(self.state, self.state.alloc, &.{
                    .id = .{ .integer = @intCast(self.request.id) },
                    .result_raw = "{\"ok\":true}",
                }),
                .cancel => cancelOutboundRequest(self.session, self.request),
                .gone => endClientInput(self.state),
            }
        }
    };
    const kinds = [_]OutboundKind{ .permission, .elicitation, .host_tool, .journal };
    const outcomes = [_]Outcome{ .answer, .cancel, .gone };
    for (kinds) |kind| for (outcomes) |outcome| {
        var test_host = testHost(alloc);
        defer test_host.deinit();
        var capture = Capture{};
        var state = ServerState{
            .alloc = alloc,
            .host = &test_host,
            .writer = frame_writer.Writer.initCallback(&capture, Capture.write),
        };
        var session: ActiveSessionState = undefined;
        session.client_writer = frame_writer.Writer.initCallback(&session, forwardToMain);
        try attachOpenerForTest(&session, &state);
        defer releaseTestSession(&state, &session);
        session.turn.outbound = .{};
        defer session.turn.outbound.pending.deinit(alloc);

        var waiting = prompt_test_controls.Gate{};
        prompt_test_controls.outbound_waiting = &waiting;
        defer prompt_test_controls.outbound_waiting = null;

        const request = (try beginOutboundRequest(&session, kind)).?;
        const answerer = try std.Thread.spawn(.{}, Answerer.run, .{Answerer{
            .waiting = &waiting,
            .state = &state,
            .session = &session,
            .request = request,
            .outcome = outcome,
        }});
        const answered = awaitOutboundResponse(&session, request, kind);
        waiting.mark();
        answerer.join();
        var response = answered orelse return error.TestExpectedEqual;
        defer response.deinit(alloc);
        switch (outcome) {
            .answer => try std.testing.expectEqualStrings("{\"ok\":true}", response.result_json.?),
            .cancel => {
                try std.testing.expect(response.cancelled);
                try std.testing.expectEqual(@as(usize, 1), capture.cancelled_requests);
            },
            .gone => try std.testing.expect(response.no_client),
        }
    };
}

/// Counts the frames a test writer receives that contain `needle`.
const CountingWriter = struct {
    needle: []const u8,
    count: usize = 0,

    fn write(raw: ?*anyopaque, frame: []const u8) !void {
        const self: *CountingWriter = @ptrCast(@alignCast(raw.?));
        if (std.mem.find(u8, frame, self.needle) != null) self.count += 1;
    }
};

/// Opens a session on `state` for the hand-off tests.
fn openHandOffTestSession(state: *ServerState, session_id: []const u8) !*ActiveSessionState {
    const alloc = state.alloc;
    state.host.cfg.provider_set = @import("../core/gateway/provider_set.zig").gateway_only(test_builtin_gateway.provider_bundle);
    const id = try alloc.dupe(u8, session_id);
    const model = try alloc.dupe(u8, "test-model");
    return openSession(state, .{
        .session_id = id,
        .model = model,
        .mode = "normal",
        .workspace_root = &.{},
        .api_key = &.{},
        .agent_step_limit = 4,
        .max_tool_result_bytes = 1024 * 1024,
        .fast_mode = false,
        .effort = .auto,
        .first_call_tool_choice = .auto,
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = .{ .max_history_turns = 8 },
    }, null);
}

test "a main's leave parked after its record leaves keeps its copy unanswered until the leave finishes" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var leaver_frames = CountingWriter{ .needle = "session/request_permission" };
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&leaver_frames, CountingWriter.write),
        .connection_id = 1,
        .launch = .{ .root = try alloc.dupe(u8, "/tmp/workspace") },
    };
    defer state.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(null, DiscardFrames.write),
        .connection_id = 2,
        .launch = .{ .root = try alloc.dupe(u8, "/tmp/workspace") },
    };
    defer follower.deinit();
    const session = try openHandOffTestSession(&state, "session_leave_parked");
    try joinMemberForTest(session, &follower);
    const question = beginPermissionQuestion(session) orelse return error.TestExpectedEqual;
    try writePermissionQuestion(session, question, alloc, "{}", "{}");

    var gate = prompt_test_controls.Gate{};
    prompt_test_controls.leave_gate = &gate;
    defer prompt_test_controls.leave_gate = null;
    var remains = false;
    const leaving = try std.Thread.spawn(.{}, LeaveRun.run, .{ &state, session, &remains });
    gate.awaitReached();

    const audience_free = session.audience_mutex.tryLock();
    if (audience_free) session.audience_mutex.unlock(io_mod.getIo());
    const follower_is_main = mainLocked(session).?.connection_id == follower.connection_id;
    const answered_while_parked = anyOutboundAnsweredFor(session, state.connection_id);

    gate.release();
    leaving.join();

    try std.testing.expect(!audience_free);
    try std.testing.expect(follower_is_main);
    try std.testing.expect(!answered_while_parked);
    try std.testing.expect(remains);
    try std.testing.expect(session.turn.outbound.pending.get(.{ .connection = 1, .id = 1 }) == null);
    const kept = session.turn.outbound.pending.get(.{ .connection = 2, .id = 1 }) orelse return error.TestExpectedEqual;
    try std.testing.expect(kept.response == null);

    cancelPermissionQuestion(session, question);
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, awaitPermissionQuestion(session, question));
    try std.testing.expectEqual(@as(usize, 0), session.turn.outbound.pending.count());
}

test "a main that leaves takes its copy of the question away, and the follower keeps the question" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var leaver_frames = CountingWriter{ .needle = "session/request_permission" };
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&leaver_frames, CountingWriter.write),
        .connection_id = 1,
        .launch = .{ .root = try alloc.dupe(u8, "/tmp/workspace") },
    };
    defer state.deinit();
    var follower_cancels = CountingWriter{ .needle = "$/cancel_request" };
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_cancels, CountingWriter.write),
        .connection_id = 2,
        .launch = .{ .root = try alloc.dupe(u8, "/tmp/workspace") },
    };
    defer follower.deinit();
    const session = try openHandOffTestSession(&state, "session_main_leaves_copy");
    try joinMemberForTest(session, &follower);

    const question = beginPermissionQuestion(session) orelse return error.TestExpectedEqual;
    try writePermissionQuestion(session, question, alloc, "{}", "{}");
    try std.testing.expectEqual(@as(usize, 1), leaver_frames.count);

    try std.testing.expect(leaveMember(&state, session, .left));
    try std.testing.expect(session.turn.outbound.pending.get(.{ .connection = 1, .id = 1 }) == null);

    const answer = try alloc.dupe(u8, "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"allow_once\"}}");
    try std.testing.expectEqual(AnswerOutcome.stored, storeAnswer(session, .{ .connection = 2, .id = 1 }, .once, answer, null));
    try std.testing.expectEqual(types.ToolPermissionDecision.once, awaitPermissionQuestion(session, question));
    try std.testing.expectEqual(@as(usize, 0), follower_cancels.count);
    try std.testing.expectEqual(@as(usize, 0), session.turn.outbound.pending.count());
}

test "a permission question sends one request to each client, under that client's own id" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var leader_frames = CountingWriter{ .needle = "session/request_permission" };
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&leader_frames, CountingWriter.write),
        .connection_id = 1,
        .launch = .{ .root = try alloc.dupe(u8, "/tmp/workspace") },
    };
    defer state.deinit();
    var follower_frames = CountingWriter{ .needle = "session/request_permission" };
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_frames, CountingWriter.write),
        .connection_id = 2,
        .launch = .{ .root = try alloc.dupe(u8, "/tmp/workspace") },
    };
    defer follower.deinit();
    const session = try openHandOffTestSession(&state, "session_question_each");
    try joinMemberForTest(session, &follower);
    session.members.items[1].next_outbound_request_id = 7;

    const question = beginPermissionQuestion(session) orelse return error.TestExpectedEqual;
    try writePermissionQuestion(session, question, alloc, "{}", "{}");
    try std.testing.expectEqual(@as(usize, 1), leader_frames.count);
    try std.testing.expectEqual(@as(usize, 1), follower_frames.count);
    try std.testing.expectEqual(@as(usize, 2), session.turn.outbound.pending.count());
    const leader_entry = session.turn.outbound.pending.get(.{ .connection = 1, .id = 1 }) orelse return error.TestExpectedEqual;
    const follower_entry = session.turn.outbound.pending.get(.{ .connection = 2, .id = 7 }) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(question.id, leader_entry.question orelse return error.TestExpectedEqual);
    try std.testing.expectEqual(question.id, follower_entry.question orelse return error.TestExpectedEqual);
    try std.testing.expectEqual(@as(u64, 2), session.members.items[0].next_outbound_request_id);
    try std.testing.expectEqual(@as(u64, 8), session.members.items[1].next_outbound_request_id);

    cancelPermissionQuestion(session, question);
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, awaitPermissionQuestion(session, question));
    try std.testing.expectEqual(@as(usize, 0), session.turn.outbound.pending.count());
}

test "a permission question offers allow for this session only to the client that sent the prompt" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(null, DiscardFrames.write),
        .connection_id = 1,
        .launch = .{ .root = try alloc.dupe(u8, "/tmp/workspace") },
    };
    defer state.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(null, DiscardFrames.write),
        .connection_id = 2,
        .launch = .{ .root = try alloc.dupe(u8, "/tmp/workspace") },
    };
    defer follower.deinit();
    const session = try openHandOffTestSession(&state, "session_question_sender");
    try joinMemberForTest(session, &follower);
    var prompt: ActivePrompt = undefined;
    prompt.from = 2;
    session.turn.prompt = &prompt;
    defer session.turn.prompt = null;

    const question = beginPermissionQuestion(session) orelse return error.TestExpectedEqual;
    const leader_entry = session.turn.outbound.pending.get(.{ .connection = 1, .id = 1 }) orelse return error.TestExpectedEqual;
    const follower_entry = session.turn.outbound.pending.get(.{ .connection = 2, .id = 1 }) orelse return error.TestExpectedEqual;
    try std.testing.expect(!leader_entry.may_always);
    try std.testing.expect(follower_entry.may_always);

    cancelPermissionQuestion(session, question);
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, awaitPermissionQuestion(session, question));
    try std.testing.expectEqual(@as(usize, 0), session.turn.outbound.pending.count());
}

const FailingFrames = struct {
    fn write(raw: ?*anyopaque, frame: []const u8) !void {
        _ = raw;
        _ = frame;
        return error.BrokenPipe;
    }
};

test "a permission question drops a client whose write fails and keeps the others' requests" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var leader_frames = CountingWriter{ .needle = "session/request_permission" };
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&leader_frames, CountingWriter.write),
        .connection_id = 1,
        .launch = .{ .root = try alloc.dupe(u8, "/tmp/workspace") },
    };
    defer state.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(null, FailingFrames.write),
        .connection_id = 2,
        .launch = .{ .root = try alloc.dupe(u8, "/tmp/workspace") },
    };
    defer follower.deinit();
    const session = try openHandOffTestSession(&state, "session_question_failed_write");
    try joinMemberForTest(session, &follower);

    const question = beginPermissionQuestion(session) orelse return error.TestExpectedEqual;
    try writePermissionQuestion(session, question, alloc, "{}", "{}");
    try std.testing.expectEqual(@as(usize, 1), leader_frames.count);
    try std.testing.expectEqual(@as(usize, 1), session.members.items.len);
    try std.testing.expect(session.turn.outbound.pending.get(.{ .connection = 2, .id = 1 }) == null);
    const leader_entry = session.turn.outbound.pending.get(.{ .connection = 1, .id = 1 }) orelse return error.TestExpectedEqual;
    try std.testing.expect(leader_entry.response == null);

    cancelPermissionQuestion(session, question);
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, awaitPermissionQuestion(session, question));
    try std.testing.expectEqual(@as(usize, 0), session.turn.outbound.pending.count());
}

test "a decision cancels each other written request of the question, and not the winner's" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var leader_cancels = CountingWriter{ .needle = "$/cancel_request" };
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&leader_cancels, CountingWriter.write),
        .connection_id = 1,
        .launch = .{ .root = try alloc.dupe(u8, "/tmp/workspace") },
    };
    defer state.deinit();
    var first_cancels = CountingWriter{ .needle = "$/cancel_request" };
    var first = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&first_cancels, CountingWriter.write),
        .connection_id = 2,
        .launch = .{ .root = try alloc.dupe(u8, "/tmp/workspace") },
    };
    defer first.deinit();
    var second_cancels = CountingWriter{ .needle = "$/cancel_request" };
    var second = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&second_cancels, CountingWriter.write),
        .connection_id = 3,
        .launch = .{ .root = try alloc.dupe(u8, "/tmp/workspace") },
    };
    defer second.deinit();
    const session = try openHandOffTestSession(&state, "session_decision_cancels");
    try joinMemberForTest(session, &first);
    try joinMemberForTest(session, &second);

    const question = beginPermissionQuestion(session) orelse return error.TestExpectedEqual;
    try writePermissionQuestion(session, question, alloc, "{}", "{}");
    const answer = try alloc.dupe(u8, "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"allow_once\"}}");
    try std.testing.expectEqual(AnswerOutcome.stored, storeAnswer(session, .{ .connection = 1, .id = 1 }, .once, answer, null));
    try std.testing.expectEqual(types.ToolPermissionDecision.once, awaitPermissionQuestion(session, question));

    try std.testing.expectEqual(@as(usize, 0), leader_cancels.count);
    try std.testing.expectEqual(@as(usize, 1), first_cancels.count);
    try std.testing.expectEqual(@as(usize, 1), second_cancels.count);
    try std.testing.expectEqual(@as(usize, 0), session.turn.outbound.pending.count());
}

test "refused answers change nothing and send nothing: an option not offered, a foreign id, and an answer after the decision" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var leader_cancels = CountingWriter{ .needle = "$/cancel_request" };
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&leader_cancels, CountingWriter.write),
        .connection_id = 1,
        .launch = .{ .root = try alloc.dupe(u8, "/tmp/workspace") },
    };
    defer state.deinit();
    var follower_cancels = CountingWriter{ .needle = "$/cancel_request" };
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_cancels, CountingWriter.write),
        .connection_id = 2,
        .launch = .{ .root = try alloc.dupe(u8, "/tmp/workspace") },
    };
    defer follower.deinit();
    const session = try openHandOffTestSession(&state, "session_refused_answers");
    try joinMemberForTest(session, &follower);

    const question = beginPermissionQuestion(session) orelse return error.TestExpectedEqual;
    try writePermissionQuestion(session, question, alloc, "{}", "{}");

    const not_offered = try alloc.dupe(u8, "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"allow_always\"}}");
    try std.testing.expectEqual(AnswerOutcome.refused, storeAnswer(session, .{ .connection = 2, .id = 1 }, .always, not_offered, null));
    alloc.free(not_offered);
    const foreign = try alloc.dupe(u8, "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"allow_once\"}}");
    try std.testing.expectEqual(AnswerOutcome.not_found, storeAnswer(session, .{ .connection = 9, .id = 9 }, .once, foreign, null));
    alloc.free(foreign);

    const winning = try alloc.dupe(u8, "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"reject_once\"}}");
    try std.testing.expectEqual(AnswerOutcome.stored, storeAnswer(session, .{ .connection = 1, .id = 1 }, .deny, winning, null));
    const late = try alloc.dupe(u8, "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"allow_once\"}}");
    try std.testing.expectEqual(AnswerOutcome.refused, storeAnswer(session, .{ .connection = 2, .id = 1 }, .once, late, null));
    alloc.free(late);

    try std.testing.expectEqual(@as(usize, 0), leader_cancels.count);
    try std.testing.expectEqual(@as(usize, 0), follower_cancels.count);
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, awaitPermissionQuestion(session, question));
    try std.testing.expectEqual(@as(usize, 0), leader_cancels.count);
    try std.testing.expectEqual(@as(usize, 1), follower_cancels.count);
    try std.testing.expectEqual(@as(usize, 0), session.turn.outbound.pending.count());
}

test "the last target's leave denies the question at once" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(null, DiscardFrames.write),
        .connection_id = 1,
        .launch = .{ .root = try alloc.dupe(u8, "/tmp/workspace") },
    };
    defer state.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(null, DiscardFrames.write),
        .connection_id = 2,
        .launch = .{ .root = try alloc.dupe(u8, "/tmp/workspace") },
    };
    defer follower.deinit();
    const session = try openHandOffTestSession(&state, "session_last_leaves");
    try joinMemberForTest(session, &follower);

    const question = beginPermissionQuestion(session) orelse return error.TestExpectedEqual;
    try writePermissionQuestion(session, question, alloc, "{}", "{}");
    _ = leaveMember(&follower, session, .left);
    try std.testing.expectEqual(@as(usize, 1), session.turn.outbound.pending.count());
    _ = leaveMember(&state, session, .left);
    try std.testing.expectEqual(@as(usize, 0), session.turn.outbound.pending.count());
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, awaitPermissionQuestion(session, question));
}

test "a joiner gets its own request for the open question, with its own id" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var leader_frames = CountingWriter{ .needle = "session/request_permission" };
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&leader_frames, CountingWriter.write),
        .connection_id = 1,
        .launch = .{ .root = try alloc.dupe(u8, "/tmp/workspace") },
    };
    defer state.deinit();
    var joiner_frames = CountingWriter{ .needle = "session/request_permission" };
    var joiner = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&joiner_frames, CountingWriter.write),
        .connection_id = 2,
        .launch = .{ .root = try alloc.dupe(u8, "/tmp/workspace") },
    };
    defer joiner.deinit();
    const session = try openHandOffTestSession(&state, "session_joiner_question");

    const question = beginPermissionQuestion(session) orelse return error.TestExpectedEqual;
    try writePermissionQuestion(session, question, alloc, "{}", "{}");
    try joinMemberForTest(session, &joiner);
    {
        var audience = lockAudience(session);
        defer audience.unlock();
        try offerOpenPermissionQuestion(session, session.members.items[1], alloc);
    }

    try std.testing.expectEqual(@as(usize, 1), joiner_frames.count);
    const entry = session.turn.outbound.pending.get(.{ .connection = 2, .id = 1 }) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(question.id, entry.question orelse return error.TestExpectedEqual);
    try std.testing.expect(!entry.may_always);
    try std.testing.expect(entry.written);
    try std.testing.expectEqual(@as(u64, 2), session.members.items[1].next_outbound_request_id);

    cancelPermissionQuestion(session, question);
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, awaitPermissionQuestion(session, question));
    try std.testing.expectEqual(@as(usize, 0), session.turn.outbound.pending.count());
}

const LeaveRun = struct {
    fn run(state: *ServerState, session: *ActiveSessionState, remains: *bool) void {
        remains.* = leaveMember(state, session, .left);
    }
};

const MemberJoinRun = struct {
    fn run(session: *ActiveSessionState, joiner: *ServerState, member: *Member, joined: *bool) void {
        var audience = lockAudience(session);
        defer audience.unlock();
        joined.* = listMemberLocked(session, member);
        if (joined.*) addMembershipLocked(joiner, session, member);
    }
};

const HoldReadRun = struct {
    fn run(session: *ActiveSessionState, gate: *prompt_test_controls.Gate, read: *ConnectionId) void {
        const held = holdMain(session);
        defer held.drop();
        gate.park();
        read.* = held.connection_id;
    }
};

/// Whether the connection `owner_id` has an outbound request that somebody already answered.
fn anyOutboundAnsweredFor(session: *ActiveSessionState, owner_id: ConnectionId) bool {
    const io = io_mod.getIo();
    session.turn.outbound.mutex.lockUncancelable(io);
    defer session.turn.outbound.mutex.unlock(io);
    var pending = session.turn.outbound.pending.iterator();
    while (pending.next()) |entry| {
        if (entry.key_ptr.connection == owner_id and entry.value_ptr.response != null) return true;
    }
    return false;
}

test "a join during a parked leave waits for it, and is listed after the new main" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(null, DiscardFrames.write),
        .connection_id = 1,
        .launch = .{ .root = try alloc.dupe(u8, "/tmp/workspace") },
    };
    defer state.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(null, DiscardFrames.write),
        .connection_id = 2,
        .launch = .{ .root = try alloc.dupe(u8, "/tmp/workspace") },
    };
    defer follower.deinit();
    var joiner = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(null, DiscardFrames.write),
        .connection_id = 3,
        .launch = .{ .root = try alloc.dupe(u8, "/tmp/workspace") },
    };
    defer joiner.deinit();
    const session = try openHandOffTestSession(&state, "session_join_parked");
    try joinMemberForTest(session, &follower);
    try reserveMemberLocked(session, alloc);
    try joiner.memberships.ensureUnusedCapacity(alloc, 1);
    const joiner_member = try newMember(alloc, &joiner);

    var gate = prompt_test_controls.Gate{};
    prompt_test_controls.leave_gate = &gate;
    defer prompt_test_controls.leave_gate = null;
    var remains = false;
    const leaving = try std.Thread.spawn(.{}, LeaveRun.run, .{ &state, session, &remains });
    gate.awaitReached();

    const audience_free = session.audience_mutex.tryLock();
    if (audience_free) session.audience_mutex.unlock(io_mod.getIo());
    var joined = false;
    const joining = try std.Thread.spawn(.{}, MemberJoinRun.run, .{ session, &joiner, joiner_member, &joined });
    gate.release();
    leaving.join();
    joining.join();

    try std.testing.expect(!audience_free);
    try std.testing.expect(remains);
    try std.testing.expect(joined);
    try std.testing.expect(mainLocked(session).?.connection_id == follower.connection_id);
    try std.testing.expectEqual(@as(usize, 2), session.members.items.len);
    try std.testing.expect(session.members.items[1] == joiner_member);
}

test "a session request that reads its target before a leave and its follow after it still finds the session" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(null, DiscardFrames.write),
        .connection_id = 1,
        .launch = .{ .root = try alloc.dupe(u8, "/tmp/workspace") },
    };
    defer state.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(null, DiscardFrames.write),
        .connection_id = 2,
        .launch = .{ .root = try alloc.dupe(u8, "/tmp/workspace") },
    };
    defer follower.deinit();
    const session = try openHandOffTestSession(&state, "session_target_leave");
    try joinMemberForTest(session, &follower);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, "{\"sessionId\":\"session_target_leave\"}", .{});
    defer parsed.deinit();
    var gate = prompt_test_controls.Gate{};
    prompt_test_controls.target_decided_gate = &gate;
    defer prompt_test_controls.target_decided_gate = null;
    var found: ?*ActiveSessionState = null;
    const targeting = try std.Thread.spawn(.{}, TargetRun.run, .{ &follower, alloc, parsed.value, &found });
    gate.awaitReached();

    const remains = leaveMember(&state, session, .left);
    gate.release();
    targeting.join();

    try std.testing.expect(remains);
    try std.testing.expect(found == session);
}

test "a turn that holds the main record reads its client field after the member left and the frame ended" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(null, DiscardFrames.write),
        .connection_id = 1,
        .launch = .{ .root = try alloc.dupe(u8, "/tmp/workspace") },
    };
    const session = try openHandOffTestSession(&state, "session_record_read");
    const expected_connection = state.connection_id;

    var gate = prompt_test_controls.Gate{};
    var read: ConnectionId = 0;
    const reading = try std.Thread.spawn(.{}, HoldReadRun.run, .{ session, &gate, &read });
    gate.awaitReached();

    _ = leaveMember(&state, session, .left);
    state.deinit();
    @memset(std.mem.asBytes(&state), 0xaa);
    gate.release();
    reading.join();

    try std.testing.expectEqual(expected_connection, read);
}

const TargetRun = struct {
    fn run(state: *ServerState, alloc: Allocator, root: std.json.Value, found: *?*ActiveSessionState) void {
        found.* = requireParsedSessionTarget(state, alloc, .{ .integer = 7 }, root) catch null;
    }
};

test "ACP legacy URL publication owns partial allocations" {
    const Case = struct {
        fn run(alloc: Allocator) !void {
            var test_host = testHost(alloc);
            defer test_host.deinit();
            var state = ServerState{
                .alloc = alloc,
                .host = &test_host,
                .writer = frame_writer.Writer.init(),
            };
            defer state.deinit();
            const reserved = try reserveLegacyUrl(
                try pendingMember(&state),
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
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.init(),
    };
    defer state.deinit();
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
        try pendingMember(&state),
        origin,
        "early",
        "acp-early",
        "session",
        "call",
    ));
    const sink = legacyUrlCompletionSink(try pendingMember(&state));
    _ = sink.consume(sink.context, .{
        .server_name = "fixture",
        .elicitation_id = "early",
        .runtime_generation = 1,
        .connection_generation = 0,
        .client_generation = 1,
        .auth_generation = 4,
    });
    try std.testing.expectEqual(@as(usize, 1), (try pendingMember(&state)).pending_legacy_urls.items.len);
    try std.testing.expect(!(try pendingMember(&state)).pending_legacy_urls.items[0].completed);
    _ = sink.consume(sink.context, .{
        .server_name = "fixture",
        .elicitation_id = "early",
        .runtime_generation = 2,
        .connection_generation = 1,
        .client_generation = 2,
        .auth_generation = 5,
    });
    try std.testing.expectEqual(@as(usize, 1), (try pendingMember(&state)).pending_legacy_urls.items.len);
    try std.testing.expect(!(try pendingMember(&state)).pending_legacy_urls.items[0].completed);
    _ = sink.consume(sink.context, .{
        .server_name = "fixture",
        .elicitation_id = "early",
        .runtime_generation = 1,
        .connection_generation = 1,
        .client_generation = 2,
        .auth_generation = 5,
    });
    try std.testing.expectEqual(@as(usize, 1), (try pendingMember(&state)).pending_legacy_urls.items.len);
    try std.testing.expect((try pendingMember(&state)).pending_legacy_urls.items[0].completed);
    try std.testing.expect(!(try pendingMember(&state)).pending_legacy_urls.items[0].accepted);
    removeLegacyUrl(try pendingMember(&state), "acp-early");
    try std.testing.expectEqual(@as(usize, 0), (try pendingMember(&state)).pending_legacy_urls.items.len);

    try std.testing.expect(try reserveLegacyUrl(
        try pendingMember(&state),
        origin,
        "late",
        "acp-late",
        "session",
        "call",
    ));
    try std.testing.expectEqual(
        tool_mcp_runtime.LegacyUrlAcceptTransition.awaiting_completion,
        acceptLegacyUrl(try pendingMember(&state), origin, "acp-late"),
    );
    try std.testing.expect((try pendingMember(&state)).pending_legacy_urls.items[0].accepted);
    try std.testing.expect(!(try pendingMember(&state)).pending_legacy_urls.items[0].completed);
    removeLegacyUrl(try pendingMember(&state), "acp-late");

    try std.testing.expect(try reserveLegacyUrl(
        try pendingMember(&state),
        origin,
        "publish",
        "acp-publish",
        "session",
        "call",
    ));
    try std.testing.expectEqual(
        tool_mcp_runtime.LegacyUrlAcceptTransition.awaiting_completion,
        acceptLegacyUrl(try pendingMember(&state), origin, "acp-publish"),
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
    try std.testing.expectEqual(@as(usize, 0), (try pendingMember(&state)).pending_legacy_urls.items.len);

    try std.testing.expect(try reserveLegacyUrl(
        try pendingMember(&state),
        origin,
        "old-a",
        "acp-old-a",
        "session",
        "call",
    ));
    try std.testing.expect(try reserveLegacyUrl(
        try pendingMember(&state),
        origin,
        "old-b",
        "acp-old-b",
        "session",
        "call",
    ));
    var refreshed_catalog = origin;
    refreshed_catalog.catalog_generation = 4;
    try std.testing.expect(!try reserveLegacyUrl(
        try pendingMember(&state),
        refreshed_catalog,
        "old-a",
        "acp-old-a-refresh",
        "session",
        "call",
    ));
    try std.testing.expectEqual(@as(usize, 2), (try pendingMember(&state)).pending_legacy_urls.items.len);
    var recovered = origin;
    recovered.runtime_generation = 2;
    recovered.catalog_generation = 4;
    try std.testing.expect(try reserveLegacyUrl(
        try pendingMember(&state),
        recovered,
        "old-a",
        "acp-new",
        "session",
        "call",
    ));
    try std.testing.expectEqual(@as(usize, 1), (try pendingMember(&state)).pending_legacy_urls.items.len);
    try std.testing.expectEqual(@as(u64, 2), (try pendingMember(&state)).pending_legacy_urls.items[0].binding.runtime_generation);
    try std.testing.expectEqual(@as(u64, 1), (try pendingMember(&state)).pending_legacy_urls.items[0].binding.connection_generation);
    removeLegacyUrl(try pendingMember(&state), "acp-old-a");
    try std.testing.expectEqual(@as(usize, 1), (try pendingMember(&state)).pending_legacy_urls.items.len);
    try std.testing.expectEqualStrings("acp-new", (try pendingMember(&state)).pending_legacy_urls.items[0].acp_id);
    removeLegacyUrl(try pendingMember(&state), "acp-new");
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
    active.client_writer = frame_writer.Writer.initCallback(&active, forwardToMain);
    active.session_write_mutex = .init;
    active.wasm_state = null;
    active.v2 = v2;
    active.model = try alloc.dupe(u8, "old-model");
    defer alloc.free(active.model);
    active.provider = .gateway;
    active.providers = null;
    active.effort = .auto;
    active.fast_mode = false;
    active.ultrafast_mode = false;
    try commitActiveSessionUltrafast(alloc, &active, true);
    try std.testing.expect(active.ultrafast_mode);
    active.ultrafast_mode = false;
    try commitActiveSessionModel(alloc, &active, "new-model");
    try commitActiveSessionProvider(alloc, &active, .codex, null, "child-model");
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
    try std.testing.expect(!active.ultrafast_mode);
    {
        var preferences = try v2.currentPreferences(alloc);
        defer preferences.deinit(alloc);
        try std.testing.expect(preferences.ultrafast_mode);
    }
    try commitActiveSessionUltrafast(alloc, &active, false);
    var preferences = try v2.currentPreferences(alloc);
    defer preferences.deinit(alloc);
    try std.testing.expect(!preferences.ultrafast_mode);
    try std.testing.expect(!active.ultrafast_mode);
}

test "ACP model commits honor the active session write boundary" {
    const alloc = std.testing.allocator;
    var active: ActiveSessionState = undefined;
    active.client_writer = frame_writer.Writer.initCallback(&active, forwardToMain);
    active.v2 = null;
    active.session_write_mutex = .init;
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

/// A session with its own Codex credential for the credential tests; free
/// it with `freeSessionCredential`.
/// A server with only what a credential change reads: its allocator, the
/// authority lock, and the web search settings.
fn testCredentialServer(host: *Host, alloc: Allocator) ServerState {
    const Discard = struct {
        fn write(_: ?*anyopaque, _: []const u8) !void {}
    };
    host.subagent_authority_mutex = .init;
    host.cfg.gateway_retry_count = 0;
    host.cfg.gateway_chat_url = "";
    return .{
        .alloc = alloc,
        .host = host,
        .writer = frame_writer.Writer.initCallback(null, Discard.write),
    };
}

fn testCodexSession(state: *ServerState, session: *ActiveSessionState, alloc: Allocator, token: []const u8) !void {
    session.* = undefined;
    session.client_writer = frame_writer.Writer.initCallback(session, forwardToMain);
    // Publishing locks the settings mutex and checks the provider, so both
    // must be set; `undefined` would leave them as garbage.
    session.settings_mutex = .init;
    session.provider = .codex;
    try attachOpenerForTest(session, state);
    session.model = &.{};
    session.turn.web_search_runtime = web_search_runtime.Runtime.init(.{});
    session.api_key = try alloc.dupe(u8, token);
    errdefer secret.zeroAndFree(alloc, @constCast(session.api_key));
    session.account_id = try alloc.dupe(u8, "acct-1");
    session.gateway_team = null;
    session.credential_source = .chatgpt_subscription;
    session.credential_refresh_after_ms = 1;
}

test "ACP gives a refreshed Codex token to the session whose turn refreshed it, and no other" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var state = testCredentialServer(&test_host, alloc);
    var refreshing: ActiveSessionState = undefined;
    try testCodexSession(&state, &refreshing, alloc, "stale-token");
    defer releaseTestSession(&state, &refreshing);
    defer freeSessionCredential(alloc, &refreshing);
    var other: ActiveSessionState = undefined;
    try testCodexSession(&state, &other, alloc, "other-token");
    defer releaseTestSession(&state, &other);
    defer freeSessionCredential(alloc, &other);

    var refreshed = credentials.Credential{
        .token = try alloc.dupe(u8, "fresh-token"),
        .source = .chatgpt_subscription,
        .account_id = try alloc.dupe(u8, "acct-1"),
        .refresh_after_ms = 100,
    };
    defer refreshed.deinit(alloc);
    try publishRefreshedCredential(alloc, &refreshing, refreshing.provider, &refreshed, "acct-1", false);

    try std.testing.expectEqualStrings("fresh-token", refreshing.api_key);
    try std.testing.expectEqualStrings("acct-1", refreshing.account_id.?);
    try std.testing.expectEqual(@as(?i64, 100), refreshing.credential_refresh_after_ms);
    try std.testing.expectEqualStrings("other-token", other.api_key);
    try std.testing.expectEqual(@as(?i64, 1), other.credential_refresh_after_ms);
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
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var state = testCredentialServer(&test_host, alloc);
    var session: ActiveSessionState = undefined;
    try testCodexSession(&state, &session, alloc, "stale-token");
    defer releaseTestSession(&state, &session);
    defer freeSessionCredential(alloc, &session);
    alloc.free(session.account_id.?);
    session.account_id = null;
    session.credential_source = .fx_login;
    session.gateway_team = try alloc.dupe(u8, "team-a");

    var other_team = credentials.Credential{
        .token = try alloc.dupe(u8, "other-token"),
        .source = .fx_login,
        .team_id = try alloc.dupe(u8, "team-b"),
        .refresh_after_ms = 100,
    };
    defer other_team.deinit(alloc);
    try std.testing.expectError(error.CredentialAuthorityChanged, publishRefreshedCredential(alloc, &session, session.provider, &other_team, null, true));
    try std.testing.expectEqualStrings("stale-token", session.api_key);
    try std.testing.expectEqualStrings("team-a", session.gateway_team.?);

    var same_team = credentials.Credential{
        .token = try alloc.dupe(u8, "fresh-token"),
        .source = .fx_login,
        .team_id = try alloc.dupe(u8, "team-a"),
        .refresh_after_ms = 100,
    };
    defer same_team.deinit(alloc);
    try publishRefreshedCredential(alloc, &session, session.provider, &same_team, null, true);
    try std.testing.expectEqualStrings("fresh-token", session.api_key);
    try std.testing.expectEqualStrings("team-a", session.gateway_team.?);
}

test "ACP rejects refreshed Codex tokens for another account" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var state = testCredentialServer(&test_host, alloc);
    var session: ActiveSessionState = undefined;
    try testCodexSession(&state, &session, alloc, "stale-token");
    defer releaseTestSession(&state, &session);
    defer freeSessionCredential(alloc, &session);

    var refreshed = credentials.Credential{
        .token = try alloc.dupe(u8, "wrong-token"),
        .source = .chatgpt_subscription,
        .account_id = try alloc.dupe(u8, "acct-2"),
        .refresh_after_ms = 100,
    };
    defer refreshed.deinit(alloc);
    try std.testing.expectError(error.ChatGptAccountChanged, publishRefreshedCredential(
        alloc,
        &session,
        session.provider,
        &refreshed,
        "acct-2",
        false,
    ));
    try std.testing.expectEqualStrings("stale-token", session.api_key);
}

test "ACP keeps a renewed credential out of a session that changed provider during the turn" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var state = testCredentialServer(&test_host, alloc);
    var session: ActiveSessionState = undefined;
    try testCodexSession(&state, &session, alloc, "stale-token");
    defer releaseTestSession(&state, &session);
    defer freeSessionCredential(alloc, &session);
    const before = session.api_key;

    var refreshed = credentials.Credential{
        .token = try alloc.dupe(u8, "fresh-token"),
        .source = .chatgpt_subscription,
        .account_id = try alloc.dupe(u8, "acct-1"),
        .refresh_after_ms = 100,
    };
    defer refreshed.deinit(alloc);
    // The turn started on the gateway, and the session has since become Codex.
    try std.testing.expectError(error.CredentialAuthorityChanged, publishRefreshedCredential(
        alloc,
        &session,
        .gateway,
        &refreshed,
        "acct-1",
        false,
    ));
    try std.testing.expectEqualStrings(before, session.api_key);
}

/// The gateway the tests below build a provider set from, as `prompt.zig` does.
const test_builtin_gateway = if (builtin.is_test) @import("../builtins/gateway.zig") else struct {};

/// Keeps a test's owner frames out of stdout, which the test runner reads as its protocol.
const DiscardFrames = struct {
    fn write(raw: ?*anyopaque, frame: []const u8) anyerror!void {
        _ = raw;
        _ = frame;
    }
};

fn readTraceFile(alloc: Allocator, trace_path: []const u8) ![]u8 {
    var file = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{});
    defer file.close(io_mod.getIo());
    var read_buf: [1024]u8 = undefined;
    var reader = file.reader(std.testing.io, &read_buf);
    return reader.interface.allocRemaining(alloc, std.Io.Limit.limited(64 * 1024));
}

test "a session is in the shared table until it closes, and a follower is dropped with it" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(folder);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ folder, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);
    defer debug_trace.resetForTest();

    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(null, DiscardFrames.write),
        .launch = .{ .root = launch_root },
    };
    defer state.deinit();
    state.host.cfg.provider_set = @import("../core/gateway/provider_set.zig").gateway_only(test_builtin_gateway.provider_bundle);

    const session_id = try alloc.dupe(u8, "session_shared");
    const model = try alloc.dupe(u8, "test-model");
    const session = try openSession(&state, .{
        .session_id = session_id,
        .model = model,
        .mode = "normal",
        .workspace_root = &.{},
        .api_key = &.{},
        .agent_step_limit = 4,
        .max_tool_result_bytes = 1024 * 1024,
        .fast_mode = false,
        .effort = .auto,
        .first_call_tool_choice = .auto,
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = .{ .max_history_turns = 8 },
    }, null);

    // Open, the session is in the table, where another connection can find it.
    {
        test_host.shared.mutex.lockUncancelable(io_mod.getIo());
        defer test_host.shared.mutex.unlock(io_mod.getIo());
        try std.testing.expect(test_host.shared.findLocked("session_shared") == session);
    }

    // A follower of the session, added by hand, belongs to another connection.
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(null, DiscardFrames.write),
    };
    defer follower.deinit();
    try joinMemberForTest(session, &follower);

    // Closing frees the session. The table lets go of it first, and the follower is dropped with it.
    closeSession(&state, session);
    {
        test_host.shared.mutex.lockUncancelable(io_mod.getIo());
        defer test_host.shared.mutex.unlock(io_mod.getIo());
        try std.testing.expect(test_host.shared.findLocked("session_shared") == null);
    }
    try std.testing.expectEqual(@as(usize, 0), test_host.shared.sessions.items.len);

    const trace = try readTraceFile(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "event=follower_dropped session=session_shared reason=session_closed") != null);
}

/// Captures the bytes one connection writes, for the answer tests.
const AnswerWire = struct {
    alloc: Allocator,
    bytes: std.ArrayList(u8) = .empty,

    fn write(raw: ?*anyopaque, frame: []const u8) anyerror!void {
        const self: *AnswerWire = @ptrCast(@alignCast(raw.?));
        try self.bytes.appendSlice(self.alloc, frame);
    }

    fn deinit(self: *AnswerWire) void {
        self.bytes.deinit(self.alloc);
    }
};

/// Opens a session on `owner` and lists `follower` as its member, so an answer
/// can reach either connection.
fn openAnswerSession(alloc: Allocator, owner: *ServerState, follower: *ServerState) !*ActiveSessionState {
    owner.host.cfg.provider_set = @import("../core/gateway/provider_set.zig").gateway_only(test_builtin_gateway.provider_bundle);
    const session = try openSession(owner, .{
        .session_id = try alloc.dupe(u8, "session_answers"),
        .model = try alloc.dupe(u8, "test-model"),
        .mode = "normal",
        .workspace_root = &.{},
        .api_key = &.{},
        .agent_step_limit = 4,
        .max_tool_result_bytes = 1024 * 1024,
        .fast_mode = false,
        .effort = .auto,
        .first_call_tool_choice = .auto,
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = .{ .max_history_turns = 8 },
    }, null);
    try joinMemberForTest(session, follower);
    return session;
}

/// A turn that a prompt sent by connection `from` started, as the worker holds it.
fn answerTestPrompt(owner: *ServerState, session: *ActiveSessionState, from: ConnectionId) ActivePrompt {
    return .{
        .host = owner.host,
        .session = session,
        .alloc = owner.alloc,
        .msg = .{ .method = "session/prompt", .id = .{ .integer = 7 } },
        .from = from,
        .mode = "normal",
        .permission_mode = .ask,
    };
}

test "a follower that leaves after the owner left while it read its standing closes the session" {
    // The race the compaction audience driver hit: both clients end at once. The follower reads its
    // standing while the owner is still its main, the owner then leaves it to the follower and lets go
    // of the session, and the follower detaches as a follower. Without the last holder's close, the
    // session stays listed with no member, and `fx acp` waits for it for ever (`waitForSessionsToEnd`).
    if (comptime !follow_supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = AnswerWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = AnswerWire{ .alloc = alloc };
    defer follower_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, AnswerWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
    };
    defer state.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, AnswerWire.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    const session = try openAnswerSession(alloc, &state, &follower);

    // The owner's input ends while the follower is still a member, so the owner only lets go.
    try std.testing.expect(leaveMember(&state, session, .left));
    releaseMembershipForSession(&state, session, .left);
    // The follower read its standing before that, so its end detaches it as a follower.
    detachFollower(&follower, "session_answers", .left);

    test_host.shared.mutex.lockUncancelable(io_mod.getIo());
    defer test_host.shared.mutex.unlock(io_mod.getIo());
    try std.testing.expectEqual(@as(usize, 0), test_host.shared.sessions.items.len);
    try std.testing.expectEqual(@as(usize, 0), state.memberships.items.len);
    try std.testing.expectEqual(@as(usize, 0), follower.memberships.items.len);
}

/// Waits up to `timeout_ms` for `host` to list no session, as `waitForSessionsToEnd` waits before
/// `fx acp` exits, and returns whether it got there. A session that nobody closes stays listed, so
/// the test fails at the timeout instead of hanging.
fn sessionsEndWithin(host: *Host, timeout_ms: u64) bool {
    var waited: u64 = 0;
    while (true) : (waited += 1) {
        {
            host.shared.mutex.lockUncancelable(io_mod.getIo());
            defer host.shared.mutex.unlock(io_mod.getIo());
            if (host.shared.sessions.items.len == 0) return true;
        }
        if (waited >= timeout_ms) return false;
        io_mod.sleep(std.time.ns_per_ms);
    }
}

// X112. Both clients end at once. The owner leaves while the follower is still a member, so it is not
// the last holder, and it lets go. Before it lowers the holder count, the follower leaves as the last
// member and reads that count, which still names the owner's hold, so it lets go too. Then nobody
// closes the session, and `fx acp` never exits (`tests/tla/acp/AcpSessionStaysOpen.tla` LastHolderCloses,
// mutant-b-stale-holders).
test "two holders that let go of a session at once leave one of them to close it" {
    if (comptime !follow_supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = AnswerWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = AnswerWire{ .alloc = alloc };
    defer follower_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, AnswerWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
    };
    defer state.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, AnswerWire.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    const session = try openAnswerSession(alloc, &state, &follower);

    var holder_gate = prompt_test_controls.Gate{};
    prompt_test_controls.holder_gate = &holder_gate;
    defer prompt_test_controls.holder_gate = null;
    // The owner's input ends while the follower is a member, and its let-go parks on its own thread.
    try std.testing.expect(leaveMember(&state, session, .left));
    const Release = struct {
        fn run(owner: *ServerState, released: *ActiveSessionState) void {
            releaseMembershipForSession(owner, released, .left);
        }
    };
    const owner_thread = try std.Thread.spawn(.{}, Release.run, .{ &state, session });
    holder_gate.awaitReached();
    // The follower's input ends while the owner's let-go is parked.
    detachFollower(&follower, "session_answers", .left);
    holder_gate.release();
    owner_thread.join();

    try std.testing.expect(sessionsEndWithin(&test_host, lock_cycle_timeout_ms));
    try std.testing.expectEqual(@as(usize, 0), state.memberships.items.len);
    try std.testing.expectEqual(@as(usize, 0), follower.memberships.items.len);
}

// X113. The owner's input ends while it is the only member, so its membership stays, as left, until
// its connection's end closes the session. A client joins before that close, and its own input then
// ends while it is the only member, so it holds a left membership too. Each connection's end then
// closes a session with no member left. Only one of the two may close it: two closes at once both
// stop the session's subagent host (`disableSubagentHost`), which takes no lock.
test "two connections whose members left a session close it only once" {
    if (comptime !follow_supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = AnswerWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var first_wire = AnswerWire{ .alloc = alloc };
    defer first_wire.deinit();
    var joiner_wire = AnswerWire{ .alloc = alloc };
    defer joiner_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, AnswerWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
    };
    defer state.deinit();
    var first = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&first_wire, AnswerWire.write),
        .connection_id = 2,
    };
    defer first.deinit();
    var joiner = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&joiner_wire, AnswerWire.write),
        .connection_id = 3,
    };
    defer joiner.deinit();
    const session = try openAnswerSession(alloc, &state, &first);
    var closes = std.atomic.Value(usize).init(0);
    prompt_test_controls.session_closes = &closes;
    defer prompt_test_controls.session_closes = null;

    // The first follower leaves and lets go, so the owner is the only member. Its input ends, as the
    // stdio end loop has it, and its membership stays as left.
    detachFollower(&first, "session_answers", .left);
    try std.testing.expect(!leaveMember(&state, session, .left));
    // A client joins before the owner's end closes the session, and its input ends as the only member.
    try joinMemberForTest(session, &joiner);
    try std.testing.expect(!leaveMember(&joiner, session, .left));

    closeAllSessions(&joiner);
    closeAllSessions(&state);

    try std.testing.expectEqual(@as(usize, 1), closes.load(.seq_cst));
    try std.testing.expect(sessionsEndWithin(&test_host, lock_cycle_timeout_ms));
    try std.testing.expectEqual(@as(usize, 0), state.memberships.items.len);
    try std.testing.expectEqual(@as(usize, 0), joiner.memberships.items.len);
}

/// Stands in for a turn's worker in the last-leave tests. It waits until the turn is stopped
/// (`wait_for_cancel`) or the test lets it go (`release`), then does what `promptWorkerMain` does as
/// its turn ends: unless the line is closing, it takes what the line runs next, and keeps that
/// prompt's request id. A wait past `lock_cycle_timeout_ms` ends too, so a test fails instead of hanging.
const LastLeaveWorker = struct {
    session: *ActiveSessionState,
    wait_for_cancel: bool,
    release: std.atomic.Value(bool) = .init(false),
    took_any: bool = false,
    took: ?i64 = null,
    /// Whether the turn was stopped (its cancel) before the wait ran out.
    stopped: bool = false,

    fn run(self: *LastLeaveWorker) void {
        var waited: u64 = 0;
        while (waited < lock_cycle_timeout_ms) : (waited += 1) {
            if (self.wait_for_cancel and self.session.turn.cancel_flag.load(.acquire)) {
                self.stopped = true;
                break;
            }
            if (self.release.load(.acquire)) break;
            io_mod.sleep(std.time.ns_per_ms);
        }
        const line = &self.session.turn.waiting_prompts;
        line.lock();
        defer line.unlock();
        if (!line.closing) if (line.takeNextLocked()) |next| {
            var taken = next;
            defer taken.deinit(std.testing.allocator);
            self.took_any = true;
            switch (taken) {
                .prompt => |queued| self.took = if (queued.msg.id) |id| switch (id) {
                    .integer => |number| number,
                    else => null,
                } else null,
                .steers => {},
            }
        };
        line.worker_running = false;
        // As the real worker's end does (`promptWorkerMain`).
        self.session.turn.prompt.?.reapable.store(true, .seq_cst);
        line.wakeWaitersLocked();
    }
};

// X103. Both clients' input ends at once. The follower reads its standing while the owner is still
// its main (`closeAllSessions` reads it once), the owner leaves first and lets go, and the follower
// then leaves as a follower, though no member is left. The last member's input end keeps its queued
// prompts: the running turn, which nobody kept, stops, and they run after it
// (src/protocol/spec/sh-fx.md "Keeping turns after a disconnect"; `tests/tla/acp/AcpSessionStaysOpen.tla`
// LastInputEndKeepsQueue, mutant-b-stale-follows).
test "a last member that leaves as a follower after a stale read still runs its queued prompt" {
    if (comptime !follow_supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = AnswerWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = AnswerWire{ .alloc = alloc };
    defer follower_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, AnswerWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
    };
    defer state.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, AnswerWire.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    const session = try openAnswerSession(alloc, &state, &follower);

    // A turn runs, and the follower's prompt waits behind it.
    try claimTurnForTest(&state, alloc, session);
    var worker = LastLeaveWorker{ .session = session, .wait_for_cancel = true };
    session.turn.prompt.?.thread = try std.Thread.spawn(.{}, LastLeaveWorker.run, .{&worker});
    {
        session.turn.waiting_prompts.lock();
        defer session.turn.waiting_prompts.unlock();
        var queued: ?jsonrpc.Message = .{
            .method = try follower.alloc.dupe(u8, "session/prompt"),
            .id = .{ .integer = 7 },
            .params_raw = try follower.alloc.dupe(u8, "{\"prompt\":[{\"type\":\"text\",\"text\":\"FOLLOWER_QUEUED\"}]}"),
        };
        defer if (queued) |*msg| jsonrpc.freeMessage(follower.alloc, msg);
        try std.testing.expect(try deliverQueueLocked(&follower, session, &queued, "FOLLOWER_QUEUED") == .queued);
    }

    // The owner's input ends while the follower is still a member, so the owner only lets go.
    try std.testing.expect(leaveMember(&state, session, .left));
    releaseMembershipForSession(&state, session, .left);
    // The follower read its standing before that, so its end detaches it as a follower.
    detachFollower(&follower, "session_answers", .left);

    // The turn was stopped, and the follower's prompt ran after it, before the session closed.
    try std.testing.expect(worker.took_any);
    try std.testing.expectEqual(@as(?i64, 7), worker.took);
    test_host.shared.mutex.lockUncancelable(io_mod.getIo());
    defer test_host.shared.mutex.unlock(io_mod.getIo());
    try std.testing.expectEqual(@as(usize, 0), test_host.shared.sessions.items.len);
}

// The gate's mutant M5 of X103's fix. The last member's input ends while it reads its standing as a
// follower, so its end detaches it as a follower (`releaseMembershipAt`), not through `runServer`'s end
// loop, which stops an unkept turn on its own. Nobody kept the running turn, so that leave must stop it
// (`tests/tla/acp/AcpSessionStaysOpen.tla` LastLeaveStopsUnkeptTurn).
test "a last member that leaves as a follower after a stale read stops the running turn that nobody kept" {
    if (comptime !follow_supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = AnswerWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = AnswerWire{ .alloc = alloc };
    defer follower_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, AnswerWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
    };
    defer state.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, AnswerWire.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    const session = try openAnswerSession(alloc, &state, &follower);

    try claimTurnForTest(&state, alloc, session);
    var worker = LastLeaveWorker{ .session = session, .wait_for_cancel = true };
    session.turn.prompt.?.thread = try std.Thread.spawn(.{}, LastLeaveWorker.run, .{&worker});

    try std.testing.expect(leaveMember(&state, session, .left));
    releaseMembershipForSession(&state, session, .left);
    detachFollower(&follower, "session_answers", .left);

    try std.testing.expect(worker.stopped);
    test_host.shared.mutex.lockUncancelable(io_mod.getIo());
    defer test_host.shared.mutex.unlock(io_mod.getIo());
    try std.testing.expectEqual(@as(usize, 0), test_host.shared.sessions.items.len);
}

// X104. The last holder's input ends with keep, so it waits for the kept turn before it closes the
// session. A client that joins during that wait keeps the session open: the close looks at the
// members again after the wait (`tests/tla/acp/AcpSessionStaysOpen.tla` StaysOpenWhileMember,
// mutant-b-wait-no-recheck).
test "a client that joins while the last holder waits for its kept turn keeps the session" {
    if (comptime !follow_supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = AnswerWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = AnswerWire{ .alloc = alloc };
    defer follower_wire.deinit();
    var joiner_wire = AnswerWire{ .alloc = alloc };
    defer joiner_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, AnswerWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
    };
    defer state.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, AnswerWire.write),
        .connection_id = 2,
        .extensions = .initMany(&.{.keep_turn_on_disconnect}),
    };
    defer follower.deinit();
    var joiner = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&joiner_wire, AnswerWire.write),
        .connection_id = 3,
    };
    defer joiner.deinit();
    const session = try openAnswerSession(alloc, &state, &follower);

    try claimTurnForTest(&state, alloc, session);
    var worker = LastLeaveWorker{ .session = session, .wait_for_cancel = false };
    session.turn.prompt.?.thread = try std.Thread.spawn(.{}, LastLeaveWorker.run, .{&worker});
    var turn_waiting = prompt_test_controls.Gate{};
    prompt_test_controls.turn_waiting = &turn_waiting;
    defer prompt_test_controls.turn_waiting = null;

    // The owner leaves first and lets go. The follower, which keeps, is then the last member, and its
    // end waits for the kept turn on its own thread, as a socket connection's end does.
    try std.testing.expect(leaveMember(&state, session, .left));
    releaseMembershipForSession(&state, session, .left);
    const Leaver = struct {
        fn run(leaver: *ServerState) void {
            detachFollower(leaver, "session_answers", .left);
        }
    };
    const leaver = try std.Thread.spawn(.{}, Leaver.run, .{&follower});
    turn_waiting.awaitReached();
    // A client joins during the wait.
    try joinMemberForTest(session, &joiner);
    worker.release.store(true, .release);
    leaver.join();

    var audience = lockAudience(session);
    defer audience.unlock();
    try std.testing.expect(!session.closed);
    try std.testing.expect(findMemberLocked(session, joiner.connection_id) != null);
}

test "a queued prompt's answer is written on the connection that sent it, not on the owner's" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = AnswerWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = AnswerWire{ .alloc = alloc };
    defer follower_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, AnswerWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
    };
    defer state.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, AnswerWire.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    const session = try openAnswerSession(alloc, &state, &follower);
    const owner_before = owner_wire.bytes.items.len;

    var active = answerTestPrompt(&state, session, 2);
    publishTurnOutcome(&active, 2, .{ .integer = 7 }, &.{}, .{ .stop_reason = .end_turn }, null);

    try std.testing.expectEqual(owner_before, owner_wire.bytes.items.len);
    try std.testing.expect(std.mem.find(u8, follower_wire.bytes.items, "\"id\":7") != null);
}

/// The frames one connection's writer got in a test, in order.
const ClientsWire = struct {
    alloc: Allocator,
    frames: std.ArrayList([]u8) = .empty,
    fail: bool = false,

    fn write(raw: ?*anyopaque, frame: []const u8) !void {
        const self: *ClientsWire = @ptrCast(@alignCast(raw.?));
        if (self.fail) return error.WriteFailed;
        try self.frames.append(self.alloc, try self.alloc.dupe(u8, frame));
    }

    fn deinit(self: *ClientsWire) void {
        for (self.frames.items) |frame| self.alloc.free(frame);
        self.frames.deinit(self.alloc);
    }

    /// How many clients updates the connection got.
    fn updates(self: *const ClientsWire) usize {
        var count: usize = 0;
        for (self.frames.items) |frame| {
            if (std.mem.find(u8, frame, sh_fx.method.session_clients_update) != null) count += 1;
        }
        return count;
    }

    /// The last clients update the connection got, or an empty slice when it got none.
    fn lastUpdate(self: *const ClientsWire) []const u8 {
        var index = self.frames.items.len;
        while (index > 0) {
            index -= 1;
            const frame = self.frames.items[index];
            if (std.mem.find(u8, frame, sh_fx.method.session_clients_update) != null) return frame;
        }
        return "";
    }
};

test "the clients list goes to the members that list sh.fx/sessionClients, and to no other" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = ClientsWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = ClientsWire{ .alloc = alloc };
    defer follower_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var owner = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, ClientsWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
        .extensions = .initMany(&.{.session_clients}),
    };
    defer owner.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, ClientsWire.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    const session = try openAnswerSession(alloc, &owner, &follower);
    releaseOpenerListHold(&owner, session);

    try std.testing.expectEqual(@as(usize, 1), owner_wire.updates());
    try std.testing.expectEqual(@as(usize, 0), follower_wire.updates());
    try std.testing.expect(std.mem.find(u8, owner_wire.lastUpdate(), "\"clients\":[{\"clientId\":\"c1\",\"main\":true},{\"clientId\":\"c2\",\"main\":false}]") != null);
}

test "the main client's takeover makes the next client in join order main in the next list" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = ClientsWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = ClientsWire{ .alloc = alloc };
    defer follower_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var owner = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, ClientsWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
        .extensions = .initMany(&.{.session_clients}),
    };
    defer owner.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, ClientsWire.write),
        .connection_id = 2,
        .extensions = .initMany(&.{.session_clients}),
    };
    defer follower.deinit();
    const session = try openAnswerSession(alloc, &owner, &follower);
    releaseOpenerListHold(&owner, session);
    {
        var audience = lockAudience(session);
        _ = removeMemberLocked(session, owner.connection_id);
        audience.unlock();
    }

    try std.testing.expectEqual(@as(usize, 2), follower_wire.updates());
    try std.testing.expect(std.mem.find(u8, follower_wire.lastUpdate(), "\"clients\":[{\"clientId\":\"c2\",\"main\":true}]") != null);
    try std.testing.expectEqual(@as(usize, 1), owner_wire.updates());
}

test "no clients list is written once no member is left" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = ClientsWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = ClientsWire{ .alloc = alloc };
    defer follower_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var owner = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, ClientsWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
        .extensions = .initMany(&.{.session_clients}),
    };
    defer owner.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, ClientsWire.write),
        .connection_id = 2,
        .extensions = .initMany(&.{.session_clients}),
    };
    defer follower.deinit();
    const session = try openAnswerSession(alloc, &owner, &follower);
    releaseOpenerListHold(&owner, session);
    {
        var audience = lockAudience(session);
        _ = removeMemberLocked(session, follower.connection_id);
        audience.unlock();
    }
    try std.testing.expectEqual(@as(usize, 2), owner_wire.updates());
    {
        var audience = lockAudience(session);
        _ = removeMemberLocked(session, owner.connection_id);
        audience.unlock();
    }

    try std.testing.expectEqual(@as(usize, 2), owner_wire.updates());
    try std.testing.expect(!session.list_dirty);
}

test "a member whose write fails is dropped, and the list goes out again without it" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = ClientsWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = ClientsWire{ .alloc = alloc };
    defer follower_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var owner = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, ClientsWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
        .extensions = .initMany(&.{.session_clients}),
    };
    defer owner.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, ClientsWire.write),
        .connection_id = 2,
        .extensions = .initMany(&.{.session_clients}),
    };
    defer follower.deinit();
    const session = try openAnswerSession(alloc, &owner, &follower);
    follower_wire.fail = true;
    releaseOpenerListHold(&owner, session);

    try std.testing.expectEqual(@as(usize, 1), session.members.items.len);
    try std.testing.expectEqual(@as(usize, 2), owner_wire.updates());
    try std.testing.expect(std.mem.find(u8, owner_wire.lastUpdate(), "\"clients\":[{\"clientId\":\"c1\",\"main\":true}]") != null);
}

const with_params_json = "{\"marker\":\"with\"}";
const without_params_json = "{\"marker\":\"without\"}";

/// The owner and the follower of the model-calls tests, both writing to the caller's wires. The
/// owner lists `model_calls`. The caller opens the session once the pair is in its final place,
/// because the session keeps a pointer to the owner.
const ModelCallsPair = struct {
    owner: ServerState,
    follower: ServerState,
};

fn initModelCallsPair(alloc: Allocator, test_host: *Host, owner_wire: *ClientsWire, follower_wire: *ClientsWire) !ModelCallsPair {
    return .{
        .owner = .{
            .alloc = alloc,
            .host = test_host,
            .writer = frame_writer.Writer.initCallback(owner_wire, ClientsWire.write),
            .launch = .{ .root = try alloc.dupe(u8, "/tmp/workspace") },
            .connection_id = 1,
            .extensions = .initMany(&.{.model_calls}),
        },
        .follower = .{
            .alloc = alloc,
            .host = test_host,
            .writer = frame_writer.Writer.initCallback(follower_wire, ClientsWire.write),
            .connection_id = 2,
        },
    };
}

test "a main whose write fails hands its update to the next client with the params that client's need picks, once" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = ClientsWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = ClientsWire{ .alloc = alloc };
    defer follower_wire.deinit();
    var listing_wire = ClientsWire{ .alloc = alloc };
    defer listing_wire.deinit();
    var pair = try initModelCallsPair(alloc, &test_host, &owner_wire, &follower_wire);
    defer pair.owner.deinit();
    defer pair.follower.deinit();
    var listing = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&listing_wire, ClientsWire.write),
        .connection_id = 3,
        .extensions = .initMany(&.{.model_calls}),
    };
    defer listing.deinit();
    const session = try openAnswerSession(alloc, &pair.owner, &pair.follower);
    try joinMemberForTest(session, &listing);
    releaseOpenerListHold(&pair.owner, session);
    owner_wire.fail = true;
    {
        var audience = lockAudience(session);
        defer audience.unlock();
        try audience.deliver(alloc, "session/update", .{ .extension = .model_calls }, with_params_json, without_params_json);
    }

    try std.testing.expectEqual(@as(usize, 2), session.members.items.len);
    try std.testing.expectEqual(@as(usize, 1), framesContaining(&follower_wire, without_params_json));
    try std.testing.expectEqual(@as(usize, 0), framesContaining(&follower_wire, with_params_json));
    try std.testing.expectEqual(@as(usize, 1), framesContaining(&listing_wire, with_params_json));
    try std.testing.expectEqual(@as(usize, 0), framesContaining(&listing_wire, without_params_json));
}

test "a main whose write fails sends the next client nothing for an update whose need takes no params" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = ClientsWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = ClientsWire{ .alloc = alloc };
    defer follower_wire.deinit();
    var pair = try initModelCallsPair(alloc, &test_host, &owner_wire, &follower_wire);
    defer pair.owner.deinit();
    defer pair.follower.deinit();
    const session = try openAnswerSession(alloc, &pair.owner, &pair.follower);
    releaseOpenerListHold(&pair.owner, session);
    owner_wire.fail = true;
    {
        var audience = lockAudience(session);
        defer audience.unlock();
        try audience.deliver(alloc, "session/update", .{ .extension = .model_calls }, with_params_json, null);
    }

    try std.testing.expectEqual(@as(usize, 1), session.members.items.len);
    try std.testing.expectEqual(@as(usize, 0), framesContaining(&follower_wire, with_params_json));
}

/// How many frames `wire` got that contain `needle`.
fn framesContaining(wire: *const ClientsWire, needle: []const u8) usize {
    var count: usize = 0;
    for (wire.frames.items) |frame| {
        if (std.mem.find(u8, frame, needle) != null) count += 1;
    }
    return count;
}

/// The first frame of `wire` that contains `needle`, or an empty slice.
fn frameWith(wire: *const ClientsWire, needle: []const u8) []const u8 {
    for (wire.frames.items) |frame| {
        if (std.mem.find(u8, frame, needle) != null) return frame;
    }
    return "";
}

test "a listing member's prompt chunk names the sender, and the sender gets no copy" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = ClientsWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = ClientsWire{ .alloc = alloc };
    defer follower_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var owner = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, ClientsWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
        .extensions = .initMany(&.{.session_clients}),
    };
    defer owner.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, ClientsWire.write),
        .connection_id = 2,
        .extensions = .initMany(&.{.session_clients}),
    };
    defer follower.deinit();
    const session = try openAnswerSession(alloc, &owner, &follower);
    try announcePromptTurn(session, follower.connection_id, alloc, "prompt-follower", "FOLLOWER_PROMPT", &.{});

    try std.testing.expect(std.mem.find(u8, frameWith(&owner_wire, "FOLLOWER_PROMPT"), "\"sh.fx/client\":\"c2\"") != null);
    try std.testing.expect(std.mem.find(u8, frameWith(&follower_wire, "FOLLOWER_PROMPT"), "FOLLOWER_PROMPT") == null);
}

test "a member that does not list sh.fx/sessionClients gets its prompt chunk without sh.fx/client" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = ClientsWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = ClientsWire{ .alloc = alloc };
    defer follower_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var owner = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, ClientsWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
        .extensions = .initMany(&.{.session_clients}),
    };
    defer owner.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, ClientsWire.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    const session = try openAnswerSession(alloc, &owner, &follower);
    try announcePromptTurn(session, owner.connection_id, alloc, "prompt-owner", "OWNER_PROMPT", &.{});

    const chunk = frameWith(&follower_wire, "OWNER_PROMPT");
    try std.testing.expect(std.mem.find(u8, chunk, "user_message_chunk") != null);
    try std.testing.expect(std.mem.find(u8, chunk, "sh.fx/client") == null);
    try std.testing.expect(std.mem.find(u8, frameWith(&owner_wire, "OWNER_PROMPT"), "OWNER_PROMPT") == null);
}

test "a steer group's chunks each name their own sender, for the listing members" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = ClientsWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = ClientsWire{ .alloc = alloc };
    defer follower_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var owner = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, ClientsWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
        .extensions = .initMany(&.{.session_clients}),
    };
    defer owner.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, ClientsWire.write),
        .connection_id = 2,
        .extensions = .initMany(&.{.session_clients}),
    };
    defer follower.deinit();
    const session = try openAnswerSession(alloc, &owner, &follower);
    const steers = [_]libfx_steering.Steer{
        .{ .text = @constCast("first steer"), .request_id = .{ .integer = 7 }, .from = 1 },
        .{ .text = @constCast("second steer"), .request_id = .{ .integer = 8 }, .from = 2 },
    };
    publishStartingSteers(session, alloc, &steers);

    try std.testing.expect(std.mem.find(u8, frameWith(&owner_wire, "first steer"), "\"sh.fx/client\":\"c1\"") != null);
    try std.testing.expect(std.mem.find(u8, frameWith(&owner_wire, "second steer"), "\"sh.fx/client\":\"c2\"") != null);
    try std.testing.expect(std.mem.find(u8, frameWith(&follower_wire, "second steer"), "\"sh.fx/client\":\"c2\"") != null);
}

/// The frames of `wire` from index `start` on that contain `needle`.
fn frameSince(wire: *const ClientsWire, start: usize, needle: []const u8) []const u8 {
    for (wire.frames.items[start..]) |frame| {
        if (std.mem.find(u8, frame, needle) != null) return frame;
    }
    return "";
}

test "with every member listing sh.fx/sessionClients, a user chunk is built once" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = ClientsWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = ClientsWire{ .alloc = alloc };
    defer follower_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var owner = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, ClientsWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
        .extensions = .initMany(&.{.session_clients}),
    };
    defer owner.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, ClientsWire.write),
        .connection_id = 2,
        .extensions = .initMany(&.{.session_clients}),
    };
    defer follower.deinit();
    const session = try openAnswerSession(alloc, &owner, &follower);
    var audience = lockAudience(session);
    defer audience.unlock();
    const built = try deliverUserChunk(&audience, alloc, session.session_id, .{
        .sender = owner.connection_id,
        .message_id = "m-all",
        .content = .{ .text = "ALL_LISTING" },
    });

    try std.testing.expectEqual(@as(usize, 1), built);
    try std.testing.expect(std.mem.find(u8, frameWith(&follower_wire, "ALL_LISTING"), "\"sh.fx/client\":\"c1\"") != null);
}

test "with listing and non-listing members, a user chunk is built once for each kind" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = ClientsWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = ClientsWire{ .alloc = alloc };
    defer follower_wire.deinit();
    var third_wire = ClientsWire{ .alloc = alloc };
    defer third_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var owner = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, ClientsWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
        .extensions = .initMany(&.{.session_clients}),
    };
    defer owner.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, ClientsWire.write),
        .connection_id = 2,
        .extensions = .initMany(&.{.session_clients}),
    };
    defer follower.deinit();
    var third = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&third_wire, ClientsWire.write),
        .connection_id = 3,
    };
    defer third.deinit();
    const session = try openAnswerSession(alloc, &owner, &follower);
    try joinMemberForTest(session, &third);
    var audience = lockAudience(session);
    defer audience.unlock();
    const built = try deliverUserChunk(&audience, alloc, session.session_id, .{
        .sender = owner.connection_id,
        .message_id = "m-mixed",
        .content = .{ .text = "MIXED" },
    });

    try std.testing.expectEqual(@as(usize, 2), built);
    try std.testing.expect(std.mem.find(u8, frameWith(&follower_wire, "MIXED"), "\"sh.fx/client\":\"c1\"") != null);
    const plain = frameWith(&third_wire, "MIXED");
    try std.testing.expect(std.mem.find(u8, plain, "user_message_chunk") != null);
    try std.testing.expect(std.mem.find(u8, plain, "sh.fx/client") == null);
}

test "a joiner's replay of a running image names the sender only for a listing joiner" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = ClientsWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var plain_wire = ClientsWire{ .alloc = alloc };
    defer plain_wire.deinit();
    var listing_wire = ClientsWire{ .alloc = alloc };
    defer listing_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var owner = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, ClientsWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
        .extensions = .initMany(&.{.session_clients}),
    };
    defer owner.deinit();
    var plain = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&plain_wire, ClientsWire.write),
        .connection_id = 2,
    };
    defer plain.deinit();
    const session = try openAnswerSession(alloc, &owner, &plain);

    const png = "\x89PNG\r\n\x1a\nimage-bytes";
    const image = try image_attachments.captureInlineImageBytesInMemory(alloc, 1, "image/png", png);
    defer types.freeImageAttachment(alloc, image);
    const images = [_]types.ImageAttachment{image};
    try announcePromptTurn(session, owner.connection_id, alloc, "m-img", "", &images);

    var listing = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&listing_wire, ClientsWire.write),
        .connection_id = 3,
        .extensions = .initMany(&.{.session_clients}),
    };
    defer listing.deinit();
    try joinMemberForTest(session, &listing);

    var audience = lockAudience(session);
    defer audience.unlock();
    const plain_start = plain_wire.frames.items.len;
    try replayRunningCopy(findMemberLocked(session, plain.connection_id).?, alloc, session);
    const listing_start = listing_wire.frames.items.len;
    try replayRunningCopy(findMemberLocked(session, listing.connection_id).?, alloc, session);

    const plain_image = frameSince(&plain_wire, plain_start, "m-img");
    try std.testing.expect(std.mem.find(u8, plain_image, "\"type\":\"image\"") != null);
    try std.testing.expect(std.mem.find(u8, plain_image, "sh.fx/client") == null);
    const listing_image = frameSince(&listing_wire, listing_start, "m-img");
    try std.testing.expect(std.mem.find(u8, listing_image, "\"sh.fx/client\":\"c1\"") != null);
}

test "a steer's outcome is written on the connection that sent the steer" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = AnswerWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = AnswerWire{ .alloc = alloc };
    defer follower_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, AnswerWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
    };
    defer state.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, AnswerWire.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    const session = try openAnswerSession(alloc, &state, &follower);
    const owner_before = owner_wire.bytes.items.len;

    var active = answerTestPrompt(&state, session, 1);
    const steers = [_]libfx_steering.Sender{.{ .id = .{ .integer = 9 }, .from = 2 }};
    publishTurnOutcome(&active, 1, null, &steers, .{ .stop_reason = .end_turn }, null);

    try std.testing.expectEqual(owner_before, owner_wire.bytes.items.len);
    try std.testing.expect(std.mem.find(u8, follower_wire.bytes.items, "\"id\":9") != null);
}

test "an answer to a connection that has left the session is dropped, and no connection gets it" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = AnswerWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = AnswerWire{ .alloc = alloc };
    defer follower_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, AnswerWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
    };
    defer state.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, AnswerWire.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    const session = try openAnswerSession(alloc, &state, &follower);
    const owner_before = owner_wire.bytes.items.len;
    const follower_before = follower_wire.bytes.items.len;

    // Connection 3 is not a member: it sent the prompt and then left.
    var active = answerTestPrompt(&state, session, 3);
    publishTurnOutcome(&active, 3, .{ .integer = 7 }, &.{}, .{ .stop_reason = .end_turn }, null);
    answerCancelled(state.host, session, 3, .{ .integer = 8 });

    try std.testing.expectEqual(owner_before, owner_wire.bytes.items.len);
    try std.testing.expectEqual(follower_before, follower_wire.bytes.items.len);
}

/// Refuses every write, as a follower whose client has gone does.
fn refuseAnswer(_: ?*anyopaque, _: []const u8) anyerror!void {
    return error.WriteFailed;
}

test "a follower that does not list usage gets its answer without the usage meta, while the owner's has it" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = AnswerWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = AnswerWire{ .alloc = alloc };
    defer follower_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, AnswerWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
    };
    defer state.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, AnswerWire.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    state.extensions = sh_fx.Set.initMany(&.{.usage});
    const session = try openAnswerSession(alloc, &state, &follower);
    session.turn.turn_summary = .{};

    var owner_turn = answerTestPrompt(&state, session, 1);
    publishTurnOutcome(&owner_turn, 1, .{ .integer = 7 }, &.{}, .{ .stop_reason = .end_turn }, null);
    var follower_turn = answerTestPrompt(&state, session, 2);
    publishTurnOutcome(&follower_turn, 2, .{ .integer = 8 }, &.{}, .{ .stop_reason = .end_turn }, null);

    try std.testing.expect(std.mem.find(u8, owner_wire.bytes.items, "\"sh.fx/usage\"") != null);
    try std.testing.expect(std.mem.find(u8, follower_wire.bytes.items, "\"id\":8") != null);
    try std.testing.expect(std.mem.find(u8, follower_wire.bytes.items, "sh.fx/usage") == null);
}

test "a write that fails to a follower drops it and is traced, and the owner's turn still answers" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(folder);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ folder, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);
    defer debug_trace.resetForTest();

    var owner_wire = AnswerWire{ .alloc = alloc };
    defer owner_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, AnswerWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
    };
    defer state.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(null, refuseAnswer),
        .connection_id = 2,
    };
    defer follower.deinit();
    const session = try openAnswerSession(alloc, &state, &follower);

    var follower_turn = answerTestPrompt(&state, session, 2);
    publishTurnOutcome(&follower_turn, 2, .{ .integer = 7 }, &.{}, .{ .stop_reason = .end_turn }, null);
    try std.testing.expectEqual(@as(usize, 0), followerCountForTest(session));

    var owner_turn = answerTestPrompt(&state, session, 1);
    publishTurnOutcome(&owner_turn, 1, .{ .integer = 8 }, &.{}, .{ .stop_reason = .end_turn }, null);
    try std.testing.expect(std.mem.find(u8, owner_wire.bytes.items, "\"id\":8") != null);

    const trace = try readTraceFile(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "event=answer_dropped session=session_answers request=7 reason=write_failed err=") != null);
    try std.testing.expect(std.mem.find(u8, trace, "event=follower_dropped session=session_answers") != null);
}

test "a next turn that fails to start answers each waiting prompt and steer with its error, on its sender's writer" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(folder);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ folder, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);
    defer debug_trace.resetForTest();

    var owner_wire = AnswerWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = AnswerWire{ .alloc = alloc };
    defer follower_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, AnswerWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
    };
    defer state.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, AnswerWire.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    const session = try openAnswerSession(alloc, &state, &follower);

    // A follower's steer, waiting when the next turn failed to start.
    var steers: std.ArrayList(libfx_steering.Steer) = .empty;
    try steers.append(alloc, .{ .text = try alloc.dupe(u8, "steer"), .request_id = .{ .integer = 9 }, .from = 2 });
    var dropped_steers: DroppedWaiting = .{ .input = .{ .steers = steers }, .err = error.OutOfMemory };
    defer dropped_steers.input.deinit(alloc);

    // The owner's queued prompt, waiting the same way.
    const queued_source = jsonrpc.Message{ .id = .{ .integer = 10 }, .method = "session/prompt" };
    const queued_msg = try cloneMessage(alloc, &queued_source);
    var dropped_prompt: DroppedWaiting = .{ .input = .{ .prompt = .{ .msg = queued_msg, .from = 1 } }, .err = error.OutOfMemory };
    defer dropped_prompt.input.deinit(alloc);

    answerDroppedWaiting(session, alloc, &dropped_steers);
    answerDroppedWaiting(session, alloc, &dropped_prompt);

    try std.testing.expect(std.mem.find(u8, follower_wire.bytes.items, "\"id\":9") != null);
    try std.testing.expect(std.mem.find(u8, follower_wire.bytes.items, "\"code\":-32603") != null);
    try std.testing.expect(std.mem.find(u8, follower_wire.bytes.items, "OutOfMemory") != null);
    try std.testing.expect(std.mem.find(u8, owner_wire.bytes.items, "\"id\":10") != null);
    try std.testing.expect(std.mem.find(u8, owner_wire.bytes.items, "\"id\":9") == null);

    const trace = try readTraceFile(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "event=waiting_input_dropped session=session_answers request=9 reason=OutOfMemory") != null);
    try std.testing.expect(std.mem.find(u8, trace, "event=waiting_input_dropped session=session_answers request=10 reason=OutOfMemory") != null);
}

/// A `session/prompt` as a client sends it, for the session tests below.
const session_prompt_params = "{\"sessionId\":\"session_answers\",\"prompt\":[{\"type\":\"text\",\"text\":\"hi\"}]}";

fn sessionPromptTestMessage(id: i64) jsonrpc.Message {
    return .{ .id = .{ .integer = id }, .method = "session/prompt", .params_raw = session_prompt_params };
}

/// A turn's worker as the line sees it. It ends the turn and marks it reapable, then
/// waits in its tail (`pauseAfterTerminalWrite`) when the test gates it.
const ParkedTurn = struct {
    line: *prompt_line.Line,
    active: *ActivePrompt,
    reapable_gate: ?*prompt_test_controls.Gate = null,
    finished: std.atomic.Value(bool) = .init(false),

    fn run(self: *ParkedTurn) void {
        self.line.lock();
        self.line.worker_running = false;
        self.active.reapable.store(true, .seq_cst);
        self.line.wakeWaitersLocked();
        self.line.unlock();
        if (self.reapable_gate) |gate| gate.mark();
        prompt_test_controls.pauseAfterTerminalWrite();
        self.finished.store(true, .seq_cst);
    }
};

/// One `session/prompt` decided on its own thread, as `decideSessionPrompt` sees it.
const DecisionCall = struct {
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
    session: *ActiveSessionState,
    decision: ?PromptDecision = null,
    failure: ?anyerror = null,
    done: std.atomic.Value(bool) = .init(false),
    /// Marked when the decision returns, if set. A claim that waited has passed its wait, and a
    /// claim that did not wait has settled at once, so a test that waits on either gate ends.
    settled: ?*prompt_test_controls.Gate = null,
    passed: ?*prompt_test_controls.Gate = null,

    fn run(self: *DecisionCall) void {
        defer {
            if (self.settled) |gate| gate.mark();
            if (self.passed) |gate| gate.mark();
        }
        if (decideSessionPrompt(self.state, self.alloc, self.msg, self.session)) |decision| {
            self.decision = decision;
        } else |err| {
            self.failure = err;
        }
        self.done.store(true, .seq_cst);
    }
};

/// One reap of the session's turn, on its own thread.
const ReapCall = struct {
    session: *ActiveSessionState,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *ReapCall) void {
        reapSessionPrompt(self.session, false);
        self.done.store(true, .seq_cst);
    }
};

/// One close of a session, on its own thread.
const CloseCall = struct {
    state: *ServerState,
    session: *ActiveSessionState,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *CloseCall) void {
        closeSession(self.state, self.session);
        self.done.store(true, .seq_cst);
    }
};

/// Joins a test thread that was started, and forgets it, so it is joined once.
fn joinIfStarted(thread: *?std.Thread) void {
    if (thread.*) |running| running.join();
    thread.* = null;
}

/// Gives back a turn that a test's claim took. The test starts no thread for it.
fn giveBackClaim(session: *ActiveSessionState, turn: *ActivePrompt) void {
    session.turn.waiting_prompts.lock();
    if (session.turn.prompt == turn) session.turn.prompt = null;
    session.turn.waiting_prompts.worker_running = false;
    session.turn.waiting_prompts.wakeWaitersLocked();
    session.turn.waiting_prompts.unlock();
    freeActivePrompt(turn);
}

test "a prompt that arrives after the close has begun is refused, and starts no turn" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = AnswerWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = AnswerWire{ .alloc = alloc };
    defer follower_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, AnswerWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
    };
    defer state.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, AnswerWire.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    const session = try openAnswerSession(alloc, &state, &follower);

    beginClose(session);
    const msg = sessionPromptTestMessage(7);
    // The decision alone: a claim here would start a worker that a test cannot run,
    // so a claimed turn is given back instead.
    switch (try decideSessionPrompt(&state, alloc, &msg, session)) {
        .refused => try answerSessionRefused(&state, alloc, msg.id, session.session_id),
        .claimed => |turn| {
            giveBackClaim(session, turn);
            return error.TestUnexpectedResult;
        },
        .delivered => return error.TestUnexpectedResult,
    }

    try std.testing.expect(session.turn.prompt == null);
    try std.testing.expect(!session.turn.waiting_prompts.worker_running);
    try std.testing.expect(std.mem.find(u8, owner_wire.bytes.items, "\"code\":-32002") != null);
}

test "a claim waits while a finished turn is being joined, and claims the slot only after the join" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = AnswerWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = AnswerWire{ .alloc = alloc };
    defer follower_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, AnswerWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
    };
    defer state.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, AnswerWire.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    const session = try openAnswerSession(alloc, &state, &follower);
    const line = &session.turn.waiting_prompts;

    var tail_gate = prompt_test_controls.Gate{};
    var reap_gate = prompt_test_controls.Gate{};
    var join_settled = prompt_test_controls.Gate{};
    var join_passed = prompt_test_controls.Gate{};
    prompt_test_controls.tail_gate = &tail_gate;
    prompt_test_controls.reap_gate = &reap_gate;
    prompt_test_controls.join_settled = &join_settled;
    prompt_test_controls.join_passed = &join_passed;
    defer {
        prompt_test_controls.tail_gate = null;
        prompt_test_controls.reap_gate = null;
        prompt_test_controls.join_settled = null;
        prompt_test_controls.join_passed = null;
    }

    // The first turn has ended: its worker is reapable, and it parks in its tail.
    const first_msg = sessionPromptTestMessage(1);
    const first = try alloc.create(ActivePrompt);
    first.* = .{
        .host = state.host,
        .session = session,
        .alloc = alloc,
        .msg = try cloneMessage(alloc, &first_msg),
        .from = state.connection_id,
        .mode = session.mode,
        .permission_mode = session.permission_mode,
    };
    line.lock();
    session.turn.prompt = first;
    line.worker_running = true;
    line.unlock();
    var parked = ParkedTurn{ .line = line, .active = first };
    first.thread = try std.Thread.spawn(.{}, ParkedTurn.run, .{&parked});
    tail_gate.awaitReached();

    const reaper_msg = sessionPromptTestMessage(2);
    const waiter_msg = sessionPromptTestMessage(3);
    var reaper = DecisionCall{ .state = &state, .alloc = alloc, .msg = &reaper_msg, .session = session };
    // A claim that does not wait marks both gates when it returns, so a bypass of the join wait
    // fails the assertion below and does not leave the test waiting on `join_settled`.
    var waiter = DecisionCall{ .state = &state, .alloc = alloc, .msg = &waiter_msg, .session = session, .settled = &join_settled, .passed = &join_passed };
    var reaper_thread: ?std.Thread = null;
    var waiter_thread: ?std.Thread = null;
    // Runs last: both requests end, and a claim the test took is given back.
    defer {
        joinIfStarted(&waiter_thread);
        joinIfStarted(&reaper_thread);
        for ([_]*const DecisionCall{ &reaper, &waiter }) |call| {
            if (call.decision) |decision| switch (decision) {
                .claimed => |turn| giveBackClaim(session, turn),
                else => {},
            };
        }
    }
    // Runs first on a failure, so the parked threads can end.
    defer {
        reap_gate.release();
        tail_gate.release();
    }

    // The first request reaps the turn: it takes the turn out of the slot, marks it
    // joining, and parks before the join.
    reaper_thread = try std.Thread.spawn(.{}, DecisionCall.run, .{&reaper});
    reap_gate.awaitReached();
    line.lock();
    const taken = session.turn.prompt == null and line.joining;
    line.unlock();
    try std.testing.expect(taken);

    // A second request arrives during the join. The join cannot end while the parked
    // tail is held, so the second request cannot have decided yet.
    waiter_thread = try std.Thread.spawn(.{}, DecisionCall.run, .{&waiter});
    reap_gate.release();
    // The claim has settled: it waits for the join, or it has passed its wait.
    join_settled.awaitReached();
    try std.testing.expect(!join_passed.hasReached());
    tail_gate.release();
    joinIfStarted(&reaper_thread);
    joinIfStarted(&waiter_thread);

    try std.testing.expect(parked.finished.load(.seq_cst));
    var claims: usize = 0;
    var delivered: usize = 0;
    for ([_]*const DecisionCall{ &reaper, &waiter }) |call| {
        if (call.failure) |err| return err;
        switch (call.decision orelse return error.TestUnexpectedResult) {
            .claimed => claims += 1,
            .delivered => |outcome| switch (outcome) {
                .in_progress => delivered += 1,
                else => return error.TestUnexpectedResult,
            },
            .refused => return error.TestUnexpectedResult,
        }
    }
    // Exactly one request claims the turn, and the other is delivered into it.
    try std.testing.expectEqual(@as(usize, 1), claims);
    try std.testing.expectEqual(@as(usize, 1), delivered);
}

test "a reap that finds a join under way waits for it, and joins nothing once the turn is taken" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = AnswerWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = AnswerWire{ .alloc = alloc };
    defer follower_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, AnswerWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
    };
    defer state.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, AnswerWire.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    const session = try openAnswerSession(alloc, &state, &follower);
    const line = &session.turn.waiting_prompts;

    var reap_gate = prompt_test_controls.Gate{};
    var ready = prompt_test_controls.Gate{};
    var join_settled = prompt_test_controls.Gate{};
    var join_passed = prompt_test_controls.Gate{};
    prompt_test_controls.reap_gate = &reap_gate;
    prompt_test_controls.join_settled = &join_settled;
    prompt_test_controls.join_passed = &join_passed;
    defer {
        prompt_test_controls.reap_gate = null;
        prompt_test_controls.join_settled = null;
        prompt_test_controls.join_passed = null;
    }

    // A turn whose worker has ended, so the turn is reapable.
    const first_msg = sessionPromptTestMessage(1);
    const first = try alloc.create(ActivePrompt);
    first.* = .{
        .host = state.host,
        .session = session,
        .alloc = alloc,
        .msg = try cloneMessage(alloc, &first_msg),
        .from = state.connection_id,
        .mode = session.mode,
        .permission_mode = session.permission_mode,
    };
    line.lock();
    session.turn.prompt = first;
    line.worker_running = true;
    line.unlock();
    var ended = ParkedTurn{ .line = line, .active = first, .reapable_gate = &ready };
    first.thread = try std.Thread.spawn(.{}, ParkedTurn.run, .{&ended});
    ready.awaitReached();

    var first_reap = ReapCall{ .session = session };
    var second_reap = ReapCall{ .session = session };
    var first_thread: ?std.Thread = null;
    var second_thread: ?std.Thread = null;
    // Runs last: both reaps end before the test does.
    defer {
        joinIfStarted(&second_thread);
        joinIfStarted(&first_thread);
    }
    // Runs first on a failure, so a parked reap can end.
    defer reap_gate.release();

    // The first reap takes the turn and parks before its join.
    first_thread = try std.Thread.spawn(.{}, ReapCall.run, .{&first_reap});
    reap_gate.awaitReached();
    second_thread = try std.Thread.spawn(.{}, ReapCall.run, .{&second_reap});
    // The second reap has settled: it waits for the join, or it has passed its wait.
    join_settled.awaitReached();
    try std.testing.expect(!join_passed.hasReached());
    reap_gate.release();
    joinIfStarted(&first_thread);
    joinIfStarted(&second_thread);

    try std.testing.expect(second_reap.done.load(.seq_cst));
    try std.testing.expect(session.turn.prompt == null);
    try std.testing.expect(!line.joining);
    try std.testing.expect(ended.finished.load(.seq_cst));
}

test "a close waits while a follower holds a use, and frees the session only after the release" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = AnswerWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = AnswerWire{ .alloc = alloc };
    defer follower_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, AnswerWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
    };
    defer state.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, AnswerWire.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    const session = try openAnswerSession(alloc, &state, &follower);

    // A follower takes a use while the session is still listed.
    const held = test_host.shared.retain(session.session_id) orelse return error.TestUnexpectedResult;
    var held_live = true;
    var detached = prompt_test_controls.Gate{};
    var uses_ended = prompt_test_controls.Gate{};
    var uses_settled = prompt_test_controls.Gate{};
    var uses_passed = prompt_test_controls.Gate{};
    prompt_test_controls.close_detached_gate = &detached;
    prompt_test_controls.close_uses_gate = &uses_ended;
    prompt_test_controls.uses_settled = &uses_settled;
    prompt_test_controls.uses_passed = &uses_passed;
    defer {
        prompt_test_controls.close_detached_gate = null;
        prompt_test_controls.close_uses_gate = null;
        prompt_test_controls.uses_settled = null;
        prompt_test_controls.uses_passed = null;
    }
    var closer = CloseCall{ .state = &state, .session = session };
    var closer_thread: ?std.Thread = null;
    // Runs last: the close ends before the test does.
    defer joinIfStarted(&closer_thread);
    // Runs second: a use the test still holds is given back, so the close can end.
    defer if (held_live) test_host.shared.release(held);
    // Runs first on a failure: a close parked at a gate goes on.
    defer {
        detached.release();
        uses_ended.release();
    }

    closer_thread = try std.Thread.spawn(.{}, CloseCall.run, .{&closer});
    // The session has left the table, and the close is about to wait for the held use.
    detached.awaitReached();
    detached.release();
    // The close settles in its wait for the held use. It must not pass that wait.
    uses_settled.awaitReached();
    try std.testing.expect(!uses_passed.hasReached());
    try std.testing.expect(!closer.done.load(.seq_cst));

    test_host.shared.release(held);
    held_live = false;
    // With the use released, the close passes the wait and parks before it frees the
    // session.
    uses_ended.awaitReached();
    try std.testing.expect(!closer.done.load(.seq_cst));
    uses_ended.release();
    joinIfStarted(&closer_thread);
    try std.testing.expect(closer.done.load(.seq_cst));
}

test "after a close has taken the session out of the table, retain finds nothing" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = AnswerWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = AnswerWire{ .alloc = alloc };
    defer follower_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, AnswerWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
    };
    defer state.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, AnswerWire.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    const session = try openAnswerSession(alloc, &state, &follower);

    var detached = prompt_test_controls.Gate{};
    prompt_test_controls.close_detached_gate = &detached;
    defer prompt_test_controls.close_detached_gate = null;
    var closer = CloseCall{ .state = &state, .session = session };
    var closer_thread: ?std.Thread = null;
    // Runs last: the close ends before the test does.
    defer joinIfStarted(&closer_thread);
    // Runs first on a failure: a close parked at the gate goes on.
    defer detached.release();

    closer_thread = try std.Thread.spawn(.{}, CloseCall.run, .{&closer});
    detached.awaitReached();
    // The close has taken the session out of the table, so no follower can take a use.
    if (test_host.shared.retain(session.session_id)) |found| {
        // Give the use back, so the close can end, and then fail.
        test_host.shared.release(found);
        return error.TestUnexpectedResult;
    }
    detached.release();
    joinIfStarted(&closer_thread);
    try std.testing.expect(closer.done.load(.seq_cst));
}

/// A `session/prompt` that queues behind a running turn (`sh.fx/delivery` = queue).
const queue_session_prompt_params = "{\"sessionId\":\"session_answers\",\"prompt\":[{\"type\":\"text\",\"text\":\"later\"}],\"_meta\":{\"sh.fx/delivery\":\"queue\"}}";
/// A `session/prompt` that steers a running turn (`sh.fx/delivery` = steer).
const steer_session_prompt_params = "{\"sessionId\":\"session_answers\",\"prompt\":[{\"type\":\"text\",\"text\":\"now\"}],\"_meta\":{\"sh.fx/delivery\":\"steer\"}}";

fn queuedTestMessage(id: i64) jsonrpc.Message {
    return .{ .id = .{ .integer = id }, .method = "session/prompt", .params_raw = queue_session_prompt_params };
}

fn steerTestMessage(id: i64) jsonrpc.Message {
    return .{ .id = .{ .integer = id }, .method = "session/prompt", .params_raw = steer_session_prompt_params };
}

/// Whether a prompt's decision claimed the session's turn.
fn isClaim(decision: PromptDecision) bool {
    return switch (decision) {
        .claimed => true,
        else => false,
    };
}

/// Gives back the turns that decisions claimed in a test, so no test leaves a turn in a session.
fn giveBackClaims(session: *ActiveSessionState, calls: []const *const DecisionCall) void {
    for (calls) |call| {
        if (call.decision) |decision| switch (decision) {
            .claimed => |turn| giveBackClaim(session, turn),
            else => {},
        };
    }
}

test "a follower's prompt on an idle session starts a turn on that session, and its answer goes to the follower only" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = AnswerWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = AnswerWire{ .alloc = alloc };
    defer follower_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, AnswerWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
    };
    defer state.deinit();
    state.host.cfg.minimal_kernel = false;
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, AnswerWire.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    follower.host.cfg.minimal_kernel = false;
    const session = try openAnswerSession(alloc, &state, &follower);
    const owner_before = owner_wire.bytes.items.len;

    // The follower's prompt finds the session idle, so it claims the turn. No thread starts here.
    const msg = sessionPromptTestMessage(4);
    var turn: ?*ActivePrompt = null;
    defer if (turn) |claimed| giveBackClaim(session, claimed);
    switch (try decideSessionPrompt(&follower, alloc, &msg, session)) {
        .claimed => |claimed| turn = claimed,
        else => return error.TestUnexpectedResult,
    }
    const won = turn orelse return error.TestUnexpectedResult;

    // The turn runs on the owner's state, and its answer goes to the follower's connection.
    try std.testing.expect(won.session == session);
    try std.testing.expectEqual(@as(ConnectionId, 2), won.from);
    publishTurnOutcome(won, 2, .{ .integer = 4 }, &.{}, .{ .stop_reason = .end_turn }, null);
    try std.testing.expectEqual(owner_before, owner_wire.bytes.items.len);
    try std.testing.expect(std.mem.find(u8, follower_wire.bytes.items, "\"id\":4") != null);
}

test "a follower's queued prompt and steer, sent while the owner's turn runs, are delivered, and the steer's answer goes to the follower" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = AnswerWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = AnswerWire{ .alloc = alloc };
    defer follower_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, AnswerWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
    };
    defer state.deinit();
    state.host.cfg.minimal_kernel = false;
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, AnswerWire.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    follower.host.cfg.minimal_kernel = false;
    const session = try openAnswerSession(alloc, &state, &follower);

    // The owner's prompt claims the turn, which runs until the test ends it.
    const owner_msg = sessionPromptTestMessage(1);
    var turn: ?*ActivePrompt = null;
    defer if (turn) |running| giveBackClaim(session, running);
    switch (try decideSessionPrompt(&state, alloc, &owner_msg, session)) {
        .claimed => |running| turn = running,
        else => return error.TestUnexpectedResult,
    }
    const running = turn orelse return error.TestUnexpectedResult;
    const owner_before = owner_wire.bytes.items.len;

    // The follower queues a prompt and steers the running turn.
    const queue_msg = queuedTestMessage(6);
    switch (try decideSessionPrompt(&follower, alloc, &queue_msg, session)) {
        .delivered => |outcome| switch (outcome) {
            .queued => {},
            else => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }
    const steer_msg = steerTestMessage(7);
    switch (try decideSessionPrompt(&follower, alloc, &steer_msg, session)) {
        .delivered => |outcome| switch (outcome) {
            .steered => {},
            else => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }

    // Neither prompt reaches the owner, and the queued prompt waits under the follower's connection.
    try std.testing.expectEqual(owner_before, owner_wire.bytes.items.len);
    {
        const line = &session.turn.waiting_prompts;
        line.lock();
        defer line.unlock();
        try std.testing.expectEqual(@as(usize, 1), line.queue.items.len);
        try std.testing.expectEqual(@as(ConnectionId, 2), line.queue.items[0].from);
    }

    // The turn ends and answers the steer on the follower's writer, and not on the owner's.
    const steers = [_]libfx_steering.Sender{.{ .id = .{ .integer = 7 }, .from = 2 }};
    publishTurnOutcome(running, 1, .{ .integer = 1 }, &steers, .{ .stop_reason = .end_turn }, null);
    try std.testing.expect(std.mem.find(u8, follower_wire.bytes.items, "\"id\":7") != null);
    try std.testing.expectEqual(owner_before, owner_wire.bytes.items.len);

    // With the turn given back, closing the session answers the queued prompt on the follower's writer.
    giveBackClaim(session, running);
    turn = null;
    cancelAndReapPrompt(&state, session);
    try std.testing.expect(std.mem.find(u8, follower_wire.bytes.items, "\"id\":6") != null);
}

test "a follower's $/cancel_request withdraws its own queued prompt, and not the owner's prompt with the same request id" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = AnswerWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = AnswerWire{ .alloc = alloc };
    defer follower_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, AnswerWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
    };
    defer state.deinit();
    state.host.cfg.minimal_kernel = false;
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, AnswerWire.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    follower.host.cfg.minimal_kernel = false;
    const session = try openAnswerSession(alloc, &state, &follower);
    // The follower's list buffer is freed last (defers run in reverse), after the entry is forgotten.

    // The owner's turn runs. The owner and the follower each queue a prompt with request id 5.
    const owner_turn_msg = sessionPromptTestMessage(1);
    var turn: ?*ActivePrompt = null;
    defer if (turn) |running| giveBackClaim(session, running);
    switch (try decideSessionPrompt(&state, alloc, &owner_turn_msg, session)) {
        .claimed => |running| turn = running,
        else => return error.TestUnexpectedResult,
    }
    const running = turn orelse return error.TestUnexpectedResult;
    const owner_queued = queuedTestMessage(5);
    switch (try decideSessionPrompt(&state, alloc, &owner_queued, session)) {
        .delivered => |outcome| switch (outcome) {
            .queued => {},
            else => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }
    const follower_queued = queuedTestMessage(5);
    switch (try decideSessionPrompt(&follower, alloc, &follower_queued, session)) {
        .delivered => |outcome| switch (outcome) {
            .queued => {},
            else => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }
    const owner_before = owner_wire.bytes.items.len;

    // The follower cancels request 5.
    handleRequestCancellation(&follower, alloc, "{\"requestId\":5}");

    // Only the owner's queued prompt remains, and the follower alone got the cancel answer.
    {
        const line = &session.turn.waiting_prompts;
        line.lock();
        defer line.unlock();
        try std.testing.expectEqual(@as(usize, 1), line.queue.items.len);
        try std.testing.expectEqual(@as(ConnectionId, 1), line.queue.items[0].from);
    }
    try std.testing.expect(std.mem.find(u8, follower_wire.bytes.items, "\"id\":5") != null);
    try std.testing.expect(std.mem.find(u8, follower_wire.bytes.items, "-32800") != null);
    try std.testing.expectEqual(owner_before, owner_wire.bytes.items.len);

    giveBackClaim(session, running);
    turn = null;
}

test "two prompts that arrive together on an idle session start one turn, and the other is delivered into it" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = AnswerWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = AnswerWire{ .alloc = alloc };
    defer follower_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, AnswerWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
    };
    defer state.deinit();
    state.host.cfg.minimal_kernel = false;
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, AnswerWire.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    follower.host.cfg.minimal_kernel = false;
    const session = try openAnswerSession(alloc, &state, &follower);

    // Each prompt decides on its own thread. The owner's parks before the line lock, so the
    // follower's decides while it waits, and both see an idle slot.
    const owner_msg = sessionPromptTestMessage(1);
    const follower_msg = sessionPromptTestMessage(2);
    var owner_call = DecisionCall{ .state = &state, .alloc = alloc, .msg = &owner_msg, .session = session };
    var follower_call = DecisionCall{ .state = &follower, .alloc = alloc, .msg = &follower_msg, .session = session };
    const calls = [_]*const DecisionCall{ &owner_call, &follower_call };
    var owner_thread: ?std.Thread = null;
    var follower_thread: ?std.Thread = null;
    var gate = prompt_test_controls.Gate{};
    prompt_test_controls.decision_gate = &gate;
    defer prompt_test_controls.decision_gate = null;
    // Runs last, after the threads end: every turn a decision claimed is given back.
    defer giveBackClaims(session, &calls);
    defer joinIfStarted(&follower_thread);
    defer joinIfStarted(&owner_thread);
    // Runs first on a failure, so a parked prompt can go on and the threads can end.
    defer gate.release();

    owner_thread = try std.Thread.spawn(.{}, DecisionCall.run, .{&owner_call});
    gate.awaitReached();
    follower_thread = try std.Thread.spawn(.{}, DecisionCall.run, .{&follower_call});
    joinIfStarted(&follower_thread);
    gate.release();
    joinIfStarted(&owner_thread);

    if (owner_call.failure) |err| return err;
    if (follower_call.failure) |err| return err;
    const owner_decision = owner_call.decision orelse return error.TestUnexpectedResult;
    const follower_decision = follower_call.decision orelse return error.TestUnexpectedResult;

    // Exactly one of the two claims the turn, and the claimed turn runs on the owner's state.
    const owner_claims = isClaim(owner_decision);
    try std.testing.expect(owner_claims != isClaim(follower_decision));
    const winner = if (owner_claims) owner_decision else follower_decision;
    const won = switch (winner) {
        .claimed => |turn| turn,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expect(won.session == session);

    // The other prompt is delivered into that turn, and gets the delivery path's answer on its own writer.
    const loser_state: *ServerState = if (owner_claims) &follower else &state;
    const loser_msg: *const jsonrpc.Message = if (owner_claims) &follower_msg else &owner_msg;
    const loser_decision = if (owner_claims) follower_decision else owner_decision;
    switch (loser_decision) {
        .delivered => |outcome| try answerDelivery(loser_state, alloc, loser_msg, outcome),
        else => return error.TestUnexpectedResult,
    }
    const loser_wire = if (owner_claims) &follower_wire else &owner_wire;
    try std.testing.expect(std.mem.find(u8, loser_wire.bytes.items, "\"code\":-32600") != null);
}

test "a follower's $/cancel_request with its own running prompt's id stops that turn, and the follower gets the cancelled answer" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = AnswerWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = AnswerWire{ .alloc = alloc };
    defer follower_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, AnswerWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
    };
    defer state.deinit();
    state.host.cfg.minimal_kernel = false;
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, AnswerWire.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    follower.host.cfg.minimal_kernel = false;
    const session = try openAnswerSession(alloc, &state, &follower);
    // The list buffer is freed last (defers run in reverse), after the entry is forgotten.

    // The follower's own prompt starts the turn, with request id 4.
    const msg = sessionPromptTestMessage(4);
    var turn: ?*ActivePrompt = null;
    defer if (turn) |claimed| giveBackClaim(session, claimed);
    switch (try decideSessionPrompt(&follower, alloc, &msg, session)) {
        .claimed => |claimed| turn = claimed,
        else => return error.TestUnexpectedResult,
    }
    const running = turn orelse return error.TestUnexpectedResult;
    const owner_before = owner_wire.bytes.items.len;

    // The follower cancels request 4, the prompt its own connection started.
    handleRequestCancellation(&follower, alloc, "{\"requestId\":4}");
    try std.testing.expect(session.turn.turn_cancel.load(.seq_cst));

    // The turn ends with the cancelled answer, which goes to the follower and not to the owner.
    publishTurnOutcome(running, 2, .{ .integer = 4 }, &.{}, .{ .stop_reason = .cancelled }, null);
    try std.testing.expect(std.mem.find(u8, follower_wire.bytes.items, "\"id\":4") != null);
    try std.testing.expect(std.mem.find(u8, follower_wire.bytes.items, "\"stopReason\":\"cancelled\"") != null);
    try std.testing.expectEqual(owner_before, owner_wire.bytes.items.len);

    giveBackClaim(session, running);
    turn = null;
}

test "a follower's $/cancel_request with the same request id number as the owner's running prompt does not stop the owner's turn" {
    const alloc = std.testing.allocator;
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var owner_wire = AnswerWire{ .alloc = alloc };
    defer owner_wire.deinit();
    var follower_wire = AnswerWire{ .alloc = alloc };
    defer follower_wire.deinit();
    const launch_root = try alloc.dupe(u8, "/tmp/workspace");
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&owner_wire, AnswerWire.write),
        .launch = .{ .root = launch_root },
        .connection_id = 1,
    };
    defer state.deinit();
    state.host.cfg.minimal_kernel = false;
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, AnswerWire.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    follower.host.cfg.minimal_kernel = false;
    const session = try openAnswerSession(alloc, &state, &follower);
    // The list buffer is freed last (defers run in reverse), after the entry is forgotten.

    // The owner's prompt starts the turn, with request id 1.
    const owner_msg = sessionPromptTestMessage(1);
    var turn: ?*ActivePrompt = null;
    defer if (turn) |claimed| giveBackClaim(session, claimed);
    switch (try decideSessionPrompt(&state, alloc, &owner_msg, session)) {
        .claimed => |claimed| turn = claimed,
        else => return error.TestUnexpectedResult,
    }
    const running = turn orelse return error.TestUnexpectedResult;
    const owner_before = owner_wire.bytes.items.len;
    const follower_before = follower_wire.bytes.items.len;

    // The follower cancels request 1, a number its own connection never sent. The owner's
    // turn is not the follower's, so nothing stops, and nothing is answered.
    handleRequestCancellation(&follower, alloc, "{\"requestId\":1}");
    try std.testing.expect(!session.turn.turn_cancel.load(.seq_cst));
    try std.testing.expect(session.turn.prompt == running);
    try std.testing.expectEqual(owner_before, owner_wire.bytes.items.len);
    try std.testing.expectEqual(follower_before, follower_wire.bytes.items.len);

    giveBackClaim(session, running);
    turn = null;
}

/// Two connections of one process: the owner, which opened the session `session_answers`,
/// and a follower that joined it. The follower's cancel tests share this setup.
const CancelPair = struct {
    owner_wire: AnswerWire,
    follower_wire: AnswerWire,
    host: Host = undefined,
    state: ServerState,
    follower: ServerState,
    session: *ActiveSessionState,

    fn open(self: *CancelPair, alloc: Allocator) !void {
        self.host = testHost(alloc);
        self.owner_wire = .{ .alloc = alloc };
        self.follower_wire = .{ .alloc = alloc };
        self.state = .{
            .alloc = alloc,
            .host = &self.host,
            .writer = frame_writer.Writer.initCallback(&self.owner_wire, AnswerWire.write),
            .launch = .{ .root = try alloc.dupe(u8, "/tmp/workspace") },
            .connection_id = 1,
        };
        self.host.cfg.minimal_kernel = false;
        self.follower = .{
            .alloc = alloc,
            .host = &self.host,
            .writer = frame_writer.Writer.initCallback(&self.follower_wire, AnswerWire.write),
            .connection_id = 2,
            .initialized = true,
        };
        self.follower.host.cfg.minimal_kernel = false;
        self.session = try openAnswerSession(alloc, &self.state, &self.follower);
    }

    fn close(self: *CancelPair) void {
        self.follower.deinit();
        self.state.deinit();
        self.host.deinit();
        self.follower_wire.deinit();
        self.owner_wire.deinit();
    }
};

test "a follower's session/cancel request stops the owner's running turn, and the prompt's answer goes to its sender" {
    const alloc = std.testing.allocator;
    var pair: CancelPair = undefined;
    try pair.open(alloc);
    defer pair.close();

    // The owner's prompt starts the turn, with request id 1.
    const owner_msg = sessionPromptTestMessage(1);
    var turn: ?*ActivePrompt = null;
    defer if (turn) |claimed| giveBackClaim(pair.session, claimed);
    switch (try decideSessionPrompt(&pair.state, alloc, &owner_msg, pair.session)) {
        .claimed => |claimed| turn = claimed,
        else => return error.TestUnexpectedResult,
    }
    const running = turn orelse return error.TestUnexpectedResult;
    const owner_before = pair.owner_wire.bytes.items.len;

    // The follower cancels with a request of its own, and gets the answer the owner's cancel gets.
    var cancel_msg = jsonrpc.Message{
        .id = .{ .integer = 9 },
        .method = "session/cancel",
        .params_raw = "{\"sessionId\":\"session_answers\"}",
    };
    try dispatch(&pair.follower, alloc, &cancel_msg);
    try std.testing.expect(pair.session.turn.turn_cancel.load(.seq_cst));
    try std.testing.expect(std.mem.find(u8, pair.follower_wire.bytes.items, "\"id\":9") != null);
    try std.testing.expect(std.mem.find(u8, pair.follower_wire.bytes.items, "\"result\":null") != null);
    try std.testing.expectEqual(owner_before, pair.owner_wire.bytes.items.len);

    // The turn ends cancelled. The prompt's sender, the owner, gets the cancelled answer.
    const follower_before = pair.follower_wire.bytes.items.len;
    publishTurnOutcome(running, 1, .{ .integer = 1 }, &.{}, .{ .stop_reason = .cancelled }, null);
    try std.testing.expect(std.mem.find(u8, pair.owner_wire.bytes.items, "\"stopReason\":\"cancelled\"") != null);
    try std.testing.expectEqual(follower_before, pair.follower_wire.bytes.items.len);

    giveBackClaim(pair.session, running);
    turn = null;
}

test "a follower's session/cancel sends $/cancel_request to the owner's client for the permission question the turn waits for" {
    const alloc = std.testing.allocator;
    var pair: CancelPair = undefined;
    try pair.open(alloc);
    defer pair.close();

    // The owner's turn runs, and it waits for the client's answer to a permission question.
    const owner_msg = sessionPromptTestMessage(1);
    var turn: ?*ActivePrompt = null;
    defer if (turn) |claimed| giveBackClaim(pair.session, claimed);
    switch (try decideSessionPrompt(&pair.state, alloc, &owner_msg, pair.session)) {
        .claimed => |claimed| turn = claimed,
        else => return error.TestUnexpectedResult,
    }
    const running = turn orelse return error.TestUnexpectedResult;
    const question = beginPermissionQuestion(pair.session) orelse return error.TestUnexpectedResult;
    try writePermissionQuestion(pair.session, question, alloc, "{}", "{}");
    const owner_request_id = questionRequestIdFor(pair.session, question.id) orelse return error.TestUnexpectedResult;

    // The follower cancels. The owner's client is told to cancel the permission request.
    var cancel_msg = jsonrpc.Message{
        .id = .{ .integer = 9 },
        .method = "session/cancel",
        .params_raw = "{\"sessionId\":\"session_answers\"}",
    };
    try dispatch(&pair.follower, alloc, &cancel_msg);
    var needle_buf: [40]u8 = undefined;
    const needle = try std.mem.print(&needle_buf, "\"requestId\":{d}", .{owner_request_id});
    try std.testing.expect(std.mem.find(u8, pair.owner_wire.bytes.items, "\"method\":\"$/cancel_request\"") != null);
    try std.testing.expect(std.mem.find(u8, pair.owner_wire.bytes.items, needle) != null);

    // The request ends as cancelled, so the wait ends with a denial.
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, awaitPermissionQuestion(pair.session, question));

    giveBackClaim(pair.session, running);
    turn = null;
}

/// The request id that the session holds for the copy of `question_id` that belongs to its main client.
fn questionRequestIdFor(session: *ActiveSessionState, question_id: u64) ?u64 {
    var pending = session.turn.outbound.pending.iterator();
    while (pending.next()) |entry| {
        if (entry.value_ptr.question == question_id) return entry.key_ptr.id;
    }
    return null;
}

test "a follower's session/cancel notification stops the owner's running turn, and gets no answer" {
    const alloc = std.testing.allocator;
    var pair: CancelPair = undefined;
    try pair.open(alloc);
    defer pair.close();

    const owner_msg = sessionPromptTestMessage(1);
    var turn: ?*ActivePrompt = null;
    defer if (turn) |claimed| giveBackClaim(pair.session, claimed);
    switch (try decideSessionPrompt(&pair.state, alloc, &owner_msg, pair.session)) {
        .claimed => |claimed| turn = claimed,
        else => return error.TestUnexpectedResult,
    }
    const running = turn orelse return error.TestUnexpectedResult;
    const owner_before = pair.owner_wire.bytes.items.len;
    const follower_before = pair.follower_wire.bytes.items.len;

    // A notification has no id, so the follower gets nothing back, and the turn stops.
    var cancel_note = jsonrpc.Message{
        .id = null,
        .method = "session/cancel",
        .params_raw = "{\"sessionId\":\"session_answers\"}",
    };
    try dispatchNotification(&pair.follower, alloc, &cancel_note);
    try std.testing.expect(pair.session.turn.turn_cancel.load(.seq_cst));
    try std.testing.expectEqual(follower_before, pair.follower_wire.bytes.items.len);
    try std.testing.expectEqual(owner_before, pair.owner_wire.bytes.items.len);

    giveBackClaim(pair.session, running);
    turn = null;
}

test "a session/cancel for a session this connection neither owns nor follows gets -32002 and stops nothing" {
    const alloc = std.testing.allocator;
    var pair: CancelPair = undefined;
    try pair.open(alloc);
    defer pair.close();

    // A third connection of the process, which neither opened nor follows the session.
    var stranger_wire = AnswerWire{ .alloc = alloc };
    defer stranger_wire.deinit();
    var stranger = ServerState{
        .alloc = alloc,
        .host = &pair.host,
        .writer = frame_writer.Writer.initCallback(&stranger_wire, AnswerWire.write),
        .connection_id = 3,
        .initialized = true,
    };
    stranger.host.cfg.minimal_kernel = false;

    var cancel_msg = jsonrpc.Message{
        .id = .{ .integer = 4 },
        .method = "session/cancel",
        .params_raw = "{\"sessionId\":\"session_answers\"}",
    };
    try dispatch(&stranger, alloc, &cancel_msg);
    try std.testing.expect(std.mem.find(u8, stranger_wire.bytes.items, "\"code\":-32002") != null);
    try std.testing.expect(std.mem.find(u8, stranger_wire.bytes.items, "No active session") != null);
    try std.testing.expect(!pair.session.turn.turn_cancel.load(.seq_cst));
}

test "a follower's cancel on an idle session does not stop the next turn" {
    const alloc = std.testing.allocator;
    var pair: CancelPair = undefined;
    try pair.open(alloc);
    defer pair.close();

    // The cancel arrives while no turn runs. It sets the flag, and the follower gets its answer.
    var cancel_msg = jsonrpc.Message{
        .id = .{ .integer = 9 },
        .method = "session/cancel",
        .params_raw = "{\"sessionId\":\"session_answers\"}",
    };
    try dispatch(&pair.follower, alloc, &cancel_msg);
    try std.testing.expect(pair.session.turn.turn_cancel.load(.seq_cst));
    try std.testing.expect(std.mem.find(u8, pair.follower_wire.bytes.items, "\"id\":9,\"result\":null") != null);

    // The owner's next prompt claims the turn. The claim clears both flags, so the cancel does not reach it.
    const owner_msg = sessionPromptTestMessage(1);
    var turn: ?*ActivePrompt = null;
    defer if (turn) |claimed| giveBackClaim(pair.session, claimed);
    switch (try decideSessionPrompt(&pair.state, alloc, &owner_msg, pair.session)) {
        .claimed => |claimed| turn = claimed,
        else => return error.TestUnexpectedResult,
    }
    const running = turn orelse return error.TestUnexpectedResult;
    try std.testing.expect(!pair.session.turn.turn_cancel.load(.seq_cst));
    try std.testing.expect(!pair.session.turn.cancel_flag.load(.seq_cst));

    // The turn ends normally, and its sender, the owner, gets end_turn.
    publishTurnOutcome(running, 1, .{ .integer = 1 }, &.{}, .{ .stop_reason = .end_turn }, null);
    try std.testing.expect(std.mem.find(u8, pair.owner_wire.bytes.items, "\"stopReason\":\"end_turn\"") != null);

    giveBackClaim(pair.session, running);
    turn = null;
}

/// Runs `handleCancel` on its own thread, so a test can hold the line lock while
/// the cancel waits for it.
const CancelCall = struct {
    state: *ServerState,
    session: *ActiveSessionState,

    fn run(self: *CancelCall) void {
        handleCancel(self.session, true);
    }
};

test "a cancel that waits for a claim stops that turn, and both flags agree" {
    const alloc = std.testing.allocator;
    var pair: CancelPair = undefined;
    try pair.open(alloc);
    defer pair.close();

    // A claim works under the line lock, so this test takes the lock too, and the
    // cancel starts on another thread and waits for it.
    const owner_msg = sessionPromptTestMessage(1);
    pair.session.turn.waiting_prompts.lock();
    var call = CancelCall{ .state = &pair.state, .session = pair.session };
    const thread = try std.Thread.spawn(.{}, CancelCall.run, .{&call});

    // Before the fix, the cancel sets its flag before it waits for the lock, so the
    // flag appears at once. After the fix it stays unset until the lock is free.
    // The cancel thread waits for the lock, so after the fix the flag stays unset for the whole
    // wait. Before the fix it is set at once, so 250 ms is enough to see it.
    const deadline = io_mod.milliTimestamp() + 250;
    while (!pair.session.turn.turn_cancel.load(.seq_cst) and io_mod.milliTimestamp() < deadline) {
        io_mod.sleep(std.time.ns_per_ms);
    }

    const claimed = claimTurnLocked(&pair.state, alloc, &owner_msg, pair.session) catch |err| {
        pair.session.turn.waiting_prompts.unlock();
        thread.join();
        return err;
    };
    pair.session.turn.waiting_prompts.unlock();
    thread.join();
    defer giveBackClaim(pair.session, claimed);

    // The claim ran first, so the cancel stops that turn and sets both flags. Before
    // the fix, the claim cleared the early flag and the cancel set only the other one.
    try std.testing.expect(pair.session.turn.turn_cancel.load(.seq_cst));
    try std.testing.expect(pair.session.turn.cancel_flag.load(.seq_cst));
}

/// Changes a session's mode as `selectSessionMode` does, under `subagent_authority_mutex`,
/// back and forth until told to stop.
const ModeChanger = struct {
    host: *Host,
    session: *ActiveSessionState,
    stop: std.atomic.Value(bool) = .init(false),

    fn run(self: *ModeChanger) void {
        var ask = true;
        while (!self.stop.load(.seq_cst)) : (ask = !ask) {
            self.host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
            defer self.host.subagent_authority_mutex.unlock(io_mod.getIo());
            _ = applySessionMode(self.host.cfg.mode_registry, self.session, if (ask) "ask" else "apply");
        }
    }
};

test "a claim reads the session's mode under the lock that session/set_mode writes it under" {
    const alloc = std.testing.allocator;
    var pair: CancelPair = undefined;
    try pair.open(alloc);
    defer pair.close();
    const modes = [_]mode_registry.ModeSpec{
        .{ .id = "ask", .name = "Ask", .permission_mode = .ask },
        .{ .id = "apply", .name = "Apply", .permission_mode = .auto },
    };
    pair.host.cfg.mode_registry = .{ .default_mode_id = "ask", .modes = modes[0..] };
    // Each claim then finds one of the two modes, also before the first change.
    _ = applySessionMode(pair.host.cfg.mode_registry, pair.session, "ask");

    var changer = ModeChanger{ .host = &pair.host, .session = pair.session };
    const thread = try std.Thread.spawn(.{}, ModeChanger.run, .{&changer});
    defer {
        changer.stop.store(true, .seq_cst);
        thread.join();
    }
    const msg = sessionPromptTestMessage(1);
    for (0..200) |_| {
        pair.session.turn.waiting_prompts.lock();
        const claimed = claimTurnLocked(&pair.state, alloc, &msg, pair.session) catch |err| {
            pair.session.turn.waiting_prompts.unlock();
            return err;
        };
        pair.session.turn.waiting_prompts.unlock();
        defer giveBackClaim(pair.session, claimed);
        // The turn starts in one mode: its id and its permission mode come from the same change.
        const expected: types.PermissionMode = if (std.mem.eql(u8, claimed.mode, "ask")) .ask else .auto;
        try std.testing.expectEqual(expected, claimed.permission_mode);
    }
}

test "the owner's prompt reaches the follower's client as its turn starts, and the owner's client gets no copy" {
    const alloc = std.testing.allocator;
    var pair: CancelPair = undefined;
    try pair.open(alloc);
    defer pair.close();

    const msg = sessionPromptTestMessage(1);
    var turn: ?*ActivePrompt = null;
    defer if (turn) |claimed| giveBackClaim(pair.session, claimed);
    switch (try decideSessionPrompt(&pair.state, alloc, &msg, pair.session)) {
        .claimed => |claimed| turn = claimed,
        else => return error.TestUnexpectedResult,
    }
    const running = turn orelse return error.TestUnexpectedResult;

    try announcePromptTurn(pair.session, pair.state.connection_id, alloc, "prompt-owner", "OWNER_PROMPT", &.{});
    try std.testing.expect(std.mem.find(u8, pair.follower_wire.bytes.items, "\"user_message_chunk\"") != null);
    try std.testing.expect(std.mem.find(u8, pair.follower_wire.bytes.items, "OWNER_PROMPT") != null);
    try std.testing.expect(std.mem.find(u8, pair.owner_wire.bytes.items, "user_message_chunk") == null);

    giveBackClaim(pair.session, running);
    turn = null;
}

test "a follower's prompt reaches the owner's client as its turn starts, and the follower's client gets no copy" {
    const alloc = std.testing.allocator;
    var pair: CancelPair = undefined;
    try pair.open(alloc);
    defer pair.close();

    const msg = sessionPromptTestMessage(4);
    var turn: ?*ActivePrompt = null;
    defer if (turn) |claimed| giveBackClaim(pair.session, claimed);
    switch (try decideSessionPrompt(&pair.follower, alloc, &msg, pair.session)) {
        .claimed => |claimed| turn = claimed,
        else => return error.TestUnexpectedResult,
    }
    const running = turn orelse return error.TestUnexpectedResult;

    try announcePromptTurn(pair.session, pair.follower.connection_id, alloc, "prompt-follower", "FOLLOWER_PROMPT", &.{});
    try std.testing.expect(std.mem.find(u8, pair.owner_wire.bytes.items, "\"user_message_chunk\"") != null);
    try std.testing.expect(std.mem.find(u8, pair.owner_wire.bytes.items, "FOLLOWER_PROMPT") != null);
    try std.testing.expect(std.mem.find(u8, pair.follower_wire.bytes.items, "user_message_chunk") == null);

    giveBackClaim(pair.session, running);
    turn = null;
}

test "a follower's prompt queued behind the owner's turn reaches the owner's client when its turn starts, not when it is queued" {
    const alloc = std.testing.allocator;
    var pair: CancelPair = undefined;
    try pair.open(alloc);
    defer pair.close();

    const owner_msg = sessionPromptTestMessage(1);
    var turn: ?*ActivePrompt = null;
    defer if (turn) |claimed| giveBackClaim(pair.session, claimed);
    switch (try decideSessionPrompt(&pair.state, alloc, &owner_msg, pair.session)) {
        .claimed => |claimed| turn = claimed,
        else => return error.TestUnexpectedResult,
    }
    const running = turn orelse return error.TestUnexpectedResult;

    // The follower's prompt waits behind the owner's turn. Queueing sends nothing.
    const follower_msg = jsonrpc.Message{ .id = .{ .integer = 4 }, .method = "session/prompt", .params_raw = queue_session_prompt_params };
    switch (try decideSessionPrompt(&pair.follower, alloc, &follower_msg, pair.session)) {
        .delivered => |outcome| switch (outcome) {
            .queued => {},
            else => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expect(std.mem.find(u8, pair.owner_wire.bytes.items, "user_message_chunk") == null);
    try std.testing.expect(std.mem.find(u8, pair.follower_wire.bytes.items, "user_message_chunk") == null);

    // The owner's turn ends, and the queued prompt is taken to run next, as the worker does.
    var taken = blk: {
        pair.session.turn.waiting_prompts.lock();
        defer pair.session.turn.waiting_prompts.unlock();
        break :blk pair.session.turn.waiting_prompts.takeNextLocked() orelse return error.TestUnexpectedResult;
    };
    defer taken.deinit(alloc);
    var ended = running.msg;
    running.msg = .{};
    defer jsonrpc.freeMessage(alloc, &ended);
    try startNextTurn(running, pair.session, &taken);
    try std.testing.expect(std.mem.find(u8, pair.owner_wire.bytes.items, "user_message_chunk") == null);

    // The queued prompt's turn starts: the owner's client gets its text, and the follower's
    // client gets none.
    // The owner lists sh.fx/sessionClients, so its copy names the queued prompt's sender.
    pair.session.members.items[0].extensions = .initMany(&.{.session_clients});
    try announcePromptTurn(pair.session, running.from, alloc, "prompt-queued", "QUEUED_PROMPT", &.{});
    try std.testing.expect(std.mem.find(u8, pair.owner_wire.bytes.items, "QUEUED_PROMPT") != null);
    const sender_key = try alloc.print("\"sh.fx/client\":\"c{d}\"", .{running.from});
    defer alloc.free(sender_key);
    try std.testing.expect(std.mem.find(u8, pair.owner_wire.bytes.items, sender_key) != null);
    try std.testing.expect(std.mem.find(u8, pair.follower_wire.bytes.items, "user_message_chunk") == null);

    giveBackClaim(pair.session, running);
    turn = null;
}

test "a queued prompt's turn keeps by its own sender's keep, not by the keep of the turn before it" {
    const alloc = std.testing.allocator;
    for ([_]bool{ true, false }) |owner_keeps| {
        var pair: CancelPair = undefined;
        try pair.open(alloc);
        defer pair.close();
        const keep_set: sh_fx.Set = .initMany(&.{.keep_turn_on_disconnect});
        const no_keep: sh_fx.Set = .initMany(&.{});
        ownMember(&pair.state, pair.session).extensions = if (owner_keeps) keep_set else no_keep;
        ownMember(&pair.follower, pair.session).extensions = if (owner_keeps) no_keep else keep_set;

        const owner_msg = sessionPromptTestMessage(1);
        var turn: ?*ActivePrompt = null;
        defer if (turn) |claimed| giveBackClaim(pair.session, claimed);
        switch (try decideSessionPrompt(&pair.state, alloc, &owner_msg, pair.session)) {
            .claimed => |claimed| turn = claimed,
            else => return error.TestUnexpectedResult,
        }
        const running = turn orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(owner_keeps, running.keep_turn);

        const follower_msg = jsonrpc.Message{ .id = .{ .integer = 4 }, .method = "session/prompt", .params_raw = queue_session_prompt_params };
        switch (try decideSessionPrompt(&pair.follower, alloc, &follower_msg, pair.session)) {
            .delivered => |outcome| switch (outcome) {
                .queued => {},
                else => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }

        // The owner's turn ends, and the follower's queued prompt is taken to run next, as the worker does.
        var taken = blk: {
            pair.session.turn.waiting_prompts.lock();
            defer pair.session.turn.waiting_prompts.unlock();
            break :blk pair.session.turn.waiting_prompts.takeNextLocked() orelse return error.TestUnexpectedResult;
        };
        defer taken.deinit(alloc);
        var ended = running.msg;
        running.msg = .{};
        defer jsonrpc.freeMessage(alloc, &ended);
        try startNextTurn(running, pair.session, &taken);
        try std.testing.expectEqual(pair.follower.connection_id, running.from);
        try std.testing.expectEqual(!owner_keeps, running.keep_turn);

        giveBackClaim(pair.session, running);
        turn = null;
    }
}

test "a turn that late steers start keeps by its first steer's sender" {
    const alloc = std.testing.allocator;
    var line: prompt_line.Line = .{};
    defer line.deinit(alloc);
    var session_id = "keep-steers".*;
    var session: ActiveSessionState = undefined;
    session.session_id = &session_id;
    for ([_]bool{ true, false }) |first_keeps| {
        line.lock();
        try line.addLateLocked(alloc, "first steer", .{ .integer = 7 }, 2, first_keeps, null);
        try line.addLateLocked(alloc, "second steer", .{ .integer = 8 }, 3, !first_keeps, null);
        var taken = line.takeNextLocked() orelse {
            line.unlock();
            return error.TestUnexpectedResult;
        };
        line.unlock();
        defer taken.deinit(alloc);
        var active: ActivePrompt = .{ .host = undefined, .session = &session, .alloc = alloc, .msg = .{}, .mode = "", .permission_mode = .auto, .keep_turn = !first_keeps };
        try startNextTurn(&active, &session, &taken);
        defer {
            jsonrpc.freeMessage(alloc, &active.msg);
            freeSenderGroup(alloc, active.group_ids);
        }
        try std.testing.expectEqual(@as(ConnectionId, 2), active.from);
        try std.testing.expectEqual(first_keeps, active.keep_turn);
    }
}

test "an image in a prompt reaches the other client as a replay sends it" {
    const alloc = std.testing.allocator;
    var pair: CancelPair = undefined;
    try pair.open(alloc);
    defer pair.close();

    const png = "\x89PNG\r\n\x1a\nimage-bytes";
    const image = try image_attachments.captureInlineImageBytesInMemory(alloc, 1, "image/png", png);
    defer types.freeImageAttachment(alloc, image);
    const images = [_]types.ImageAttachment{image};
    try announcePromptTurn(pair.session, pair.follower.connection_id, alloc, "prompt-image", "", &images);

    var expected: std.Io.Writer.Allocating = .init(alloc);
    defer expected.deinit();
    try acp_types.writeUserImageChunk(&expected.writer, "prompt-image", "image/png", png);
    try std.testing.expect(std.mem.find(u8, pair.owner_wire.bytes.items, expected.writer.buffered()) != null);
    try std.testing.expect(std.mem.find(u8, pair.follower_wire.bytes.items, "user_message_chunk") == null);
}

/// How many times `needle` occurs in `haystack`.
fn countText(haystack: []const u8, needle: []const u8) usize {
    var count: usize = 0;
    var rest = haystack;
    while (std.mem.find(u8, rest, needle)) |at| {
        count += 1;
        rest = rest[at + needle.len ..];
    }
    return count;
}

test "a follower's session/close withdraws its waiting input, answers it cancelled before its close answer, and leaves the owner's queued prompt" {
    const alloc = std.testing.allocator;
    var pair: CancelPair = undefined;
    try pair.open(alloc);
    defer pair.close();

    // The owner's turn runs, and its claim opens the steering runtime to take input.
    const owner_msg = sessionPromptTestMessage(1);
    var turn: ?*ActivePrompt = null;
    defer if (turn) |claimed| giveBackClaim(pair.session, claimed);
    switch (try decideSessionPrompt(&pair.state, alloc, &owner_msg, pair.session)) {
        .claimed => |claimed| turn = claimed,
        else => return error.TestUnexpectedResult,
    }

    // While the turn takes input, the follower's steer waits in the steering runtime.
    const steer_msg = jsonrpc.Message{ .id = .{ .integer = 6 }, .method = "session/prompt", .params_raw = steer_session_prompt_params };
    switch (try decideSessionPrompt(&pair.follower, alloc, &steer_msg, pair.session)) {
        .delivered => |outcome| switch (outcome) {
            .steered => {},
            else => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }

    // The turn stops taking input, as `finishTurn` leaves the runtime. The follower's next
    // steer waits on the line as a late steer.
    pair.session.turn.steering.accepting = false;
    const late_msg = jsonrpc.Message{ .id = .{ .integer = 7 }, .method = "session/prompt", .params_raw = steer_session_prompt_params };
    switch (try decideSessionPrompt(&pair.follower, alloc, &late_msg, pair.session)) {
        .delivered => |outcome| switch (outcome) {
            .late => {},
            else => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }

    // Both connections queue a prompt with request id 4. The owner's must survive the
    // follower's close.
    const owner_queued = jsonrpc.Message{ .id = .{ .integer = 4 }, .method = "session/prompt", .params_raw = queue_session_prompt_params };
    switch (try decideSessionPrompt(&pair.state, alloc, &owner_queued, pair.session)) {
        .delivered => |outcome| switch (outcome) {
            .queued => {},
            else => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }
    const follower_queued = jsonrpc.Message{ .id = .{ .integer = 4 }, .method = "session/prompt", .params_raw = queue_session_prompt_params };
    switch (try decideSessionPrompt(&pair.follower, alloc, &follower_queued, pair.session)) {
        .delivered => |outcome| switch (outcome) {
            .queued => {},
            else => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }

    // The follower closes the session. Its withdrawn input is answered before its close answer.
    var close_msg = jsonrpc.Message{ .id = .{ .integer = 9 }, .method = "session/close", .params_raw = "{\"sessionId\":\"session_answers\"}" };
    try handleCloseSession(&pair.follower, alloc, &close_msg);

    // The owner's queued prompt stays, with its sender and request id. The owner hears nothing.
    pair.session.turn.waiting_prompts.lock();
    defer pair.session.turn.waiting_prompts.unlock();
    try std.testing.expectEqual(@as(usize, 1), pair.session.turn.waiting_prompts.queue.items.len);
    try std.testing.expectEqual(pair.state.connection_id, pair.session.turn.waiting_prompts.queue.items[0].from);
    try std.testing.expectEqual(@as(i64, 4), pair.session.turn.waiting_prompts.queue.items[0].msg.id.?.integer);
    try std.testing.expectEqual(@as(usize, 0), pair.session.turn.waiting_prompts.late.items.len);
    try std.testing.expectEqual(@as(usize, 0), pair.session.turn.steering.messages.items.len);
    try std.testing.expect(std.mem.find(u8, pair.owner_wire.bytes.items, "Request cancelled") == null);
    try std.testing.expect(!followsSession(&pair.follower, "session_answers"));

    // Each withdrawn steer and prompt gets exactly one cancelled answer on the follower's
    // writer, and all of them come before the close's answer. Their order among themselves
    // is not part of the contract.
    const wire = pair.follower_wire.bytes.items;
    const at_close = std.mem.find(u8, wire, "\"id\":9") orelse return error.TestUnexpectedResult;
    const needles = [_][]const u8{
        "\"id\":6,\"error\":{\"code\":-32800,\"message\":\"Request cancelled\"}",
        "\"id\":7,\"error\":{\"code\":-32800,\"message\":\"Request cancelled\"}",
        "\"id\":4,\"error\":{\"code\":-32800,\"message\":\"Request cancelled\"}",
    };
    for (needles) |needle| {
        try std.testing.expectEqual(@as(usize, 1), countText(wire, needle));
        const at = std.mem.find(u8, wire, needle) orelse return error.TestUnexpectedResult;
        try std.testing.expect(at < at_close);
    }
    try std.testing.expect(std.mem.find(u8, wire[at_close..], "\"result\":{}") != null);
    try std.testing.expectEqual(@as(usize, 3), countText(wire, "\"code\":-32800"));
}

test "a follower's disconnect withdraws its queued prompt with no write, and the trace names it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(folder);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ folder, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);
    defer debug_trace.resetForTest();

    var pair: CancelPair = undefined;
    try pair.open(alloc);
    defer pair.close();

    const owner_msg = sessionPromptTestMessage(1);
    var turn: ?*ActivePrompt = null;
    defer if (turn) |claimed| giveBackClaim(pair.session, claimed);
    switch (try decideSessionPrompt(&pair.state, alloc, &owner_msg, pair.session)) {
        .claimed => |claimed| turn = claimed,
        else => return error.TestUnexpectedResult,
    }

    const queued_msg = jsonrpc.Message{ .id = .{ .integer = 4 }, .method = "session/prompt", .params_raw = queue_session_prompt_params };
    switch (try decideSessionPrompt(&pair.follower, alloc, &queued_msg, pair.session)) {
        .delivered => |outcome| switch (outcome) {
            .queued => {},
            else => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }

    // The follower's connection ends. Its deinit leaves each session it follows the same way.
    detachFollower(&pair.follower, "session_answers", .left);

    // Nothing reaches the follower, and its queued prompt is gone.
    try std.testing.expectEqual(@as(usize, 0), pair.follower_wire.bytes.items.len);
    pair.session.turn.waiting_prompts.lock();
    const queued_after = pair.session.turn.waiting_prompts.queue.items.len;
    pair.session.turn.waiting_prompts.unlock();
    try std.testing.expectEqual(@as(usize, 0), queued_after);

    const trace = try readTraceFile(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "event=waiting_input_dropped session=session_answers request=4 reason=follower_left") != null);
}

test "a follower that closes while its own prompt's turn runs: it is answered cancelled, the turn goes on, and the turn's answer is dropped and traced" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(folder);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ folder, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);
    defer debug_trace.resetForTest();

    var pair: CancelPair = undefined;
    try pair.open(alloc);
    defer pair.close();

    // The follower's own prompt starts the turn.
    const follower_msg = sessionPromptTestMessage(3);
    var turn: ?*ActivePrompt = null;
    defer if (turn) |claimed| giveBackClaim(pair.session, claimed);
    switch (try decideSessionPrompt(&pair.follower, alloc, &follower_msg, pair.session)) {
        .claimed => |claimed| turn = claimed,
        else => return error.TestUnexpectedResult,
    }
    const running = turn orelse return error.TestUnexpectedResult;

    // The follower closes the session while its turn runs.
    var close_msg = jsonrpc.Message{ .id = .{ .integer = 9 }, .method = "session/close", .params_raw = "{\"sessionId\":\"session_answers\"}" };
    try handleCloseSession(&pair.follower, alloc, &close_msg);
    // The close answers the follower's own prompt first, so that answer is on its wire already.
    try std.testing.expect(std.mem.find(u8, pair.follower_wire.bytes.items, "\"stopReason\":\"cancelled\"") != null);

    // The turn goes on: it still holds the slot, and its worker still runs.
    pair.session.turn.waiting_prompts.lock();
    const still_running = pair.session.turn.prompt == running and pair.session.turn.waiting_prompts.worker_running;
    pair.session.turn.waiting_prompts.unlock();
    try std.testing.expect(still_running);

    // The turn ends. The close already answered the prompt, so the turn's answer is dropped and
    // traced, and the follower's wire holds exactly one answer.
    publishTurnOutcome(running, pair.follower.connection_id, .{ .integer = 3 }, &.{}, .{ .stop_reason = .end_turn }, null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, pair.follower_wire.bytes.items, "stopReason"));

    const trace = try readTraceFile(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "event=answer_dropped session=session_answers request=3 reason=answered_at_close") != null);
}

test "a steer that waits for a turn whose worker cannot start is answered to its sender, and traced" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(folder);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ folder, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);
    defer debug_trace.resetForTest();

    var pair: CancelPair = undefined;
    try pair.open(alloc);
    defer pair.close();

    // The owner's prompt is claimed, and the claim opens the steering runtime. No worker runs yet.
    const owner_msg = sessionPromptTestMessage(1);
    var claimed: ?*ActivePrompt = null;
    defer if (claimed) |claim| giveBackClaim(pair.session, claim);
    switch (try decideSessionPrompt(&pair.state, alloc, &owner_msg, pair.session)) {
        .claimed => |claim| claimed = claim,
        else => return error.TestUnexpectedResult,
    }

    // In the gap before the worker starts, the follower's steer joins the runtime.
    const steer_msg = jsonrpc.Message{ .id = .{ .integer = 6 }, .method = "session/prompt", .params_raw = steer_session_prompt_params };
    switch (try decideSessionPrompt(&pair.follower, alloc, &steer_msg, pair.session)) {
        .delivered => |outcome| switch (outcome) {
            .steered => {},
            else => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }

    // The spawn fails. startClaimedTurn takes the claim whether or not the spawn works, so
    // the test stops holding it before the call.
    const claim = claimed orelse return error.TestUnexpectedResult;
    claimed = null;
    prompt_test_controls.fail_next_spawn = true;
    try std.testing.expectError(error.SystemResources, startClaimedTurn(pair.session, claim));

    // The claim is given back, and the runtime holds no steer.
    pair.session.turn.waiting_prompts.lock();
    const given_back = pair.session.turn.prompt == null and !pair.session.turn.waiting_prompts.worker_running;
    pair.session.turn.waiting_prompts.unlock();
    try std.testing.expect(given_back);
    try std.testing.expectEqual(@as(usize, 0), pair.session.turn.steering.messages.items.len);

    // The follower gets the spawn error for its steer, once. The owner's writer gets nothing
    // from this path, and the trace names the steer.
    try std.testing.expectEqual(@as(usize, 1), countText(pair.follower_wire.bytes.items, "\"id\":6,\"error\":{\"code\":-32603,\"message\":\"SystemResources\"}"));
    try std.testing.expectEqual(@as(usize, 0), pair.owner_wire.bytes.items.len);
    const trace = try readTraceFile(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "event=waiting_input_dropped session=session_answers request=6 reason=spawn_failed") != null);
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

/// A session value for the accepted-input tests, open on `v2` when it is given.
fn acceptedInputTestSession(alloc: Allocator, session_id: []const u8, v2: ?*session_adapter.Session) !ActiveSessionState {
    return .{
        .session_id = try alloc.dupe(u8, session_id),
        .v2 = v2,
        .model = try alloc.dupe(u8, "m"),
        .mode = "default",
        .workspace_root = "/tmp",
        .api_key = &.{},
        .agent_step_limit = 1,
        .max_tool_result_bytes = 1024,
        .fast_mode = false,
        .effort = .auto,
        .first_call_tool_choice = .auto,
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = session_runtime.SessionRuntime.init(10),
    };
}

/// Delivers `text` as a steer from `state` to the running turn of `session`, as `session/prompt` does.
fn deliverSteerForTest(state: *ServerState, session: *ActiveSessionState, id: i64, text: []const u8) !DeliveryOutcome {
    session.turn.waiting_prompts.lock();
    defer session.turn.waiting_prompts.unlock();
    return deliverSteerLocked(state, session, .{ .integer = id }, text);
}

const DiscardTestFrames = struct {
    fn write(_: ?*anyopaque, _: []const u8) !void {}
};

/// A libfx host's attachment store for the checkpoint, restore and snapshot
/// pins: one table with ids from 1, and a switch that fills it.
const PinAttachments = struct {
    alloc: Allocator,
    payloads: std.ArrayList(?[]u8) = .empty,
    full: bool = false,

    fn store(self: *PinAttachments) host_attachments.Store {
        return .{ .context = self, .take_fn = take, .put_fn = put };
    }

    fn take(raw: ?*anyopaque, alloc: Allocator, id: host_attachments.Id, max_bytes: usize) host_attachments.TakeError![]u8 {
        const self: *PinAttachments = @ptrCast(@alignCast(raw.?));
        if (id == 0 or id > self.payloads.items.len) return error.AttachmentUnavailable;
        const bytes = self.payloads.items[id - 1] orelse return error.AttachmentUnavailable;
        if (bytes.len > max_bytes) return error.AttachmentTooLarge;
        self.payloads.items[id - 1] = null;
        defer self.alloc.free(bytes);
        return alloc.dupe(u8, bytes);
    }

    fn put(raw: ?*anyopaque, bytes: []const u8) host_attachments.PutError!host_attachments.Id {
        const self: *PinAttachments = @ptrCast(@alignCast(raw.?));
        if (self.full) return error.AttachmentStoreFull;
        const copy = try self.alloc.dupe(u8, bytes);
        errdefer self.alloc.free(copy);
        try self.payloads.append(self.alloc, copy);
        return @intCast(self.payloads.items.len);
    }

    /// The payload at `id`, which the test reads without taking it.
    fn peek(self: *const PinAttachments, id: host_attachments.Id) []const u8 {
        return self.payloads.items[id - 1].?;
    }

    fn deinit(self: *PinAttachments) void {
        for (self.payloads.items) |bytes| if (bytes) |held| self.alloc.free(held);
        self.payloads.deinit(self.alloc);
    }
};

const PinFrames = struct {
    bytes: std.ArrayList(u8) = .empty,

    fn write(raw: ?*anyopaque, line: []const u8) !void {
        const self: *PinFrames = @ptrCast(@alignCast(raw.?));
        try self.bytes.appendSlice(std.testing.allocator, line);
    }
};

/// A libfx host's server with an attachment store, for the pins of the
/// journal methods. It points into itself, so it stays where `init` put it.
const JournalPinFixture = struct {
    frames: PinFrames = .{},
    attachments: PinAttachments,
    host: Host,
    state: ServerState,

    fn init(self: *JournalPinFixture, alloc: Allocator) void {
        self.* = .{ .attachments = .{ .alloc = alloc }, .host = testHost(alloc), .state = undefined };
        self.host.cfg.minimal_kernel = true;
        self.host.cfg.host_attachments = self.attachments.store();
        self.state = .{
            .alloc = alloc,
            .host = &self.host,
            .writer = frame_writer.Writer.initCallback(&self.frames, PinFrames.write),
            .initialized = true,
        };
    }

    fn deinit(self: *JournalPinFixture) void {
        self.state.deinit();
        self.host.deinit();
        self.attachments.deinit();
        self.frames.bytes.deinit(std.testing.allocator);
    }

    fn open(self: *JournalPinFixture, session_id: []const u8) !*ActiveSessionState {
        return openSession(&self.state, try acceptedInputTestSession(self.state.alloc, session_id, null), null);
    }

    /// Sends `method` with `params` through the dispatch, and checks the exact frame it answers with.
    fn expectAnswer(self: *JournalPinFixture, method: []const u8, params: ?[]const u8, expected: []const u8) !void {
        defer self.frames.bytes.clearRetainingCapacity();
        var msg = jsonrpc.Message{ .id = .{ .integer = 9 }, .method = method, .params_raw = params };
        try dispatch(&self.state, std.testing.allocator, &msg);
        try std.testing.expectEqualStrings(expected, self.frames.bytes.items);
    }
};

/// Appends `count` turns whose answer is `answer_len` bytes to `agent`'s history.
fn appendPinTurns(alloc: Allocator, agent: anytype, count: usize, answer_len: usize) !void {
    for (0..count) |_| {
        const user = try alloc.dupe(u8, "hello");
        errdefer alloc.free(user);
        const answer = try alloc.alloc(u8, answer_len);
        errdefer alloc.free(answer);
        @memset(answer, 'w');
        try agent.history.append(alloc, .{ .assistant = .{ .user = .{ .text = user }, .assistant = answer } });
    }
}

fn clearPinTurns(alloc: Allocator, agent: anytype) void {
    for (agent.history.items) |turn| types.freeHistoryTurn(alloc, turn);
    agent.history.clearRetainingCapacity();
}

test "_sh.fx/session/checkpoint answers each request with the same bytes" {
    const alloc = std.testing.allocator;
    var fixture: JournalPinFixture = undefined;
    fixture.init(alloc);
    defer fixture.deinit();
    const session = try fixture.open("s-pin");
    try appendPinTurns(alloc, &session.session_rt.agent, 1, 5);
    const method = sh_fx.method.session_checkpoint;

    try fixture.expectAnswer(method, null, "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32602,\"message\":\"Invalid checkpoint params\"}}\n");
    try fixture.expectAnswer(method, "{\"sessionId\":\"other\"}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32002,\"message\":\"Unknown session\",\"data\":{\"sessionId\":\"other\"}}}\n");
    try fixture.expectAnswer(method, "{}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32602,\"message\":\"Unknown session\"}}\n");
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\",\"checkpointMeta\":5}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32602,\"message\":\"Invalid checkpoint meta\"}}\n");
    fixture.host.cfg.host_attachments = null;
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\"}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32600,\"message\":\"Checkpoint is unavailable\"}}\n");
    fixture.host.cfg.host_attachments = fixture.attachments.store();
    fixture.attachments.full = true;
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\"}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32600,\"message\":\"Checkpoint is unavailable\"}}\n");
    fixture.attachments.full = false;
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\",\"checkpointMeta\":{\"libfxVersion\":\"1.2.3\",\"model\":\"m\"}}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{\"checkpointAttachment\":1}}\n");

    // The attachment holds the session's checkpoint, with the meta it was given.
    const expected = try agent_checkpoint.encode(alloc, session.session_rt.agent.history.items, session.session_rt.agent.turn_usage, .{ .libfx_version = "1.2.3", .model = "m" });
    defer alloc.free(expected);
    try std.testing.expectEqualSlices(u8, expected, fixture.attachments.peek(1));
}

test "_sh.fx/session/restore answers each request with the same bytes" {
    const alloc = std.testing.allocator;
    var fixture: JournalPinFixture = undefined;
    fixture.init(alloc);
    defer fixture.deinit();
    const session = try fixture.open("s-pin");
    _ = try fixture.open("s-empty-meta");
    const method = sh_fx.method.session_restore;
    const history = [_]types.HistoryTurn{.{ .assistant = .{ .user = .{ .text = @constCast("hello") }, .assistant = @constCast("world") } }};
    const with_meta = try agent_checkpoint.encode(alloc, &history, .{}, .{ .libfx_version = "1.2.3", .tool_schema_hash = "h", .model = "m" });
    defer alloc.free(with_meta);
    const without_meta = try agent_checkpoint.encode(alloc, &history, .{}, .{});
    defer alloc.free(without_meta);
    const newer = try alloc.dupe(u8, with_meta);
    defer alloc.free(newer);
    @memset(newer[4..6], 0xff);
    const store = fixture.attachments.store();

    try fixture.expectAnswer(method, null, "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32602,\"message\":\"Invalid restore params\"}}\n");
    try fixture.expectAnswer(method, "{\"sessionId\":\"other\",\"checkpointAttachment\":1}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32002,\"message\":\"Unknown session\",\"data\":{\"sessionId\":\"other\"}}}\n");
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\"}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32602,\"message\":\"Missing checkpoint\"}}\n");
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\",\"checkpointAttachment\":\"1\"}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32602,\"message\":\"Invalid checkpoint\"}}\n");
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\",\"checkpointAttachment\":99}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32602,\"message\":\"Invalid checkpoint\"}}\n");
    fixture.host.cfg.host_attachments = null;
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\",\"checkpointAttachment\":1}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32602,\"message\":\"Invalid checkpoint\"}}\n");
    fixture.host.cfg.host_attachments = store;

    const too_large = try alloc.alloc(u8, agent_checkpoint.max_checkpoint_bytes + 1);
    defer alloc.free(too_large);
    @memset(too_large, 0);
    try std.testing.expectEqual(@as(host_attachments.Id, 1), try store.put(too_large));
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\",\"checkpointAttachment\":1}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32602,\"message\":\"Checkpoint is too large\"}}\n");

    // A journaled session's history changes only through its journal.
    session.journal = .{ .writer = &fixture.state.writer };
    try std.testing.expectEqual(@as(host_attachments.Id, 2), try store.put(with_meta));
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\",\"checkpointAttachment\":2}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32600,\"message\":\"A journaled session cannot restore a checkpoint\"}}\n");
    session.journal = null;

    try std.testing.expectEqual(@as(host_attachments.Id, 3), try store.put("not a checkpoint"));
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\",\"checkpointAttachment\":3}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32602,\"message\":\"Invalid or non-fresh checkpoint\"}}\n");
    try std.testing.expectEqual(@as(host_attachments.Id, 4), try store.put(newer));
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\",\"checkpointAttachment\":4}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32602,\"message\":\"Checkpoint was written by a newer fx\"}}\n");

    try std.testing.expectEqual(@as(host_attachments.Id, 5), try store.put(with_meta));
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\",\"checkpointAttachment\":5}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{\"checkpointMeta\":{\"libfxVersion\":\"1.2.3\",\"toolSchemaHash\":\"h\",\"model\":\"m\"}}}\n");
    try std.testing.expectEqual(@as(usize, 1), session.session_rt.agent.history.items.len);
    // The session is no longer fresh.
    try std.testing.expectEqual(@as(host_attachments.Id, 6), try store.put(with_meta));
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\",\"checkpointAttachment\":6}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32602,\"message\":\"Invalid or non-fresh checkpoint\"}}\n");

    try std.testing.expectEqual(@as(host_attachments.Id, 7), try store.put(without_meta));
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-empty-meta\",\"checkpointAttachment\":7}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"result\":null}\n");
}

test "_sh.fx/journal/snapshot answers each request with the same bytes" {
    const alloc = std.testing.allocator;
    var fixture: JournalPinFixture = undefined;
    fixture.init(alloc);
    defer fixture.deinit();
    const session = try fixture.open("s-pin");
    const agent = &session.session_rt.agent;
    try appendPinTurns(alloc, agent, 1, 5);
    const method = sh_fx.method.journal_snapshot;
    const none = "{\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{\"snapshotAttachment\":null}}\n";

    try fixture.expectAnswer(method, null, "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32602,\"message\":\"Invalid snapshot params\"}}\n");
    try fixture.expectAnswer(method, "{\"sessionId\":\"other\"}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32002,\"message\":\"Unknown session\",\"data\":{\"sessionId\":\"other\"}}}\n");
    fixture.host.cfg.host_attachments = null;
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\"}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32600,\"message\":\"Snapshot is unavailable\"}}\n");
    fixture.host.cfg.host_attachments = fixture.attachments.store();
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\",\"checkpointMeta\":[]}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32602,\"message\":\"Invalid checkpoint meta\"}}\n");
    // No journal, then a journal with no event yet: not quiet.
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\"}", none);
    session.journal = .{ .writer = &fixture.state.writer };
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\"}", none);
    session.journal.?.cursor.next_seq = 4;
    session.journal.?.progress_open = true;
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\"}", none);
    session.journal.?.progress_open = false;

    fixture.attachments.full = true;
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\"}", none);
    fixture.attachments.full = false;
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\",\"checkpointMeta\":{\"model\":\"m\"}}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{\"snapshotAttachment\":1,\"atSeq\":3}}\n");
    const checkpoint = try agent.checkpoint(alloc, .{ .model = "m" });
    defer alloc.free(checkpoint);
    const cursor = session.journal.?.cursor;
    const expected = try journal_events.encodeSnapshot(alloc, 3, cursor.turn, session.journal.?.last_turn_id.slice(), null, checkpoint);
    defer alloc.free(expected);
    try std.testing.expectEqualSlices(u8, expected, fixture.attachments.peek(1));

    // A session past a snapshot's bounds gets none, and the answer says why.
    try appendPinTurns(alloc, agent, agent_checkpoint.max_history_turns, 1);
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\"}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{\"snapshotAttachment\":null,\"skipped\":\"too_many_turns\"}}\n");
    clearPinTurns(alloc, agent);
    try appendPinTurns(alloc, agent, 1, agent_checkpoint.max_checkpoint_bytes);
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\"}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{\"snapshotAttachment\":null,\"skipped\":\"too_large\"}}\n");
    try std.testing.expectEqual(@as(usize, 1), fixture.attachments.payloads.items.len);
}

/// The journal events `events` as the JSON array a host stores, from seq 1.
fn pinJournalEvents(alloc: Allocator, events: []const journal_events.Event, stored: ?*const session_codec.StoredImages) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var cursor: journal_events.Cursor = .{};
    try out.writer.writeByte('[');
    for (events, 0..) |event, index| {
        if (index > 0) try out.writer.writeByte(',');
        cursor = if (stored) |names| try cursor.writeNamingImages(&out.writer, event, names) else try cursor.write(&out.writer, event);
    }
    try out.writer.writeByte(']');
    return out.toOwnedSlice();
}

fn pinOpenTurn() session_codec.RecoveryCheckpoint {
    return .{
        .turn_id = 2,
        .user = .{ .text = @constCast("open prompt") },
        .assistant_source = @constCast(""),
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{ .provider = .gateway, .model = @constCast("fake/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 3,
        .consumed_provider_attempts = 0,
    };
}

/// Puts `bytes` in the fixture's store and returns the params that name it as `field`.
fn pinAttachmentParams(fixture: *JournalPinFixture, session_id: []const u8, field: []const u8, bytes: []const u8, extra: []const u8) ![]u8 {
    const id = try fixture.attachments.store().put(bytes);
    return std.testing.allocator.print("{{\"sessionId\":\"{s}\",\"{s}\":{d}{s}}}", .{ session_id, field, id, extra });
}

fn expectPinOpen(fixture: *JournalPinFixture, session_id: []const u8, events: []const u8, extra: []const u8, expected: []const u8) !void {
    const params = try pinAttachmentParams(fixture, session_id, "journalAttachment", events, extra);
    defer std.testing.allocator.free(params);
    try fixture.expectAnswer(sh_fx.method.journal_open, params, expected);
}

test "_sh.fx/journal/open answers each request with the same bytes" {
    const alloc = std.testing.allocator;
    var fixture: JournalPinFixture = undefined;
    fixture.init(alloc);
    defer fixture.deinit();
    const session = try fixture.open("s-pin");
    const used = try fixture.open("s-used");
    used.session_rt.agent.fresh = false;
    const method = sh_fx.method.journal_open;
    const invalid_params = "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32602,\"message\":\"Invalid journal params\"}}\n";
    const invalid = "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32602,\"message\":\"Invalid journal\"}}\n";
    const too_large = "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32602,\"message\":\"Journal is too large\"}}\n";

    // An open journal writes frames only a client that lists sh.fx/journal reads.
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\"}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32602,\"message\":\"The journal needs the sh.fx/journal capability in clientCapabilities._meta\"}}\n");
    fixture.state.extensions = sh_fx.Set.initMany(&.{.journal});
    try fixture.expectAnswer(method, null, invalid_params);
    try fixture.expectAnswer(method, "{\"sessionId\":\"other\"}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32002,\"message\":\"Unknown session\",\"data\":{\"sessionId\":\"other\"}}}\n");

    // The attachments.
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\",\"journalAttachment\":\"1\"}", invalid);
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\",\"journalAttachment\":99}", invalid);
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\",\"snapshotAttachment\":0}", invalid);
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\",\"snapshotAttachment\":99}", invalid);
    fixture.host.cfg.host_attachments = null;
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\",\"journalAttachment\":1}", invalid);
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\",\"snapshotAttachment\":1}", invalid);
    fixture.host.cfg.host_attachments = fixture.attachments.store();
    const big = try alloc.alloc(u8, @max(libfx_journal.max_load_bytes, journal_events.max_snapshot_bytes) + 1);
    defer alloc.free(big);
    @memset(big, ' ');
    try expectPinOpen(&fixture, "s-pin", big, "", too_large);
    {
        const params = try pinAttachmentParams(&fixture, "s-pin", "snapshotAttachment", big, "");
        defer alloc.free(params);
        try fixture.expectAnswer(method, params, too_large);
    }

    // The flags and the image window.
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\",\"inputsDurable\":\"yes\"}", invalid_params);
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\",\"imageStore\":1}", invalid_params);
    for ([_][]const u8{ "[]", "{\"images\":0}", "{\"bytes\":-1}", "{\"images\":\"4\"}", "{\"frames\":4}" }) |window| {
        const params = try alloc.print("{{\"sessionId\":\"s-pin\",\"imageWindow\":{s}}}", .{window});
        defer alloc.free(params);
        try fixture.expectAnswer(method, params, invalid_params);
    }

    // What the events can be.
    try expectPinOpen(&fixture, "s-pin", "not a journal", "", invalid);
    const history = [_]types.HistoryTurn{.{ .assistant = .{ .user = .{ .text = @constCast("hello") }, .assistant = @constCast("world") } }};
    const committed = try pinJournalEvents(alloc, &.{.{ .turn_committed = history[0] }}, null);
    defer alloc.free(committed);
    const newer = try std.mem.replaceOwned(u8, alloc, committed, "\"v\":1,", "\"v\":99,");
    defer alloc.free(newer);
    try expectPinOpen(&fixture, "s-pin", newer, "", "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32602,\"message\":\"Journal was written by a newer fx\"}}\n");
    const out_of_order = try std.mem.replaceOwned(u8, alloc, committed, "\"seq\":1,", "\"seq\":2,");
    defer alloc.free(out_of_order);
    try expectPinOpen(&fixture, "s-pin", out_of_order, "", "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32602,\"message\":\"Journal events are out of order\"}}\n");
    {
        var many: [journal_events.max_history_turns + 1]journal_events.Event = undefined;
        for (&many) |*event| event.* = .{ .turn_committed = history[0] };
        const events = try pinJournalEvents(alloc, &many, null);
        defer alloc.free(events);
        try expectPinOpen(&fixture, "s-pin", events, "", "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32602,\"message\":\"Journal holds more than 1024 turns\"}}\n");
    }
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-used\"}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32600,\"message\":\"A journal opens only on a new session\"}}\n");

    // A journal with a finished turn, a follow-up no turn ran, and an open turn that left a call running.
    const call = [_]types.ToolCall{.{ .id = "call-1", .name = "shell", .arguments_json = "{\"cmd\":\"ls\"}" }};
    const open_events = try pinJournalEvents(alloc, &.{
        .{ .turn_committed = history[0] },
        .{ .input_accepted = .{ .id = "in-1", .text = "then add tests", .kind = .follow_up } },
        .{ .turn_progress = .{ .checkpoint = pinOpenTurn(), .model = "fake/model", .turn_id = "t-open" } },
        .{ .tool_intent = &call },
    }, null);
    defer alloc.free(open_events);
    try expectPinOpen(&fixture, "s-pin", open_events, ",\"inputsDurable\":true,\"imageWindow\":{\"images\":3,\"bytes\":1000}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{\"turns\":1,\"resumable\":true,\"openTurnId\":\"t-open\",\"runningCalls\":[{\"id\":\"call-1\",\"name\":\"shell\",\"arguments\":\"{\\\"cmd\\\":\\\"ls\\\"}\"}],\"followUps\":[{\"id\":\"in-1\",\"text\":\"then add tests\"}]}}\n");
    try std.testing.expect(session.journal.?.inputs_durable);
    try std.testing.expectEqual(@as(usize, 3), session.journal.?.image_window.max_images);
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\"}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32600,\"message\":\"Journal is already open\"}}\n");

    // No attachment is an empty journal.
    _ = try fixture.open("s-empty");
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-empty\"}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{\"turns\":0,\"resumable\":false,\"followUps\":[]}}\n");

    // A yielded open turn says so.
    const yielded_events = try pinJournalEvents(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = pinOpenTurn(), .model = "fake/model", .turn_id = "t-yield" } },
        .turn_yielded,
    }, null);
    defer alloc.free(yielded_events);
    _ = try fixture.open("s-yield");
    try expectPinOpen(&fixture, "s-yield", yielded_events, "", "{\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{\"turns\":0,\"resumable\":true,\"yielded\":true,\"openTurnId\":\"t-yield\",\"followUps\":[]}}\n");
}

test "_sh.fx/journal/stage_images answers each request with the same bytes, and the open that needs them" {
    const alloc = std.testing.allocator;
    var fixture: JournalPinFixture = undefined;
    fixture.init(alloc);
    defer fixture.deinit();
    fixture.state.extensions = sh_fx.Set.initMany(&.{.journal});
    const session = try fixture.open("s-pin");
    const method = sh_fx.method.journal_stage_images;
    const invalid = "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32602,\"message\":\"Invalid journal images\"}}\n";
    const too_large = "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32602,\"message\":\"Journal images are too large\"}}\n";

    // A journal whose one turn names an image the host stored.
    const shot = "\x89PNG\r\n\x1a\nstaged shot";
    var name = session_codec.imageNameOf(shot);
    var stored: session_codec.StoredImages = .{};
    defer stored.deinit(alloc);
    try stored.add(alloc, name);
    var images = [_]types.ImageAttachment{.{ .id = 1, .path = @constCast("inline://image"), .media_type = @constCast("image/png"), .snapshot_sha256 = &name, .inline_data = @constCast(shot) }};
    const turn: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("look"), .images = &images }, .assistant = @constCast("ok") } };
    const events = try pinJournalEvents(alloc, &.{.{ .turn_committed = turn }}, &stored);
    defer alloc.free(events);
    const needed = try alloc.print("{{\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{{\"imagesNeeded\":[\"{s}\"]}}}}\n", .{&name});
    defer alloc.free(needed);
    try expectPinOpen(&fixture, "s-pin", events, ",\"imageStore\":true", needed);
    try std.testing.expect(session.journal == null);

    try fixture.expectAnswer(method, null, invalid);
    try fixture.expectAnswer(method, "{\"sessionId\":\"other\",\"images\":[]}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32002,\"message\":\"Unknown session\",\"data\":{\"sessionId\":\"other\"}}}\n");
    fixture.host.cfg.host_attachments = null;
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\",\"images\":[{}]}", invalid);
    fixture.host.cfg.host_attachments = fixture.attachments.store();
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\"}", invalid);
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\",\"images\":[]}", invalid);
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\",\"images\":{}}", invalid);
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\",\"images\":[1]}", invalid);
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\",\"images\":[{\"attachment\":1}]}", invalid);
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\",\"images\":[{\"name\":7,\"attachment\":1}]}", invalid);
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\",\"images\":[{\"name\":\"not-a-name\",\"attachment\":1}]}", invalid);
    const named = struct {
        fn params(name_text: []const u8, attachment: []const u8) ![]u8 {
            return std.testing.allocator.print("{{\"sessionId\":\"s-pin\",\"images\":[{{\"name\":\"{s}\",\"attachment\":{s}}}]}}", .{ name_text, attachment });
        }
    }.params;
    inline for (.{ "\"1\"", "0", "99" }) |attachment| {
        const params = try named(&name, attachment);
        defer alloc.free(params);
        try fixture.expectAnswer(method, params, invalid);
    }
    {
        const over = try alloc.alloc(u8, image_attachments.max_image_bytes + 1);
        defer alloc.free(over);
        @memset(over, 1);
        const id = try fixture.attachments.store().put(over);
        const id_text = try alloc.print("{d}", .{id});
        defer alloc.free(id_text);
        const params = try named(&name, id_text);
        defer alloc.free(params);
        try fixture.expectAnswer(method, params, too_large);
    }
    {
        const id = try fixture.attachments.store().put("other bytes");
        const id_text = try alloc.print("{d}", .{id});
        defer alloc.free(id_text);
        const params = try named(&name, id_text);
        defer alloc.free(params);
        try fixture.expectAnswer(method, params, "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32602,\"message\":\"Image does not match its name\"}}\n");
    }
    // Past the staging limits: the image count, then the bytes.
    {
        const id = try fixture.attachments.store().put(shot);
        const id_text = try alloc.print("{d}", .{id});
        defer alloc.free(id_text);
        const params = try named(&name, id_text);
        defer alloc.free(params);
        var filler: usize = 0;
        while (session.staged_images.images.count() < max_staged_images) : (filler += 1) {
            var text: [24]u8 = undefined;
            const bytes = try alloc.dupe(u8, try std.mem.print(&text, "filler {d}", .{filler}));
            try session.staged_images.add(alloc, session_codec.imageNameOf(bytes), bytes);
        }
        try fixture.expectAnswer(method, params, too_large);
        session.staged_images.clear(alloc);
        session.staged_images.bytes = max_staged_image_bytes;
        const again = try fixture.attachments.store().put(shot);
        const again_text = try alloc.print("{d}", .{again});
        defer alloc.free(again_text);
        const again_params = try named(&name, again_text);
        defer alloc.free(again_params);
        try fixture.expectAnswer(method, again_params, too_large);
        session.staged_images.bytes = 0;
    }
    {
        const id = try fixture.attachments.store().put(shot);
        const id_text = try alloc.print("{d}", .{id});
        defer alloc.free(id_text);
        const params = try named(&name, id_text);
        defer alloc.free(params);
        try fixture.expectAnswer(method, params, "{\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{\"staged\":1}}\n");
    }

    // The next open finds the image, and staging after it is refused.
    try expectPinOpen(&fixture, "s-pin", events, ",\"imageStore\":true", "{\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{\"turns\":1,\"resumable\":false,\"followUps\":[]}}\n");
    try std.testing.expectEqual(@as(usize, 0), session.staged_images.images.count());
    try fixture.expectAnswer(method, "{\"sessionId\":\"s-pin\",\"images\":[{}]}", "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32600,\"message\":\"Journal is already open\"}}\n");
}

test "eb03: ACP steering records input_accepted unless session journal declares inputs_durable" {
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

    var test_host = testHost(alloc);
    defer test_host.deinit();
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(null, DiscardTestFrames.write),
    };
    defer state.deinit();
    const session = try openSession(&state, try acceptedInputTestSession(alloc, v2.id(), v2), null);
    try v2.beginTurn();
    session.turn.steering.open(alloc);

    // Case 1: no libfx journal -> writes input_accepted.
    _ = try deliverSteerForTest(&state, session, 1, "no journal steer");
    // Case 2: journal with inputs_durable == false -> writes input_accepted.
    session.journal = .{ .writer = &state.writer, .inputs_durable = false };
    _ = try deliverSteerForTest(&state, session, 2, "non-durable journal steer");
    // Case 3: journal with inputs_durable == true -> writes nothing to v2, still queues steer.
    session.journal.?.inputs_durable = true;
    _ = try deliverSteerForTest(&state, session, 3, "durable journal steer");

    var pending = try v2.pendingAcceptedInputs(alloc);
    defer pending.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), pending.texts.len);
    try std.testing.expectEqualStrings("no journal steer", pending.texts[0]);
    try std.testing.expectEqualStrings("non-durable journal steer", pending.texts[1]);

    const from = ownMember(&state, session).connection_id;
    try std.testing.expect(session.turn.steering.findQueuedRequest(from, .{ .integer = 3 }) != null);
    try std.testing.expectEqual(@as(?u64, null), session.turn.steering.findQueuedRequest(from, .{ .integer = 3 }).?.v2_input_id);
}

test "eb03: handleKernelWithdraw writes input_withdrawn before modifying memory" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The write fails with an I/O error and then succeeds. It is not `BrokenPipe`: that one means the
    // client closed for good, so the writer drops later notifications and refuses later frames
    // (`frame_writer.Writer.dropping`), and no client comes back on it.
    const FailingWriter = struct {
        fail_writes: bool = true,
        frames: std.ArrayList(u8) = .empty,

        fn write(raw: ?*anyopaque, line: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.fail_writes) return error.InputOutput;
            try self.frames.appendSlice(std.testing.allocator, line);
        }
    };
    var capture = FailingWriter{};
    defer capture.frames.deinit(alloc);

    var test_host = testHost(alloc);
    defer test_host.deinit();
    test_host.cfg.minimal_kernel = true;
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&capture, FailingWriter.write),
    };
    defer state.deinit();
    var value = try acceptedInputTestSession(alloc, "s-withdraw", null);
    value.journal = .{ .writer = &state.writer };
    const session = try openSession(&state, value, null);
    session.turn.steering.open(alloc);
    try session.turn.steering.enqueueInput(alloc, "keep until written", "in_1");

    var withdraw_msg = jsonrpc.Message{
        .id = .{ .integer = 7 },
        .method = sh_fx.method.session_withdraw_steer,
        .params_raw = "{\"sessionId\":\"s-withdraw\",\"id\":\"in_1\"}",
    };
    // Journal append fails: memory must remain unchanged.
    try std.testing.expectError(error.InputOutput, handleKernelWithdraw(&state, arena, &withdraw_msg));
    try std.testing.expect(session.turn.steering.hasInput("in_1"));

    // Journal append succeeds: input_withdrawn is written and memory is removed.
    capture.fail_writes = false;
    try handleKernelWithdraw(&state, arena, &withdraw_msg);
    try std.testing.expect(!session.turn.steering.hasInput("in_1"));
    try std.testing.expect(std.mem.find(u8, capture.frames.items, "input_withdrawn") != null);
    try std.testing.expect(std.mem.find(u8, capture.frames.items, "\"result\":\"withdrawn\"") != null);
}

test "eb03: $/cancel_request withdraws queued steer, records input_withdrawn, and answers it cancelled" {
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

    var wire = AnswerWire{ .alloc = alloc };
    defer wire.deinit();
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&wire, AnswerWire.write),
    };
    defer state.deinit();
    const session = try openSession(&state, try acceptedInputTestSession(alloc, v2.id(), v2), null);
    try v2.beginTurn();
    const from = ownMember(&state, session).connection_id;
    // A steer is queued only while a turn runs, and `$/cancel_request` looks for it while one does.
    var running = answerTestPrompt(&state, session, from);
    session.turn.waiting_prompts.lock();
    session.turn.prompt = &running;
    session.turn.waiting_prompts.unlock();
    defer {
        session.turn.waiting_prompts.lock();
        session.turn.prompt = null;
        session.turn.waiting_prompts.unlock();
    }
    session.turn.steering.open(alloc);
    _ = try deliverSteerForTest(&state, session, 99, "cancel me");
    try std.testing.expect(session.turn.steering.findQueuedRequest(from, .{ .integer = 99 }).?.v2_input_id != null);

    handleRequestCancellation(&state, alloc, "{\"requestId\":99}");
    try std.testing.expect(session.turn.steering.findQueuedRequest(from, .{ .integer = 99 }) == null);

    var pending = try v2.pendingAcceptedInputs(alloc);
    defer pending.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), pending.ids.len);

    // The withdrawn steer is answered on its own request, as the stack answers withdrawn input.
    try std.testing.expect(std.mem.find(u8, wire.bytes.items, "\"id\":99") != null);
    try std.testing.expect(std.mem.find(u8, wire.bytes.items, "-32800") != null);
}

test "a turn's end keeps the accepted records of the steers it hands back, and their next turn runs as one record" {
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

    var test_host = testHost(alloc);
    defer test_host.deinit();
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(null, DiscardTestFrames.write),
    };
    defer state.deinit();
    const session = try openSession(&state, try acceptedInputTestSession(alloc, v2.id(), v2), null);
    try v2.beginTurn();
    session.turn.steering.open(alloc);

    // More steers than one chunk of `withdrawLeavingInputs` holds.
    const queued_count: usize = 40;
    for (0..queued_count) |i| {
        var text_buf: [24]u8 = undefined;
        const text = try std.mem.print(&text_buf, "steer-{d}", .{i});
        _ = try deliverSteerForTest(&state, session, @intCast(i + 100), text);
    }

    // The turn's end hands every steer back with its record still accepted
    // (`tests/tla/session/AcceptedInput.tla` HandBack).
    const finished = finished: {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        break :finished try session.turn.steering.finishTurn(alloc, alloc, "turn_finished");
    };
    defer finished.deinit(alloc);
    try std.testing.expectEqual(queued_count, finished.untaken.len);
    {
        var pending = try v2.pendingAcceptedInputs(alloc);
        defer pending.deinit(alloc);
        try std.testing.expectEqual(queued_count, pending.ids.len);
    }

    // One steer runs as its own record.
    try std.testing.expectEqual(finished.untaken[0].v2_input_id, acceptedInputForNextTurn(alloc, session, finished.untaken[0..1]));

    // Several run as one new record for their joined text, which replaces theirs.
    const group = finished.untaken[0..3];
    const joined = acceptedInputForNextTurn(alloc, session, group).?;
    {
        var pending = try v2.pendingAcceptedInputs(alloc);
        defer pending.deinit(alloc);
        try std.testing.expectEqual(queued_count - 2, pending.ids.len);
        try std.testing.expectEqual(joined, pending.ids[pending.ids.len - 1]);
        try std.testing.expectEqualStrings("steer-0\nsteer-1\nsteer-2", pending.texts[pending.texts.len - 1]);
    }

    // Steers that leave without running are withdrawn, in chunks, with no allocation.
    withdrawLeavingInputs(session, finished.untaken[3..], &.{});
    var pending = try v2.pendingAcceptedInputs(alloc);
    defer pending.deinit(alloc);
    try std.testing.expectEqualSlices(u64, &.{joined}, pending.ids);
}

test "a session opens with its store's home as its capture home while workspace captures are on, and with none while they are off" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var test_host = testHost(alloc);
    defer test_host.deinit();
    test_host.store = try session_adapter.Store.open(alloc, home);
    for ([_]bool{ true, false }) |captures| {
        var state = ServerState{
            .alloc = alloc,
            .host = &test_host,
            .writer = frame_writer.Writer.initCallback(null, DiscardTestFrames.write),
            .connection_id = 1,
        };
        defer state.deinit();
        state.workspace_capture = captures;
        const session = try openSession(&state, try acceptedInputTestSession(alloc, "s-capture", null), null);
        if (captures) {
            try std.testing.expectEqualStrings(test_host.store.?.home, session.turn.capture_home orelse return error.TestExpectedCaptureHome);
        } else {
            try std.testing.expect(session.turn.capture_home == null);
        }
    }
}

/// A saved v2 session with one committed turn and an open one, for the lock tests below.
const LockTestLog = struct {
    tmp: std.testing.TmpDir,
    home_path: []u8,
    store: session_adapter.Store,
    v2: *session_adapter.Session = undefined,

    fn init(self: *LockTestLog, alloc: Allocator) !void {
        self.tmp = std.testing.tmpDir(.{});
        try self.tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
        self.home_path = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, "home");
        self.store = try session_adapter.Store.open(alloc, self.home_path);
        var model = "m".*;
        self.v2 = try session_adapter.Session.create(alloc, &self.store, "/tmp", .acp, .{
            .preferences = .{ .provider = .gateway, .model = &model, .effort = .auto, .fast_mode = false },
            .language = session_runtime.ConversationLanguage.default(),
            .permission_state = .{},
        });
        try self.v2.commitTurn(.{ .assistant = .{
            .user = .{ .text = @constCast("initial turn") },
            .assistant = @constCast("initial reply"),
        } }, session_runtime.ConversationLanguage.default());
    }

    fn deinit(self: *LockTestLog, alloc: Allocator) void {
        self.store.deinit(alloc);
        alloc.free(self.home_path);
        self.tmp.cleanup();
    }

    fn pendingCount(self: *LockTestLog, alloc: Allocator) !usize {
        var pending = try self.v2.pendingAcceptedInputs(alloc);
        defer pending.deinit(alloc);
        return pending.ids.len;
    }
};

// A load holds `session_write_mutex` and then the audience lock, and a follower can leave
// inside that hold (`joinSession`'s list of clients drops a follower whose write fails). The
// leave's withdrawal must not wait for `session_write_mutex`, or it waits on itself. The test
// thread holds that lock across the leave, so a withdrawal that takes it never returns.
test "a follower's leave withdraws its waiting steer while session_write_mutex is held" {
    if (comptime host_target.is_wasm or !follow_supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var log: LockTestLog = undefined;
    try log.init(alloc);
    defer log.deinit(alloc);

    var test_host = testHost(alloc);
    defer test_host.deinit();
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(null, DiscardTestFrames.write),
        .connection_id = 1,
    };
    defer state.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(null, DiscardTestFrames.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    const session = try openSession(&state, try acceptedInputTestSession(alloc, log.v2.id(), log.v2), null);
    try joinMemberForTest(session, &follower);
    try log.v2.beginTurn();
    session.turn.steering.open(alloc);
    _ = try deliverSteerForTest(&follower, session, 7, "follower steer");
    try std.testing.expectEqual(@as(usize, 1), try log.pendingCount(alloc));

    {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        try std.testing.expect(leaveMember(&follower, session, .left));
    }
    try std.testing.expectEqual(@as(usize, 0), try log.pendingCount(alloc));
    try std.testing.expect(session.turn.steering.findQueuedRequest(follower.connection_id, .{ .integer = 7 }) == null);
}

// `$/cancel_request` for a late steer writes its withdrawal under the line lock alone. The
// test thread holds `session_write_mutex` across the call, so a withdrawal that takes it
// never returns.
test "$/cancel_request withdraws a late steer's record without session_write_mutex" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var log: LockTestLog = undefined;
    try log.init(alloc);
    defer log.deinit(alloc);

    var test_host = testHost(alloc);
    defer test_host.deinit();
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(null, DiscardTestFrames.write),
        .connection_id = 1,
    };
    defer state.deinit();
    const session = try openSession(&state, try acceptedInputTestSession(alloc, log.v2.id(), log.v2), null);
    try log.v2.beginTurn();
    session.turn.steering.open(alloc);
    _ = try deliverSteerForTest(&state, session, 9, "late steer");

    // The turn ends without taking it, and the line holds it, with its record, for the next turn.
    const finished = finished: {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        break :finished try session.turn.steering.finishTurn(alloc, alloc, "turn_finished");
    };
    defer {
        libfx_steering.freeSenders(alloc, finished.absorbed);
        alloc.free(finished.absorbed);
        alloc.free(finished.untaken);
    }
    {
        session.turn.waiting_prompts.lock();
        defer session.turn.waiting_prompts.unlock();
        try session.turn.waiting_prompts.handBackLocked(alloc, finished.untaken);
    }
    try std.testing.expectEqual(@as(usize, 1), try log.pendingCount(alloc));

    const from = ownMember(&state, session).connection_id;
    {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        session.turn.waiting_prompts.lock();
        defer session.turn.waiting_prompts.unlock();
        try std.testing.expect(withdrawWaitingLocked(&state, session, from, .{ .integer = 9 }));
    }
    try std.testing.expectEqual(@as(usize, 0), try log.pendingCount(alloc));
}

// X93: a late steer and a queued prompt wait on the line, so each gets an accepted record as it
// arrives (`tests/tla/session/AcceptedInput.tla` Submit), and a follower's leave withdraws both.
test "a late steer and a queued prompt get accepted records as they arrive, and a follower's leave withdraws them" {
    if (comptime host_target.is_wasm or !follow_supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var log: LockTestLog = undefined;
    try log.init(alloc);
    defer log.deinit(alloc);

    var test_host = testHost(alloc);
    defer test_host.deinit();
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(null, DiscardTestFrames.write),
        .connection_id = 1,
    };
    defer state.deinit();
    var follower = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(null, DiscardTestFrames.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    const session = try openSession(&state, try acceptedInputTestSession(alloc, log.v2.id(), log.v2), null);
    try joinMemberForTest(session, &follower);
    try log.v2.beginTurn();
    // The turn takes no steering, so a steer goes to the line as a late one.
    try std.testing.expect(try deliverSteerForTest(&follower, session, 5, "late steer") == .late);
    {
        session.turn.waiting_prompts.lock();
        defer session.turn.waiting_prompts.unlock();
        var queued: ?jsonrpc.Message = .{
            .method = try follower.alloc.dupe(u8, "session/prompt"),
            .id = .{ .integer = 6 },
            .params_raw = try follower.alloc.dupe(u8, "{\"prompt\":[{\"type\":\"text\",\"text\":\"queued text\"}]}"),
        };
        defer if (queued) |*msg| jsonrpc.freeMessage(follower.alloc, msg);
        try std.testing.expect(try deliverQueueLocked(&follower, session, &queued, "queued text") == .queued);
    }
    {
        var pending = try log.v2.pendingAcceptedInputs(alloc);
        defer pending.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 2), pending.ids.len);
        try std.testing.expectEqualStrings("late steer", pending.texts[0]);
        try std.testing.expectEqualStrings("queued text", pending.texts[1]);
    }

    try std.testing.expect(leaveMember(&follower, session, .left));
    try std.testing.expectEqual(@as(usize, 0), try log.pendingCount(alloc));
}

test "a queued prompt's accepted record keeps its turn's text, with its image" {
    const alloc = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc,
        \\{"prompt":[{"type":"text","text":"one"},{"type":"image","data":"AA==","mimeType":"image/png"},{"type":"text","text":"two"}]}
    , .{});
    defer parsed.deinit();
    const text = try prompt_handler.queuedPromptText(alloc, parsed.value.object);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("one\n[Image #1]\ntwo", text);
}

/// A session with an owner and a follower that lists the clients and whose writes fail once
/// `fail` is set, so its next write drops it from the audience, for the lock order tests below.
/// It lives on the heap: a test whose threads block leaves it in place, since a blocked thread
/// still uses it.
const DropFixture = struct {
    log: LockTestLog = undefined,
    test_host: Host = undefined,
    owner: ServerState = undefined,
    follower: ServerState = undefined,
    session: *ActiveSessionState = undefined,
    fail: std.atomic.Value(bool) = .init(false),

    fn create(alloc: Allocator) !*DropFixture {
        const self = try alloc.create(DropFixture);
        self.* = .{};
        try self.log.init(alloc);
        self.test_host = testHost(alloc);
        self.owner = .{
            .alloc = alloc,
            .host = &self.test_host,
            .writer = frame_writer.Writer.initCallback(null, DiscardTestFrames.write),
            .connection_id = 1,
        };
        self.follower = .{
            .alloc = alloc,
            .host = &self.test_host,
            .writer = frame_writer.Writer.initCallback(self, write),
            .connection_id = 2,
            .extensions = .initMany(&.{.session_clients}),
        };
        self.session = try openSession(&self.owner, try acceptedInputTestSession(alloc, self.log.v2.id(), self.log.v2), null);
        try joinMemberForTest(self.session, &self.follower);
        // The list that names the follower goes out while its writes still succeed.
        var audience = lockAudience(self.session);
        audience.unlock();
        try self.log.v2.beginTurn();
        return self;
    }

    fn destroy(self: *DropFixture, alloc: Allocator) void {
        self.follower.deinit();
        self.owner.deinit();
        self.test_host.deinit();
        self.log.deinit(alloc);
        alloc.destroy(self);
    }

    fn write(raw: ?*anyopaque, _: []const u8) !void {
        const self: *DropFixture = @ptrCast(@alignCast(raw.?));
        if (self.fail.load(.acquire)) return error.InputOutput;
    }

    /// The follower's next write fails, and a list of clients is due, so the audience's next
    /// unlock or flush drops it.
    fn failFollowerLocked(self: *DropFixture) void {
        self.fail.store(true, .release);
        self.session.list_dirty = true;
    }

    fn followerListed(self: *DropFixture) bool {
        var audience = lockAudience(self.session);
        defer audience.unlock();
        return findMemberLocked(self.session, self.follower.connection_id) != null;
    }
};

/// The lock order tests run each side on its own thread and wait this long for both to end. One
/// that has not ended by then waits for a lock the other side holds: a lock order cycle.
const lock_cycle_timeout_ms: u64 = 10_000;

const LockCycleFlags = struct {
    a_started: std.atomic.Value(bool) = .init(false),
    b_started: std.atomic.Value(bool) = .init(false),
    a_done: std.atomic.Value(bool) = .init(false),
    b_done: std.atomic.Value(bool) = .init(false),
};

fn waitFlag(flag: *const std.atomic.Value(bool), timeout_ms: u64) bool {
    var waited: u64 = 0;
    while (!flag.load(.acquire)) : (waited += 1) {
        if (waited >= timeout_ms) return false;
        io_mod.sleep(std.time.ns_per_ms);
    }
    return true;
}

/// Waits up to `timeout_ms` until another thread holds `mutex`. Returns whether one does.
fn waitHeld(mutex: *std.Io.Mutex, timeout_ms: u64) bool {
    var waited: u64 = 0;
    while (mutex.tryLock()) : (waited += 1) {
        mutex.unlock(io_mod.getIo());
        if (waited >= timeout_ms) return false;
        io_mod.sleep(std.time.ns_per_ms);
    }
    return true;
}

/// Waits for both sides of a lock order test. On a timeout the threads stay blocked, and the
/// caller leaves its fixture in place for them.
fn awaitBothSides(flags: *LockCycleFlags, a: std.Thread, b: std.Thread) error{LockOrderCycle}!void {
    const ended = waitFlag(&flags.a_done, lock_cycle_timeout_ms) and waitFlag(&flags.b_done, lock_cycle_timeout_ms);
    if (!ended) {
        std.debug.print("lock order cycle: side a ended={}, side b ended={} after {d} ms\n", .{ flags.a_done.load(.acquire), flags.b_done.load(.acquire), lock_cycle_timeout_ms });
        a.detach();
        b.detach();
        return error.LockOrderCycle;
    }
    a.join();
    b.join();
}

// X100. A load holds `session_write_mutex` and then the audience lock, and its list of clients
// can drop a follower whose write fails (`joinSession`). A steer holds the line lock and then
// takes `session_write_mutex` (`deliverSteerLocked`). The drop must not take the line lock.
test "a follower dropped during a load's replay does not wait for the line a steer holds" {
    if (comptime host_target.is_wasm or !follow_supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const fixture = try DropFixture.create(alloc);
    var cycle = false;
    defer if (!cycle) fixture.destroy(alloc);
    const session = fixture.session;
    // The follower's steer arrives while the turn takes none, so it waits on the line.
    try std.testing.expect(try deliverSteerForTest(&fixture.follower, session, 7, "FOLLOWER_LATE") == .late);
    session.turn.steering.open(alloc);

    var flags: LockCycleFlags = .{};
    const Load = struct {
        fn run(f: *DropFixture, fl: *LockCycleFlags) void {
            const io = io_mod.getIo();
            f.session.session_write_mutex.lockUncancelable(io);
            fl.a_started.store(true, .release);
            // The steer holds the line now, and waits for this lock.
            _ = waitHeld(&f.session.turn.waiting_prompts.mutex, lock_cycle_timeout_ms);
            f.session.audience_mutex.lockUncancelable(io);
            f.failFollowerLocked();
            flushClientsListLocked(f.session);
            f.session.audience_mutex.unlock(io);
            f.session.session_write_mutex.unlock(io);
            fl.a_done.store(true, .release);
        }
    };
    const Steer = struct {
        fn run(f: *DropFixture, fl: *LockCycleFlags) void {
            _ = waitFlag(&fl.a_started, lock_cycle_timeout_ms);
            // The owner's steer is traffic on the line. The test checks that the drop finishes, not this steer's outcome.
            _ = deliverSteerForTest(&f.owner, f.session, 21, "OWNER_STEER") catch {};
            fl.b_done.store(true, .release);
        }
    };
    const a = try std.Thread.spawn(.{}, Load.run, .{ fixture, &flags });
    const b = try std.Thread.spawn(.{}, Steer.run, .{ fixture, &flags });
    awaitBothSides(&flags, a, b) catch |err| {
        cycle = true;
        return err;
    };

    try std.testing.expect(!fixture.followerListed());
    // The follower's late steer leaves with it, and its record is withdrawn.
    _ = sessionPromptRunning(session);
    var pending = try fixture.log.v2.pendingAcceptedInputs(alloc);
    defer pending.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), pending.texts.len);
    try std.testing.expectEqualStrings("OWNER_STEER", pending.texts[0]);
}

// X101. `setObserverHooks` holds the line lock and takes the audience lock (`holdMain`). A turn's
// update holds the audience lock, and its write can drop a follower. The drop must not take the
// line lock.
test "a follower dropped by a turn's update does not wait for the line that setObserverHooks holds" {
    if (comptime host_target.is_wasm or !follow_supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const fixture = try DropFixture.create(alloc);
    var cycle = false;
    defer if (!cycle) fixture.destroy(alloc);

    var flags: LockCycleFlags = .{};
    const Update = struct {
        fn run(f: *DropFixture, fl: *LockCycleFlags) void {
            var audience = lockAudience(f.session);
            fl.b_started.store(true, .release);
            // Until the hooks change holds the line, or a short while when it waits for this lock first.
            _ = waitHeld(&f.session.turn.waiting_prompts.mutex, 300);
            f.fail.store(true, .release);
            if (findMemberLocked(f.session, f.follower.connection_id)) |member| {
                // The notice goes to the member the drop just failed. The test checks that the drop finishes, not this write.
                audience.writeNotification(member, f.owner.alloc, "session/update", .none, "{}", null) catch {};
            }
            audience.unlock();
            fl.b_done.store(true, .release);
        }
    };
    const Hooks = struct {
        fn run(f: *DropFixture, fl: *LockCycleFlags) void {
            _ = waitFlag(&fl.b_started, lock_cycle_timeout_ms);
            sessions.setObserverHooksForTest(f.session, null);
            fl.a_done.store(true, .release);
        }
    };
    const b = try std.Thread.spawn(.{}, Update.run, .{ fixture, &flags });
    const a = try std.Thread.spawn(.{}, Hooks.run, .{ fixture, &flags });
    awaitBothSides(&flags, a, b) catch |err| {
        cycle = true;
        return err;
    };
    try std.testing.expect(!fixture.followerListed());
}

// X101, on one thread: `holdMain`'s unlock sends a due list of clients, which can drop a follower,
// inside `setObserverHooks`'s hold of the line lock.
test "setObserverHooks finishes when its holdMain drops a follower" {
    if (comptime host_target.is_wasm or !follow_supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const fixture = try DropFixture.create(alloc);
    var cycle = false;
    defer if (!cycle) fixture.destroy(alloc);
    // The mutex itself, not `lockAudience`, so no flush sends the list: it is still due for
    // `holdMain`'s unlock.
    fixture.session.audience_mutex.lockUncancelable(io_mod.getIo());
    fixture.failFollowerLocked();
    fixture.session.audience_mutex.unlock(io_mod.getIo());

    var flags: LockCycleFlags = .{};
    const Hooks = struct {
        fn run(f: *DropFixture, fl: *LockCycleFlags) void {
            sessions.setObserverHooksForTest(f.session, null);
            fl.a_done.store(true, .release);
        }
        fn idle(fl: *LockCycleFlags) void {
            fl.b_done.store(true, .release);
        }
    };
    const a = try std.Thread.spawn(.{}, Hooks.run, .{ fixture, &flags });
    const b = try std.Thread.spawn(.{}, Hooks.idle, .{&flags});
    awaitBothSides(&flags, a, b) catch |err| {
        cycle = true;
        return err;
    };
    try std.testing.expect(!fixture.followerListed());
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

    var test_host = testHost(alloc);
    defer test_host.deinit();
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(null, DiscardTestFrames.write),
    };
    defer state.deinit();
    const session = try openSession(&state, try acceptedInputTestSession(alloc, "s-trace", null), null);
    session.turn.steering.open(alloc);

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

    const StubChatUrl = struct {
        fn resolve(_: ?*anyopaque, fallback: []const u8) []const u8 {
            return fallback;
        }
    };
    var test_host = testHost(alloc);
    defer test_host.deinit();
    test_host.cfg.auth_mode = .local;
    test_host.cfg.provider_auth_mode = .local;
    test_host.cfg.credential_override = null;
    test_host.cfg.gateway_provider = .{
        .oauth_transport = @import("../core/auth/oauth_transport.zig").unavailable_provider,
        .chat_url = .{ .resolve_fn = StubChatUrl.resolve },
    };
    test_host.cfg.secret_store = @import("../core/hosts/native_secret_store.zig").provider;
    var state = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&capture, Capture.write),
    };
    defer state.deinit();
    var value = try acceptedInputTestSession(alloc, "s-google-missing", null);
    alloc.free(value.model);
    value.model = try alloc.dupe(u8, "openai/gpt-5");
    value.workspace_root = home;
    _ = try openSession(&state, value, null);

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

test "ACP missingCredentialMessage returns provider-specific guidance for every provider" {
    try std.testing.expectEqualStrings(credentials.missing_credential_message, missingCredentialMessage(.gateway));
    try std.testing.expectEqualStrings(credentials.missing_chatgpt_credential_message, missingCredentialMessage(.codex));
    try std.testing.expectEqualStrings(credentials.missing_grok_credential_message, missingCredentialMessage(.grok));
    try std.testing.expectEqualStrings(credentials.missing_google_credential_message, missingCredentialMessage(.google));
    try std.testing.expectEqualStrings("Configured provider authentication is unavailable", missingCredentialMessage(.{ .configured = .{ .len = 0 } }));
}

/// Runs in `leaveMember` just before the step that decides, takes the input and removes the member, in tests only.
var leave_window_hook: ?*const fn (*ActiveSessionState) void = null;
var leave_window_joiner: ?*ServerState = null;
var leave_window_join_failure: ?anyerror = null;

fn joinInLeaveWindow(session: *ActiveSessionState) void {
    joinMemberForTest(session, leave_window_joiner.?) catch |err| {
        leave_window_join_failure = err;
    };
}

// A follower whose steer the turn never took is dropped after the turn ends and before the next line
// hold. That hold hands the steer back and then takes the next turn's input, so the steer must not run.
test "a follower dropped after a turn ends does not run its untaken steer as the next turn" {
    if (comptime host_target.is_wasm or !follow_supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const fixture = try DropFixture.create(alloc);
    defer fixture.destroy(alloc);
    const session = fixture.session;
    const io = io_mod.getIo();
    session.turn.steering.open(alloc);
    try std.testing.expect(try deliverSteerForTest(&fixture.follower, session, 7, "FOLLOWER_STEER") == .steered);
    var finished: ?libfx_steering.Finished = blk: {
        session.session_write_mutex.lockUncancelable(io);
        defer session.session_write_mutex.unlock(io);
        break :blk try session.turn.steering.finishTurn(alloc, alloc, "turn_finished");
    };
    defer if (finished) |*value| value.deinit(alloc);
    session.audience_mutex.lockUncancelable(io);
    fixture.failFollowerLocked();
    flushClientsListLocked(session);
    session.audience_mutex.unlock(io);
    session.turn.waiting_prompts.lock();
    const hold = handBackAndTakeNextLocked(alloc, session, &finished);
    session.turn.waiting_prompts.unlock();
    var next = hold.taken;
    defer if (next) |*taken| taken.deinit(alloc);
    var follower_steers: usize = 0;
    if (next) |taken| switch (taken) {
        .steers => |steers| for (steers.items) |steer| {
            if (sameConnection(steer.from, fixture.follower.connection_id)) follower_steers += 1;
        },
        .prompt => {},
    };
    try std.testing.expectEqual(@as(usize, 0), follower_steers);
}

// A client joins just before `leaveMember` decides, so the leave finds a member when it ends. The leaver's late steer must not wait on the line for that member's turn.
test "a late steer of a member that leaves while another client joins does not wait for the joiner's turn" {
    if (comptime host_target.is_wasm or !follow_supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var log: LockTestLog = undefined;
    try log.init(alloc);
    defer log.deinit(alloc);
    var test_host = testHost(alloc);
    defer test_host.deinit();
    var leaver = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(null, DiscardTestFrames.write),
        .connection_id = 1,
    };
    defer leaver.deinit();
    var joiner = ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(null, DiscardTestFrames.write),
        .connection_id = 3,
    };
    defer joiner.deinit();
    const session = try openSession(&leaver, try acceptedInputTestSession(alloc, log.v2.id(), log.v2), null);
    try log.v2.beginTurn();
    try std.testing.expect(try deliverSteerForTest(&leaver, session, 7, "LEAVER_LATE") == .late);
    leave_window_joiner = &joiner;
    leave_window_join_failure = null;
    leave_window_hook = joinInLeaveWindow;
    const remains = leaveMember(&leaver, session, .left);
    leave_window_hook = null;
    leave_window_joiner = null;
    try std.testing.expectEqual(@as(?anyerror, null), leave_window_join_failure);
    try std.testing.expect(remains);
    lockLine(session);
    var leaver_late: usize = 0;
    for (session.turn.waiting_prompts.late.items) |steer| {
        if (sameConnection(steer.from, leaver.connection_id)) leaver_late += 1;
    }
    session.turn.waiting_prompts.unlock();
    try std.testing.expectEqual(@as(usize, 0), leaver_late);
}
