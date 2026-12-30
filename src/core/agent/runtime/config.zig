const std = @import("std");
const toolbox = @import("../../tooling/toolbox.zig");
const skill_invocation = @import("../../skills/skill_invocation.zig");
const session_child_store = @import("../../session/session_child_store.zig");
const tool_image_display = @import("../../images/tool_image_display.zig");
const command_replay_store = @import("../../session/command_replay_store.zig");
const context_limits = @import("../../config/context_limits.zig");
const model_capabilities = @import("../../config/model_capabilities.zig");
const workspace_access = @import("../../workspace/workspace_access.zig");
const provider_set = @import("../../gateway/provider_set.zig");
const model_tool_schema = @import("../../tooling/model_tool_schema.zig");
const stream_provider = @import("../stream_provider.zig");

/// Who owns the prompt driving this run. A root turn's prompt is real user
/// input; a subagent turn's prompt is assistant-authored delegation and can
/// never establish user authorization for the automatic reviewer.
pub const TurnOrigin = enum { root, subagent };

pub const Config = struct {
    pub const default_step_limit_notice = "Agent step limit reached; continue with a follow-up prompt if needed.";

    system_prompt: []const u8,
    model_prompt_overlay: ?[]const u8 = null,
    host_instructions: []const u8 = "",
    /// Per-subagent `<subagent_role>` and `<subagent_instructions>` placed after
    /// the second cache breakpoint so sibling subagents share the cached prefix.
    subagent_context: []const u8 = "",
    skill_catalog: skill_invocation.Catalog = .{ .skills = &.{} },
    /// The configured MCP servers the toolbox menu lists, by name.
    toolbox_mcp_servers: []const []const u8 = &.{},
    /// Where the menu a conversation makes first reads those servers' tool
    /// names; a server it names no tools of is listed by name. Null lists
    /// every server by name.
    toolbox_mcp_tools: ?toolbox.MenuTools = null,
    /// Built-in tools the toolbox menu lists instead of fx sending them.
    toolbox_behind: []const []const u8 = &toolbox.default_behind,
    skill_bindings: []const skill_invocation.ExplicitBinding = &.{},
    gateway_retry_count: usize,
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
    cancel_flag: *std.atomic.Value(bool),
    review_cancel_flag: ?*std.atomic.Value(bool) = null,
    /// Set by a host that can ask the user, which only the TUI does: a
    /// request that needs the user then waits for this flag or the cancel
    /// flag. Without it, such a request ends the turn.
    recovery_continue_flag: ?*std.atomic.Value(bool) = null,
    /// Optional retry budget in milliseconds from a request's first failure.
    /// `fx ask` and its subagents set this; null retries transient failures without a cap.
    recovery_retry_budget_ms: ?u64,
    omit_reasoning_summary: bool = false,
    /// Call-scoped output flag set when the turn ended because
    /// `recovery_retry_budget_ms` ran out. Only `fx ask`'s parent turn sets this.
    recovery_retry_budget_exhausted: ?*bool = null,
    /// Set by the same host when the sign-in it opened for a request that
    /// waits for one closes without a new login, so the request tries the
    /// saved login once more.
    recovery_sign_in_closed_flag: ?*std.atomic.Value(bool) = null,
    /// Set by the same host when the person switches provider while a
    /// request waits for their answer, so the request ends instead of
    /// resending on the old provider.
    recovery_end_flag: ?*std.atomic.Value(bool) = null,
    /// Set by the same host when the person picks another model for a
    /// waiting subagent request, which then goes on with it at once.
    recovery_model_pick_flag: ?*std.atomic.Value(bool) = null,
    /// Set by a host that restarts between steps, which only the TUI does
    /// for an upgrade (Ctrl+G): the turn stops at its next step boundary
    /// after its first model request (`src/core/quiesce/`).
    yield_flag: ?*const std.atomic.Value(bool) = null,
    /// Set once fx exits. A cancel that this exit makes while the turn's
    /// request waits to be sent again leaves the turn open, as a closed
    /// window does, so the next launch goes on with it and nothing the
    /// person sent is lost (`tests/tla/recovery/Resume.tla` QuitKeepsWait).
    /// Null where a turn's request cannot wait for the person.
    exit_flag: ?*const std.atomic.Value(bool) = null,
    /// Set by the turn while its request waits to be sent again, so the
    /// exit that `exit_flag` names leaves the turn's workspace captures
    /// running until it saves its start capture
    /// (`WorkerRuntime.requestShutdown`). Null where `exit_flag` is.
    resend_wait_flag: ?*std.atomic.Value(bool) = null,
    workspace_root: []const u8 = "",
    access_scope: ?workspace_access.AccessScope = null,
    origin: TurnOrigin = .root,
    /// True for a hosted subagent turn even when `origin` is `.root` (such as
    /// a user-started or child-woken turn), so uncertain tool reconciliation
    /// fails the turn instead of pausing it.
    fail_uncertain_tool_review: bool = false,
    /// Root-user evidence inherited by a subagent turn. Unused for root turns.
    root_user_intent_context: []const u8 = "",
    /// Exact ordered root-user authority inherited by a child. The child task
    /// prompt is intentionally excluded.
    root_user_messages: []const []const u8 = &.{},
    root_user_evidence_complete: bool = false,
    enforce_response_language: bool = true,
    tool_result_dir: ?[]const u8 = null,
    session_child_capability: ?*session_child_store.SessionChildCapability = null,
    /// Set by a host whose terminal draws images: each tool image is copied
    /// there for the terminal to read (`ToolResultMemory.tool_image_views`).
    tool_image_display: ?*tool_image_display.Store = null,
    ephemeral_command_replay: ?*command_replay_store.EphemeralStore = null,
    subagent_id: u64 = 0,
    /// Human-readable subagent name recorded in `/trace` so closed subagents stay identifiable.
    subagent_name: []const u8 = "",
    /// The chat this turn's work belongs to (`diagnostics.openChat`), which
    /// its trace records carry; a subagent's turn takes its instance's.
    trace_chat: u64 = 0,
    context_limits: context_limits.Values = .{},

    /// What a request of this turn sends with `resolved`, the options its model
    /// takes for the turn's effort and speed: the provider's prompt caching and
    /// `routing`, the turn's provider routing
    /// (`AgentTurnSettings.gatewayRouting`). Every request of a turn and a
    /// manual compaction's summary add them here, so none can leave one out.
    pub fn requestProviderOptions(
        self: *const Config,
        resolved: model_capabilities.ResolvedProviderOptions,
        routing: model_capabilities.GatewayRouting,
    ) model_capabilities.ResolvedProviderOptions {
        var options = resolved;
        options.prompt_caching = self.provider_capabilities.gateway_prompt_caching;
        options.omit_reasoning_summary = self.omit_reasoning_summary;
        return routing.apply(options, .agent);
    }
};

