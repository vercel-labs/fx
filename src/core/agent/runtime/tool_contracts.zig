const std = @import("std");
const observation = @import("observation.zig");
const skill_contract = @import("../../skills/skill_contract.zig");
const command_admission = @import("../../permissions/command_admission.zig");
const types = @import("../../shared/types.zig");
const diff = @import("../../output/diff.zig");
const file_mutation = @import("../../tooling/file_mutation.zig");
const session_permission_state = @import("../../permissions/session_permission_state.zig");
const command_replay_store = @import("../../session/command_replay_store.zig");
const result_commit = @import("../../tooling/result_commit.zig");
const tool_dispatch = @import("../../tooling/tool_dispatch.zig");
const AgentTurnSettings = @import("../worker_runtime.zig").AgentTurnSettings;

pub const vision = @import("vision_contracts.zig");

test {
    _ = vision;
}

const Allocator = std.mem.Allocator;
const ChatMessage = types.ChatMessage;
const PermissionGrant = types.PermissionGrant;
const ToolCall = types.ToolCall;

/// Borrowed child-only authority refreshed immediately before one tool action.
/// Main-agent requests leave this null and retain their existing behavior.
pub const LiveToolAuthority = struct {
    generation: u64,
    root_id: []const u8,
    tools: []const []const u8,
    integrations: []const []const u8,
    rules: types.PermissionRuleSet,
    grants: []const PermissionGrant,
    permission_state: ?*const session_permission_state.State = null,
    permission_mode: types.PermissionMode = .yolo,
};

pub const ToolExecutionStatus = enum {
    success,
    failure,
};

/// Exact action identity and approval provenance retained while a child action
/// is revalidated against a newer live-authority generation.
pub const LivePermissionRevalidation = union(enum) {
    action: struct {
        authority: command_admission.ToolExecutionAuthority,
        human_approval: command_admission.HumanApprovalProvenance,
    },
};

pub const DeferredToolCompletion = struct {
    transport_id: []const u8,
    content_text: []const u8,
    command_result_json: ?[]const u8 = null,
};

pub const TransportPublicationOutcome = enum {
    published,
    failed,
};

pub const SecondarySinkOutcome = enum {
    skipped,
    published,
    failed,
};

pub const SecondaryPublicationReport = struct {
    diff: SecondarySinkOutcome,
    tracker: SecondarySinkOutcome,

    pub fn degraded(self: SecondaryPublicationReport) bool {
        return self.diff == .failed or self.tracker == .failed;
    }
};

/// Machine-readable provenance for a failed tool execution, so downstream
/// diagnostics can distinguish a denial (never authorized to run) from a
/// failure of an already-authorized execution.
pub const ToolFailureKind = enum(u8) {
    /// Producer did not declare a kind.
    none,
    /// The action was not authorized to execute (invalid or missing
    /// authority, approval required, approved binding invalidated, cancelled).
    denied,
    /// Authorized execution failed before any effect (semantic mismatch,
    /// invalid input, size limits).
    preflight,
    /// Authorized execution failed at the effect boundary (stale preview,
    /// I/O failure before commit).
    apply,
};

pub const ToolExecutionResult = struct {
    model_content_kind: tool_dispatch.ModelContentKind = .ordinary,
    model_output: []const u8,
    display_output: ?[]const u8 = null,
    status: ToolExecutionStatus = .success,
    cancelled: bool = false,
    status_detail: ?[]const u8 = null,
    failure_kind: ToolFailureKind = .none,
    diff_entry: ?DiffEntryPayload = null,
    finish_turn: bool = false,
    system_notice: ?[]const u8 = null,
    interactive_notice: ?types.SemanticNotice = null,
    context_notices: []const []const u8 = &.{},
    command_result_json: ?[]const u8 = null,
    web_search_completion: ?types.WebSearchCompletion = null,
    web_fetch_completion: ?types.WebFetchCompletion = null,
    subagent_completion: ?types.SubagentStatus = null,
    inner_usage: ?types.ToolUsage = null,
    selected_dynamic_tools: []const @import("../../tooling/tool_mcp_runtime.zig").SelectedTool = &.{},
    retired_dynamic_tool_names: []const []const u8 = &.{},
    tool_result_memory: ?types.ToolResultMemory = null,
    tool_result_memory_prepared: bool = false,
    committed_file_handoff: ?file_mutation.CommittedFileHandoff = null,
    deferred_tool_completion: ?DeferredToolCompletion = null,
    command_replay_capture: ?*command_replay_store.Capture = null,
    result_commit: ?result_commit.Token = null,
    /// Set when the tool returned early because new steering arrived (for
    /// example a `shell` call returning running with `steering_notice`), so
    /// the orchestrator defers remaining unexecuted calls in the same batch.
    yielded_for_steering: bool = false,
};

test "tool result retains one memory payload across preparation" {
    try std.testing.expect(@hasField(ToolExecutionResult, "tool_result_memory"));
    try std.testing.expect(@hasField(ToolExecutionResult, "tool_result_memory_prepared"));
    try std.testing.expect(!@hasField(ToolExecutionResult, "prepared_result_memory"));
}

