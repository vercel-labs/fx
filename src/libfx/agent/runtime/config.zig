const std = @import("std");
const toolbox = @import("../../tools/tools.zig").toolbox;
const skill_invocation = @import("../../skills/skills.zig").skill_invocation;
const types = @import("../../../core/shared/types.zig");
const tool_result_limits = @import("../../tools/tools.zig").tool_result_limits;
const session_child_store = @import("../../../core/session/session.zig").session_child_store;
const command_replay_store = @import("../../../core/session/session.zig").command_replay_store;
const context_limits = @import("../../../core/config/context_limits.zig");
const compactor = @import("../../compactor/compactor.zig");
const workspace_access = @import("../../../core/workspace/workspace_access.zig");
const provider_set = @import("../../../core/gateway/provider_set.zig");
const model_tool_schema = @import("../../tools/tools.zig").model_tool_schema;
const stream_provider = @import("../stream_provider.zig");

const ReasoningEffort = types.ReasoningEffort;

/// Who owns the prompt driving this run. A root turn's prompt is real user
/// input; a subagent turn's prompt is assistant-authored delegation and can
/// never establish user authorization for the automatic reviewer.
pub const TurnOrigin = enum { root, subagent };

pub const Config = struct {
    pub const default_step_limit_notice = "Agent step limit reached; continue with a follow-up prompt if needed.";

    system_prompt: []const u8,
    model_prompt_overlay: ?[]const u8 = null,
    host_instructions: []const u8 = "",
    skill_catalog: skill_invocation.Catalog = .{ .skills = &.{} },
    /// The configured MCP servers the toolbox menu lists, by name.
    toolbox_mcp_servers: []const []const u8 = &.{},
    /// Built-in tools the toolbox menu lists instead of fx sending them.
    toolbox_behind: []const []const u8 = &toolbox.default_behind,
    skill_bindings: []const skill_invocation.ExplicitBinding = &.{},
    gateway_retry_count: usize,
    gateway_chat_url: []const u8,
    advertised_tool_names: []const []const u8 = &.{},
    advertised_functions: []const model_tool_schema.FunctionSchema = &.{},
    initial_dynamic_tools: []const stream_provider.DynamicFunctionTool = &.{},
    provider_capabilities: provider_set.Bundle.Capabilities = .{
        .gateway_prompt_caching = true,
        .fx_search = true,
        .vision_fallback = true,
        .declares_effort_levels = true,
    },
    custom_tool_guidance: []const u8 = "",
    agent_step_limit: usize,
    max_tool_result_bytes: usize = tool_result_limits.default_max_tool_result_bytes,
    /// Share of the model's usable input at which automatic compaction starts.
    auto_compact_percent: u8 = compactor.default_percent,
    step_limit_notice: []const u8 = default_step_limit_notice,
    cancel_flag: *std.atomic.Value(bool),
    /// Set by a host that can ask the user, which only the TUI does: a
    /// request that needs the user then waits for this flag or the cancel
    /// flag. Without it, such a request ends the turn.
    recovery_continue_flag: ?*std.atomic.Value(bool) = null,
    /// Optional retry budget in milliseconds from a request's first failure.
    /// Only `fx ask` sets this; null retries transient failures without a cap.
    recovery_retry_budget_ms: ?u64 = null,
    /// Call-scoped output flag set when the turn ended because
    /// `recovery_retry_budget_ms` ran out. Only `fx ask` sets this.
    recovery_retry_budget_exhausted: ?*bool = null,
    /// Set by the same host when the sign-in it opened for a request that
    /// waits for one closes without a new login, so the request tries the
    /// saved login once more.
    recovery_sign_in_closed_flag: ?*std.atomic.Value(bool) = null,
    /// Set by a host that restarts between steps, which only the TUI does
    /// for an upgrade (Ctrl+G): the turn stops at its next step boundary
    /// after its first model request (`src/libfx/quiesce/`).
    yield_flag: ?*const std.atomic.Value(bool) = null,
    review_enabled: bool = false,
    fast_mode: bool = false,
    ultrafast_mode: bool = false,
    effort: ReasoningEffort = .auto,
    /// Borrowed gateway provider slugs in preference order; empty leaves
    /// routing to the gateway. Backing memory is owned by the caller and must
    /// outlive every request built from this config.
    provider_order: []const []const u8 = &.{},
    /// Sends `provider_order` as the gateway's hard `only` restriction instead
    /// of its `order` preference.
    provider_strict: bool = false,
    first_call_tool_choice: types.ToolChoice = .auto,
    workspace_root: []const u8 = "",
    access_scope: ?workspace_access.AccessScope = null,
    origin: TurnOrigin = .root,
    /// Root-user evidence inherited by a subagent turn. Unused for root turns.
    root_user_intent_context: []const u8 = "",
    /// Exact ordered root-user authority inherited by a child. The child task
    /// prompt is intentionally excluded.
    root_user_messages: []const []const u8 = &.{},
    root_user_evidence_complete: bool = false,
    /// True only for a real external user prompt appended to a resumed
    /// persistent child. Internal assistant-authored delegations leave this
    /// false.
    current_prompt_is_root_authority: bool = false,
    enforce_response_language: bool = true,
    tool_result_dir: ?[]const u8 = null,
    session_child_capability: ?*session_child_store.SessionChildCapability = null,
    ephemeral_command_replay: ?*command_replay_store.EphemeralStore = null,
    subagent_id: u64 = 0,
    context_limits: context_limits.Values = .{},
};
