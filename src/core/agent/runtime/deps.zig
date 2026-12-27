const std = @import("std");
const observation = @import("observation.zig");
const cache_warmer = @import("cache_warmer.zig");
const agent_stream_provider = @import("../stream_provider.zig");
const auth_runtime = @import("../../auth/auth_runtime.zig");
const credentials = @import("../../auth/credentials.zig");
const session_codec = @import("../../session/session_codec.zig");
const command_admission = @import("../../permissions/command_admission.zig");
const permission_auto_classifier = @import("../../permissions/auto_classifier.zig");
const model_capabilities = @import("../../config/model_capabilities.zig");
const model_provider = @import("../../config/model_provider.zig");
const model_catalog = @import("../../gateway/model_catalog.zig");
const types = @import("../../shared/types.zig");
const language_script = @import("../../shared/language_script.zig");
const session_usage = @import("../../session_usage/session_usage.zig");
const worker_runtime = @import("../worker_runtime.zig");
const file_mutation = @import("../../tooling/file_mutation.zig");
const tool_admission = @import("../../tooling/tool_admission.zig");
const tool_dispatch = @import("../../tooling/tool_dispatch.zig");
const tool_contracts = @import("tool_contracts.zig");
const deferred_batch = @import("deferred_batch.zig");
const managed_execution = @import("../../execution/managed_execution.zig");
const close_latch = @import("../../shared/close_latch.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const turn_marks = @import("../../session/turn_marks.zig");

const context_contract = @import("../../workspace/context_contract.zig");
const compaction_activity = @import("../../output/compaction_activity.zig");

const Allocator = std.mem.Allocator;
const ChatMessage = types.ChatMessage;
const HistoryTurn = types.HistoryTurn;
const PermissionGrant = types.PermissionGrant;
const PermissionMode = types.PermissionMode;
const ToolCall = types.ToolCall;
const WorkerEvent = worker_runtime.WorkerEvent;

const DeferredToolCompletion = tool_contracts.DeferredToolCompletion;
const DiffEntryPayload = tool_contracts.DiffEntryPayload;
const ToolCallValidationTexts = tool_contracts.ToolCallValidationTexts;
const ToolExecutionRequest = tool_contracts.ToolExecutionRequest;
const ToolExecutionResult = tool_contracts.ToolExecutionResult;
const TransportPublicationOutcome = tool_contracts.TransportPublicationOutcome;
pub const LiveToolAuthority = tool_contracts.LiveToolAuthority;

/// The turn so far: the user's message and every piece completed since.
/// Borrowed only for the call; a sink copies or serializes what it keeps.
pub const TurnProgress = struct {
    user: types.UserTurn,
    /// The turn as fx's history keeps it: after a compaction inside it,
    /// only the part after the cut. A reload sends the model this again.
    execution: types.ExecutionMemory,
    /// The whole turn, with the steps that compaction summarized, once one
    /// cut some; null otherwise. Only the session log saves it (D87).
    saved_execution: ?types.ExecutionMemory = null,
    /// Tool calls the model issued that have no result yet, in their saved
    /// form, so a crash while they run leaves them in the session (D28).
    running_calls: []const types.ToolCall = &.{},
    /// The text of the message that issued `running_calls`, so a crash also
    /// leaves what fx already showed (D51).
    running_assistant: ?[]const u8 = null,
    /// Discards earlier `running_calls` and `running_assistant` entries recorded
    /// in the open v2 turn (for example when a stream-guard abort drops an
    /// attempt before retry) before saving any new `running_calls`. Ignored by
    /// hosts whose `session_log_turns` is false.
    discard_running: bool = false,
    /// The recovery module's record for the send this write goes before,
    /// saved in the same write (`tests/tla/recovery/Resume.tla`).
    recovery_record: types.RecoveryRecordWrite = .keep,
};

/// Borrows checkpoint slices only for the call. A sink must synchronously copy
/// or serialize anything it retains, including when a save fails.
const RecoveryCheckpointEffect = struct {
    set: *const fn (ctx: *anyopaque, checkpoint: session_codec.RecoveryCheckpoint) anyerror!void,
    /// Terminally dead turns clear the durable checkpoint so a later resume
    /// cannot resurrect a turn the product already called stopped.
    clear: *const fn (ctx: *anyopaque) anyerror!void,
};

/// Presentation only. Called outside history publication's worker critical section.
const CompactionActivityEffect = struct {
    begin: *const fn (ctx: *anyopaque, origin: compaction_activity.Origin, turn_id: ?u64) compaction_activity.OperationId,
    running: *const fn (ctx: *anyopaque, id: compaction_activity.OperationId, stage: compaction_activity.Stage) void,
    settle: *const fn (ctx: *anyopaque, id: compaction_activity.OperationId, feedback: compaction_activity.Feedback) void,
    /// How much of the summary the model has written, from 1 to 100. The row holds it below 100% until fx saves.
    written: ?*const fn (ctx: *anyopaque, id: compaction_activity.OperationId, percent: u8) void = null,
    /// A summary request is about to be sent; the row counts its wait.
    asked: ?*const fn (ctx: *anyopaque, id: compaction_activity.OperationId) void = null,
};

const ContextCompactionCommitEffect = struct {
    commit: *const fn (
        ctx: *anyopaque,
        summary: types.CompactedSummaryHistoryTurn,
        active_prefix: ?types.AssistantHistoryTurn,
        retained_from: ?types.ContextHistoryCut,
    ) anyerror!void,
};

pub const LiveToolAuthorityDecision = enum {
    allow,
    ask,
    deny,
    unavailable,
};

pub const ResolvedLiveToolAuthority = struct {
    authority: LiveToolAuthority,
    decision: LiveToolAuthorityDecision,
};

/// Child-only provider. Any returned slices borrow `alloc`, whose action arena
/// remains alive through permission admission and tool execution.
pub const LiveToolAuthorityProvider = struct {
    context: *anyopaque,
    resolve_fn: *const fn (
        *anyopaque,
        Allocator,
        ToolCall,
        []const u8,
        []const u8,
        tool_dispatch.PermissionTargetKind,
    ) anyerror!ResolvedLiveToolAuthority,
    /// The child's permission mode as its tool calls resolve it now, for what
    /// its hooks report. Null leaves the host's root mode in its place.
    permission_mode_fn: ?*const fn (*anyopaque, Allocator) anyerror!PermissionMode = null,

    /// The child's live permission mode, or null when the provider cannot say.
    /// Only hooks read it, so a lookup that fails reports like a host without
    /// one instead of failing the turn.
    pub fn livePermissionMode(self: LiveToolAuthorityProvider, alloc: Allocator) ?PermissionMode {
        const permission_mode = self.permission_mode_fn orelse return null;
        return permission_mode(self.context, alloc) catch null;
    }

    pub fn resolve(
        self: LiveToolAuthorityProvider,
        alloc: Allocator,
        call: ToolCall,
        workspace_root: []const u8,
        target: []const u8,
        target_kind: tool_dispatch.PermissionTargetKind,
    ) !ResolvedLiveToolAuthority {
        return self.resolve_fn(
            self.context,
            alloc,
            call,
            workspace_root,
            target,
            target_kind,
        );
    }
};

pub const ToolActivityPhase = enum { started, succeeded, failed, denied };

pub const ToolActivityRecorder = struct {
    context: *anyopaque,
    record_fn: *const fn (
        *anyopaque,
        []const u8,
        []const u8,
        ToolActivityPhase,
    ) anyerror!void,

    pub fn record(
        self: ToolActivityRecorder,
        call_id: []const u8,
        tool_name: []const u8,
        phase: ToolActivityPhase,
    ) !void {
        return self.record_fn(self.context, call_id, tool_name, phase);
    }
};

fn acknowledgePromptFinalization(_: *anyopaque, _: types.TurnFinished) !void {}
fn discardToolLifecycle(_: *anyopaque, _: types.ToolLifecycleEvent) !void {}
fn discardRouteRecoveryStatus(_: *anyopaque, _: types.RouteRecoveryStatus) !void {}
fn localAvailableModelCapabilities(_: *anyopaque, model: []const u8) model_capabilities.Capabilities {
    return model_capabilities.capabilitiesForModel(model);
}
fn localModelCapabilities(_: *anyopaque, _: Allocator, model: []const u8) !model_capabilities.Capabilities {
    return model_capabilities.capabilitiesForModel(model);
}

/// The user's answer when the account is out of credits.
pub const OutOfCreditsChoice = enum {
    /// "I added credits, retry": resend the request.
    retry,
    /// "Switch to another model": end the turn with the prompt back in the
    /// composer and the model picker open.
    switch_model,
    /// "Switch provider": open the provider picker while the request waits.
    /// A switch ends the turn with the prompt back in the composer.
    switch_provider,
    /// "Cancel this turn", or Esc.
    cancel,
};

/// The user's answer when a provider's daily limit is reached.
pub const DailyLimitChoice = enum {
    /// "Switch to another model": end the turn with the prompt back in the
    /// composer and the model picker open.
    switch_model,
    /// "Use a Gemini API key": end the turn with the prompt back in the
    /// composer and `/provider google api-key` open.
    use_api_key,
    /// "Switch provider": open the provider picker while the request waits.
    /// A switch ends the turn with the prompt back in the composer.
    switch_provider,
    /// "Cancel this turn", or Esc.
    cancel,
};

pub const CredentialRefreshMode = auth_runtime.CredentialRefreshMode;

/// Ordered text emitted by the agent runtime. Payloads are borrowed for the
/// duration of the callback.
pub const TextEmission = union(enum) {
    assistant_started,
    assistant_source: []const u8,
    assistant_rendered: []const u8,
    assistant_restarted: []const u8,
    /// The next assistant text starts a new answer, as after a tool row,
    /// though no row may show: a reply ended and another may follow, from
    /// steering, a Stop hook, a later turn, a failed turn, or a cut reply that
    /// fx answered with new work rather than the rest of its text. It also
    /// comes after a provider-run tool in the middle of a reply; there the
    /// text after the tool brings its own paragraph break. A host that draws
    /// a separator or a tool row has already ended the answer and can ignore it.
    answer_break,
    /// fx's own text about the turn, such as a notice that it resends.
    operational: []const u8,
    /// Operational text that says why the turn failed, sent as the turn
    /// ends. A host shows it as `operational` text; ACP keeps it an agent
    /// message even for a client that shows notices, since a client may
    /// ignore notices (`tests/tla/acp/AcpNotices.tla` FailureReportIsMessage).
    turn_failure: []const u8,
    /// Operational text fx saves as the assistant's reply, such as "Done."
    /// for a reply with no text. A host shows it as `operational` text; ACP
    /// keeps it an agent message so the turn matches what session/load
    /// replays (`tests/tla/acp/AcpNotices.tla` ConversationStaysMessages).
    saved_reply: []const u8,
};

/// Accent colors for diff add/remove markers. Named fields so the two styles
/// cannot be swapped silently at a call site. Empty means the neutral accent.
pub const DiffMarkerStyles = struct {
    added: []const u8 = "",
    removed: []const u8 = "",
};

/// A refreshed login for the request that asked for it. Every field is
/// allocated with the allocator the hook was given, and the caller owns it;
/// the caller zeroes `token` when it frees it.
pub const RefreshedGatewayCredential = struct {
    token: []u8,
    /// The Vercel team the refreshed login sends. Null keeps the request's
    /// team, which is what a host that refuses a team change during a request
    /// returns.
    gateway_team: ?[]u8 = null,
    /// That team's slug, which fx shows the user.
    gateway_team_label: ?[]u8 = null,
};

/// Outcome of proving a turn's live fx login token against an unlearned old
/// login that another process rewrote during a model pick.
pub const ChangedFxLoginProof = union(enum) {
    same: RefreshedGatewayCredential,
    turn_bound,
    unproven,
};

/// The tone a hook's notice shows with. A failure or a dropped answer is a warning; the rest are neutral.
pub const HookNoticeTone = enum { neutral, warning };

/// One hook notice with the tone it shows with.
pub const HookNotice = struct {
    tone: HookNoticeTone,
    text: []const u8,
};

/// The provider and model a waiting request continues with, as the worker
/// holds them: its own copy, set under that worker's lock.
pub const CurrentSelection = struct {
    provider: model_provider.ProviderId,
    model: []u8,
    /// Null: the request keeps the effort and speed it started with.
    settings: ?PickedSettings = null,
};

pub const PickedSettings = worker_runtime.PickedSettings;

pub const MissingModelWaitInput = worker_runtime.MissingModelWaitInput;

pub const AgentRuntimeDeps = struct {
    /// One turn in its host's record of cancels (`turn_cancel`).
    pub const TurnCancel = struct {
        marks: *const turn_marks.TurnMarks,
        turn: u64,

        /// Whether this turn's cancel mark was asked for: the person or a
        /// parent cancelled this turn, and no other.
        pub fn kept(self: TurnCancel) bool {
            return self.marks.requested(self.turn);
        }
    };

    /// The steps of `start_workspace_capture`.
    pub const WorkspaceCaptureStep = enum { begin, capture, settle };

    /// How a turn held for an upgrade's restart ends.
    pub const RestartHoldEnd = worker_runtime.WorkerRuntime.RestartHoldEnd;

    /// What `wait_for_handoff_mail` ended on.
    pub const HandoffMailWait = enum {
        /// Nothing waits in the hand-off for this agent, so the call did not wait.
        none,
        /// The mail reached the worker's queue and joins the turn.
        joined,
        /// The mail does not join the turn, either because older work waits
        /// ahead of it or because the hand-off no longer holds it, so it goes to
        /// a later turn.
        delivered,
        /// The turn takes no more mail, so the call did not wait.
        closed,
        /// A stop, a shutdown, or a cancel ended the wait.
        interrupted,
        /// The time ran out with the mail still in the hand-off.
        timed_out,
    };

    ctx: *anyopaque,
    observer: ?*observation.Observer = null,
    agent_stream_provider: agent_stream_provider.Provider = agent_stream_provider.unavailable_provider,
    flush_assistant_stream_per_content_chunk: bool = false,
    render_assistant_text: bool = true,
    /// Whether synthesized early tool-request notices (without a separate wire
    /// start event, such as standalone AI Gateway `tool-call` or Chat
    /// Completions tool deltas) enter the live provisional lifecycle. Only
    /// interactive TUI hosts enable this alongside `pending_tool_headers`;
    /// non-TUI hosts (`fx ask`, ACP, libfx) keep it false while preserving
    /// genuine wire start events (`tool-input-start`, Responses, Anthropic,
    /// Gemini).
    early_tool_request_notices: bool = false,
    cooperative_transport_pulse: ?agent_stream_provider.CooperativePulse = null,
    tool_registry: tool_dispatch.Registry = .{},
    context_registry: ?context_contract.Registry = null,
    context_enabled: bool = false,
    /// True where a turn's images are files the user named by path, as in the
    /// TUI and `fx ask`. The rules of each image's folder then reach the model
    /// the way a tool call's do: a note on the turn's own message, so the
    /// instructions stay as they were cached. Hosts whose images carry no
    /// workspace path leave it false. Other attached files reach the model the
    /// same way through the prompt's `attached_files`.
    image_folder_rules: bool = false,
    live_tool_authority: ?LiveToolAuthorityProvider = null,
    /// Whether admission allows this agent's `read_file` of `path` with no
    /// prompt and no review (`tool_admission.instructionReadAllowed`), under
    /// the mode, grants, and live authority the agent loop resolved for it, as
    /// for the agent's own read. A context selection asks it before it touches
    /// an `AGENTS.md` outside the workspace; a host that leaves it null loads
    /// none of them.
    instruction_read_allowed: ?*const fn (
        ctx: *anyopaque,
        arena: Allocator,
        path: []const u8,
        permission_mode: PermissionMode,
        grants: []const PermissionGrant,
        live_authority: ?LiveToolAuthority,
    ) anyerror!bool = null,
    /// Samples host-owned root permission mode at an action boundary.
    snapshot_root_permission_mode: ?*const fn (ctx: *anyopaque) PermissionMode = null,
    tool_activity_recorder: ?ToolActivityRecorder = null,
    finalize_turn: *const fn (ctx: *anyopaque, finished: types.TurnFinished) anyerror!void = acknowledgePromptFinalization,
    /// Classifies one observed steering boundary. Continued text is arena-owned
    /// non-authoritative context; handoff leaves the prompt host-owned.
    take_steering_boundary: ?*const fn (
        ctx: *anyopaque,
        arena: Allocator,
        turn_id: u64,
        kind: worker_runtime.SteeringBoundaryKind,
    ) anyerror!worker_runtime.SteeringBoundaryResult = null,
    /// Asked once as each of the turn's model requests is about to leave (`WorkerRuntime.admitModelRequest`).
    /// False refuses it, and the turn ends as cancelled: the exit counted the steering it would carry as unsent.
    admit_model_request: ?*const fn (ctx: *anyopaque, turn_id: u64) bool = null,
    /// Asked each time one of the turn's model requests is about to send its first byte
    /// (`WorkerRuntime.deliverModelRequest`). False refuses it as `admit_model_request` does; true lets it go,
    /// from when it may reach the provider.
    deliver_model_request: ?*const fn (ctx: *anyopaque, turn_id: u64) bool = null,
    /// Told when the client judges that the latest attempt never reached the provider and sends the request
    /// again (`WorkerRuntime.withdrawModelRequest`).
    withdraw_model_request: ?*const fn (ctx: *anyopaque, turn_id: u64) void = null,
    /// Told when a response byte of one of the turn's model requests comes back
    /// (`WorkerRuntime.confirmModelRequest`).
    confirm_model_request: ?*const fn (ctx: *anyopaque, turn_id: u64) void = null,
    /// Mirrors raw assistant bytes while held by the response-language gate so
    /// the single exit-flush owner can decide and print eligible text on exit.
    note_held_language_chunk: ?*const fn (ctx: *anyopaque, expected: ?language_script.Script, chunk: []const u8) void = null,
    /// Clears the mirrored response-language-held buffer once accepted, dropped,
    /// retried, or finalized.
    clear_held_language_text: ?*const fn (ctx: *anyopaque) void = null,
    /// Set only by a host whose subagents' reports and messages reach this
    /// agent's worker through a hand-off that the worker cannot see, as the
    /// TUI's main loop is. Called as an empty reply's step ends, with no lock
    /// held. When the hand-off holds mail for this agent, it waits at most
    /// `bound_ms` for that mail to reach the worker's queue, so the check for
    /// mail that follows finds it.
    wait_for_handoff_mail: ?*const fn (ctx: *anyopaque, turn_id: u64, bound_ms: i64) HandoffMailWait = null,
    release_agent_terminal_lease: *const fn (ctx: *anyopaque, session_id: []const u8) anyerror!void = terminalLeaseCleanupUnavailable,
    /// Whether turn `turn_id`, which ends interrupted, ends because the user
    /// cancelled it rather than because steering ended it. Asked before the
    /// turn is reported, since a prompt typed once it is reported can join
    /// its ending as steering. Hosts without steering leave it unset.
    turn_ends_by_explicit_cancel: ?*const fn (ctx: *anyopaque, turn_id: u64) bool = null,
    /// True only when steering ended this turn to run the next prompt.
    turn_handed_off: ?*const fn (ctx: *anyopaque, turn_id: u64) bool = null,
    /// What the "Cancelled" line of turn `turn_id` asked, which its saved
    /// end keeps (`types.CancelQuestion`). Hosts that draw no such line
    /// leave it unset, and the turn asks.
    cancel_question: ?*const fn (ctx: *anyopaque, turn_id: u64) types.CancelQuestion = null,
    /// Stops the commands that steering moved to the background during turn
    /// `turn_id`, after the user cancelled it (`turn_ends_by_explicit_cancel`).
    /// Called once the turn is reported. It starts the stops and returns
    /// without waiting for them, so a command that ignores SIGTERM and takes
    /// seconds to stop holds neither the turn's end nor the next prompt.
    /// Hosts without steering leave it unset.
    stop_steering_detached_commands: ?*const fn (ctx: *anyopaque, turn_id: u64) anyerror!void = null,
    append_runtime_context: *const fn (ctx: *anyopaque, arena: Allocator, model: []const u8, messages: *std.ArrayList(ChatMessage)) anyerror!void,
    append_static_context: ?*const fn (ctx: *anyopaque, arena: Allocator, messages: *std.ArrayList(ChatMessage)) anyerror!void = null,
    validate_tool_call_texts: ?*const fn (ctx: *anyopaque, arena: Allocator, call: ToolCall) anyerror!ToolCallValidationTexts = null,
    snapshot_mcp_definition: ?*const fn (*anyopaque, Allocator, []const u8, types.McpToolBinding) anyerror!@import("../../tooling/tool_mcp_runtime.zig").DefinitionSnapshot = null,
    /// Resolves a model call naming a live MCP tool that this step did not
    /// advertise. A returned definition is advertised before admission, so
    /// the call runs under the normal MCP validation and permission path.
    resolve_unselected_mcp_tool: ?*const fn (ctx: *anyopaque, arena: Allocator, name: []const u8) anyerror!?@import("../../tooling/tool_mcp_runtime.zig").SelectedTool = null,
    check_tool_availability: ?*const fn (ctx: *anyopaque, arena: Allocator, call: ToolCall) anyerror!?[]const u8 = null,
    request_tool_permission: *const fn (ctx: *anyopaque, arena: Allocator, call: ToolCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?LiveToolAuthority, revalidation: ?tool_contracts.LivePermissionRevalidation, advertised_dynamic_tool_names: []const []const u8, mcp_review_schema_json: ?[]const u8) anyerror!command_admission.PermissionOutcome,
    /// Admission consumes `prepared`; callers must not retry the same value through the raw callback.
    request_prepared_file_mutation_permission: ?*const fn (ctx: *anyopaque, arena: Allocator, call: ToolCall, prepared: *tool_admission.PreparedFileMutationCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?LiveToolAuthority, advertised_dynamic_tool_names: []const []const u8) anyerror!command_admission.PermissionOutcome = null,
    resolve_tool_action_display_target: ?*const fn (ctx: *anyopaque, arena: Allocator, call: ToolCall) anyerror!?[]const u8 = null,
    resolve_command_placement: ?*const fn (ctx: *anyopaque, arena: Allocator, call: ToolCall) anyerror!?types.CommandPlacement = null,
    describe_tool_action: *const fn (ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) anyerror![]const u8,
    describe_tool_action_completed: *const fn (ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) anyerror![]const u8,
    describe_tool_action_denied: *const fn (ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, label: []const u8, advertised_dynamic_tool_names: []const []const u8) anyerror![]const u8,
    subagent_status_renderer: ?types.SubagentStatusRenderer = null,
    /// Interactive TUI hosts enable immediate `Pending ...` provisional rows
    /// for every known tool call before arguments finish streaming. Non-TUI
    /// hosts (`fx ask`, ACP, libfx) leave this false to keep their existing
    /// output and event contracts.
    pending_tool_headers: bool = false,
    permission_target_for_call: *const fn (ctx: *anyopaque, arena: Allocator, call: ToolCall, advertised_dynamic_tool_names: []const []const u8) anyerror![]const u8,
    /// The names of the MCP tool `call` runs, directly or through a toolbox
    /// run, for the hooks that match it (`tool_admission.mcpPermissionForCall`);
    /// null for any other call. A host with no MCP leaves it null.
    mcp_permission_for_call: ?*const fn (ctx: *anyopaque, arena: Allocator, call: ToolCall, advertised_dynamic_tool_names: []const []const u8) anyerror!?types.McpPermission = null,
    execute_tool_call: *const fn (ctx: *anyopaque, request: ToolExecutionRequest) anyerror!ToolExecutionResult,
    publish_committed_file_handoff: *const fn (ctx: *anyopaque, handoff: file_mutation.CommittedFileHandoff) tool_contracts.SecondaryPublicationReport,
    publish_deferred_tool_completion: ?*const fn (ctx: *anyopaque, completion: DeferredToolCompletion) TransportPublicationOutcome = null,
    propagate_history_turn: *const fn (ctx: *anyopaque, turn: HistoryTurn) anyerror!void,
    commit_context_compaction: ?ContextCompactionCommitEffect = null,
    compaction_activity: ?CompactionActivityEffect = null,
    /// Call-scoped output for the exact error returned through compaction, never retained.
    compaction_failure: ?*?compaction_activity.ErrorProvenance = null,
    recovery_checkpoint: ?RecoveryCheckpointEffect = null,
    /// Called at every model-request boundary with the turn so far, so each
    /// completed piece is saved as it happens rather than at the turn's end.
    append_turn_piece: ?*const fn (ctx: *anyopaque, progress: TurnProgress) anyerror!void = null,
    /// Saves or clears the recovery module's record in the open turn outside
    /// the writes before and after each send, which carry it in
    /// `TurnProgress.recovery_record`. Returns false when the turn has no
    /// pieces on disk yet. Null on hosts that never resume a request, which
    /// keep no record.
    save_recovery_record: ?*const fn (ctx: *anyopaque, record: types.RecoveryRecordWrite) anyerror!bool = null,
    /// Returns once every line the session wrote is on disk. The turn calls
    /// it right before each request leaves fx, so the prompt the request
    /// carries is never only in memory when the model has it (`RULES.md`
    /// H1). Null on hosts that keep no session log.
    sync_session_log: ?*const fn (ctx: *anyopaque) anyerror!void = null,
    /// This turn, in the host's record of the turns whose cancel their log
    /// keeps (D108). A close writes no clean record for the request of a
    /// turn whose mark was asked for: its mark decides the next launch
    /// (`tests/tla/recovery/HeadlessClose.tla` NoCleanAfterCancel). Null on
    /// hosts that keep no cancel mark.
    turn_cancel: ?TurnCancel = null,
    /// `append_turn_piece` writes to a session log, which keeps the turn
    /// open until its end is written: a failure that ends the turn with no
    /// reply ends it there as failed (`tests/tla/recovery/Resume.tla`
    /// EndFail). False on a host whose store ends such a turn itself, as the
    /// libfx journal does with `turn_progress_cleared`.
    session_log_turns: bool = false,
    /// Marks the open turn as one that stopped between steps for its host,
    /// after its record was saved clean, so the next launch continues it as
    /// the same turn (`tests/tla/recovery/Resume.tla` Hold). Null on
    /// hosts that never stop a turn this way.
    mark_turn_yielded: ?*const fn (ctx: *anyopaque) anyerror!void = null,
    /// Holds a turn that stopped for an upgrade's restart until the restart
    /// goes ahead or is cancelled (`WorkerRuntime.holdForRestart`). Null: the
    /// turn returns `error.TurnYielded` at once.
    hold_for_restart: ?*const fn (ctx: *anyopaque) RestartHoldEnd = null,
    /// Called once with each main-model completion's provider usage, and the
    /// provider, billing mode, and request id behind it, as soon as it
    /// arrives, so a saved session keeps the usage of every reply even when
    /// the turn never ends. A failure is traced and never fails the turn.
    record_usage: ?*const fn (ctx: *anyopaque, reply: session_usage.Reply) anyerror!void = null,
    /// Keeps the conversation's Claude prompt cache warm between requests.
    /// Owned by the conversation's `SessionRuntime`; null where no one waits
    /// on the conversation, as in `fx ask` and subagents.
    cache_warmer: ?*cache_warmer.Warmer = null,
    /// `SessionRuntime.warmingEpoch` captured when the turn was queued; a
    /// completion whose epoch no longer matches is ignored by `Warmer.arm`.
    cache_warmer_epoch: u64 = 0,
    /// Saves the turn's prompt images in the session before its first
    /// request is built, so the note naming each saved file is true when
    /// that request is sent (D89). It sets `blob_path`, allocated with
    /// `alloc`, which owns `images`, on each image it saves and clears its
    /// `inline_data`, so the turn holds only the handle; those bytes stay
    /// the caller's. An image the session cannot save keeps its bytes
    /// inline and gets no path.
    save_prompt_images: ?*const fn (ctx: *anyopaque, alloc: Allocator, images: []types.ImageAttachment) anyerror!void = null,
    /// Captures the repository the session works in as the turn starts,
    /// before any tool acts, when `experimental.workspace_capture` is on
    /// (D98, `src/core/workspace/turn_capture.zig`). `.begin` takes the
    /// turn's capture token; once the user's prompt is saved through
    /// `append_turn_piece`, so a kill during the capture keeps it,
    /// `.capture` starts the start capture, which runs beside the turn's
    /// first request; and `.settle`, which `executeToolCall` sends before
    /// every tool and the turn sends as it returns, however it ends, waits
    /// until it is saved. `fresh` is false for a steering
    /// message inside the turn, which keeps the turn's capture. It never
    /// fails the turn.
    start_workspace_capture: ?*const fn (ctx: *anyopaque, fresh: bool, step: WorkspaceCaptureStep) void = null,
    /// An admitted tool is about to act in `dir`: a command's working folder
    /// or the folder of the file a mutation writes. Captures a repository the
    /// turn had not reached yet before the action runs (D98). Never fails
    /// the call.
    reach_workspace: ?*const fn (ctx: *anyopaque, dir: []const u8, tool_name: []const u8) void = null,
    /// Confirms, without writing, that this process still owns the saved
    /// session after a main-model completion and before its tool calls run.
    /// Another process may have taken the session over.
    confirm_session_writer: ?*const fn (ctx: *anyopaque) anyerror!void = null,
    propagate_grant: *const fn (ctx: *anyopaque, tool_name: []const u8, target_path: []const u8, shell_epoch: u64) anyerror!void,
    push_event: *const fn (ctx: *anyopaque, event: WorkerEvent) anyerror!void,
    push_text: *const fn (ctx: *anyopaque, emission: TextEmission) anyerror!void,
    push_reasoning_delta: ?*const fn (ctx: *anyopaque, delta: []const u8) anyerror!void = null,
    push_tool_lifecycle: *const fn (ctx: *anyopaque, event: types.ToolLifecycleEvent) anyerror!void = discardToolLifecycle,
    push_diff_block: *const fn (ctx: *anyopaque, payload: DiffEntryPayload) anyerror!void,
    push_system_notice: *const fn (ctx: *anyopaque, text: []const u8) anyerror!void,
    /// The text that ends a turn on an error, such as a provider's error
    /// event. A host that sets no hook shows it as a system notice. ACP sets
    /// one to keep it an agent message, since a client may ignore a notice
    /// and this text is then the only reason the turn ended
    /// (`tests/tla/acp/AcpNotices.tla` NoTurnEndingNotice).
    push_turn_failure_notice: ?*const fn (ctx: *anyopaque, text: []const u8) anyerror!void = null,
    /// Set to true when the turn shows the text that ends it on an error, so
    /// the host adds no closing line of its own that only repeats it, such as
    /// "Request failed: model error". The host clears it before each turn.
    turn_failure_told: ?*bool = null,
    push_interactive_notice: ?*const fn (ctx: *anyopaque, notice: types.SemanticNotice) anyerror!void = null,
    /// Source-limit notices use a session-scoped deduplicating path when the
    /// host provides one; ordinary system notices remain unaffected.
    push_context_notice: ?*const fn (ctx: *anyopaque, text: []const u8) anyerror!void = null,
    skill_description_notices: enum { show, trace } = .show,
    /// Shows a hook's notice with its tone, under topic `hooks`. Null: the notice goes to `push_system_notice`.
    push_hook_notice: ?*const fn (ctx: *anyopaque, tone: HookNoticeTone, text: []const u8) anyerror!void = null,
    /// A notice the person should see once in a live session, however many
    /// turns repeat its cause. The host shows it where they read the
    /// transcript and drops a text it has already shown. Null: the host has
    /// no session to remember it in, and the notice is not shown. The topic
    /// labels the notice where the host shows it, such as `effort`.
    push_session_notice: ?*const fn (ctx: *anyopaque, topic: []const u8, text: []const u8) anyerror!void = null,
    push_route_recovery_status: *const fn (ctx: *anyopaque, status: types.RouteRecoveryStatus) anyerror!void = discardRouteRecoveryStatus,
    /// Saves a recovery status in the session log's open turn, as a
    /// `model_recovery` item. `RequestRecovery` calls it when the status's
    /// kind or attempt changes, and for the request's outcome. Null: the host
    /// keeps no session log.
    save_route_recovery_status: ?*const fn (ctx: *anyopaque, status: types.RouteRecoveryStatus) anyerror!void = null,
    /// A new model request starts. A host that reports the last request's
    /// recovery, as `fx ask --json` does, forgets the previous request's
    /// here. Null: the host keeps no per-request report.
    begin_route_recovery_request: ?*const fn (ctx: *anyopaque) void = null,
    /// Gives the running turn's prompt back to the person's composer, as its
    /// one owner from now on: the host's session leaves the turn out and
    /// keeps `prompt` as an unsent input in place of `taken`, the input the
    /// turn took it from, in one write, then puts the prompt in the composer
    /// (`tests/tla/session/GiveBack.tla` NoDoubleInstruction, NoLoss). An error leaves the turn
    /// as it was: the caller then keeps the prompt in the turn. Null: the
    /// host has no composer.
    give_back_prompt: ?*const fn (ctx: *anyopaque, prompt: []const u8, taken: ?u64) anyerror!void = null,
    /// Puts a copy of the running turn's prompt in the person's composer
    /// when it is empty, for a prompt that cannot go back whole, such as one
    /// with images: the turn keeps the prompt too. `taken`, when set, is the
    /// accepted input the turn took it from; the host withdraws it, so the
    /// session's next open does not restore it as well. Null: the host has
    /// no composer.
    copy_prompt_back: ?*const fn (ctx: *anyopaque, prompt: []const u8, copy: worker_runtime.PromptCopy, taken: ?u64) anyerror!void = null,
    push_command_output_complete: *const fn (ctx: *anyopaque, lifecycle_id: ?types.ToolLifecycleId) anyerror!void,
    push_http_error: *const fn (ctx: *anyopaque, status: std.http.Status, detail: []const u8, credential_source: ?types.CredentialSource) anyerror!void,
    /// `rejected_token` is the access token the provider just answered 401
    /// for, with `.force`; see `auth_runtime.refreshCredentialForAccount`.
    refresh_gateway_credential: ?*const fn (ctx: *anyopaque, alloc: Allocator, source: types.CredentialSource, mode: CredentialRefreshMode, expected_account_id: ?[]const u8, rejected_token: ?[]const u8) anyerror!?RefreshedGatewayCredential = null,
    /// What a model pick may do with `new_token`, an fx login read since the
    /// turn began, in place of `turn_token`, which the turn sends
    /// (`credentials.sameFxLoginAccount`). Only the TUI, which continues a
    /// turn after a model pick, sets it.
    same_fx_login_account: ?*const fn (ctx: *anyopaque, alloc: Allocator, turn_token: []const u8, new_token: []const u8) anyerror!credentials.TurnAccountProof = null,
    /// Compares `turn_token` against an unlearned old login refused with
    /// `error.OldFxLoginChanged` during a model pick (`credentials.proveChangedFxLogin`).
    /// Only the TUI sets it.
    prove_changed_fx_login: ?*const fn (ctx: *anyopaque, alloc: Allocator, turn_token: []const u8) anyerror!?ChangedFxLoginProof = null,
    /// Asks the user what to do when the account is out of credits, and
    /// blocks until they answer. Only the TUI sets it.
    ask_out_of_credits: ?*const fn (ctx: *anyopaque) anyerror!OutOfCreditsChoice = null,
    /// Asks the user what to do when a provider's daily limit is reached, and
    /// blocks until they answer. Only the TUI sets it.
    ask_daily_limit: ?*const fn (ctx: *anyopaque, model: []const u8, on_google_plan: bool) anyerror!DailyLimitChoice = null,
    /// The provider and model a waiting request continues with, taken once
    /// from the worker's own copy so the worker thread never touches the
    /// view's strings. Null: the request keeps the job's model.
    continue_selection: ?*const fn (ctx: *anyopaque, alloc: Allocator) anyerror!?CurrentSelection = null,
    /// Records an active root/instance definitive `model_not_found` wait with
    /// its verified identity so a deliberate different `/model` pick can resume
    /// only this failed model call once. Returns the wait generation (0 on drop).
    set_missing_model_wait: ?*const fn (ctx: *anyopaque, wait: MissingModelWaitInput) u64 = null,
    /// Clears a previously recorded root/instance missing-model wait when the
    /// wait exits, preventing late or stale selections from firing.
    clear_missing_model_wait: ?*const fn (ctx: *anyopaque, generation: u64) void = null,
    /// Takes the generation-matched replacement selection for a root/instance
    /// missing-model wait. Returns null when absent or stale (fail closed).
    take_missing_model_selection: ?*const fn (ctx: *anyopaque, alloc: Allocator, expected_generation: u64) anyerror!?CurrentSelection = null,
    /// A request that waited for a sign-in found the login another fx
    /// process stored, and sends again with no answer from the host. The TUI
    /// marks the turn as working for Herdr. Null: nothing marks it.
    stored_sign_in_resumed: ?*const fn (ctx: *anyopaque) void = null,
    available_model_capabilities: *const fn (ctx: *anyopaque, model: []const u8) model_capabilities.Capabilities = localAvailableModelCapabilities,
    resolve_model_capabilities: *const fn (ctx: *anyopaque, arena: Allocator, model: []const u8) anyerror!model_capabilities.Capabilities = localModelCapabilities,
    /// Reads `model`'s capabilities for a turn that starts with a launch
    /// effort no turn checked yet (`Config.effort_if_unlisted`), waiting a
    /// bounded time for a catalog load that is due or running, and says
    /// whether the catalog was read. Null: the host sets no launch effort.
    read_capabilities_for_launch_effort: ?*const fn (ctx: *anyopaque, model: []const u8) anyerror!model_capabilities.CatalogRead = null,
    /// Tells the host the effort the turn that checked the launch effort
    /// runs at, so its later turns run at it too, and whether the model
    /// refused the launch effort.
    settle_launch_effort: ?*const fn (ctx: *anyopaque, settled: model_capabilities.SettledLaunchEffort) void = null,
    /// The failure that keeps the model catalog down, so capability drops are
    /// provenance-attributed instead of silent and the notice can name the
    /// cause. Returns null while the catalog loads, after it loaded, or when a
    /// failed refresh kept an earlier copy. A null callback means the host
    /// cannot tell, and capability drops stay quiet.
    model_catalog_failure: ?*const fn (ctx: *anyopaque) ?model_catalog.FailureCategory = null,
    format_tool_execution_error: *const fn (ctx: *anyopaque, arena: Allocator, tool_name: []const u8, err: anyerror) anyerror![]const u8,
    /// `trace` is the step whose model reply asked for the call, for its trace rows.
    record_tool_call_rejected: ?*const fn (ctx: *anyopaque, arena: Allocator, call: ToolCall, model_output: []const u8, display_output: ?[]const u8, command_result_json: ?[]const u8, trace: debug_trace.TraceContext) anyerror!void = null,
    /// Records a call that reached the tool's own preflight/content checks and
    /// failed them (never denied, never fully executed its effect). Kept
    /// distinct from record_tool_call_rejected so diagnostics do not report
    /// content failures as permission rejections.
    record_tool_call_failed: ?*const fn (ctx: *anyopaque, arena: Allocator, call: ToolCall, model_output: []const u8, display_output: ?[]const u8, command_result_json: ?[]const u8, trace: debug_trace.TraceContext) anyerror!void = null,
    /// Tells the host's trace that steering cancelled the model request of
    /// the step `turn_id` and `step_id` name, from the agent `subagent_id`
    /// names, and the turn went on with it. Null in a host with no trace,
    /// such as libfx, which then links no network record.
    note_steering_replaced_request: ?*const fn (ctx: *anyopaque, turn_id: u64, step_id: u64, subagent_id: u64) void = null,
    report_usage: ?*const fn (ctx: *anyopaque, usage: types.Usage) void = null,
    report_inner_tool_usage: ?*const fn (ctx: *anyopaque, tool_name: []const u8, usage: types.ToolUsage) void = null,
    // Accent for the +N / -N counts in a committed file's status line.
    // Captured by value at construction; that is safe only while the marker
    // colors never change after startup (they are theme-independent).
    diff_marker_styles: DiffMarkerStyles = .{},
    /// Enqueues remaining unexecuted calls after a tool yields for steering.
    /// Null disables deferral; callers fall back to waiting or running inline.
    defer_remaining_calls: ?*const fn (ctx: *anyopaque, turn_id: u64, items: []const deferred_batch.QueuedItem, wait_for_exec_id: ?[]const u8, remaining_yield_ms: u64) anyerror!deferred_batch.EnqueueResult = null,
    /// Removes and returns the next ready deferred batch, or null when none is
    /// ready. The caller frees the returned batch with `deinit`.
    take_ready_deferred_batch: ?*const fn (ctx: *anyopaque, alloc: Allocator) anyerror!?deferred_batch.DeferredBatch = null,
    /// Waits read-only for `execution_id` to finish or `max_wait_ms` to expire.
    wait_for_execution_barrier: ?*const fn (ctx: *anyopaque, execution_id: []const u8, max_wait_ms: u64) managed_execution.BarrierOutcome = null,
    /// Reports whether any deferred batch is currently waiting for this agent.
    has_deferred_batches: ?*const fn (ctx: *anyopaque) bool = null,

    /// Shows a hook's notice with its tone. Without `push_hook_notice`, the text goes out as a system notice.
    pub fn pushHookNotice(self: *const AgentRuntimeDeps, tone: HookNoticeTone, text: []const u8) !void {
        if (self.push_hook_notice) |push| return push(self.ctx, tone, text);
        return self.push_system_notice(self.ctx, text);
    }

    pub fn pushContextNotice(self: *const AgentRuntimeDeps, text: []const u8) !void {
        // A host ends a notice's line itself, so a notice written as a line,
        // such as the skill description one, does not end it twice.
        const line = std.mem.trimEnd(u8, text, "\n");
        if (self.push_context_notice) |push| return push(self.ctx, line);
        return self.push_system_notice(self.ctx, line);
    }

    /// A warning in the transcript where the host shows one, else the plain system notice.
    pub fn pushWarningNotice(self: *const AgentRuntimeDeps, text: []const u8) !void {
        if (self.push_interactive_notice) |push| return push(self.ctx, .{ .topic = "", .tone = .warning, .body = text });
        return self.push_system_notice(self.ctx, text);
    }

    /// A plain notice about the context in the transcript where the host shows one, else the plain system notice.
    pub fn pushContextInformation(self: *const AgentRuntimeDeps, text: []const u8) !void {
        if (self.push_interactive_notice) |push| return push(self.ctx, .{ .topic = "context", .tone = .neutral, .body = text });
        return self.push_system_notice(self.ctx, text);
    }

    pub fn pushTurnFailureNotice(self: *const AgentRuntimeDeps, text: []const u8) !void {
        if (self.push_turn_failure_notice) |push| try push(self.ctx, text) else try self.push_system_notice(self.ctx, text);
        if (self.turn_failure_told) |told| told.* = true;
    }

    /// A turn failure that a host without a turn-failure hook shows as a warning.
    pub fn pushTurnFailureWarning(self: *const AgentRuntimeDeps, text: []const u8) !void {
        if (self.push_turn_failure_notice) |push| try push(self.ctx, text) else try self.pushWarningNotice(text);
        if (self.turn_failure_told) |told| told.* = true;
    }

    pub fn executeToolCall(self: *const AgentRuntimeDeps, request: ToolExecutionRequest) !ToolExecutionResult {
        // No tool starts once a close has saved the turn
        // (`tests/tla/recovery/HeadlessClose.tla` NoStepAfterClose).
        close_latch.holdWhileClosing("tool_start");
        // No tool acts before the turn's start capture is saved (D98).
        if (self.start_workspace_capture) |capture| capture(self.ctx, false, .settle);
        if (self.reach_workspace) |reach| if (reachedDirectory(request.authority)) |dir| reach(self.ctx, dir, request.call.name);
        if (self.observer) |observer| observer.emit(.{ .tool_start = .{ .call = request.call } });
        var observed_request = request;
        observed_request.observer = self.observer orelse request.observer;
        const result = self.execute_tool_call(self.ctx, observed_request) catch |err| {
            close_latch.holdToolEnd();
            if (self.observer) |observer| observer.emit(.{ .tool_end = .{
                .call = request.call,
                .status = if (err == error.Cancelled) "cancelled" else "failure",
                .error_name = @errorName(err),
            } });
            return err;
        };
        // Nor is its end saved once the close stopped the process it may
        // have waited on (`tests/tla/recovery/HeadlessClose.tla`
        // StoppedToolUnsaved).
        close_latch.holdToolEnd();
        if (self.observer) |observer| observer.emit(.{ .tool_end = .{
            .call = request.call,
            .output = result.model_output,
            .status = if (result.cancelled) "cancelled" else @tagName(result.status),
            .usage = result.inner_usage,
        } });
        return result;
    }
};

/// The folder an admitted action works in, from its typed authority: a
/// command's resolved working folder, or the folder of a mutation's
/// canonical target. Permission text is never parsed for a path (D98).
fn reachedDirectory(authority: command_admission.ToolExecutionAuthority) ?[]const u8 {
    return switch (authority) {
        .run_command => |command| switch (command) {
            .direct_only => |fingerprint| fingerprint.resolved_cwd,
            .shell_allowed => |allowed| allowed.fingerprint.resolved_cwd,
        },
        .file_mutation => |mutation| std.Io.Dir.path.dirname(mutation.policy_targets.canonical_target_path),
        .ordinary, .vision_paths => null,
    };
}

fn terminalLeaseCleanupUnavailable(_: *anyopaque, _: []const u8) !void {
    return error.TerminalLeaseCleanupUnavailable;
}

test "a reached directory comes only from a command's or a mutation's typed authority" {
    const fingerprint: command_admission.AdmissionFingerprint = .{ .command = "make", .resolved_cwd = "/repo/sub", .target_os = .linux };
    try std.testing.expectEqualStrings("/repo/sub", reachedDirectory(.{ .run_command = .{ .direct_only = fingerprint } }).?);
    try std.testing.expectEqualStrings("/repo/sub", reachedDirectory(.{ .run_command = .{ .shell_allowed = .{ .fingerprint = fingerprint, .source = .auto_classifier } } }).?);
    try std.testing.expect(reachedDirectory(.ordinary) == null);
    try std.testing.expect(reachedDirectory(.{ .vision_paths = .{ .targets = &.{} } }) == null);
}

/// The permission mode an action runs under: a child's live mode, else the
/// host's live root mode, else the mode the turn captured.
pub fn permissionModeForAction(
    captured: PermissionMode,
    root_live: ?PermissionMode,
    child_live: ?PermissionMode,
) PermissionMode {
    return child_live orelse root_live orelse captured;
}

test "default deps: deferred batch hooks default to null" {
    const info = @typeInfo(AgentRuntimeDeps).@"struct";
    inline for (.{
        "defer_remaining_calls",
        "take_ready_deferred_batch",
        "wait_for_execution_barrier",
        "has_deferred_batches",
    }) |target_name| {
        const default_val = comptime blk: {
            @setEvalBranchQuota(10_000);
            for (info.field_names, info.field_types, info.field_attrs) |fname, ftype, fattrs| {
                if (std.mem.eql(u8, fname, target_name)) break :blk fattrs.defaultValue(ftype);
            }
            @compileError("missing field: " ++ target_name);
        };
        try std.testing.expect(default_val.? == null);
    }
}