// The turn's settings have one owner, the job's `AgentTurnSettings`
// (RULES.md A4): `Config`, the tool context and a tool call's request hold
// none of them, so neither the loop nor a tool can read a second copy. A tool
// call brings the job's own (`ToolExecutionRequest.agent_settings`), and the
// tool context keeps them whole, in `agent_settings`.
test "Config and the tool context hold no field of the turn's settings" {
    const AgentTurnSettings = @import("../worker_runtime.zig").AgentTurnSettings;
    const ToolContext = @import("../../tooling/tool_runtime.zig").Context;
    const ToolExecutionRequest = @import("tool_contracts.zig").ToolExecutionRequest;
    inline for (@typeInfo(AgentTurnSettings).@"struct".field_names) |name| {
        if (@hasField(Config, name)) @compileError("Config holds the turn setting " ++ name ++ "; read it from job.agent_settings");
        if (@hasField(ToolContext, name)) @compileError("the tool context holds the turn setting " ++ name ++ "; read it from its agent_settings");
        if (@hasField(ToolExecutionRequest, name)) @compileError("a tool call's request holds the turn setting " ++ name ++ "; send it in its agent_settings");
    }
    // The reviewer's model is the settings' `review_model`, under no name of
    // its own.
    if (@hasField(ToolContext, "reviewer_model")) @compileError("the tool context holds reviewer_model; read agent_settings.review_model");
    try std.testing.expect(@FieldType(ToolContext, "agent_settings") == AgentTurnSettings);
    try std.testing.expect(@FieldType(ToolExecutionRequest, "agent_settings") == AgentTurnSettings);
    // A routing is derived from the settings, never kept beside them.
    try std.testing.expect(!@hasField(Config, "gateway_routing"));
    try std.testing.expect(!@hasField(ToolContext, "gateway_routing"));
}

test "a request's provider options keep what its model takes and add the provider's caching and the turn's routing" {
    var cancel = std.atomic.Value(bool).init(false);
    const order = [_][]const u8{ "azure", "anthropic" };
    const config: Config = .{
        .system_prompt = "",
        .gateway_retry_count = 0,
        .agent_step_limit = 1,
        .cancel_flag = &cancel,
        .recovery_retry_budget_ms = null,
        .provider_capabilities = .{ .gateway_prompt_caching = false },
    };
    const options = config.requestProviderOptions(.{ .fast = true, .parallel_tool_calls = false, .prompt_caching = true }, .on(.gateway, &order, true));
    try std.testing.expect(options.fast);
    try std.testing.expectEqual(@as(?bool, false), options.parallel_tool_calls);
    try std.testing.expect(!options.prompt_caching);
    try std.testing.expectEqualDeep(@as([]const []const u8, &order), options.provider_order);
    try std.testing.expect(options.provider_strict);
}

test "config defaults and forwards omit reasoning summary" {
    var cancel = std.atomic.Value(bool).init(false);
    const default_cfg: Config = .{
        .system_prompt = "",
        .gateway_retry_count = 0,
        .agent_step_limit = 1,
        .cancel_flag = &cancel,
        .recovery_retry_budget_ms = null,
    };
    try std.testing.expect(!default_cfg.omit_reasoning_summary);
    const default_opts = default_cfg.requestProviderOptions(.{ .omit_reasoning_summary = true }, .{});
    try std.testing.expect(!default_opts.omit_reasoning_summary);

    const ask_cfg: Config = .{
        .system_prompt = "",
        .gateway_retry_count = 0,
        .agent_step_limit = 1,
        .cancel_flag = &cancel,
        .recovery_retry_budget_ms = null,
        .omit_reasoning_summary = true,
    };
    const order = [_][]const u8{"openai"};
    const ask_opts = ask_cfg.requestProviderOptions(.{ .omit_reasoning_summary = false }, .on(.gateway, &order, false));
    try std.testing.expect(ask_opts.omit_reasoning_summary);
}
