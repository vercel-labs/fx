const std = @import("std");
const toolbox = @import("../../tooling/toolbox.zig");
const skill_invocation = @import("../../skills/skill_invocation.zig");
const types = @import("../../shared/types.zig");
const tool_result_limits = @import("../../tooling/tool_result_limits.zig");
const session_child_store = @import("../../session/session_child_store.zig");
const command_replay_store = @import("../../session/command_replay_store.zig");
const context_limits = @import("../../config/context_limits.zig");
const model_capabilities = @import("../../config/model_capabilities.zig");
const compactor = @import("../../compactor/compactor.zig");
const workspace_access = @import("../../workspace/workspace_access.zig");
const provider_set = @import("../../gateway/provider_set.zig");
const model_tool_schema = @import("../../tooling/model_tool_schema.zig");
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
    /// after its first model request (`src/core/quiesce/`).
    yield_flag: ?*const std.atomic.Value(bool) = null,
    review_enabled: bool = false,
    fast_mode: bool = false,
    ultrafast_mode: bool = false,
    effort: ReasoningEffort = .auto,
    /// Set when `effort` is a launch `--effort` that no turn has checked:
    /// the turn checks it against the model's levels when it starts, and
    /// runs at this effort when the model does not list it.
    effort_if_unlisted: ?ReasoningEffort = null,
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
    enforce_response_language: bool = true,
    tool_result_dir: ?[]const u8 = null,
    session_child_capability: ?*session_child_store.SessionChildCapability = null,
    ephemeral_command_replay: ?*command_replay_store.EphemeralStore = null,
    subagent_id: u64 = 0,
    context_limits: context_limits.Values = .{},

    /// What a request of this turn sends with `resolved`, the options its model
    /// takes for the turn's effort and speed: the provider's prompt caching and
    /// the turn's provider routing. Every request of a turn and a manual
    /// compaction's summary add them here, so none can leave one out.
    pub fn requestProviderOptions(self: *const Config, resolved: model_capabilities.ResolvedProviderOptions) model_capabilities.ResolvedProviderOptions {
        var options = resolved;
        options.prompt_caching = self.provider_capabilities.gateway_prompt_caching;
        const routing: model_capabilities.GatewayRouting = .{ .order = self.provider_order, .strict = self.provider_strict };
        return routing.apply(options, .agent);
    }
};

test "a request's provider options keep what its model takes and add the provider's caching and the turn's routing" {
    var cancel = std.atomic.Value(bool).init(false);
    const order = [_][]const u8{ "azure", "anthropic" };
    const config: Config = .{
        .system_prompt = "",
        .gateway_retry_count = 0,
        .gateway_chat_url = "",
        .agent_step_limit = 1,
        .cancel_flag = &cancel,
        .provider_capabilities = .{ .gateway_prompt_caching = false },
        .provider_order = &order,
        .provider_strict = true,
    };
    const options = config.requestProviderOptions(.{ .fast = true, .parallel_tool_calls = false, .prompt_caching = true });
    try std.testing.expect(options.fast);
    try std.testing.expectEqual(@as(?bool, false), options.parallel_tool_calls);
    try std.testing.expect(!options.prompt_caching);
    try std.testing.expectEqualDeep(@as([]const []const u8, &order), options.provider_order);
    try std.testing.expect(options.provider_strict);
}