pub inline fn failToolExecutionResult(err: anytype) @TypeOf(err)!ToolExecutionResult {
    return @errorCast(failToolExecutionResultDynamic(err));
}

noinline fn failToolExecutionResultDynamic(err: anyerror) anyerror!ToolExecutionResult {
    return err;
}

test "tool result failure writer preserves exact error type and identity" {
    const failure = failToolExecutionResult(error.LiveToolAuthorityUnavailable);
    try std.testing.expect(
        @TypeOf(failure) == error{LiveToolAuthorityUnavailable}!ToolExecutionResult,
    );
    try std.testing.expectError(error.LiveToolAuthorityUnavailable, failure);
}

pub fn unavailableHostToolResult(alloc: Allocator) Allocator.Error!ToolExecutionResult {
    return .{
        .status = .failure,
        .model_output = try alloc.dupe(u8, "Tools are unavailable in the current JavaScript host."),
    };
}

pub const ToolExecutionRequest = struct {
    observer: ?*observation.Observer = null,
    skill_locations: ?*const skill_contract.Locations = null,
    call_allocator: Allocator,
    result_allocator: Allocator,
    /// Optional owner for `CommittedFileHandoff` (preview, preimage, and full
    /// view). When null, `file_mutation_execution` allocates the handoff on
    /// `result_allocator` so direct callers keep the result-scoped contract.
    handoff_allocator: ?Allocator = null,
    call: ToolCall,
    authority: command_admission.ToolExecutionAuthority,
    credential: types.CredentialLease = .{ .direct = .{} },
    /// Action-scoped root mode sampled before permission admission. Direct
    /// callers without a sampled mode retain their execution context value.
    permission_mode: ?types.PermissionMode = null,
    /// Borrowed root-user evidence for subagent execution. This is never
    /// populated from an assistant-authored task prompt.
    root_user_intent_context: []const u8 = "",
    root_user_messages: []const []const u8 = &.{},
    root_user_evidence_complete: bool = false,
    /// Borrowed caller-owned catalog of images authorized for this call. The
    /// executor must not retain this slice or any attachment pointer.
    authorized_image_catalog: []const types.ImageAttachment = &.{},
    /// Borrowed execution evidence retained by the owning agent loop until
    /// the current turn is committed.
    current_turn_messages: []const ChatMessage = &.{},
    peer_tainted: bool = false,
    session_message_pin: if (command_admission.session_message_pin_supported) ?command_admission.SessionMessagePin else void =
        if (command_admission.session_message_pin_supported) null else {},
    session_message_user_opened: if (command_admission.session_message_pin_supported) bool else void =
        if (command_admission.session_message_pin_supported) false else {},
    session_grants: []const PermissionGrant,
    live_authority: ?LiveToolAuthority = null,
    expected_mcp_runtime_generation: ?u64 = null,
    expected_mcp_binding: ?types.McpToolBinding = null,
    advertised_dynamic_tool_names: []const []const u8,
    /// The turn's settings, borrowed from its job (`QueuedPrompt.agent_settings`).
    /// The executor gives them to the tool context for this call, so a tool
    /// reads the result limit, a subagent's starting settings, the reviewer's
    /// model and the routing from the job, never from a copy of its own.
    agent_settings: AgentTurnSettings,
    /// The built-in tools this agent offers through toolbox, which
    /// `toolbox {search}` finds by name and description.
    toolbox_behind: []const []const u8 = &.{},
    /// The MCP servers the toolbox menu lists, so an open of a name that is
    /// also a skill can ask which one is meant.
    toolbox_mcp_servers: []const []const u8 = &.{},
    /// The owning agent loop already ran its policy-neutral idempotency and
    /// availability classifiers for this exact effective call.
    classification_complete: bool = false,
    /// Timeout origin retained across preparation and execution.
    command_timeout_started_ms: ?i64 = null,
    /// Continues accepted-byte capture across the prepared execution.
    command_replay_capture: ?*command_replay_store.Capture = null,
    command_replay_unavailable: bool = false,
    /// Present for interactive tool calls so streamed command output can stay
    /// attached to the status row that owns this exact call.
    lifecycle_id: ?types.ToolLifecycleId = null,
    /// The row group of that status row, for rows the call adds beside it.
    presentation_group_id: ?types.ToolPresentationGroupId = null,
    /// The trace turn and step whose model reply asked for this call, so the
    /// call's trace rows link to that reply's `network_call`; 0 when unknown.
    trace_turn_id: u64 = 0,
    trace_step_id: u64 = 0,
    /// True when a later ready call in the same assistant batch is still slated
    /// to execute, letting `shell` skip its solo-run yield floor.
    has_trailing_ready_call: bool = false,
};

pub const DiffEntryPayload = diff.DiffEntryPayload;

const ToolCallValidationWitness = struct {
    mcp_runtime_generation: ?u64 = null,
};

pub const ToolCallValidationResult = union(enum) {
    not_registered,
    valid: ToolCallValidationWitness,
    failure: []const u8,
};

pub const ToolCallValidationTexts = struct {
    result: ToolCallValidationResult,
    display_output: ?[]const u8 = null,
};
