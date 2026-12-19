const std = @import("std");
const testing_allocator = @import("../../../shared/testing_allocator.zig");
const agent_stream_provider = @import("../../stream_provider.zig");
const builtin_tools = @import("../../../../builtins/tools.zig");
const builtin_context = @import("../../../../builtins/context.zig");
const context_contract = @import("../../../workspace/context_contract.zig");
const types = @import("../../../shared/types.zig");
const credentials = @import("../../../auth/credentials.zig");
const full_transcript_metadata = @import("../../../output/full_transcript_metadata.zig");
const token_estimate = @import("../../../shared/token_estimate.zig");
const result_store = @import("../../../session/result_store.zig");
const session_child_store = @import("../../../session/session_child_store.zig");
const worker_runtime = @import("../../worker_runtime.zig");
const session_runtime = @import("../../../session/session.zig");
const session_codec = @import("../../../session/session_codec.zig");
const model_capabilities = @import("../../../config/model_capabilities.zig");
const model_provider = @import("../../../config/model_provider.zig");
const config_runtime = @import("../../../config/config_runtime.zig");
const debug_trace = @import("../../../shared/debug_trace.zig");
const image_attachments = @import("../../../images/image_attachments.zig");
const png_downscale = @import("../../../images/png_downscale.zig");
const io_mod = @import("../../../shared/io.zig");
const runtime_config = @import("../config.zig");
const runtime_deps = @import("../deps.zig");
const runtime_tool_contracts = @import("../tool_contracts.zig");
const vision_executor = @import("../vision_executor.zig");
const diagnostics = @import("../../../workspace/diagnostics.zig");
const lifecycle_hooks = @import("../../../hooks/hooks.zig");
const tool_dispatch = @import("../../../tooling/tool_dispatch.zig");
const model_tool_schema = @import("../../../tooling/model_tool_schema.zig");
const prompt_context = @import("../prompt_context.zig");
const runtime_agent = @import("../agent.zig");
const runtime_orchestrator = @import("../orchestrator.zig");
const runtime_observation = @import("../observation.zig");
const cache_warmer = @import("../cache_warmer.zig");
const session_usage = @import("../../../session_usage/session_usage.zig");

const test_support = @import("support.zig");
const RequestRecovery = @import("../request_recovery.zig").RequestRecovery;
const text_utils = @import("../../../shared/text_utils.zig");
const recovery = @import("../../../recovery/recovery.zig");

const Allocator = std.mem.Allocator;
const HistoryTurn = types.HistoryTurn;
const PermissionGrant = types.PermissionGrant;
const ToolCall = types.ToolCall;
const QueuedPrompt = worker_runtime.QueuedPrompt;

const FakeCompletion = test_support.FakeCompletion;
const FakeGateway = test_support.FakeGateway;
const FakeAgentRuntimeDeps = test_support.FakeAgentRuntimeDeps;
const ModelCapabilityOverride = test_support.ModelCapabilityOverride;
const PromptFixture = test_support.PromptFixture;
const ToolExecutionOverride = test_support.ToolExecutionOverride;
const VisionAgentToolRuntime = test_support.VisionAgentToolRuntime;
const ExecuteDelegate = test_support.ExecuteDelegate;
const ToolExecutionRequest = runtime_tool_contracts.ToolExecutionRequest;
const ToolExecutionResult = runtime_tool_contracts.ToolExecutionResult;

const runFakePrompt = test_support.runFakePrompt;
const expectBodyContains = test_support.expectBodyContains;
const expectBodyNotContains = test_support.expectBodyNotContains;
const expectBodyContainsInOrder = test_support.expectBodyContainsInOrder;
const expectSingleTerminalOutcome = test_support.expectSingleTerminalOutcome;
const expectNewlineBeforeText = test_support.expectNewlineBeforeText;
const expectGatewayPromptFinalUserText = test_support.expectGatewayPromptFinalUserText;
const countPromptEntryText = test_support.countPromptEntryText;
const countText = test_support.countText;
const countNeedle = test_support.countNeedle;
const readTraceFile = test_support.readTraceFile;
const logIndex = test_support.logIndex;
const toolCall = test_support.toolCall;

const vision_and_read_file_tools = [_]tool_dispatch.Tool{
    builtin_tools.vision,
    builtin_tools.read_file,
};
const vision_read_and_terminal_tools = [_]tool_dispatch.Tool{
    builtin_tools.vision,
    builtin_tools.read_file,
    builtin_tools.shell,
};
const terminal_advertised_names = [_][]const u8{"shell"};
const terminal_advertised_functions = [_]model_tool_schema.FunctionSchema{builtin_tools.shell.model_schema};
const test_image_base64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";

const VisionAndReadExecutor = struct {
    vision: ExecuteDelegate,

    fn delegate(self: *@This()) ExecuteDelegate {
        return .{
            .ctx = self,
            .run = execute,
            .set_agent_stream_provider = setAgentStreamProvider,
        };
    }

    fn setAgentStreamProvider(raw: *anyopaque, provider: agent_stream_provider.Provider) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (self.vision.set_agent_stream_provider) |set_provider| {
            set_provider(self.vision.ctx, provider);
        }
    }

    fn execute(raw: *anyopaque, request: ToolExecutionRequest) !ToolExecutionResult {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (std.mem.eql(u8, request.call.name, "vision")) {
            return self.vision.run(self.vision.ctx, request);
        }
        if (std.mem.eql(u8, request.call.name, "read_file")) {
            return .{ .model_output = "ordinary read contents" };
        }
        return error.TestUnexpectedTool;
    }
};

fn lifecycleEventCallId(event: types.ToolLifecycleEvent) ?[]const u8 {
    return switch (event) {
        .provisional => |value| value.id.call_id,
        .authoritative_started => |value| value.id.call_id,
        .progress => |value| value.id.call_id,
        .command_status => |value| value.id.call_id,
        .terminal => |value| value.id.call_id,
        .turn_finished => null,
    };
}

fn expectNoLifecycleForCall(events: []const types.ToolLifecycleEvent, call_id: []const u8) !void {
    for (events) |event| {
        const event_call_id = lifecycleEventCallId(event) orelse continue;
        try std.testing.expect(!std.mem.eql(u8, event_call_id, call_id));
    }
}

fn expectFailedLifecycleContains(
    events: []const types.ToolLifecycleEvent,
    call_id: []const u8,
    needle: []const u8,
) !void {
    for (events) |event| {
        if (event != .terminal) continue;
        const terminal = event.terminal;
        if (!std.mem.eql(u8, terminal.id.call_id, call_id)) continue;
        try std.testing.expectEqual(types.ToolOutcomeKind.failed, terminal.outcome.kind);
        try std.testing.expect(std.mem.find(u8, terminal.outcome.summary, needle) != null);
        return;
    }
    return error.TestExpectedEqual;
}

fn expectRouteStatus(
    hooks: *const FakeAgentRuntimeDeps,
    index: usize,
    kind: types.RouteRecoveryStatus.Kind,
    expected_label: []const u8,
) !void {
    try std.testing.expect(index < hooks.route_recovery_statuses.items.len);
    const status = hooks.route_recovery_statuses.items[index];
    try std.testing.expectEqual(kind, status.kind);
    var label_buf: [types.RouteRecoveryStatus.label_max_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(expected_label, status.label(&label_buf));
}

/// A recovery-module status: its kind and the start of its wording.
fn expectModuleStatus(
    hooks: *const FakeAgentRuntimeDeps,
    index: usize,
    kind: types.RouteRecoveryStatus.Kind,
    prefix: []const u8,
) !void {
    try std.testing.expect(index < hooks.route_recovery_statuses.items.len);
    const status = hooks.route_recovery_statuses.items[index];
    try std.testing.expectEqual(kind, status.kind);
    try std.testing.expect(std.mem.startsWith(u8, status.text.slice(), prefix));
}

/// Some recovery-module status of `kind` whose wording starts with `prefix`.
fn expectAnyModuleStatus(
    hooks: *const FakeAgentRuntimeDeps,
    kind: types.RouteRecoveryStatus.Kind,
    prefix: []const u8,
) !void {
    for (hooks.route_recovery_statuses.items) |status| {
        if (status.kind == kind and std.mem.startsWith(u8, status.text.slice(), prefix)) return;
    }
    return error.TestExpectedRecoveryStatus;
}

/// The request recovered: the last status reports `recovered` on `attempt`.
fn expectRecovered(hooks: *const FakeAgentRuntimeDeps, attempt: usize) !void {
    const statuses = hooks.route_recovery_statuses.items;
    try std.testing.expect(statuses.len > 0);
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.recovered, statuses[statuses.len - 1].kind);
    try std.testing.expectEqual(attempt, statuses[statuses.len - 1].attempt);
}

test "processQueuedPrompt projects lifecycle session identity to the provider" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "ok" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var lifecycle = test_support.testLifecycleContext(
        lifecycle_hooks.RuntimeView.empty(),
        alloc,
        config.workspace_root,
    );
    lifecycle.scope.session_id = "session-provider-123";

    try test_support.runFakePromptWithLifecycle(
        &gateway,
        &hooks,
        config,
        fixture.job(),
        lifecycle,
    );

    try std.testing.expectEqual(@as(usize, 1), gateway.request_session_ids.items.len);
    try std.testing.expectEqualStrings(
        "session-provider-123",
        gateway.request_session_ids.items[0].?,
    );
}

/// Runs one fake Claude turn with a cache warmer attached, as a subagent of
/// `parent_session_id` when it is set. The caller destroys the warmer.
fn runWarmedTurn(
    gateway: *FakeGateway,
    hooks: *FakeAgentRuntimeDeps,
    config: runtime_config.Config,
    job: worker_runtime.QueuedPrompt,
    parent_session_id: ?[]const u8,
) !*cache_warmer.Warmer {
    const warmer = try cache_warmer.Warmer.create();
    errdefer warmer.destroy();
    hooks.cache_warmer = warmer;
    var lifecycle = test_support.testLifecycleContext(
        lifecycle_hooks.RuntimeView.empty(),
        hooks.alloc,
        config.workspace_root,
    );
    lifecycle.scope.session_id = "session-warm";
    if (parent_session_id) |parent| {
        lifecycle.scope.kind = .subagent;
        lifecycle.parent_session_id = parent;
    }
    try test_support.runFakePromptWithLifecycle(gateway, hooks, config, job, lifecycle);
    return warmer;
}

test "a request's admission says Working, and only the provider's reasoning start says Thinking, once" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { completion: FakeCompletion, phases: []const types.TurnPhase }{
        // A model that does not reason: the admission's Working, then the answer.
        .{ .completion = .{ .chunks = &.{"answer"}, .content = "answer" }, .phases = &.{ .working, .generating } },
        // Two encrypted reasoning blocks with no text: Thinking once.
        .{ .completion = .{ .reasoning_starts = 2, .chunks = &.{"answer"}, .content = "answer" }, .phases = &.{ .working, .thinking, .generating } },
    };
    for (cases) |case| {
        const completions = [_]FakeCompletion{case.completion};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        try test_support.runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());
        try std.testing.expectEqualSlices(types.TurnPhase, case.phases, hooks.turn_phases.items);
    }
}

test "a completed Claude request arms cache warming with exactly its body" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "ok" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const warmer = try runWarmedTurn(&gateway, &hooks, fixture.config(), fixture.job(), null);
    defer warmer.destroy();

    try std.testing.expect(warmer.state.armed);
    const armed = warmer.armed.?;
    // The ping differs from the request only in its one-token reply limit.
    const expected = (try cache_warmer.pingBody(alloc, gateway.request_bodies.items[0])).?;
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, armed.ping_body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, armed.ping_body, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("maxOutputTokens").?.integer);
    try std.testing.expectEqualStrings("anthropic/claude-opus-4.6", armed.model);
    try std.testing.expectEqualStrings("session-warm", armed.session_id.?);
    try std.testing.expectEqualStrings("key", armed.api_key);
}

test "the next request disarms cache warming and saves the usage of its pings" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "ok" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.record_usages = true;
    var fixture = PromptFixture{};
    const warmer = try cache_warmer.Warmer.create();
    defer warmer.destroy();
    // Pings since the last request read 777 cached tokens.
    warmer.usage = .{ .cache_read_tokens = 777, .output_tokens = 2 };
    hooks.cache_warmer = warmer;
    try test_support.runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expect(hooks.recorded_usages.items.len >= 1);
    try std.testing.expectEqual(@as(?u64, 777), hooks.recorded_usages.items[0].cache_read_tokens);
    try std.testing.expectEqual(@as(?types.Usage, null), warmer.takeUsage());
}

test "a reply's usage reaches the session with its provider, billing mode, and request id, and a ping's with none" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "done", .generation_id = "gen_first", .usage = .{ .input_tokens = 100, .output_tokens = 7 } }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.record_usages = true;
    const warmer = try cache_warmer.Warmer.create();
    defer warmer.destroy();
    warmer.usage = .{ .cache_read_tokens = 777 };
    hooks.cache_warmer = warmer;
    var fixture = PromptFixture{};
    try test_support.runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 2), hooks.recorded_sources.items.len);
    // The pings since the last request are tied to no request.
    try std.testing.expect(hooks.recorded_sources.items[0] == null);
    const reply = hooks.recorded_sources.items[1] orelse return error.TestExpectedRequestSource;
    try std.testing.expectEqualStrings("gateway", reply.provider);
    try std.testing.expectEqual(@as(?session_usage.Billing, .metered), reply.billing);
    try std.testing.expectEqualStrings("gen_first", reply.request_id.?);
    try std.testing.expectEqual(@as(?u64, 100), hooks.recorded_usages.items[1].input_tokens);
}

test "requests from other models are not kept warm" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "ok" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("openai/gpt-6.1-sol");
    const warmer = try runWarmedTurn(&gateway, &hooks, fixture.config(), job, null);
    defer warmer.destroy();
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try std.testing.expect(!warmer.state.armed);
    try std.testing.expect(warmer.task == null);
}

// A subagent the parent sends work to often waits minutes for its next
// message; re-writing its cache then costs as much as the parent's. Its own
// session's warmer keeps it warm, and the pings name the subagent and its
// parent.
test "a subagent's request is kept warm by its own session's warmer" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "ok" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.origin = .subagent;
    const warmer = try runWarmedTurn(&gateway, &hooks, config, fixture.job(), "session-parent");
    defer warmer.destroy();

    try std.testing.expect(warmer.state.armed);
    const armed = warmer.armed.?;
    const expected = (try cache_warmer.pingBody(alloc, gateway.request_bodies.items[0])).?;
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, armed.ping_body);
    try std.testing.expectEqualStrings("session-warm", armed.session_id.?);
    try std.testing.expectEqual(agent_stream_provider.AgentTrace.Kind.subagent, armed.trace_kind);
    try std.testing.expectEqualStrings("session-parent", armed.parent_session_id.?);
}

test "terminal assistant completion continues with steering admitted during the response" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .content = "Original answer" },
        .{ .content = "Updated answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    const steering = [_][]const u8{"change direction"};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.steering_messages = &steering;
    hooks.steering_take_at = 2;
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContainsInOrder(&gateway, 1, &.{
        "Original answer",
        "user_steering",
        "change direction",
    });
    try std.testing.expectEqualStrings("Updated answer", hooks.finish_assistant_text.?);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    const execution = hooks.history_turns.items[0].assistant.execution;
    try std.testing.expectEqual(@as(usize, 1), execution.steering.len);
    try std.testing.expectEqualStrings("change direction", execution.steering[0].text);

    const resumed_completions = [_]FakeCompletion{.{ .content = "Follow-up answer" }};
    var resumed_gateway = FakeGateway.init(alloc, &resumed_completions);
    defer resumed_gateway.deinit();
    var resumed_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer resumed_hooks.deinit();
    var resumed_fixture = PromptFixture{};
    var resumed_job = resumed_fixture.job();
    resumed_job.prompt = @constCast("follow up");
    resumed_job.history = hooks.history_turns.items;

    try runFakePrompt(
        &resumed_gateway,
        &resumed_hooks,
        resumed_fixture.config(),
        resumed_job,
    );

    // The steer comes back as the live update the model saw, not as a plain
    // user message.
    try expectBodyContainsInOrder(&resumed_gateway, 0, &.{
        "user prompt",
        "Original answer",
        "user_steering",
        "change direction",
        "Updated answer",
        "follow up",
    });
}

test "promoted steering remains model marked across the worker handoff" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "Updated answer" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.delivery = .continuation;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try expectBodyContainsInOrder(&gateway, 0, &.{
        "user_steering",
        "user prompt",
    });
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expectEqualStrings(
        "user prompt",
        hooks.history_turns.items[0].assistant.user.text,
    );
}

fn makeOwnedProviderPrompt(alloc: Allocator, text: []const u8, model: []const u8) !QueuedPrompt {
    const prompt = try alloc.dupe(u8, text);
    errdefer alloc.free(prompt);
    const model_copy = try alloc.dupe(u8, model);
    errdefer alloc.free(model_copy);
    const api_key = try alloc.dupe(u8, "key");
    errdefer alloc.free(api_key);
    const history = try alloc.alloc(HistoryTurn, 0);
    errdefer alloc.free(history);
    const grants = try alloc.alloc(PermissionGrant, 0);
    errdefer alloc.free(grants);

    return .{
        .author = .user,
        .prompt = prompt,
        .images = &.{},
        .model = model_copy,
        .api_key = api_key,
        .permission_mode = .ask,
        .history = history,
        .grants = grants,
    };
}

fn expectPromptEntryRole(entry: std.json.Value, expected_role: types.ChatRole) !void {
    try std.testing.expect(entry == .object);
    const role = entry.object.get("role") orelse return error.TestExpectedPromptRoleMissing;
    try std.testing.expect(role == .string);
    try std.testing.expectEqualStrings(@tagName(expected_role), role.string);
}

fn expectGatewayPromptRoles(gateway: *const FakeGateway, index: usize, expected_roles: []const types.ChatRole) !void {
    const alloc = std.testing.allocator;
    try std.testing.expect(index < gateway.request_bodies.items.len);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, gateway.request_bodies.items[index], .{});
    defer parsed.deinit();

    const prompt = parsed.value.object.get("prompt").?.array.items;
    try std.testing.expectEqual(expected_roles.len, prompt.len);
    for (expected_roles, 0..) |expected_role, i| {
        try expectPromptEntryRole(prompt[i], expected_role);
    }
}

fn expectGatewayPromptTailText(
    gateway: *const FakeGateway,
    index: usize,
    expected_role: types.ChatRole,
    expected_text: []const u8,
) !void {
    const alloc = std.testing.allocator;
    try std.testing.expect(index < gateway.request_bodies.items.len);

    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        gateway.request_bodies.items[index],
        .{},
    );
    defer parsed.deinit();

    const prompt = parsed.value.object.get("prompt").?.array.items;
    try std.testing.expect(prompt.len > 0);
    const tail = prompt[prompt.len - 1];
    try expectPromptEntryRole(tail, expected_role);
    try std.testing.expectEqual(
        @as(usize, 1),
        countPromptEntryText(tail, expected_text),
    );
}

fn expectRootFieldAbsent(gateway: *const FakeGateway, index: usize, field: []const u8) !void {
    const alloc = std.testing.allocator;
    try std.testing.expect(index < gateway.request_bodies.items.len);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, gateway.request_bodies.items[index], .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get(field) == null);
}

fn expectGatewayPromptStringEntry(gateway: *const FakeGateway, index: usize, entry_index: usize, expected: []const u8) !void {
    const alloc = std.testing.allocator;
    try std.testing.expect(index < gateway.request_bodies.items.len);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, gateway.request_bodies.items[index], .{});
    defer parsed.deinit();

    const prompt = parsed.value.object.get("prompt").?.array.items;
    try std.testing.expect(entry_index < prompt.len);
    const entry = prompt[entry_index];
    try std.testing.expect(entry == .object);
    const content = entry.object.get("content") orelse return error.TestExpectedPromptMessageMissing;
    try std.testing.expect(content == .string);
    try std.testing.expectEqualStrings(expected, content.string);
}

fn expectGatewayToolResultOutput(
    gateway: *const FakeGateway,
    index: usize,
    tool_call_id: []const u8,
    expected: []const u8,
) !void {
    const alloc = std.testing.allocator;
    try std.testing.expect(index < gateway.request_bodies.items.len);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, gateway.request_bodies.items[index], .{});
    defer parsed.deinit();

    const prompt = parsed.value.object.get("prompt").?.array.items;
    for (prompt) |entry| {
        if (entry != .object) continue;
        const content = entry.object.get("content") orelse continue;
        if (content != .array) continue;
        for (content.array.items) |part| {
            if (part != .object) continue;
            const part_call_id = part.object.get("toolCallId") orelse continue;
            if (part_call_id != .string or !std.mem.eql(u8, part_call_id.string, tool_call_id)) continue;
            const output = part.object.get("output") orelse continue;
            if (output != .object) continue;
            const value = output.object.get("value") orelse continue;
            if (value != .string) continue;
            try std.testing.expectEqualStrings(expected, value.string);
            return;
        }
    }
    return error.TestExpectedPromptMessageMissing;
}

fn expectGatewayPromptTextCount(gateway: *const FakeGateway, index: usize, needle: []const u8, expected_count: usize) !void {
    const alloc = std.testing.allocator;
    try std.testing.expect(index < gateway.request_bodies.items.len);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, gateway.request_bodies.items[index], .{});
    defer parsed.deinit();

    const prompt = parsed.value.object.get("prompt").?.array.items;
    var count: usize = 0;
    for (prompt) |entry| count += countPromptEntryText(entry, needle);
    try std.testing.expectEqual(expected_count, count);
}

fn writeTestImagePath(alloc: Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    const size = try std.base64.standard.Decoder.calcSizeForSlice(test_image_base64);
    const bytes = try alloc.alloc(u8, size);
    defer alloc.free(bytes);
    try std.base64.standard.Decoder.decode(bytes, test_image_base64);
    {
        var file = try tmp.dir.createFile(std.testing.io, "fixture-image.png", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, bytes);
    }
    return io_mod.dirRealpathAlloc(alloc, tmp.dir, "fixture-image.png");
}

fn testSnapshotDir(alloc: Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    return std.Io.Dir.path.join(alloc, &.{ root, "snapshots" });
}

fn testCapturedImage(
    alloc: Allocator,
    tmp: *std.testing.TmpDir,
    image_path: []const u8,
    id: usize,
) !types.ImageAttachment {
    const source = [_]types.ImageAttachment{.{
        .id = id,
        .path = @constCast(image_path),
        .media_type = @constCast("image/png"),
    }};
    const owned = try types.dupeImageAttachmentSlice(alloc, &source);
    defer alloc.free(owned);

    var image = owned[0];
    errdefer types.freeImageAttachment(alloc, image);
    const snapshot_dir = try testSnapshotDir(alloc, tmp);
    defer alloc.free(snapshot_dir);
    try image_attachments.captureImageSnapshot(alloc, &image, snapshot_dir);
    return image;
}

fn freeImageSlice(alloc: Allocator, images: []types.ImageAttachment) void {
    for (images) |image| types.freeImageAttachment(alloc, image);
}

fn visionArgumentsForIds(alloc: Allocator, image_ids: []const usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeAll("{\"image_ids\":[");
    for (image_ids, 0..) |image_id, index| {
        if (index > 0) try out.writer.writeByte(',');
        try out.writer.print("{d}", .{image_id});
    }
    try out.writer.writeAll("],\"focus\":\"inspect all images\"}");
    return out.toOwnedSlice();
}

fn visionProviderResultForIds(alloc: Allocator, image_ids: []const usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeAll("{\"images\":[");
    for (image_ids, 0..) |image_id, index| {
        if (index > 0) try out.writer.writeByte(',');
        try out.writer.print(
            "{{\"image_id\":{d},\"status\":\"ok\",\"summary\":\"image {d}\",\"visible_text\":[],\"details\":[]}}",
            .{ image_id, image_id },
        );
    }
    try out.writer.writeAll("]}");
    return out.toOwnedSlice();
}

fn denseVisionProviderResult(alloc: Allocator) ![]u8 {
    const long_summary = try alloc.alloc(u8, 5000);
    defer alloc.free(long_summary);
    @memset(long_summary, 'x');

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeAll(
        "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"dense evidence\",\"visible_text\":[",
    );
    for (0..40) |index| {
        if (index > 0) try out.writer.writeByte(',');
        try out.writer.print("\"visible item {d}\"", .{index});
    }
    try out.writer.writeAll("],\"details\":[]},{\"image_id\":2,\"status\":\"ok\",\"summary\":");
    try text_utils.writeJsonCompact(long_summary, &out.writer);
    try out.writer.writeAll(",\"visible_text\":[],\"details\":[]}]}");
    return out.toOwnedSlice();
}

fn countVisionProviderCalls(gateway: *const FakeGateway) usize {
    var count: usize = 0;
    for (gateway.request_models.items) |request_model| {
        if (std.mem.eql(u8, request_model, "google/gemini-2.5-flash")) count += 1;
    }
    return count;
}

fn oversizedVisionProviderResult(alloc: Allocator, summary_bytes: usize) ![]u8 {
    const summary = try alloc.alloc(u8, summary_bytes);
    defer alloc.free(summary);
    @memset(summary, 'a');
    return alloc.print(
        "{{\"images\":[{{\"image_id\":1,\"status\":\"ok\",\"summary\":\"{s}\",\"visible_text\":[],\"details\":[]}}]}}",
        .{summary},
    );
}

/// Drives `vision_executor.execute` against a scripted provider so a single batch's
/// retry classification can be observed without the surrounding prompt pipeline.
const VisionProviderScript = struct {
    responses: []const Response,
    calls: usize = 0,

    const Response = union(enum) {
        content: []const u8,
        http_status: std.http.Status,
        cancel,
    };

    fn stream(
        context: ?*anyopaque,
        _: Allocator,
        request: agent_stream_provider.ModelRequest,
    ) anyerror!agent_stream_provider.Result {
        const self: *VisionProviderScript = @ptrCast(@alignCast(context.?));
        if (self.calls >= self.responses.len) return error.TestVisionScriptExhausted;
        const response = self.responses[self.calls];
        self.calls += 1;
        try request.admission.admit();
        return switch (response) {
            .content => |text| .{ .completed = .{ .completion = .{ .content = text } } },
            .http_status => |status| .{ .failed = .{ .kind = switch (status) {
                .unauthorized => .unauthorized,
                .too_many_requests => .rate_limited,
                .service_unavailable => .unavailable,
                else => .provider_error,
            } } },
            .cancel => blk: {
                request.cancel_flag.store(true, .seq_cst);
                break :blk .{ .completed = .{} };
            },
        };
    }
};

fn runScriptedVision(
    alloc: Allocator,
    script: *VisionProviderScript,
    catalog: []const types.ImageAttachment,
    args_json: []const u8,
    output_limit_bytes: usize,
) !runtime_tool_contracts.ToolExecutionResult {
    var provider = @import("../../../../builtins/gateway.zig").agent_stream_provider;
    provider.context = script;
    provider.stream_fn = VisionProviderScript.stream;
    return vision_executor.execute(alloc, args_json, catalog, .{
        .stream_provider = provider,
        .api_key = "key",
        .gateway_team = null,
        .retry_count = 1,
        .cancel_flag = null,
        .trace_ctx = .{},
        .output_limit = .{
            .value = .{ .bytes = output_limit_bytes },
            .source = .command_line,
        },
    });
}

test "processQueuedPrompt gates text-only images through the real Vision runtime" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};

    const calls = [_]ToolCall{toolCall(
        "call_vision",
        "vision",
        "{\"image_ids\":[1],\"focus\":\"describe the image\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"FX logo\",\"visible_text\":[\"FX LOGO\"],\"details\":[\"square mark\"]}]}" },
        .{ .content = "Final selected-model answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.fast_mode = true;
    job.model = @constCast("zai/glm-5.2");
    job.prompt = @constCast("Describe the attached image.");
    job.images = &images;
    job.authorized_image_catalog = &images;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 1), hooks.capability_queries.items.len);
    try std.testing.expectEqualStrings("zai/glm-5.2", hooks.capability_queries.items[0]);
    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[0]);
    try std.testing.expectEqualStrings("google/gemini-2.5-flash", gateway.request_models.items[1]);
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[2]);
    try expectBodyContains(&gateway, 0, "\"toolChoice\":{\"type\":\"required\"}");
    try expectBodyContains(&gateway, 0, "\"name\":\"vision\"");
    try expectBodyContains(&gateway, 0, "[Image #1]");
    try expectBodyNotContains(&gateway, 0, "\"type\":\"file\"");
    try expectBodyNotContains(&gateway, 0, image_path);
    try expectBodyContains(&gateway, 1, "\"type\":\"file\"");
    try expectBodyNotContains(&gateway, 1, image_path);
    try expectBodyContains(&gateway, 2, "FX logo");
    try expectBodyContains(&gateway, 2, "FX LOGO");
    try expectBodyNotContains(&gateway, 2, image_path);
    try std.testing.expectEqualStrings("Final selected-model answer", hooks.finish_assistant_text.?);
}

/// Every message of the `earlier` request comes back unchanged at the start
/// of the `later` one, so a provider's cached prefix still matches.
fn expectPromptStartsWith(alloc: Allocator, earlier: []const u8, later: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before = (try std.json.parseFromSliceLeaky(std.json.Value, arena, earlier, .{})).object.get("prompt").?.array.items;
    const after = (try std.json.parseFromSliceLeaky(std.json.Value, arena, later, .{})).object.get("prompt").?.array.items;
    try std.testing.expect(after.len > before.len);
    for (before, after[0..before.len]) |expected, actual| {
        try std.testing.expectEqualStrings(expected.object.get("role").?.string, actual.object.get("role").?.string);
        try std.testing.expectEqualStrings(
            try std.json.Stringify.valueAlloc(arena, expected.object.get("content").?, .{}),
            try std.json.Stringify.valueAlloc(arena, actual.object.get("content").?, .{}),
        );
    }
}

test "an image from a folder with its own rules brings them as a note on the turn's message and leaves the instructions alone (D93)" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace/assets/nested");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/assets/nested/AGENTS.md", .data = "IMAGE_FOLDER_RULE" });
    {
        const size = try std.base64.standard.Decoder.calcSizeForSlice(test_image_base64);
        const bytes = try alloc.alloc(u8, size);
        defer alloc.free(bytes);
        try std.base64.standard.Decoder.decode(bytes, test_image_base64);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/assets/nested/fixture.png", .data = bytes });
    }
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const image_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace/assets/nested/fixture.png");
    defer alloc.free(image_path);
    const rules_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "assets", "nested", "AGENTS.md" });
    defer alloc.free(rules_path);
    const block = "<scoped-rules from=\"assets/nested/AGENTS.md\" scope=\"assets/nested\">\nIMAGE_FOLDER_RULE\n</scoped-rules>\n" ++ builtin_context.repository_rules_note;
    const reminder = "<scoped-rules-reminder from=\"assets/nested/AGENTS.md\" scope=\"assets/nested\">" ++
        "The rules fx added earlier for this folder still apply.</scoped-rules-reminder>";
    const registry = context_contract.Registry{ .default_provider = builtin_context.provider };
    const completions = [_]FakeCompletion{.{ .content = "Answer" }};
    const capability_overrides = [_]ModelCapabilityOverride{.{
        .model = "native/test-vision",
        .capabilities = .{
            .image_input_support = .native,
            .supports_vision = true,
            .supports_file_input = true,
        },
    }};
    var fixture = PromptFixture{ .workspace_root = workspace };

    // Turn 1 has no image.
    var first_gateway = FakeGateway.init(alloc, &completions);
    defer first_gateway.deinit();
    var first_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer first_hooks.deinit();
    first_hooks.capability_overrides = &capability_overrides;
    first_hooks.context_enabled = true;
    first_hooks.context_registry = registry;
    first_hooks.image_folder_rules = true;
    var first = fixture.job();
    first.model = @constCast("native/test-vision");
    first.prompt = @constCast("Hello there.");
    try runFakePrompt(&first_gateway, &first_hooks, fixture.config(), first);
    try expectBodyNotContains(&first_gateway, 0, "IMAGE_FOLDER_RULE");
    try std.testing.expectEqual(@as(usize, 0), first_hooks.history_turns.items[0].assistant.execution.context_notes.len);

    // Turn 2 attaches an image from a folder the session has not seen. The
    // request starts with every message turn 1 sent, instructions included,
    // and the folder's rules end the turn's own message once.
    var history: std.ArrayList(HistoryTurn) = .empty;
    defer history.deinit(alloc);
    try history.append(alloc, first_hooks.history_turns.items[0]);
    const second_image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, second_image);
    var second_images = [_]types.ImageAttachment{second_image};
    var second_gateway = FakeGateway.init(alloc, &completions);
    defer second_gateway.deinit();
    var second_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer second_hooks.deinit();
    second_hooks.capability_overrides = &capability_overrides;
    second_hooks.context_enabled = true;
    second_hooks.context_registry = registry;
    second_hooks.image_folder_rules = true;
    var second = fixture.job();
    second.model = @constCast("native/test-vision");
    second.prompt = @constCast("Describe the image.");
    second.history = history.items;
    second.images = &second_images;
    second.authorized_image_catalog = &second_images;
    try runFakePrompt(&second_gateway, &second_hooks, fixture.config(), second);
    try std.testing.expectEqual(@as(usize, 1), second_gateway.request_bodies.items.len);
    try expectPromptStartsWith(alloc, first_gateway.request_bodies.items[0], second_gateway.request_bodies.items[0]);
    try expectGatewayPromptFinalUserText(&second_gateway, 0, "Describe the image.\n\n" ++ block);
    try std.testing.expectEqual(@as(usize, 1), countNeedle(second_gateway.request_bodies.items[0], "IMAGE_FOLDER_RULE"));
    try expectBodyNotContains(&second_gateway, 0, image_path);
    // The saved turn keeps the note at its start, with the file it delivered.
    const saved = second_hooks.history_turns.items[0].assistant.execution;
    try std.testing.expectEqual(@as(usize, 1), saved.context_notes.len);
    try std.testing.expectEqual(@as(usize, 0), saved.context_notes[0].after_tool_step_count);
    try std.testing.expectEqualStrings(block, saved.context_notes[0].text);
    try std.testing.expectEqual(@as(usize, 1), saved.context_notes[0].sources.len);
    try std.testing.expectEqualStrings(rules_path, saved.context_notes[0].sources[0].path);
    try std.testing.expect(saved.context_notes[0].sources[0].stamp != 0);

    // Turn 3 attaches another image from the same folder. The rules stay in
    // turn 2's message, which comes back as it was, and this turn's message
    // ends with a reminder line instead of a second copy.
    try history.append(alloc, second_hooks.history_turns.items[0]);
    const third_image = try testCapturedImage(alloc, &tmp, image_path, 2);
    defer types.freeImageAttachment(alloc, third_image);
    var third_images = [_]types.ImageAttachment{third_image};
    var third_gateway = FakeGateway.init(alloc, &completions);
    defer third_gateway.deinit();
    var third_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer third_hooks.deinit();
    third_hooks.capability_overrides = &capability_overrides;
    third_hooks.context_enabled = true;
    third_hooks.context_registry = registry;
    third_hooks.image_folder_rules = true;
    var third = fixture.job();
    third.model = @constCast("native/test-vision");
    third.prompt = @constCast("And this one?");
    third.history = history.items;
    third.images = &third_images;
    third.authorized_image_catalog = &third_images;
    try runFakePrompt(&third_gateway, &third_hooks, fixture.config(), third);
    try expectPromptStartsWith(alloc, second_gateway.request_bodies.items[0], third_gateway.request_bodies.items[0]);
    try expectGatewayPromptFinalUserText(&third_gateway, 0, "And this one?\n\n" ++ reminder);
    try std.testing.expectEqual(@as(usize, 1), countNeedle(third_gateway.request_bodies.items[0], "IMAGE_FOLDER_RULE"));
    try std.testing.expectEqual(@as(usize, 1), third_hooks.history_turns.items[0].assistant.execution.context_notes.len);
    try std.testing.expectEqual(@as(usize, 0), third_hooks.history_turns.items[0].assistant.execution.context_notes[0].sources.len);

    // A host whose images carry no workspace path sends no such note.
    var plain_gateway = FakeGateway.init(alloc, &completions);
    defer plain_gateway.deinit();
    var plain_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer plain_hooks.deinit();
    plain_hooks.capability_overrides = &capability_overrides;
    plain_hooks.context_enabled = true;
    plain_hooks.context_registry = registry;
    const plain_image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, plain_image);
    var plain_images = [_]types.ImageAttachment{plain_image};
    var plain = fixture.job();
    plain.model = @constCast("native/test-vision");
    plain.prompt = @constCast("Describe the image.");
    plain.images = &plain_images;
    plain.authorized_image_catalog = &plain_images;
    try runFakePrompt(&plain_gateway, &plain_hooks, fixture.config(), plain);
    try expectBodyNotContains(&plain_gateway, 0, "IMAGE_FOLDER_RULE");
    try std.testing.expectEqual(@as(usize, 0), plain_hooks.history_turns.items[0].assistant.execution.context_notes.len);
}

test "files attached by path bring their folders' rules as a note on the turn's message and leave the instructions alone (D93)" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace/docs");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/docs/AGENTS.md", .data = "ATTACHED_FOLDER_RULE" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/docs/a.txt", .data = "a" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/docs/b.txt", .data = "b" });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const a_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace/docs/a.txt");
    defer alloc.free(a_path);
    const b_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace/docs/b.txt");
    defer alloc.free(b_path);
    const rules_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "docs", "AGENTS.md" });
    defer alloc.free(rules_path);
    const block = "<scoped-rules from=\"docs/AGENTS.md\" scope=\"docs\">\nATTACHED_FOLDER_RULE\n</scoped-rules>\n" ++ builtin_context.repository_rules_note;
    const omitted = "<project-rules-omitted from=\"https://example.test/doc.md\" reason=\"unsafe target\" />";
    const reminder = "<scoped-rules-reminder from=\"docs/AGENTS.md\" scope=\"docs\">" ++
        "The rules fx added earlier for this folder still apply.</scoped-rules-reminder>";
    const registry = context_contract.Registry{ .default_provider = builtin_context.provider };
    const completions = [_]FakeCompletion{.{ .content = "Answer" }};
    var fixture = PromptFixture{ .workspace_root = workspace };

    // Turn 1 attaches nothing.
    var first_gateway = FakeGateway.init(alloc, &completions);
    defer first_gateway.deinit();
    var first_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer first_hooks.deinit();
    first_hooks.context_enabled = true;
    first_hooks.context_registry = registry;
    var first = fixture.job();
    first.prompt = @constCast("Hello there.");
    try runFakePrompt(&first_gateway, &first_hooks, fixture.config(), first);
    try expectBodyNotContains(&first_gateway, 0, "ATTACHED_FOLDER_RULE");

    // Turn 2 attaches a file from a folder the session has not seen and a
    // source that is no file. The request opens with every message turn 1
    // sent, and the folder's rules and the omission end the turn's message.
    var history: std.ArrayList(HistoryTurn) = .empty;
    defer history.deinit(alloc);
    try history.append(alloc, first_hooks.history_turns.items[0]);
    const second_targets = [_]context_contract.ApplicableTarget{.{ .path = a_path, .kind = .file }};
    const second_omissions = [_]context_contract.ContextOmissionInput{.{ .source = "https://example.test/doc.md", .reason = .unsafe_target }};
    var second_gateway = FakeGateway.init(alloc, &completions);
    defer second_gateway.deinit();
    var second_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer second_hooks.deinit();
    second_hooks.context_enabled = true;
    second_hooks.context_registry = registry;
    var second = fixture.job();
    second.prompt = @constCast("Look at this file.");
    second.history = history.items;
    second.attached_files = .{ .targets = &second_targets, .omissions = &second_omissions };
    try runFakePrompt(&second_gateway, &second_hooks, fixture.config(), second);
    try expectPromptStartsWith(alloc, first_gateway.request_bodies.items[0], second_gateway.request_bodies.items[0]);
    try expectGatewayPromptFinalUserText(&second_gateway, 0, "Look at this file.\n\n" ++ block ++ "\n\n" ++ omitted);
    try std.testing.expectEqual(@as(usize, 1), countNeedle(second_gateway.request_bodies.items[0], "ATTACHED_FOLDER_RULE"));
    // The saved turn keeps the note at its start, with the file it delivered.
    const saved = second_hooks.history_turns.items[0].assistant.execution;
    try std.testing.expectEqual(@as(usize, 1), saved.context_notes.len);
    try std.testing.expectEqual(@as(usize, 0), saved.context_notes[0].after_tool_step_count);
    try std.testing.expectEqual(@as(usize, 1), saved.context_notes[0].sources.len);
    try std.testing.expectEqualStrings(rules_path, saved.context_notes[0].sources[0].path);
    try std.testing.expect(saved.context_notes[0].sources[0].stamp != 0);

    // Turn 3 attaches another file from the same folder: turn 2's message
    // comes back as it was and this one ends with the reminder line.
    try history.append(alloc, second_hooks.history_turns.items[0]);
    const third_targets = [_]context_contract.ApplicableTarget{.{ .path = b_path, .kind = .file }};
    var third_gateway = FakeGateway.init(alloc, &completions);
    defer third_gateway.deinit();
    var third_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer third_hooks.deinit();
    third_hooks.context_enabled = true;
    third_hooks.context_registry = registry;
    var third = fixture.job();
    third.prompt = @constCast("And this one?");
    third.history = history.items;
    third.attached_files = .{ .targets = &third_targets };
    try runFakePrompt(&third_gateway, &third_hooks, fixture.config(), third);
    try expectPromptStartsWith(alloc, second_gateway.request_bodies.items[0], third_gateway.request_bodies.items[0]);
    try expectGatewayPromptFinalUserText(&third_gateway, 0, "And this one?\n\n" ++ reminder);
    try std.testing.expectEqual(@as(usize, 1), countNeedle(third_gateway.request_bodies.items[0], "ATTACHED_FOLDER_RULE"));

    // A turn that carries no attached files sends no such note, and the
    // images stay out of it unless the host says they are workspace files.
    var plain_gateway = FakeGateway.init(alloc, &completions);
    defer plain_gateway.deinit();
    var plain_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer plain_hooks.deinit();
    plain_hooks.context_enabled = true;
    plain_hooks.context_registry = registry;
    var plain = fixture.job();
    plain.prompt = @constCast("Nothing attached.");
    try runFakePrompt(&plain_gateway, &plain_hooks, fixture.config(), plain);
    try expectBodyNotContains(&plain_gateway, 0, "ATTACHED_FOLDER_RULE");
    try std.testing.expectEqual(@as(usize, 0), plain_hooks.history_turns.items[0].assistant.execution.context_notes.len);

    // A host that registers no project instructions, as the libfx cores do,
    // gets no note for the same attachments.
    var empty_gateway = FakeGateway.init(alloc, &completions);
    defer empty_gateway.deinit();
    var empty_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer empty_hooks.deinit();
    empty_hooks.context_enabled = true;
    empty_hooks.context_registry = .{ .default_provider = context_contract.empty_provider };
    var empty = fixture.job();
    empty.prompt = @constCast("Look at this file.");
    empty.attached_files = .{ .targets = &second_targets, .omissions = &second_omissions };
    try runFakePrompt(&empty_gateway, &empty_hooks, fixture.config(), empty);
    try expectBodyNotContains(&empty_gateway, 0, "ATTACHED_FOLDER_RULE");
    try expectBodyNotContains(&empty_gateway, 0, "project-rules-omitted");
    try std.testing.expectEqual(@as(usize, 0), empty_hooks.history_turns.items[0].assistant.execution.context_notes.len);
}

test "processQueuedPrompt recovers when a model rejects post-Vision assistant prefill" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};

    const calls = [_]ToolCall{toolCall(
        "call_vision_prefill_recovery",
        "vision",
        "{\"image_ids\":[1],\"focus\":\"describe the image\"}",
    )};
    const prefill_rejection =
        "{\"error\":{\"message\":\"AI_APICallError: This model does not support " ++
        "assistant message prefill. The conversation must end with a user message.\"}}";
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"FX logo\",\"visible_text\":[],\"details\":[]}] }" },
        .{ .status = .bad_request, .err_body = prefill_rejection },
        .{ .content = "Recovered final answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("anthropic/claude-fable-5");
    job.prompt = @constCast("Describe the attached image.");
    job.images = &images;
    job.authorized_image_catalog = &images;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 4), gateway.request_bodies.items.len);
    try expectGatewayPromptTextCount(&gateway, 2, "FX logo", 1);
    try expectGatewayPromptTailText(&gateway, 2, .tool, "FX logo");
    try expectGatewayPromptTailText(
        &gateway,
        3,
        .user,
        "Continue from the preceding tool result.",
    );
    try std.testing.expectEqual(@as(?std.http.Status, null), hooks.http_status);
    try std.testing.expectEqualStrings("Recovered final answer", hooks.finish_assistant_text.?);
}

test "fake gateway rejects assistant prefill and unexpected tail continuations" {
    const alloc = std.testing.allocator;
    const check = test_support.expectReplyablePromptTail;
    try check(alloc, "{\"prompt\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"go\"}]}]}", false);
    try check(alloc, "{\"prompt\":[{\"role\":\"user\",\"content\":[]},{\"role\":\"tool\",\"content\":[]}]}", false);
    try std.testing.expectError(
        error.TestAssistantPrefillRequest,
        check(alloc, "{\"prompt\":[{\"role\":\"user\",\"content\":[]},{\"role\":\"assistant\",\"content\":[]}]}", true),
    );
    const continued = try alloc.print(
        "{{\"prompt\":[{{\"role\":\"assistant\",\"content\":[]}},{{\"role\":\"user\",\"content\":[{{\"type\":\"text\",\"text\":\"{s}\"}}]}}]}}",
        .{runtime_orchestrator.assistant_tail_continuation_prompt},
    );
    defer alloc.free(continued);
    try std.testing.expectError(error.TestAssistantTailContinued, check(alloc, continued, false));
    try check(alloc, continued, true);
}

fn expectMalformedArgumentFeedback(
    gateway: *const FakeGateway,
    index: usize,
    failure: []const u8,
    received_bytes: usize,
) !void {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, gateway.request_bodies.items[index], .{});
    defer parsed.deinit();
    const prompt = parsed.value.object.get("prompt").?.array.items;
    const tail = prompt[prompt.len - 1].object;
    try std.testing.expectEqualStrings("tool", tail.get("role").?.string);
    const result = tail.get("content").?.array.items[0].object;
    try std.testing.expectEqualStrings("error-text", result.get("output").?.object.get("type").?.string);
    var feedback = try std.json.parseFromSlice(std.json.Value, alloc, result.get("output").?.object.get("value").?.string, .{});
    defer feedback.deinit();
    const details = feedback.value.object.get("error").?.object.get("details").?.object;
    try std.testing.expectEqualStrings(failure, details.get("failure").?.string);
    try std.testing.expectEqual(@as(i64, @intCast(received_bytes)), details.get("received_bytes").?.integer);
}

test "processQueuedPrompt returns diagnosed feedback so the model can correct malformed arguments" {
    const alloc = std.testing.allocator;
    const malformed = [_]ToolCall{toolCall("call_cut", "read_file", "{\"path\":\"a")};
    const corrected = [_]ToolCall{toolCall("call_fixed", "read_file", "{\"path\":\"a\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &malformed },
        .{ .tool_calls = &corrected },
        .{ .content = "Read after correcting the call" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try expectMalformedArgumentFeedback(&gateway, 1, "truncated", malformed[0].arguments_json.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqualStrings("read_file", hooks.executed_names.items[0]);
    try std.testing.expectEqualStrings("Read after correcting the call", hooks.finish_assistant_text.?);
}

test "processQueuedPrompt recovers when a model rejects assistant prefill after a malformed tool call" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_bad_prefill", "read_file", "{\"path\":\"a\",}")};
    const prefill_rejection =
        "{\"error\":{\"message\":\"AI_APICallError: This model does not support " ++
        "assistant message prefill. The conversation must end with a user message.\"}}";
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .status = .bad_request, .err_body = prefill_rejection },
        .{ .content = "Recovered after malformed call" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try expectMalformedArgumentFeedback(&gateway, 1, "syntax_error", calls[0].arguments_json.len);
    try expectGatewayPromptTailText(
        &gateway,
        2,
        .user,
        "Continue from the preceding tool result.",
    );
    try std.testing.expectEqual(@as(?std.http.Status, null), hooks.http_status);
    try std.testing.expectEqualStrings("Recovered after malformed call", hooks.finish_assistant_text.?);
}

test "text-only Vision keeps later permission restriction trusted across model steps" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};

    const vision_calls = [_]ToolCall{toolCall(
        "call_vision",
        "vision",
        "{\"image_ids\":[1],\"focus\":\"describe the image\"}",
    )};
    const restricted_calls = [_]ToolCall{toolCall(
        "call_restricted_write",
        "write_file",
        "{\"path\":\"blocked.txt\",\"content\":\"must not execute\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &vision_calls },
        .{ .content = "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"FX logo\",\"visible_text\":[],\"details\":[]}]}" },
        .{ .tool_calls = &restricted_calls },
        .{ .content = "Final without mutation" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = &.{ builtin_tools.vision, builtin_tools.write_file } };
    hooks.permission_decisions = &.{ .once, .permission_required };
    hooks.permission_feedback = &.{ "Do not modify any more files.", "" };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.prompt = @constCast("Make the requested changes.");
    job.images = &images;
    job.authorized_image_catalog = &images;
    job.permission_mode = .auto;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 4), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 2), hooks.permission_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqualStrings("vision", hooks.executed_names.items[0]);
    try std.testing.expectEqual(@as(usize, 0), hooks.permission_review_feedback_counts.items[1]);
    try std.testing.expect(std.mem.find(
        u8,
        hooks.permission_user_intent_contexts.items[1],
        "Do not modify any more files.",
    ) == null);
    try std.testing.expectEqual(@as(usize, 1), countNeedle(
        gateway.request_bodies.items[0],
        "<available_images>",
    ));
    try std.testing.expectEqual(@as(usize, 1), countNeedle(
        gateway.request_bodies.items[2],
        "<available_images>",
    ));
    try std.testing.expectEqual(@as(usize, 1), countNeedle(
        gateway.request_bodies.items[3],
        "<available_images>",
    ));
    try std.testing.expectEqual(@as(usize, 0), countNeedle(
        gateway.request_bodies.items[1],
        "<available_images>",
    ));
    const persisted = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results[0];
    try std.testing.expectEqual(@as(usize, 1), persisted.permission_feedback.len);
    try std.testing.expectEqualStrings(
        "Do not modify any more files.",
        persisted.permission_feedback[0],
    );
}

test "processQueuedPrompt settles mixed local results and recovers after one Vision attempt" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    var images = [_]types.ImageAttachment{
        try testCapturedImage(alloc, &tmp, image_path, 1),
        try testCapturedImage(alloc, &tmp, image_path, 2),
    };
    defer freeImageSlice(alloc, &images);
    {
        var corrupt = try std.Io.Dir.createFileAbsolute(
            std.testing.io,
            images[0].snapshot_path.?,
            .{ .truncate = true },
        );
        defer corrupt.close(std.testing.io);
        try corrupt.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\ncorrupt");
    }

    const calls = [_]ToolCall{toolCall(
        "call_vision_partial_local",
        "vision",
        "{\"image_ids\":[1,2],\"focus\":\"inspect both\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "{\"images\":[{\"image_id\":2,\"status\":\"ok\",\"summary\":\"healthy sibling\",\"visible_text\":[],\"details\":[]}]}" },
        .{ .content = "Final partial answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.images = &images;
    job.authorized_image_catalog = &images;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), countNeedle(gateway.request_bodies.items[1], "\"type\":\"file\""));
    try expectBodyContainsInOrder(
        &gateway,
        2,
        &.{ "image_id", "image_unavailable", "image_id", "healthy sibling" },
    );
    try expectBodyNotContains(&gateway, 2, "\"toolChoice\":{\"type\":\"required\"}");
    try std.testing.expectEqualStrings("Final partial answer", hooks.finish_assistant_text.?);
}

test "processQueuedPrompt delivers dense under-budget Vision evidence unchanged" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    var images = [_]types.ImageAttachment{
        try testCapturedImage(alloc, &tmp, image_path, 1),
        try testCapturedImage(alloc, &tmp, image_path, 2),
    };
    defer freeImageSlice(alloc, &images);

    const calls = [_]ToolCall{toolCall(
        "call_vision_dense_evidence",
        "vision",
        "{\"image_ids\":[1,2],\"focus\":\"inspect dense evidence\"}",
    )};
    const provider_result = try denseVisionProviderResult(alloc);
    defer alloc.free(provider_result);
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = provider_result },
        .{ .content = "Final dense-evidence answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.images = &images;
    job.authorized_image_catalog = &images;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 1), countVisionProviderCalls(&gateway));
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    const persisted = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results[0];
    try std.testing.expectEqual(types.PersistedToolStatus.success, persisted.status);
    try std.testing.expectEqual(@as(usize, 40), std.mem.count(u8, persisted.output, "visible item "));
    try std.testing.expect(std.mem.find(u8, persisted.output, text_utils.repeat("x", 5000)) != null);
    try expectGatewayToolResultOutput(&gateway, 2, "call_vision_dense_evidence", persisted.output);
    try expectBodyNotContains(&gateway, 2, image_path);
}

test "processQueuedPrompt preserves a provider omission as mixed success" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    var images = [_]types.ImageAttachment{
        try testCapturedImage(alloc, &tmp, image_path, 1),
        try testCapturedImage(alloc, &tmp, image_path, 2),
    };
    defer freeImageSlice(alloc, &images);

    const calls = [_]ToolCall{toolCall(
        "call_vision_provider_omission",
        "vision",
        "{\"image_ids\":[1,2],\"focus\":\"inspect both\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"retained evidence\",\"visible_text\":[],\"details\":[]}] }" },
        .{ .content = "Final omission answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.images = &images;
    job.authorized_image_catalog = &images;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 1), countVisionProviderCalls(&gateway));
    const persisted = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results[0];
    try std.testing.expectEqual(types.PersistedToolStatus.success, persisted.status);
    try std.testing.expect(std.mem.find(u8, persisted.output, "retained evidence") != null);
    try std.testing.expect(std.mem.find(u8, persisted.output, "missing_provider_record") != null);
    try expectGatewayToolResultOutput(&gateway, 2, "call_vision_provider_omission", persisted.output);
    try expectBodyNotContains(&gateway, 2, "\"toolChoice\":{\"type\":\"required\"}");
}

fn deleteLocallyFilteredSnapshots(images: []const types.ImageAttachment) !void {
    for (images) |image| {
        try std.Io.Dir.deleteFileAbsolute(std.testing.io, image.snapshot_path.?);
    }
}

test "processQueuedPrompt serializes retained bytes after locally filtered paths are replaced" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    var images = [_]types.ImageAttachment{
        try testCapturedImage(alloc, &tmp, image_path, 1),
        try testCapturedImage(alloc, &tmp, image_path, 2),
    };
    defer freeImageSlice(alloc, &images);

    const calls = [_]ToolCall{toolCall(
        "call_vision_retained_bytes",
        "vision",
        "{\"image_ids\":[1,2],\"focus\":\"inspect both\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"first retained\",\"visible_text\":[],\"details\":[]},{\"image_id\":2,\"status\":\"ok\",\"summary\":\"second retained\",\"visible_text\":[],\"details\":[]}]}" },
        .{ .content = "Final retained-byte answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.images = &images;
    job.authorized_image_catalog = &images;

    vision_executor.TestHooks.after_local_filter = deleteLocallyFilteredSnapshots;
    defer vision_executor.TestHooks.after_local_filter = null;
    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try std.testing.expectEqual(
        @as(usize, 2),
        countNeedle(gateway.request_bodies.items[1], "\"type\":\"file\""),
    );
    try expectBodyContainsInOrder(
        &gateway,
        2,
        &.{ "first retained", "second retained" },
    );
}

test "required Vision rejects non-Vision before effects and stays required until Vision settles" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};

    const wrapped_terminal_arguments =
        "{\"request\":{\"action\":\"run\",\"command\":\"printf must-not-run\"}}";
    const blocked_calls = [_]ToolCall{toolCall(
        "call_terminal_while_vision_required",
        "shell",
        wrapped_terminal_arguments,
    )};
    const vision_calls = [_]ToolCall{toolCall(
        "call_required_vision",
        "vision",
        "{\"image_ids\":[1],\"focus\":\"inspect\"}",
    )};
    const ordinary_calls = [_]ToolCall{toolCall(
        "call_read_after_vision",
        "read_file",
        "{\"path\":\"after-vision.txt\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &blocked_calls, .streamed_tool_starts = &blocked_calls },
        .{ .tool_calls = &vision_calls },
        .{
            .content = "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"required evidence\",\"visible_text\":[],\"details\":[]}]}",
        },
        .{ .tool_calls = &ordinary_calls },
        .{ .content = "Final after ordinary read" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = vision_read_and_terminal_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{
        .alloc = alloc,
        .session_id = "session-vision-123",
    };
    defer vision_runtime.deinit();
    var executor = VisionAndReadExecutor{ .vision = vision_runtime.delegate() };
    hooks.execute_delegate = executor.delegate();
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var pre_tool = test_support.PreToolUseTestHandler{
        .alloc = alloc,
        .action = .continue_,
    };
    defer pre_tool.deinit();
    const lifecycle_view = try test_support.registerPreToolUseTestHandler(
        &lifecycle_runtime,
        &pre_tool,
    );
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.images = &images;
    job.authorized_image_catalog = &images;
    job.permission_mode = .ask;

    var config = fixture.config();
    config.advertised_tool_names = &terminal_advertised_names;
    config.advertised_functions = &terminal_advertised_functions;
    var lifecycle = test_support.testLifecycleContext(
        lifecycle_view,
        alloc,
        config.workspace_root,
    );
    lifecycle.scope.session_id = "session-vision-123";
    try test_support.runFakePromptWithLifecycle(
        &gateway,
        &hooks,
        config,
        job,
        lifecycle,
    );

    try std.testing.expectEqual(@as(usize, 5), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 5), gateway.request_session_ids.items.len);
    for (gateway.request_session_ids.items) |session_id| {
        try std.testing.expectEqualStrings("session-vision-123", session_id.?);
    }
    try expectBodyContains(&gateway, 0, "\"toolChoice\":{\"type\":\"required\"}");
    try expectBodyContains(&gateway, 1, "\"toolChoice\":{\"type\":\"required\"}");
    try expectBodyContains(&gateway, 1, "call_terminal_while_vision_required");
    try expectBodyContains(&gateway, 1, "Only Vision can be called while attached images are pending.");
    try expectBodyNotContains(&gateway, 3, "\"toolChoice\":{\"type\":\"required\"}");
    try expectBodyContains(&gateway, 2, "\"type\":\"file\"");
    try expectBodyContains(&gateway, 4, "ordinary read contents");

    try std.testing.expectEqual(@as(usize, 2), pre_tool.calls);
    try std.testing.expectEqualStrings(
        "{\"image_ids\":[1],\"focus\":\"inspect\"}",
        pre_tool.seen_arguments.items[0],
    );
    try std.testing.expectEqualStrings(
        "{\"path\":\"after-vision.txt\"}",
        pre_tool.seen_arguments.items[1],
    );
    try std.testing.expectEqual(@as(usize, 2), hooks.permission_names.items.len);
    try std.testing.expectEqualStrings("vision", hooks.permission_names.items[0]);
    try std.testing.expectEqualStrings("read_file", hooks.permission_names.items[1]);
    try std.testing.expectEqual(@as(usize, 2), hooks.executed_call_ids.items.len);
    try std.testing.expectEqualStrings("call_required_vision", hooks.executed_call_ids.items[0]);
    try std.testing.expectEqualStrings("call_read_after_vision", hooks.executed_call_ids.items[1]);
    try expectNoLifecycleForCall(
        hooks.lifecycle_events.items,
        "call_terminal_while_vision_required",
    );
    try std.testing.expectEqual(@as(usize, 1), hooks.rejected_names.items.len);
    try std.testing.expectEqualStrings("shell", hooks.rejected_names.items[0]);
    try std.testing.expectEqual(@as(usize, 1), vision_runtime.execution_count);
    var persisted_arguments: ?[]const u8 = null;
    for (hooks.history_turns.items) |turn| {
        const assistant = switch (turn) {
            .assistant => |value| value,
            else => continue,
        };
        for (assistant.execution.tool_steps) |step| {
            for (step.tool_calls) |call| {
                if (std.mem.eql(u8, call.id, "call_terminal_while_vision_required")) {
                    persisted_arguments = call.arguments_json;
                }
            }
        }
    }
    try std.testing.expectEqualStrings(
        wrapped_terminal_arguments,
        persisted_arguments orelse return error.TestExpectedEqual,
    );
    try std.testing.expectEqualStrings("Final after ordinary read", hooks.finish_assistant_text.?);
}

test "required Vision mixed response executes Vision and rejects non-Vision sibling" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};

    const mixed_calls = [_]ToolCall{
        toolCall(
            "call_mixed_vision",
            "vision",
            "{\"image_ids\":[1],\"focus\":\"inspect\"}",
        ),
        toolCall(
            "call_mixed_read_blocked",
            "read_file",
            "{\"path\":\"must-not-read-mixed.txt\"}",
        ),
    };
    const ordinary_calls = [_]ToolCall{toolCall(
        "call_mixed_read_after",
        "read_file",
        "{\"path\":\"after-mixed-vision.txt\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &mixed_calls, .streamed_tool_starts = &mixed_calls },
        .{
            .content = "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"mixed evidence\",\"visible_text\":[],\"details\":[]}]}",
        },
        .{ .tool_calls = &ordinary_calls },
        .{ .content = "Final mixed answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = vision_and_read_file_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    var executor = VisionAndReadExecutor{ .vision = vision_runtime.delegate() };
    hooks.execute_delegate = executor.delegate();
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var pre_tool = test_support.PreToolUseTestHandler{
        .alloc = alloc,
        .action = .continue_,
    };
    defer pre_tool.deinit();
    const lifecycle_view = try test_support.registerPreToolUseTestHandler(
        &lifecycle_runtime,
        &pre_tool,
    );
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.images = &images;
    job.authorized_image_catalog = &images;
    job.permission_mode = .auto;

    const config = fixture.config();
    try test_support.runFakePromptWithLifecycle(
        &gateway,
        &hooks,
        config,
        job,
        test_support.testLifecycleContext(lifecycle_view, alloc, config.workspace_root),
    );

    try std.testing.expectEqual(@as(usize, 4), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 0, "\"toolChoice\":{\"type\":\"required\"}");
    try expectBodyContains(&gateway, 2, "mixed evidence");
    try expectBodyContains(&gateway, 2, "Only Vision can be called while attached images are pending.");
    try expectBodyNotContains(&gateway, 2, "\"toolChoice\":{\"type\":\"required\"}");
    try expectBodyContains(&gateway, 3, "ordinary read contents");
    try std.testing.expectEqual(@as(usize, 2), hooks.executed_call_ids.items.len);
    try std.testing.expectEqualStrings("call_mixed_vision", hooks.executed_call_ids.items[0]);
    try std.testing.expectEqualStrings("call_mixed_read_after", hooks.executed_call_ids.items[1]);
    try expectNoLifecycleForCall(hooks.lifecycle_events.items, "call_mixed_read_blocked");
    try std.testing.expectEqual(@as(usize, 2), pre_tool.calls);
    try std.testing.expectEqual(@as(usize, 1), hooks.rejected_names.items.len);
    try std.testing.expectEqualStrings("read_file", hooks.rejected_names.items[0]);
    try std.testing.expectEqual(@as(usize, 1), vision_runtime.execution_count);
    try std.testing.expectEqualStrings("Final mixed answer", hooks.finish_assistant_text.?);
}

test "processQueuedPrompt batches twenty text-only images through Vision as 8 8 4" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    var images: [20]types.ImageAttachment = undefined;
    var initialized_images: usize = 0;
    defer freeImageSlice(alloc, images[0..initialized_images]);
    var image_ids: [20]usize = undefined;
    for (&images, &image_ids, 0..) |*image, *image_id, index| {
        const id = index + 1;
        image.* = try testCapturedImage(alloc, &tmp, image_path, id);
        initialized_images += 1;
        image_id.* = id;
    }
    const arguments = try visionArgumentsForIds(alloc, &image_ids);
    defer alloc.free(arguments);
    const first_batch = try visionProviderResultForIds(alloc, image_ids[0..8]);
    defer alloc.free(first_batch);
    const second_batch = try visionProviderResultForIds(alloc, image_ids[8..16]);
    defer alloc.free(second_batch);
    const third_batch = try visionProviderResultForIds(alloc, image_ids[16..20]);
    defer alloc.free(third_batch);
    const calls = [_]ToolCall{toolCall("call_vision_twenty", "vision", arguments)};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = first_batch },
        .{ .content = second_batch },
        .{ .content = third_batch },
        .{ .content = "Final twenty-image answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.prompt = @constCast("Inspect all attached images.");
    job.images = &images;
    job.authorized_image_catalog = &images;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 5), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 8), countNeedle(gateway.request_bodies.items[1], "\"type\":\"file\""));
    try std.testing.expectEqual(@as(usize, 8), countNeedle(gateway.request_bodies.items[2], "\"type\":\"file\""));
    try std.testing.expectEqual(@as(usize, 4), countNeedle(gateway.request_bodies.items[3], "\"type\":\"file\""));
    try expectBodyContains(&gateway, 0, "[Image #1]");
    try expectBodyContains(&gateway, 0, "[Image #20]");
    try expectBodyNotContains(&gateway, 0, image_path);
    try expectBodyContains(&gateway, 4, "image 20");
    try expectBodyNotContains(&gateway, 4, image_path);
}

test "processQueuedPrompt keeps corrupt twenty-image members inside their original batches" {
    const alloc = std.testing.allocator;
    const corrupt_indexes = [_]usize{ 0, 8, 16 };
    const expected_counts = [_][3]usize{
        .{ 7, 8, 4 },
        .{ 8, 7, 4 },
        .{ 8, 8, 3 },
    };

    for (corrupt_indexes, expected_counts) |corrupt_index, expected| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const image_path = try writeTestImagePath(alloc, &tmp);
        defer alloc.free(image_path);
        var images: [20]types.ImageAttachment = undefined;
        var initialized_images: usize = 0;
        defer freeImageSlice(alloc, images[0..initialized_images]);
        var image_ids: [20]usize = undefined;
        for (&images, &image_ids, 0..) |*image, *image_id, index| {
            const id = index + 1;
            image.* = try testCapturedImage(alloc, &tmp, image_path, id);
            initialized_images += 1;
            image_id.* = id;
        }
        {
            var corrupt = try std.Io.Dir.createFileAbsolute(
                std.testing.io,
                images[corrupt_index].snapshot_path.?,
                .{ .truncate = true },
            );
            defer corrupt.close(std.testing.io);
            try corrupt.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\ncorrupt");
        }

        const arguments = try visionArgumentsForIds(alloc, &image_ids);
        defer alloc.free(arguments);
        var first_ids: [8]usize = undefined;
        var first_len: usize = 0;
        var second_ids: [8]usize = undefined;
        var second_len: usize = 0;
        var third_ids: [4]usize = undefined;
        var third_len: usize = 0;
        for (image_ids, 0..) |image_id, index| {
            if (index == corrupt_index) continue;
            if (index < 8) {
                first_ids[first_len] = image_id;
                first_len += 1;
            } else if (index < 16) {
                second_ids[second_len] = image_id;
                second_len += 1;
            } else {
                third_ids[third_len] = image_id;
                third_len += 1;
            }
        }
        const first_batch = try visionProviderResultForIds(alloc, first_ids[0..first_len]);
        defer alloc.free(first_batch);
        const second_batch = try visionProviderResultForIds(alloc, second_ids[0..second_len]);
        defer alloc.free(second_batch);
        const third_batch = try visionProviderResultForIds(alloc, third_ids[0..third_len]);
        defer alloc.free(third_batch);
        const calls = [_]ToolCall{toolCall("call_vision_twenty_partial", "vision", arguments)};
        const completions = [_]FakeCompletion{
            .{ .tool_calls = &calls },
            .{ .content = first_batch },
            .{ .content = second_batch },
            .{ .content = third_batch },
            .{ .content = "Final partial twenty-image answer" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
        defer hooks.deinit();
        var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
        defer vision_runtime.deinit();
        hooks.execute_delegate = vision_runtime.delegate();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.model = @constCast("zai/glm-5.2");
        job.images = &images;
        job.authorized_image_catalog = &images;

        try runFakePrompt(&gateway, &hooks, fixture.config(), job);
        try std.testing.expectEqual(@as(usize, 5), gateway.request_bodies.items.len);
        try std.testing.expectEqual(expected[0], countNeedle(gateway.request_bodies.items[1], "\"type\":\"file\""));
        try std.testing.expectEqual(expected[1], countNeedle(gateway.request_bodies.items[2], "\"type\":\"file\""));
        try std.testing.expectEqual(expected[2], countNeedle(gateway.request_bodies.items[3], "\"type\":\"file\""));
        var invalid_marker: [32]u8 = undefined;
        const marker = try std.mem.print(
            &invalid_marker,
            "image_id={d}",
            .{corrupt_index + 1},
        );
        try expectBodyNotContains(&gateway, 1 + corrupt_index / 8, marker);
        try expectBodyContainsInOrder(
            &gateway,
            4,
            &.{ "image_id", "image_unavailable", "image 20" },
        );
        try expectBodyNotContains(&gateway, 4, "\"toolChoice\":{\"type\":\"required\"}");
        try std.testing.expectEqualStrings(
            "Final partial twenty-image answer",
            hooks.finish_assistant_text.?,
        );
    }
}

test "processQueuedPrompt filters one missing image from an eight-image batch" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    var images: [8]types.ImageAttachment = undefined;
    var initialized_images: usize = 0;
    defer freeImageSlice(alloc, images[0..initialized_images]);
    var image_ids: [8]usize = undefined;
    for (&images, &image_ids, 0..) |*image, *image_id, index| {
        image.* = try testCapturedImage(alloc, &tmp, image_path, index + 1);
        initialized_images += 1;
        image_id.* = index + 1;
    }
    try std.Io.Dir.deleteFileAbsolute(std.testing.io, images[0].snapshot_path.?);
    const arguments = try visionArgumentsForIds(alloc, &image_ids);
    defer alloc.free(arguments);
    const provider = try visionProviderResultForIds(alloc, image_ids[1..]);
    defer alloc.free(provider);
    const calls = [_]ToolCall{toolCall("call_vision_missing", "vision", arguments)};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = provider },
        .{ .content = "Final missing-image answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.images = &images;
    job.authorized_image_catalog = &images;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);
    try std.testing.expectEqual(@as(usize, 7), countNeedle(gateway.request_bodies.items[1], "\"type\":\"file\""));
    try expectBodyContainsInOrder(
        &gateway,
        2,
        &.{ "image_id", "image_unavailable", "image 8" },
    );
    try expectBodyNotContains(&gateway, 2, "\"toolChoice\":{\"type\":\"required\"}");
    try std.testing.expectEqualStrings("Final missing-image answer", hooks.finish_assistant_text.?);
}

test "processQueuedPrompt skips an entirely invalid local Vision batch" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    var images: [8]types.ImageAttachment = undefined;
    var initialized_images: usize = 0;
    defer freeImageSlice(alloc, images[0..initialized_images]);
    var image_ids: [8]usize = undefined;
    for (&images, &image_ids, 0..) |*image, *image_id, index| {
        image.* = try testCapturedImage(alloc, &tmp, image_path, index + 1);
        initialized_images += 1;
        image_id.* = index + 1;
        try std.Io.Dir.deleteFileAbsolute(std.testing.io, image.snapshot_path.?);
    }
    const arguments = try visionArgumentsForIds(alloc, &image_ids);
    defer alloc.free(arguments);
    const calls = [_]ToolCall{toolCall("call_vision_invalid_batch", "vision", arguments)};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "Final invalid-batch answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.images = &images;
    job.authorized_image_catalog = &images;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[0]);
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[1]);
    try std.testing.expectEqual(@as(usize, 8), countNeedle(gateway.request_bodies.items[1], "image_unavailable"));
    try expectBodyNotContains(&gateway, 1, "\"toolChoice\":{\"type\":\"required\"}");
    try std.testing.expectEqualStrings("Final invalid-batch answer", hooks.finish_assistant_text.?);
}

test "processQueuedPrompt preserves local failures when the filtered provider batch fails" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    var images = [_]types.ImageAttachment{
        try testCapturedImage(alloc, &tmp, image_path, 1),
        try testCapturedImage(alloc, &tmp, image_path, 2),
    };
    defer freeImageSlice(alloc, &images);
    try std.Io.Dir.deleteFileAbsolute(std.testing.io, images[0].snapshot_path.?);
    const calls = [_]ToolCall{toolCall(
        "call_vision_filtered_outage",
        "vision",
        "{\"image_ids\":[1,2],\"focus\":\"inspect\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .status = .service_unavailable },
        .{ .content = "Final filtered-outage answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    hooks.enable_interactive_notices = true;
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.images = &images;
    job.authorized_image_catalog = &images;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);
    try std.testing.expectEqual(@as(usize, 1), countNeedle(gateway.request_bodies.items[1], "\"type\":\"file\""));
    try expectBodyContainsInOrder(
        &gateway,
        2,
        &.{ "image_unavailable", "vision_unavailable" },
    );
    try std.testing.expectEqual(@as(usize, 0), hooks.interactive_notices.items.len);
    try expectBodyNotContains(&gateway, 2, "\"toolChoice\":{\"type\":\"required\"}");
    try std.testing.expectEqualStrings("Final filtered-outage answer", hooks.finish_assistant_text.?);
}

test "processQueuedPrompt advertises historical Vision access without requiring it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 7);
    defer types.freeImageAttachment(alloc, image);
    var catalog = [_]types.ImageAttachment{image};
    const completions = [_]FakeCompletion{.{ .content = "Historical answer" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.first_call_tool_choice = .none;
    job.model = @constCast("zai/glm-5.2");
    job.prompt = @constCast("Use prior image context if useful.");
    job.authorized_image_catalog = &catalog;

    try runFakePrompt(&gateway, &hooks, config, job);

    try expectBodyContains(&gateway, 0, "\"name\":\"vision\"");
    try expectBodyContains(&gateway, 0, "\"toolChoice\":{\"type\":\"none\"}");
    try expectBodyContains(&gateway, 0, "[Image #7]");
    try expectBodyNotContains(&gateway, 0, "\"type\":\"file\"");
    try expectBodyNotContains(&gateway, 0, image_path);
}

test "processQueuedPrompt preserves configured first choice for first unrestricted request after Vision gate" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};

    const calls = [_]ToolCall{toolCall("call_vision", "vision", "{\"image_ids\":[1],\"focus\":\"inspect\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{
            .content = "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"FX logo\",\"visible_text\":[],\"details\":[]}]}",
        },
        .{ .content = "Final selected-model answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.fast_mode = true;
    job.agent_settings.first_call_tool_choice = .none;
    job.model = @constCast("zai/glm-5.2");
    job.prompt = @constCast("Describe the attached image.");
    job.images = &images;
    job.authorized_image_catalog = &images;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 1), hooks.capability_queries.items.len);
    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[0]);
    try std.testing.expectEqualStrings("google/gemini-2.5-flash", gateway.request_models.items[1]);
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[2]);
    try expectBodyContains(&gateway, 0, "\"toolChoice\":{\"type\":\"required\"}");
    try expectBodyContains(&gateway, 2, "\"toolChoice\":{\"type\":\"none\"}");
    try expectBodyContains(&gateway, 2, "FX logo");
    try expectBodyNotContains(&gateway, 0, image_path);
    try expectBodyNotContains(&gateway, 2, image_path);
    try std.testing.expectEqualStrings("Final selected-model answer", hooks.finish_assistant_text.?);
}

test "processQueuedPrompt keeps unauthorized Vision calls gated" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};
    const unauthorized_calls = [_]ToolCall{toolCall(
        "call_vision_unauthorized",
        "vision",
        "{\"image_ids\":[2],\"focus\":\"inspect\"}",
    )};
    const valid_calls = [_]ToolCall{toolCall(
        "call_vision_valid",
        "vision",
        "{\"image_ids\":[1],\"focus\":\"inspect\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &unauthorized_calls },
        .{ .tool_calls = &valid_calls },
        .{
            .content = "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"valid\",\"visible_text\":[],\"details\":[]}]}",
        },
        .{ .content = "Final" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.images = &images;
    job.authorized_image_catalog = &images;
    job.permission_mode = .auto;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 4), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 0, "\"toolChoice\":{\"type\":\"required\"}");
    try expectBodyContains(&gateway, 1, "\"toolChoice\":{\"type\":\"required\"}");
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[0]);
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[1]);
    try std.testing.expectEqualStrings("google/gemini-2.5-flash", gateway.request_models.items[2]);
    try expectBodyContains(&gateway, 3, "valid");
}

test "processQueuedPrompt rereads historical authorized image through optional Vision" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const history_image = try testCapturedImage(alloc, &tmp, image_path, 7);
    defer types.freeImageAttachment(alloc, history_image);
    var history_images = [_]types.ImageAttachment{history_image};
    var history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{
            .text = @constCast("Previous image prompt."),
            .images = &history_images,
        },
        .assistant = @constCast("Previous answer."),
    } }};

    const calls = [_]ToolCall{toolCall("call_vision_history", "vision", "{\"image_ids\":[7],\"focus\":\"reread historical text\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{
            .content = "{\"images\":[{\"image_id\":7,\"status\":\"ok\",\"summary\":\"historical FX logo\",\"visible_text\":[\"HISTORICAL FX LOGO\"],\"details\":[]}]}",
        },
        .{ .content = "Final selected-model answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.fast_mode = true;
    job.model = @constCast("zai/glm-5.2");
    job.prompt = @constCast("Use the prior image and read a file.");
    job.history = history[0..];
    job.authorized_image_catalog = &history_images;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 1), hooks.capability_queries.items.len);
    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[0]);
    try std.testing.expectEqualStrings("google/gemini-2.5-flash", gateway.request_models.items[1]);
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[2]);
    try expectBodyContains(&gateway, 0, "\"name\":\"vision\"");
    try expectBodyContains(&gateway, 0, "[Image #7]");
    try expectBodyContains(&gateway, 2, "HISTORICAL FX LOGO");
    try expectBodyNotContains(&gateway, 0, "\"type\":\"file\"");
    try expectBodyNotContains(&gateway, 0, image_path);
    try expectBodyNotContains(&gateway, 2, image_path);
    try std.testing.expectEqualStrings("Final selected-model answer", hooks.finish_assistant_text.?);
}

test "processQueuedPrompt sends a text-only turn while a down catalog withholds an earlier image" {
    // The reported session: a screenshot from an earlier turn, then a
    // text-only turn after a restart, while the model catalog is unreachable.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const history_image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, history_image);
    var history_images = [_]types.ImageAttachment{history_image};
    var history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{
            .text = @constCast("Is this redirect right? [Image #1]"),
            .images = &history_images,
        },
        .assistant = @constCast("It is the local callback."),
    } }};
    const completions = [_]FakeCompletion{.{ .content = "Here is the preview." }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.catalog_failure = .gateway_unavailable;
    hooks.default_model_capabilities = .{ .image_input_support = .unknown, .context_window = 1_000_000 };
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.prompt = @constCast("Testing");
    job.history = history[0..];
    job.authorized_image_catalog = &history_images;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try expectBodyNotContains(&gateway, 0, "\"type\":\"file\"");
    try expectBodyNotContains(&gateway, 0, "\"name\":\"vision\"");
    try expectBodyContains(&gateway, 0, "[Image #1 was not sent with this request: fx could not confirm image input support");
    try std.testing.expectEqualStrings("Here is the preview.", hooks.finish_assistant_text.?);
    var notices: usize = 0;
    for (hooks.texts.items) |text| {
        if (std.mem.find(u8, text, "Earlier images aren't reaching the model right now") != null) notices += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), notices);
}

test "processQueuedPrompt keeps required Vision gate cancellation neutral" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};

    const completions = [_]FakeCompletion{.{
        .cancel_before_output = true,
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.fast_mode = true;
    job.model = @constCast("zai/glm-5.2");
    job.prompt = @constCast("Describe the attached image.");
    job.images = &images;
    job.authorized_image_catalog = &images;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expect(fixture.cancel_flag.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[0]);
    try expectBodyContains(&gateway, 0, "\"toolChoice\":{\"type\":\"required\"}");
    try expectBodyNotContains(&gateway, 0, image_path);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.finalization_count);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
}

test "processQueuedPrompt reports exact Vision outage tip and permits normal recovery" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};

    const calls = [_]ToolCall{toolCall("call_vision_outage", "vision", "{\"image_ids\":[1],\"focus\":\"inspect\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .status = .bad_gateway, .err_body = "vision unavailable" },
        .{ .content = "I could not inspect the image." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    hooks.enable_interactive_notices = true;
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.fast_mode = true;
    job.model = @constCast("zai/glm-5.2");
    job.prompt = @constCast("Describe the attached image.");
    job.images = &images;
    job.authorized_image_catalog = &images;

    try runFakePrompt(&gateway, &hooks, config, job);
    try std.testing.expectEqual(@as(usize, 1), hooks.capability_queries.items.len);
    try std.testing.expectEqualStrings("zai/glm-5.2", hooks.capability_queries.items[0]);
    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[0]);
    try std.testing.expectEqualStrings("google/gemini-2.5-flash", gateway.request_models.items[1]);
    try std.testing.expectEqual(@as(usize, 1), hooks.interactive_notices.items.len);
    try std.testing.expectEqualStrings(
        "Tip: This model doesn’t support OCR, and Vision is unavailable right now. Try switching to a vision-capable model.",
        hooks.interactive_notices.items[0].body,
    );
    try expectBodyContains(&gateway, 2, "None of the requested images were read");
    try expectBodyNotContains(&gateway, 2, image_path);
    try expectBodyNotContains(&gateway, 2, "\"toolChoice\":{\"type\":\"required\"}");
    try std.testing.expectEqualStrings(
        "I could not inspect the image.",
        hooks.finish_assistant_text.?,
    );
}

test "processQueuedPrompt classifies empty successful Vision provider response as invalid" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};

    const calls = [_]ToolCall{toolCall("call_vision_empty", "vision", "{\"image_ids\":[1],\"focus\":\"inspect\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "{\"images\":[]}" },
        .{ .content = "{\"images\":[]}" },
        .{ .content = "I handled the invalid Vision result." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    hooks.enable_interactive_notices = true;
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.fast_mode = true;
    job.model = @constCast("zai/glm-5.2");
    job.prompt = @constCast("Describe the attached image.");
    job.images = &images;
    job.authorized_image_catalog = &images;

    try runFakePrompt(&gateway, &hooks, config, job);
    try std.testing.expectEqual(@as(usize, 4), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 2), countVisionProviderCalls(&gateway));
    try std.testing.expectEqual(@as(usize, 0), hooks.interactive_notices.items.len);
    try expectBodyContains(&gateway, 3, "provider_response_invalid");
    try expectBodyNotContains(&gateway, 3, "Vision is unavailable right now");
    try expectBodyNotContains(&gateway, 3, "None of the requested images were read");
    try expectBodyNotContains(&gateway, 3, image_path);
    try expectBodyNotContains(&gateway, 3, "\"toolChoice\":{\"type\":\"required\"}");
    try std.testing.expectEqualStrings(
        "I handled the invalid Vision result.",
        hooks.finish_assistant_text.?,
    );
}

test "processQueuedPrompt recovers from Vision capacity failure with a narrower request" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    var images = [_]types.ImageAttachment{
        try testCapturedImage(alloc, &tmp, image_path, 1),
        try testCapturedImage(alloc, &tmp, image_path, 2),
    };
    defer freeImageSlice(alloc, &images);

    const broad_calls = [_]ToolCall{toolCall(
        "call_vision_broad",
        "vision",
        "{\"image_ids\":[1,2],\"focus\":\"inspect the broad scene\"}",
    )};
    const narrow_calls = [_]ToolCall{toolCall(
        "call_vision_narrow",
        "vision",
        "{\"image_ids\":[1],\"focus\":\"read only the status label\"}",
    )};
    const oversized = try oversizedVisionProviderResult(alloc, 70 * 1024);
    defer alloc.free(oversized);
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &broad_calls },
        .{ .content = oversized },
        .{ .tool_calls = &narrow_calls },
        .{ .content = "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"narrow validated evidence\",\"visible_text\":[\"READY\"],\"details\":[]}] }" },
        .{ .content = "The later validated evidence shows READY." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.images = &images;
    job.authorized_image_catalog = &images;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 5), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 2), countVisionProviderCalls(&gateway));
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[0]);
    try std.testing.expectEqualStrings("google/gemini-2.5-flash", gateway.request_models.items[1]);
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[2]);
    try std.testing.expectEqualStrings("google/gemini-2.5-flash", gateway.request_models.items[3]);
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[4]);
    try std.testing.expectEqual(@as(usize, 2), countNeedle(gateway.request_bodies.items[1], "\"type\":\"file\""));
    try std.testing.expectEqual(@as(usize, 1), countNeedle(gateway.request_bodies.items[3], "\"type\":\"file\""));
    try expectBodyContains(&gateway, 2, "output_limit_exceeded");
    try expectBodyContains(&gateway, 2, "narrower focus or fewer images");
    try expectBodyNotContains(&gateway, 2, text_utils.repeat("a", 1024));
    try expectBodyContains(&gateway, 4, "narrow validated evidence");
    try expectBodyContains(&gateway, 4, "READY");
    try expectBodyNotContains(&gateway, 4, text_utils.repeat("a", 1024));
    const execution = hooks.history_turns.items[0].assistant.execution;
    try std.testing.expectEqual(@as(usize, 2), execution.tool_steps.len);
    try std.testing.expectEqual(types.PersistedToolStatus.failure, execution.tool_steps[0].tool_results[0].status);
    try std.testing.expect(std.mem.find(u8, execution.tool_steps[0].tool_results[0].output, "output_limit_exceeded") != null);
    try std.testing.expectEqual(types.PersistedToolStatus.success, execution.tool_steps[1].tool_results[0].status);
    try std.testing.expect(std.mem.find(u8, execution.tool_steps[1].tool_results[0].output, "narrow validated evidence") != null);
    try std.testing.expectEqualStrings("The later validated evidence shows READY.", hooks.finish_assistant_text.?);
}

const scripted_vision_args = "{\"image_ids\":[1],\"focus\":\"inspect\"}";
const scripted_vision_ok =
    "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"retried evidence\"," ++
    "\"visible_text\":[],\"details\":[]}]}";

fn scriptedVisionCatalog(
    alloc: Allocator,
    tmp: *std.testing.TmpDir,
    image_path: []const u8,
) !types.ImageAttachment {
    return testCapturedImage(alloc, tmp, image_path, 1);
}

test "vision retries one malformed provider response and returns the retried evidence" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try scriptedVisionCatalog(alloc, &tmp, image_path);
    defer types.freeImageAttachment(alloc, image);
    const catalog = [_]types.ImageAttachment{image};

    const responses = [_]VisionProviderScript.Response{
        .{ .content = "not json at all" },
        .{ .content = scripted_vision_ok },
    };
    var script = VisionProviderScript{ .responses = &responses };
    const result = try runScriptedVision(alloc, &script, &catalog, scripted_vision_args, 64 * 1024);
    defer alloc.free(result.model_output);

    try std.testing.expectEqual(@as(usize, 2), script.calls);
    try std.testing.expectEqual(runtime_tool_contracts.ToolExecutionStatus.success, result.status);
    try std.testing.expect(std.mem.find(u8, result.model_output, "retried evidence") != null);
    try std.testing.expect(std.mem.find(u8, result.model_output, "provider_response_invalid") == null);
    try std.testing.expect(result.status_detail == null);
    try std.testing.expect(result.system_notice == null);
    try std.testing.expect(result.interactive_notice == null);
}

test "vision retries a malformed provider response at most once" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try scriptedVisionCatalog(alloc, &tmp, image_path);
    defer types.freeImageAttachment(alloc, image);
    const catalog = [_]types.ImageAttachment{image};

    const responses = [_]VisionProviderScript.Response{
        .{ .content = "not json at all" },
        .{ .content = "still not json" },
    };
    var script = VisionProviderScript{ .responses = &responses };
    const result = try runScriptedVision(alloc, &script, &catalog, scripted_vision_args, 64 * 1024);
    defer alloc.free(result.model_output);

    try std.testing.expectEqual(@as(usize, 2), script.calls);
    try std.testing.expectEqual(runtime_tool_contracts.ToolExecutionStatus.failure, result.status);
    try std.testing.expect(std.mem.find(u8, result.model_output, "provider_response_invalid") != null);
    try std.testing.expect(std.mem.find(u8, result.model_output, "Try a later explicit Vision call") != null);
    try std.testing.expectEqualStrings("provider response stayed invalid after one retry", result.status_detail.?);
    try std.testing.expect(result.system_notice == null);
    try std.testing.expect(result.interactive_notice == null);
}

test "vision retries a structurally unauthorized provider batch exactly once" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try scriptedVisionCatalog(alloc, &tmp, image_path);
    defer types.freeImageAttachment(alloc, image);
    const catalog = [_]types.ImageAttachment{image};

    const foreign_record =
        "{\"images\":[{\"image_id\":2,\"status\":\"ok\",\"summary\":\"other image\"," ++
        "\"visible_text\":[],\"details\":[]}]}";
    const responses = [_]VisionProviderScript.Response{
        .{ .content = foreign_record },
        .{ .content = scripted_vision_ok },
    };
    var script = VisionProviderScript{ .responses = &responses };
    const result = try runScriptedVision(alloc, &script, &catalog, scripted_vision_args, 64 * 1024);
    defer alloc.free(result.model_output);

    try std.testing.expectEqual(@as(usize, 2), script.calls);
    try std.testing.expect(std.mem.find(u8, result.model_output, "retried evidence") != null);
    try std.testing.expect(std.mem.find(u8, result.model_output, "other image") == null);
}

test "vision does not retry a valid provider response reporting per-image failure" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try scriptedVisionCatalog(alloc, &tmp, image_path);
    defer types.freeImageAttachment(alloc, image);
    const catalog = [_]types.ImageAttachment{image};

    const failure_record =
        "{\"images\":[{\"image_id\":1,\"status\":\"failed\"," ++
        "\"error\":\"vision_unavailable\"}]}";
    const responses = [_]VisionProviderScript.Response{
        .{ .content = failure_record },
        .{ .content = scripted_vision_ok },
    };
    var script = VisionProviderScript{ .responses = &responses };
    const result = try runScriptedVision(alloc, &script, &catalog, scripted_vision_args, 64 * 1024);
    defer alloc.free(result.model_output);

    try std.testing.expectEqual(@as(usize, 1), script.calls);
    try std.testing.expectEqual(runtime_tool_contracts.ToolExecutionStatus.failure, result.status);
    try std.testing.expect(std.mem.find(u8, result.model_output, "vision_unavailable") != null);
    try std.testing.expect(std.mem.find(u8, result.model_output, "retried evidence") == null);
    try std.testing.expectEqualStrings("Vision is unavailable right now", result.status_detail.?);
}

test "vision does not retry a provider outage" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try scriptedVisionCatalog(alloc, &tmp, image_path);
    defer types.freeImageAttachment(alloc, image);
    const catalog = [_]types.ImageAttachment{image};

    const responses = [_]VisionProviderScript.Response{
        .{ .http_status = .bad_gateway },
        .{ .content = scripted_vision_ok },
    };
    var script = VisionProviderScript{ .responses = &responses };
    const result = try runScriptedVision(alloc, &script, &catalog, scripted_vision_args, 64 * 1024);
    defer alloc.free(result.model_output);

    try std.testing.expectEqual(@as(usize, 1), script.calls);
    try std.testing.expect(std.mem.find(u8, result.model_output, "vision_unavailable") != null);
    try std.testing.expectEqualStrings("Vision is unavailable right now", result.status_detail.?);
    try std.testing.expectEqualStrings(vision_executor.outage_system_notice, result.system_notice.?);
}

test "vision does not retry a provider response over the output limit" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try scriptedVisionCatalog(alloc, &tmp, image_path);
    defer types.freeImageAttachment(alloc, image);
    const catalog = [_]types.ImageAttachment{image};

    const oversized = try oversizedVisionProviderResult(alloc, 4096);
    defer alloc.free(oversized);
    const responses = [_]VisionProviderScript.Response{
        .{ .content = oversized },
        .{ .content = scripted_vision_ok },
    };
    var script = VisionProviderScript{ .responses = &responses };
    const result = try runScriptedVision(alloc, &script, &catalog, scripted_vision_args, 1024);
    defer alloc.free(result.model_output);

    try std.testing.expectEqual(@as(usize, 1), script.calls);
    try std.testing.expect(std.mem.find(u8, result.model_output, "output_limit_exceeded") != null);
    const expected_message = try alloc.print(
        "Vision produced {d} bytes; the configured budget is 1024 bytes.",
        .{oversized.len},
    );
    defer alloc.free(expected_message);
    try std.testing.expect(std.mem.find(u8, result.model_output, expected_message) != null);
    try std.testing.expectEqualStrings("response exceeded the configured output budget", result.status_detail.?);
    try std.testing.expect(std.mem.find(u8, result.model_output, "retried evidence") == null);
}

test "vision makes exactly one provider call when the first response is valid" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try scriptedVisionCatalog(alloc, &tmp, image_path);
    defer types.freeImageAttachment(alloc, image);
    const catalog = [_]types.ImageAttachment{image};

    const responses = [_]VisionProviderScript.Response{
        .{ .content = scripted_vision_ok },
        .{ .content = scripted_vision_ok },
    };
    var script = VisionProviderScript{ .responses = &responses };
    const result = try runScriptedVision(alloc, &script, &catalog, scripted_vision_args, 64 * 1024);
    defer alloc.free(result.model_output);

    try std.testing.expectEqual(@as(usize, 1), script.calls);
    try std.testing.expectEqual(runtime_tool_contracts.ToolExecutionStatus.success, result.status);
}

test "vision propagates cancellation raised on either provider attempt" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try scriptedVisionCatalog(alloc, &tmp, image_path);
    defer types.freeImageAttachment(alloc, image);
    const catalog = [_]types.ImageAttachment{image};

    const first_attempt = [_]VisionProviderScript.Response{
        .cancel,
        .{ .content = scripted_vision_ok },
    };
    var first_script = VisionProviderScript{ .responses = &first_attempt };
    try std.testing.expectError(error.Cancelled, runScriptedVision(
        alloc,
        &first_script,
        &catalog,
        scripted_vision_args,
        64 * 1024,
    ));
    try std.testing.expectEqual(@as(usize, 1), first_script.calls);

    const retry_attempt = [_]VisionProviderScript.Response{
        .{ .content = "not json at all" },
        .cancel,
    };
    var retry_script = VisionProviderScript{ .responses = &retry_attempt };
    try std.testing.expectError(error.Cancelled, runScriptedVision(
        alloc,
        &retry_script,
        &catalog,
        scripted_vision_args,
        64 * 1024,
    ));
    try std.testing.expectEqual(@as(usize, 2), retry_script.calls);
}

test "vision surfaces allocation failure on either provider attempt" {
    const alloc = testing_allocator.no_resize;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try scriptedVisionCatalog(alloc, &tmp, image_path);
    defer types.freeImageAttachment(alloc, image);
    const catalog = [_]types.ImageAttachment{image};
    const responses = [_]VisionProviderScript.Response{
        .{ .content = "not json at all" },
        .{ .content = scripted_vision_ok },
    };

    var counting = std.testing.FailingAllocator.init(alloc, .{});
    {
        var script = VisionProviderScript{ .responses = &responses };
        const result = try runScriptedVision(
            counting.allocator(),
            &script,
            &catalog,
            scripted_vision_args,
            64 * 1024,
        );
        counting.allocator().free(result.model_output);
        try std.testing.expectEqual(@as(usize, 2), script.calls);
    }

    var fail_index: usize = 0;
    while (fail_index < counting.alloc_index) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        var script = VisionProviderScript{ .responses = &responses };
        if (runScriptedVision(
            failing.allocator(),
            &script,
            &catalog,
            scripted_vision_args,
            64 * 1024,
        )) |result| {
            failing.allocator().free(result.model_output);
            return error.TestExpectedAllocationFailureToPropagate;
        } else |_| {}
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "processQueuedPrompt keeps one Vision permission decision across an internal retry" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};

    const calls = [_]ToolCall{toolCall("call_vision_retry", "vision", scripted_vision_args)};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "not json at all" },
        .{ .content = scripted_vision_ok },
        .{ .content = "The image shows retried evidence." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    hooks.enable_interactive_notices = true;
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.fast_mode = true;
    job.model = @constCast("zai/glm-5.2");
    job.prompt = @constCast("Describe the attached image.");
    job.images = &images;
    job.authorized_image_catalog = &images;
    job.permission_mode = .ask;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), countVisionProviderCalls(&gateway));
    try std.testing.expectEqual(@as(usize, 1), hooks.permission_index);
    try std.testing.expectEqual(@as(usize, 1), vision_runtime.execution_count);
    try std.testing.expectEqual(@as(usize, 1), vision_runtime.result_count);
    try std.testing.expectEqual(@as(usize, 0), hooks.interactive_notices.items.len);
    try expectBodyContains(&gateway, 3, "retried evidence");
    try expectBodyNotContains(&gateway, 3, "provider_response_invalid");
    try expectBodyNotContains(&gateway, 3, image_path);
    try std.testing.expectEqualStrings(
        "The image shows retried evidence.",
        hooks.finish_assistant_text.?,
    );
}

test "processQueuedPrompt retries only the invalid batch of twenty images" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    var images: [20]types.ImageAttachment = undefined;
    var initialized_images: usize = 0;
    defer freeImageSlice(alloc, images[0..initialized_images]);
    var image_ids: [20]usize = undefined;
    for (&images, &image_ids, 0..) |*image, *image_id, index| {
        const id = index + 1;
        image.* = try testCapturedImage(alloc, &tmp, image_path, id);
        initialized_images += 1;
        image_id.* = id;
    }
    const arguments = try visionArgumentsForIds(alloc, &image_ids);
    defer alloc.free(arguments);
    const first_batch = try visionProviderResultForIds(alloc, image_ids[0..8]);
    defer alloc.free(first_batch);
    const second_batch = try visionProviderResultForIds(alloc, image_ids[8..16]);
    defer alloc.free(second_batch);
    const third_batch = try visionProviderResultForIds(alloc, image_ids[16..20]);
    defer alloc.free(third_batch);
    const calls = [_]ToolCall{toolCall("call_vision_batch_retry", "vision", arguments)};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = first_batch },
        .{ .content = "not json at all" },
        .{ .content = second_batch },
        .{ .content = third_batch },
        .{ .content = "Final twenty-image answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.prompt = @constCast("Inspect all attached images.");
    job.images = &images;
    job.authorized_image_catalog = &images;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 6), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 4), countVisionProviderCalls(&gateway));
    try std.testing.expectEqual(@as(usize, 8), countNeedle(gateway.request_bodies.items[1], "\"type\":\"file\""));
    try std.testing.expectEqual(@as(usize, 8), countNeedle(gateway.request_bodies.items[2], "\"type\":\"file\""));
    try std.testing.expectEqual(@as(usize, 8), countNeedle(gateway.request_bodies.items[3], "\"type\":\"file\""));
    try std.testing.expectEqual(@as(usize, 4), countNeedle(gateway.request_bodies.items[4], "\"type\":\"file\""));
    try std.testing.expectEqual(
        @as(usize, 20),
        countNeedle(gateway.request_bodies.items[5], "\\\"image_id\\\""),
    );
    try expectBodyContainsInOrder(&gateway, 5, &.{ "image 1", "image 9", "image 20" });
    try expectBodyNotContains(&gateway, 5, "provider_response_invalid");
    try expectBodyNotContains(&gateway, 5, image_path);
}

test "processQueuedPrompt keeps native image parts for vision route model" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};

    const completions = [_]FakeCompletion{.{ .content = "Native image answer" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    const capability_overrides = [_]ModelCapabilityOverride{.{
        .model = "google/gemini-2.5-flash",
        .capabilities = .{
            .image_input_support = .native,
            .supports_vision = true,
            .supports_file_input = true,
        },
    }};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.capability_overrides = &capability_overrides;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("google/gemini-2.5-flash");
    job.prompt = @constCast("Describe the attached image.");
    job.images = &images;
    job.authorized_image_catalog = &images;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 1), hooks.capability_queries.items.len);
    try std.testing.expectEqualStrings("google/gemini-2.5-flash", hooks.capability_queries.items[0]);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqualStrings("google/gemini-2.5-flash", gateway.request_models.items[0]);
    try expectBodyContains(&gateway, 0, "\"type\":\"file\"");
    try expectBodyContains(&gateway, 0, "\"mediaType\":\"image/png\"");
    try expectBodyNotContains(&gateway, 0, "<image_context>");
    try expectBodyNotContains(&gateway, 0, "\"name\":\"vision\"");
    try std.testing.expectEqualStrings("Native image answer", hooks.finish_assistant_text.?);
}

test "processQueuedPrompt never uses the vision fallback for Codex" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};
    const capability_overrides = [_]ModelCapabilityOverride{.{
        .model = "gpt-5.6-sol",
        .capabilities = .{ .image_input_support = .non_native },
    }};
    var gateway = FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.capability_overrides = &capability_overrides;
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.provider = .codex;
    job.model = @constCast("gpt-5.6-sol");
    job.prompt = @constCast("Describe the attached image.");
    job.images = &images;
    job.authorized_image_catalog = &images;

    var config = fixture.config();
    config.provider_capabilities = .{};
    try std.testing.expectError(
        error.SubscriptionNativeImageUnavailable,
        runFakePrompt(&gateway, &hooks, config, job),
    );
    try std.testing.expectEqual(@as(usize, 0), gateway.request_bodies.items.len);
}

test "processQueuedPrompt routes images natively whenever the catalog lists vision" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        label: []const u8,
        supports_vision: bool,
        supports_file_input: bool,
        expect_native: bool,
    }{
        .{ .label = "vision-file", .supports_vision = true, .supports_file_input = true, .expect_native = true },
        .{ .label = "vision-no-file", .supports_vision = true, .supports_file_input = false, .expect_native = true },
        .{ .label = "file-no-vision", .supports_vision = false, .supports_file_input = true, .expect_native = false },
        .{ .label = "neither", .supports_vision = false, .supports_file_input = false, .expect_native = false },
    };

    for (cases) |entry| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const image_path = try writeTestImagePath(alloc, &tmp);
        defer alloc.free(image_path);
        const image = try testCapturedImage(alloc, &tmp, image_path, 1);
        defer types.freeImageAttachment(alloc, image);
        var images = [_]types.ImageAttachment{image};
        const model = try alloc.print("test/{s}", .{entry.label});
        defer alloc.free(model);
        const capability_overrides = [_]ModelCapabilityOverride{.{
            .model = model,
            .capabilities = .{
                .image_input_support = model_capabilities.mergeCapabilities(.{}, .{
                    .supports_vision = entry.supports_vision,
                    .supports_file_input = entry.supports_file_input,
                }).image_input_support,
                .supports_vision = entry.supports_vision,
                .supports_file_input = entry.supports_file_input,
            },
        }};
        const vision_calls = [_]ToolCall{toolCall(
            "call_route_vision",
            "vision",
            "{\"image_ids\":[1],\"focus\":\"inspect\"}",
        )};
        const native_completions = [_]FakeCompletion{.{ .content = "Native route answer" }};
        const text_completions = [_]FakeCompletion{
            .{ .tool_calls = &vision_calls },
            .{
                .content = "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"text route evidence\",\"visible_text\":[],\"details\":[]}]}",
            },
            .{ .content = "Text route answer" },
        };
        const completions = if (entry.expect_native)
            native_completions[0..]
        else
            text_completions[0..];
        var gateway = FakeGateway.init(alloc, completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.capability_overrides = &capability_overrides;
        hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
        defer hooks.deinit();
        var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
        defer vision_runtime.deinit();
        hooks.execute_delegate = vision_runtime.delegate();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.model = model;
        job.prompt = @constCast("Describe the attached image.");
        job.images = &images;
        job.authorized_image_catalog = &images;

        try runFakePrompt(&gateway, &hooks, fixture.config(), job);

        try std.testing.expectEqual(@as(usize, 1), hooks.capability_queries.items.len);
        try std.testing.expectEqualStrings(model, hooks.capability_queries.items[0]);
        if (entry.expect_native) {
            try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
            try expectBodyContains(&gateway, 0, "\"type\":\"file\"");
            try expectBodyContains(&gateway, 0, test_image_base64);
            try expectBodyNotContains(&gateway, 0, "\"name\":\"vision\"");
            try std.testing.expectEqualStrings("Native route answer", hooks.finish_assistant_text.?);
        } else {
            try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
            try expectBodyContains(&gateway, 0, "\"name\":\"vision\"");
            try expectBodyNotContains(&gateway, 0, "\"type\":\"file\"");
            try expectBodyContains(&gateway, 0, "[Image #1]");
            try expectBodyContains(&gateway, 1, "\"type\":\"file\"");
            try expectBodyContains(&gateway, 1, test_image_base64);
            try expectBodyContains(&gateway, 2, "text route evidence");
            try std.testing.expectEqualStrings(model, gateway.request_models.items[0]);
            try std.testing.expectEqualStrings("google/gemini-2.5-flash", gateway.request_models.items[1]);
            try std.testing.expectEqualStrings(model, gateway.request_models.items[2]);
            try std.testing.expectEqualStrings("Text route answer", hooks.finish_assistant_text.?);
        }
        for (gateway.request_bodies.items) |body| {
            try std.testing.expect(std.mem.find(u8, body, image_path) == null);
        }
    }
}

test "a model picked for a refused request routes the turn's image by the picked model's support" {
    const alloc = std.testing.allocator;
    const Direction = enum { vision_to_plain, plain_to_vision, plain_to_unlisted_vision, vision_to_plain_without_tool };
    const not_found: FakeCompletion = .{
        .status = .not_found,
        .err_body = "{\"error\":{\"message\":\"Model 'refused' not found\",\"type\":\"model_not_found\",\"code\":\"model_not_found\"}}",
    };
    // A vision model reads the image on its first request and calls a tool;
    // its next request is the one refused, so no new image rides on it.
    const read_calls = [_]ToolCall{toolCall("call_read_once", "read_file", "{\"path\":\"README.md\"}")};
    const read_file_tools = [_]tool_dispatch.Tool{builtin_tools.read_file};
    const vision_calls = [_]ToolCall{toolCall("call_pick_vision", "vision", "{\"image_ids\":[1],\"focus\":\"inspect\"}")};
    const vision_reply = "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"text route evidence\",\"visible_text\":[],\"details\":[]}]}";
    const vision: model_capabilities.Capabilities = .{ .image_input_support = .native, .supports_vision = true };
    const plain: model_capabilities.Capabilities = .{ .image_input_support = .non_native };
    for ([_]runtime_config.TurnOrigin{ .root, .subagent }) |origin| {
        for (std.enums.values(Direction)) |direction| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const image_path = try writeTestImagePath(alloc, &tmp);
            defer alloc.free(image_path);
            const image = try testCapturedImage(alloc, &tmp, image_path, 1);
            defer types.freeImageAttachment(alloc, image);
            var images = [_]types.ImageAttachment{image};
            const refused, const refused_caps, const picked, const picked_caps = switch (direction) {
                .vision_to_plain, .vision_to_plain_without_tool => .{ "test/refused-vision", vision, "test/picked-plain", plain },
                .plain_to_vision, .plain_to_unlisted_vision => .{ "test/refused-plain", plain, "test/picked-vision", vision },
            };
            const capability_overrides = [_]ModelCapabilityOverride{
                .{ .model = refused, .capabilities = refused_caps },
                .{ .model = picked, .capabilities = picked_caps },
            };
            // The catalog fx holds lists the picked model, except where the
            // turn must ask the catalog about it after the pick.
            const unlisted = [_]ModelCapabilityOverride{ capability_overrides[0], .{ .model = picked, .capabilities = .{ .image_input_support = .unknown } } };
            const listed = if (direction == .plain_to_unlisted_vision) unlisted[0..] else capability_overrides[0..];
            const to_plain = [_]FakeCompletion{
                .{ .tool_calls = &read_calls },
                not_found,
                .{ .tool_calls = &vision_calls },
                .{ .content = vision_reply },
                .{ .content = "Text route answer" },
            };
            const to_vision = [_]FakeCompletion{ not_found, .{ .content = "Native route answer" } };
            var gateway = FakeGateway.init(alloc, switch (direction) {
                .vision_to_plain => to_plain[0..],
                .vision_to_plain_without_tool => to_plain[0..2],
                .plain_to_vision, .plain_to_unlisted_vision => to_vision[0..],
            });
            defer gateway.deinit();
            var hooks = FakeAgentRuntimeDeps.init(alloc);
            defer hooks.deinit();
            hooks.capability_overrides = &capability_overrides;
            hooks.available_capability_overrides = listed;
            hooks.tool_registry = .{ .tools = switch (direction) {
                .vision_to_plain => vision_and_read_file_tools[0..],
                .vision_to_plain_without_tool => read_file_tools[0..],
                .plain_to_vision, .plain_to_unlisted_vision => test_support.vision_agent_test_tools[0..],
            } };
            var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
            defer vision_runtime.deinit();
            var executor = VisionAndReadExecutor{ .vision = vision_runtime.delegate() };
            hooks.execute_delegate = executor.delegate();
            var fixture = PromptFixture{};
            var continue_flag: std.atomic.Value(bool) = .init(false);
            var pick_flag: std.atomic.Value(bool) = .init(false);
            var config = fixture.config();
            const picks = [_][]const u8{picked};
            if (origin == .root) {
                config.recovery_continue_flag = &continue_flag;
                config.recovery_model_pick_flag = &pick_flag;
                hooks.pick_on_need_user = &pick_flag;
                hooks.missing_model_picks = &picks;
            } else {
                pickForSubagentWait(&hooks, &config, &continue_flag, &pick_flag, picked, null);
            }
            var job = fixture.job();
            job.model = @constCast(refused);
            job.prompt = @constCast("Describe the attached image.");
            job.images = &images;
            job.authorized_image_catalog = &images;

            switch (direction) {
                .vision_to_plain_without_tool => {
                    // No route reaches the picked model, and the turn says so
                    // instead of sending the image to a model that cannot read it.
                    try std.testing.expectError(error.SubscriptionNativeImageUnavailable, runFakePrompt(&gateway, &hooks, config, job));
                    try expectRequestModels(&gateway, &.{ refused, refused });
                },
                .vision_to_plain => {
                    try runFakePrompt(&gateway, &hooks, config, job);
                    // The tool step is not run again, and its result stays.
                    try expectRequestModels(&gateway, &.{ refused, refused, picked, "google/gemini-2.5-flash", picked });
                    try expectBodyContains(&gateway, 0, "\"type\":\"file\"");
                    try expectBodyContains(&gateway, 2, "ordinary read contents");
                    // The picked model reads no images: the image stays out of
                    // the request and waits for the vision tool.
                    try expectBodyContains(&gateway, 2, "\"toolChoice\":{\"type\":\"required\"}");
                    try expectBodyContains(&gateway, 2, "\"name\":\"vision\"");
                    try expectBodyContains(&gateway, 2, "[Image #1]");
                    try expectBodyNotContains(&gateway, 2, "\"type\":\"file\"");
                    try expectBodyContains(&gateway, 3, "\"type\":\"file\"");
                    try expectBodyContains(&gateway, 4, "text route evidence");
                    try expectBodyNotContains(&gateway, 4, "\"type\":\"file\"");
                    try std.testing.expectEqualStrings("Text route answer", hooks.finish_assistant_text.?);
                },
                .plain_to_vision, .plain_to_unlisted_vision => {
                    try runFakePrompt(&gateway, &hooks, config, job);
                    try expectRequestModels(&gateway, &.{ refused, picked });
                    try expectBodyContains(&gateway, 0, "\"name\":\"vision\"");
                    try expectBodyNotContains(&gateway, 0, "\"type\":\"file\"");
                    try expectBodyContains(&gateway, 1, "\"type\":\"file\"");
                    try expectBodyContains(&gateway, 1, test_image_base64);
                    try expectBodyNotContains(&gateway, 1, "\"name\":\"vision\"");
                    try std.testing.expectEqualStrings("Native route answer", hooks.finish_assistant_text.?);
                    // The turn asked the catalog about the picked model only
                    // when the catalog it held did not list it.
                    var asked_picked = false;
                    for (hooks.capability_queries.items) |model| asked_picked = asked_picked or std.mem.eql(u8, model, picked);
                    try std.testing.expectEqual(direction == .plain_to_unlisted_vision, asked_picked);
                },
            }
        }
    }
}

/// A model the person picks for a refused request, which the catalog fx holds
/// does not list, so the turn asks the catalog about it before the model's
/// first request.
const UnlistedPick = enum {
    /// The model reads neither images nor tools; an image is attached now.
    toolless_attached,
    /// The model reads neither images nor tools; an earlier turn left an image.
    toolless_earlier,
    /// The catalog goes down as the turn asks about the model; an earlier
    /// turn left an image.
    catalog_down_earlier,
    /// The model takes tools but no images; an image is attached now.
    tools_attached,
};

/// Runs `case` for a waiting subagent's request, then a root request, and
/// checks that each image choice of the picked model's request reads the
/// catalog's answer about that model: whether it reads images, whether it
/// takes tools and so can call the vision tool, and whether the catalog is
/// down (`tests/tla/image_route/design/DESIGN.md` L7, L9, L16).
fn expectUnlistedPickRoute(case: UnlistedPick) !void {
    const alloc = std.testing.allocator;
    const refused = "test/refused-plain";
    const picked = "test/picked-unlisted";
    const not_found: FakeCompletion = .{
        .status = .not_found,
        .err_body = "{\"error\":{\"message\":\"Model 'refused' not found\",\"type\":\"model_not_found\",\"code\":\"model_not_found\"}}",
    };
    const vision_calls = [_]ToolCall{toolCall("call_pick_vision", "vision", "{\"image_ids\":[1],\"focus\":\"inspect\"}")};
    const vision_reply = "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"text route evidence\",\"visible_text\":[],\"details\":[]}]}";
    const listed = [_]ModelCapabilityOverride{
        .{ .model = refused, .capabilities = .{ .image_input_support = .non_native } },
        .{ .model = picked, .capabilities = .{ .image_input_support = .unknown } },
    };
    const toolless: model_capabilities.Capabilities = .{ .catalog_listed = true, .refuses_tools = true, .image_input_support = .non_native, .context_window = 32_000 };
    const with_tools: model_capabilities.Capabilities = .{ .catalog_listed = true, .image_input_support = .non_native, .context_window = 32_000 };
    const to_answer = [_]FakeCompletion{ not_found, .{ .content = "Picked model answer" } };
    const to_vision = [_]FakeCompletion{
        not_found,
        .{ .tool_calls = &vision_calls },
        .{ .content = vision_reply },
        .{ .content = "Text route answer" },
    };
    for ([_]runtime_config.TurnOrigin{ .subagent, .root }) |origin| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const image_path = try writeTestImagePath(alloc, &tmp);
        defer alloc.free(image_path);
        const image = try testCapturedImage(alloc, &tmp, image_path, 1);
        defer types.freeImageAttachment(alloc, image);
        var images = [_]types.ImageAttachment{image};
        const answered = [_]ModelCapabilityOverride{ listed[0], .{ .model = picked, .capabilities = switch (case) {
            .toolless_attached, .toolless_earlier => toolless,
            .catalog_down_earlier => .{ .image_input_support = .unknown },
            .tools_attached => with_tools,
        } } };
        var gateway = FakeGateway.init(alloc, switch (case) {
            .toolless_attached => to_answer[0..1],
            .toolless_earlier, .catalog_down_earlier => to_answer[0..],
            .tools_attached => to_vision[0..],
        });
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.capability_overrides = &answered;
        hooks.available_capability_overrides = &listed;
        if (case == .catalog_down_earlier) hooks.catalog_down_on_resolving = picked;
        hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
        var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
        defer vision_runtime.deinit();
        hooks.execute_delegate = vision_runtime.delegate();
        var fixture = PromptFixture{};
        var continue_flag: std.atomic.Value(bool) = .init(false);
        var pick_flag: std.atomic.Value(bool) = .init(false);
        var config = fixture.config();
        const picks = [_][]const u8{picked};
        if (origin == .root) {
            config.recovery_continue_flag = &continue_flag;
            config.recovery_model_pick_flag = &pick_flag;
            hooks.pick_on_need_user = &pick_flag;
            hooks.missing_model_picks = &picks;
        } else {
            pickForSubagentWait(&hooks, &config, &continue_flag, &pick_flag, picked, null);
        }
        var history = [_]HistoryTurn{.{ .assistant = .{
            .user = .{ .text = @constCast("What is on this screen? [Image #1]"), .images = &images },
            .assistant = @constCast("A sign-in form."),
        } }};
        var job = fixture.job();
        job.model = @constCast(refused);
        job.authorized_image_catalog = &images;
        switch (case) {
            .toolless_attached, .tools_attached => {
                job.prompt = @constCast("Describe the attached image.");
                job.images = &images;
            },
            .toolless_earlier, .catalog_down_earlier => {
                job.prompt = @constCast("Which button signs in?");
                job.history = history[0..];
            },
        }

        switch (case) {
            .toolless_attached => {
                // No route reaches the picked model, and the turn says why
                // before it sends the model anything.
                try std.testing.expectError(error.SubscriptionNativeImageUnavailable, runFakePrompt(&gateway, &hooks, config, job));
                try expectRequestModels(&gateway, &.{refused});
                var said_why = false;
                for (hooks.texts.items) |text| said_why = said_why or std.mem.find(u8, text, picked ++ " can't read images or use tools") != null;
                try std.testing.expect(said_why);
            },
            .toolless_earlier => {
                // The turn goes on without the earlier image, which leaves
                // the request as a note, and without tools.
                try runFakePrompt(&gateway, &hooks, config, job);
                try expectRequestModels(&gateway, &.{ refused, picked });
                try expectBodyNotContains(&gateway, 1, "\"type\":\"file\"");
                try expectBodyNotContains(&gateway, 1, "\"name\":\"vision\"");
                try expectBodyContains(&gateway, 1, "\"tools\":[]");
                try expectBodyContains(&gateway, 1, "\"toolChoice\":{\"type\":\"none\"}");
                try expectBodyContains(&gateway, 1, "this model does not accept inline images and no vision fallback is available");
                try std.testing.expectEqualStrings("Picked model answer", hooks.finish_assistant_text.?);
            },
            .catalog_down_earlier => {
                // The image waits for a catalog that can confirm the
                // model, and the user hears once why it is not sent.
                try runFakePrompt(&gateway, &hooks, config, job);
                try expectRequestModels(&gateway, &.{ refused, picked });
                try expectBodyNotContains(&gateway, 1, "\"type\":\"file\"");
                try expectBodyNotContains(&gateway, 1, "\"name\":\"vision\"");
                try expectBodyContains(&gateway, 1, "fx could not confirm image input support for this model");
                var notices: usize = 0;
                for (hooks.texts.items) |text| {
                    if (std.mem.find(u8, text, "Earlier images aren't reaching the model right now") != null) notices += 1;
                }
                try std.testing.expectEqual(@as(usize, 1), notices);
                try std.testing.expectEqualStrings("Picked model answer", hooks.finish_assistant_text.?);
            },
            .tools_attached => {
                // The image waits for the vision tool, which the model
                // must call first.
                try runFakePrompt(&gateway, &hooks, config, job);
                try expectRequestModels(&gateway, &.{ refused, picked, "google/gemini-2.5-flash", picked });
                try expectBodyContains(&gateway, 1, "\"toolChoice\":{\"type\":\"required\"}");
                try expectBodyContains(&gateway, 1, "\"name\":\"vision\"");
                try expectBodyContains(&gateway, 1, "[Image #1]");
                try expectBodyNotContains(&gateway, 1, "\"type\":\"file\"");
                try expectBodyContains(&gateway, 2, "\"type\":\"file\"");
                try expectBodyContains(&gateway, 3, "text route evidence");
                try std.testing.expectEqualStrings("Text route answer", hooks.finish_assistant_text.?);
            },
        }
        // Each case asked the catalog about the picked model before its
        // request was judged.
        var asked_picked = false;
        for (hooks.capability_queries.items) |model| asked_picked = asked_picked or std.mem.eql(u8, model, picked);
        try std.testing.expect(asked_picked);
    }
}

test "an unlisted model picked for a refused request without tools or image input fails an attached image and says why" {
    try expectUnlistedPickRoute(.toolless_attached);
}

test "an unlisted model picked for a refused request without tools or image input goes on without an earlier image" {
    try expectUnlistedPickRoute(.toolless_earlier);
}

test "an unlisted model picked for a refused request tells the user once that a catalog gone down holds an earlier image" {
    try expectUnlistedPickRoute(.catalog_down_earlier);
}

test "an unlisted model picked for a refused request that takes tools but no images sends an attached image through the vision tool" {
    try expectUnlistedPickRoute(.tools_attached);
}

test "processQueuedPrompt rejects unadvertised native-route Vision calls before permission or execution" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};

    const calls = [_]ToolCall{toolCall(
        "call_native_vision",
        "vision",
        "{\"image_ids\":[1],\"focus\":\"inspect\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "Recovered after unavailable Vision" },
        .{ .content = "Pre-fix provider continuation" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    const capability_overrides = [_]ModelCapabilityOverride{.{
        .model = "native/test-vision",
        .capabilities = .{
            .image_input_support = .native,
            .supports_vision = true,
            .supports_file_input = true,
        },
    }};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.capability_overrides = &capability_overrides;
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("native/test-vision");
    job.prompt = @constCast("Describe the attached image.");
    job.images = &images;
    job.authorized_image_catalog = &images;
    job.permission_mode = .auto;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqualStrings("native/test-vision", gateway.request_models.items[0]);
    try std.testing.expectEqualStrings("native/test-vision", gateway.request_models.items[1]);
    try expectBodyContains(&gateway, 0, "\"type\":\"file\"");
    try expectBodyNotContains(&gateway, 0, "\"name\":\"vision\"");
    try expectBodyNotContains(&gateway, 1, image_path);
    try std.testing.expectEqual(@as(usize, 0), hooks.permission_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.lifecycle_events.items.len);
    try std.testing.expectEqual(@as(usize, 0), vision_runtime.execution_count);
    try std.testing.expectEqual(@as(usize, 0), vision_runtime.result_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.rejected_names.items.len);
    try std.testing.expectEqualStrings("vision", hooks.rejected_names.items[0]);
    try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.interactive_notices.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqual(types.PersistedToolStatus.failure, results[0].status);
    try std.testing.expectEqualStrings("vision", results[0].tool_name);
    try std.testing.expect(std.mem.find(u8, results[0].output, "Vision is unavailable for this request.") != null);
    try expectBodyContains(&gateway, 1, "Vision is unavailable for this request.");
    try std.testing.expectEqualStrings("Recovered after unavailable Vision", hooks.finish_assistant_text.?);
}

test "processQueuedPrompt routes a user-supplied image path through Vision" {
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

    const calls = [_]ToolCall{toolCall(
        "call_path_vision",
        "vision",
        "{\"paths\":[\"photo.png\"],\"focus\":\"read the image\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{
            .content = "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"path evidence\",\"visible_text\":[],\"details\":[]}]}",
        },
        .{ .content = "Final path answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{
        .alloc = alloc,
        .workspace_root = workspace,
    };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.prompt = @constCast("Inspect photo.png.");

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 0, "\"name\":\"vision\"");
    try expectBodyContains(&gateway, 0, "\"paths\":{\"type\":\"array\"");
    try expectBodyNotContains(&gateway, 0, "\"type\":\"file\"");
    try expectBodyContains(&gateway, 1, "\"type\":\"file\"");
    try expectBodyNotContains(&gateway, 1, source_path);
    try expectBodyContains(&gateway, 2, "path evidence");
    try std.testing.expectEqual(@as(usize, 1), hooks.permission_names.items.len);
    try std.testing.expectEqualStrings("vision", hooks.permission_names.items[0]);
    try std.testing.expectEqual(@as(usize, 1), vision_runtime.execution_count);
    try std.testing.expectEqualStrings("Final path answer", hooks.finish_assistant_text.?);
}

test "processQueuedPrompt traces selected live controls without request payloads" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "provider-options-trace.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "gateway");

    const completions = [_]FakeCompletion{.{ .content = "Done" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("max")};
    const capability_overrides = [_]ModelCapabilityOverride{.{
        .model = "openai/gpt-5.6-sol",
        .capabilities = model_capabilities.resolveCapabilities("openai/gpt-5.6-sol", .{
            .reasoning_efforts = .fromSlice(&efforts),
            .supports_fast_mode = true,
        }),
    }};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.capability_overrides = &capability_overrides;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.fast_mode = true;
    job.agent_settings.effort = types.ReasoningEffort.literal("max");
    job.model = @constCast("openai/gpt-5.6-sol");

    try runFakePrompt(&gateway, &hooks, config, job);
    debug_trace.shutdown();

    const trace = try readTraceFile(alloc, trace_path, 65536);
    defer alloc.free(trace);

    try std.testing.expect(std.mem.find(u8, trace, "event=provider_options") != null);
    try std.testing.expect(std.mem.find(u8, trace, "model=openai/gpt-5.6-sol") != null);
    try std.testing.expect(std.mem.find(u8, trace, "fast_mode=true") != null);
    try std.testing.expect(std.mem.find(u8, trace, "effort=max") != null);
    try std.testing.expect(std.mem.find(u8, trace, "reasoning=selected") != null);
    try std.testing.expect(std.mem.find(u8, trace, "fast=selected") != null);
    try std.testing.expect(std.mem.find(u8, trace, "\"reasoning\"") == null);
    try std.testing.expect(std.mem.find(u8, trace, "api-key") == null);
    try std.testing.expect(std.mem.find(u8, trace, "user prompt") == null);
}

test "processQueuedPrompt omits Fast without catalog support" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "Done" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("high")};
    const capability_overrides = [_]ModelCapabilityOverride{.{
        .model = "anthropic/claude-opus-4.6",
        .capabilities = model_capabilities.resolveCapabilities("anthropic/claude-opus-4.6", .{
            .reasoning_efforts = .fromSlice(&efforts),
        }),
    }};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.capability_overrides = &capability_overrides;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();
    fixture.settings.fast_mode = true;
    fixture.settings.effort = types.ReasoningEffort.literal("high");

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 1), hooks.capability_queries.items.len);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 0, "\"reasoning\":\"high\"");
    try expectRootFieldAbsent(&gateway, 0, "fast");
    try expectBodyContains(&gateway, 0, "\"providerOptions\":{\"gateway\":{\"caching\":\"auto\"}}");
    try expectBodyNotContains(&gateway, 0, "\"maxOutputTokens\"");
}

test "processQueuedPrompt uses one available capability snapshot for compaction and output" {
    const alloc = std.testing.allocator;
    const old_marker = "OLD_ASSISTANT_TEXT_MUST_BE_SUMMARIZED";
    const old_assistant = try alloc.alloc(u8, 96_000);
    defer alloc.free(old_assistant);
    @memset(old_assistant, 'a');
    @memcpy(old_assistant[0..old_marker.len], old_marker);
    var old_steps = [_]types.ToolExecutionStep{.{ .assistant = old_assistant }};
    var history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("OLD_USER_REQUEST_KEPT_EXACTLY") },
            .assistant = @constCast("OLD_FINAL_REPLY_KEPT_EXACTLY"),
            .execution = .{ .tool_steps = &old_steps },
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("NEW_HISTORY_USER") },
            .assistant = @constCast("NEW_HISTORY_ASSISTANT"),
        } },
    };
    const available_overrides = [_]ModelCapabilityOverride{.{
        .model = "anthropic/claude-opus-4.6",
        .capabilities = model_capabilities.resolveCapabilities(
            "anthropic/claude-opus-4.6",
            .{ .context_window = 32_000, .max_output_tokens = 16_000 },
        ),
    }};
    const completions = [_]FakeCompletion{
        .{ .content = "Turn 1\nIn between: The earlier assistant work is summarized." },
        .{ .content = "Done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.available_capability_overrides = &available_overrides;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.history = &history;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 0), hooks.capability_queries.items.len);
    // The older turn exceeds the model's normal 16k input allowance: one
    // summary request, then the continued turn.
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 0, old_marker);
    try expectBodyNotContains(&gateway, 0, "NEW_HISTORY_USER");
    try expectBodyNotContains(&gateway, 0, "NEW_HISTORY_ASSISTANT");
    try expectBodyContains(&gateway, 0, "\"maxOutputTokens\":16000");
    try expectBodyContains(&gateway, 1, "compacted_conversation");
    // The user message and final reply stay exact; the work in between is
    // summarized.
    try expectBodyContains(&gateway, 1, "User 1:\\nOLD_USER_REQUEST_KEPT_EXACTLY");
    try expectBodyContains(&gateway, 1, "Assistant 1, in between:\\nThe earlier assistant work is summarized.");
    try expectBodyContains(&gateway, 1, "Assistant 1, final reply:\\nOLD_FINAL_REPLY_KEPT_EXACTLY");
    try expectBodyNotContains(&gateway, 1, old_marker);
    try expectBodyContains(&gateway, 1, "NEW_HISTORY_USER");
    try expectBodyContains(&gateway, 1, "NEW_HISTORY_ASSISTANT");
    try expectBodyContains(&gateway, 1, "\"maxOutputTokens\":16000");
}

test "a turn whose compaction cuts out the only text in another script does not hold its reply, through the turn loop" {
    const alloc = std.testing.allocator;
    const han = "中文中文中文中文中文中文中文中文中文中文中文中文中文中文中文中文";
    const old_assistant = try alloc.alloc(u8, han.len * 1_000);
    defer alloc.free(old_assistant);
    for (0..1_000) |i| @memcpy(old_assistant[i * han.len ..][0..han.len], han);
    const old_user = try alloc.alloc(u8, 48_000);
    defer alloc.free(old_user);
    @memset(old_user, 'u');
    var old_steps = [_]types.ToolExecutionStep{.{ .assistant = old_assistant }};
    var history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = old_user },
            .assistant = @constCast("old final reply"),
            .execution = .{ .tool_steps = &old_steps },
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("recent user") },
            .assistant = @constCast("recent assistant in plain words"),
        } },
    };
    for ([_]bool{ true, false }) |compacts| {
        const overrides = [_]ModelCapabilityOverride{.{
            .model = "test-model",
            .capabilities = .{ .context_window = if (compacts) 32_000 else 1_000_000, .max_output_tokens = 16_000 },
        }};
        const completions = [_]FakeCompletion{
            .{ .content = test_support.compactionNotes("The earlier assistant work is summarized.") },
            .{ .content = "Done" },
        };
        var gateway = FakeGateway.init(alloc, if (compacts) &completions else completions[1..]);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.available_capability_overrides = &overrides;
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.model = @constCast("test-model");
        job.prompt = @constCast("Please go on with the plain English summary of the work.");
        job.history = &history;
        runtime_orchestrator.test_last_language_hold = null;
        try runFakePrompt(&gateway, &hooks, fixture.config(), job);
        try std.testing.expectEqual(@as(usize, if (compacts) 2 else 1), gateway.request_models.items.len);
        // Carried, the other script holds the reply; cut out, it does not.
        try std.testing.expectEqual(@as(?bool, !compacts), runtime_orchestrator.test_last_language_hold);
    }
}

test "processQueuedPrompt compacts with the selected working model" {
    const alloc = std.testing.allocator;
    const old_user = try alloc.alloc(u8, 48_000);
    defer alloc.free(old_user);
    @memset(old_user, 'u');
    const old_assistant = try alloc.alloc(u8, 48_000);
    defer alloc.free(old_assistant);
    @memset(old_assistant, 'a');
    var old_steps = [_]types.ToolExecutionStep{.{ .assistant = old_assistant }};
    var history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = old_user },
            .assistant = @constCast("old final reply"),
            .execution = .{ .tool_steps = &old_steps },
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("recent user") },
            .assistant = @constCast("recent assistant"),
        } },
    };
    const cases = [_]struct {
        provider: model_provider.ProviderId,
        credential_source: types.CredentialSource,
        working_model: []const u8,
    }{
        .{
            .provider = .codex,
            .credential_source = .chatgpt_subscription,
            .working_model = "gpt-5.6-sol",
        },
        .{
            .provider = .grok,
            .credential_source = .grok_subscription,
            .working_model = "grok-4.6",
        },
        .{
            .provider = .gateway,
            .credential_source = .ai_gateway_api_key,
            .working_model = "zai/glm-5.2",
        },
        .{
            .provider = .gateway,
            .credential_source = .ai_gateway_api_key,
            .working_model = "moonshotai/kimi-k3",
        },
    };
    for (cases) |case| {
        const available_overrides = [_]ModelCapabilityOverride{.{
            .model = case.working_model,
            .capabilities = .{ .context_window = 32_000, .max_output_tokens = 16_000 },
        }};
        const completions = [_]FakeCompletion{
            .{ .content = test_support.compactionNotes("The earlier assistant work is summarized.") },
            .{ .content = "Done" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.available_capability_overrides = &available_overrides;
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.provider = case.provider;
        job.credential_source = case.credential_source;
        job.model = @constCast(case.working_model);
        job.history = &history;

        try runFakePrompt(&gateway, &hooks, fixture.config(), job);

        try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
        for (gateway.request_models.items) |model| try std.testing.expectEqualStrings(case.working_model, model);
        try std.testing.expectEqualStrings("Done", hooks.finish_assistant_text.?);
    }

    const unavailable_capabilities = [_]ModelCapabilityOverride{.{
        .model = "anthropic/claude-opus-4.6",
        .capabilities = .{ .context_window = 32_000, .max_output_tokens = 16_000 },
    }};
    const unused = [_]FakeCompletion{.{ .content = "must not run" }};
    var unavailable_gateway = FakeGateway.init(alloc, &unused);
    defer unavailable_gateway.deinit();
    var unavailable_hooks = FakeAgentRuntimeDeps.init(alloc);
    unavailable_hooks.available_capability_overrides = &unavailable_capabilities;
    defer unavailable_hooks.deinit();
    var unavailable_fixture = PromptFixture{};
    var unavailable_job = unavailable_fixture.job();
    unavailable_job.provider = .codex;
    unavailable_job.credential_source = .ai_gateway_api_key;
    unavailable_job.history = &history;

    try std.testing.expectError(
        error.ContextCompactionUnavailable,
        runFakePrompt(
            &unavailable_gateway,
            &unavailable_hooks,
            unavailable_fixture.config(),
            unavailable_job,
        ),
    );
    try std.testing.expectEqual(@as(usize, 0), unavailable_gateway.request_models.items.len);
}

const gpt6_efforts = [_]types.ReasoningEffort{
    types.ReasoningEffort.literal("low"),
    types.ReasoningEffort.literal("medium"),
    types.ReasoningEffort.literal("high"),
    types.ReasoningEffort.literal("xhigh"),
};

/// A finished turn that asked for `effort`, as a GPT-6 session saves it.
fn turnThatAsked(effort: ?types.ReasoningEffort) HistoryTurn {
    return .{ .assistant = .{
        .user = .{ .text = @constCast("earlier request") },
        .assistant = @constCast("earlier answer"),
        .execution = .{ .turn_effort = effort },
    } };
}

fn expectSavedEffort(hooks: *const FakeAgentRuntimeDeps, asked: ?[]const u8, update: ?[]const u8) !void {
    const execution = hooks.history_turns.items[hooks.history_turns.items.len - 1].assistant.execution;
    if (asked) |label| try std.testing.expectEqualStrings(label, execution.turn_effort.?.label()) else try std.testing.expect(execution.turn_effort == null);
    if (update) |label| try std.testing.expectEqualStrings(label, execution.effort_update.?.label()) else try std.testing.expect(execution.effort_update == null);
}

const effort_update_low = "{\"role\":\"system\",\"content\":\"\",\"providerOptions\":{\"openai\":{\"reasoningEffortUpdate\":\"low\"}}}";

test "a GPT-6 turn keeps the session's first effort on the request, adds an update for its own, and saves it" {
    const alloc = std.testing.allocator;
    const model = "openai/gpt-6.1-sol";
    const overrides = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = 400_000, .reasoning_efforts = .fromSlice(&gpt6_efforts) } }};
    const completions = [_]FakeCompletion{.{ .content = "Done" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &overrides;
    hooks.capability_overrides = &overrides;
    var history = [_]HistoryTurn{turnThatAsked(types.ReasoningEffort.literal("high"))};
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.effort = types.ReasoningEffort.literal("low");
    job.model = @constCast(model);
    job.history = &history;

    try runFakePrompt(&gateway, &hooks, config, job);

    try expectBodyContains(&gateway, 0, "\"reasoning\":\"high\"");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, gateway.request_bodies.items[0], "reasoningEffortUpdate"));
    const order = [_][]const u8{ "earlier answer", effort_update_low, "user prompt" };
    try expectBodyContainsInOrder(&gateway, 0, &order);
    try expectSavedEffort(&hooks, "low", "low");
}

/// A GPT-6 session that asked for high, then for low and sent that update.
fn highThenLowHistory() [2]HistoryTurn {
    var lowered = turnThatAsked(types.ReasoningEffort.literal("low"));
    lowered.assistant.execution.effort_update = types.ReasoningEffort.literal("low");
    return .{ turnThatAsked(types.ReasoningEffort.literal("high")), lowered };
}

test "a GPT-6 turn at the default effort looks up the efforts the model lists, so it keeps the anchor and the saved update and sends medium (D106)" {
    const alloc = std.testing.allocator;
    const model = "openai/gpt-6.1-sol";
    // What a host that loaded no catalog knows: the context window, no efforts.
    const available = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = 400_000 } }};
    const resolved = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = 400_000, .reasoning_efforts = .fromSlice(&gpt6_efforts) } }};
    const completions = [_]FakeCompletion{.{ .content = "Done" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &available;
    hooks.capability_overrides = &resolved;
    var history = highThenLowHistory();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.effort = .auto;
    job.model = @constCast(model);
    job.history = &history;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 1), hooks.capability_queries.items.len);
    try expectBodyContains(&gateway, 0, "\"reasoning\":\"high\"");
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, gateway.request_bodies.items[0], "reasoningEffortUpdate"));
    const effort_update_medium = "{\"role\":\"system\",\"content\":\"\",\"providerOptions\":{\"openai\":{\"reasoningEffortUpdate\":\"medium\"}}}";
    const order = [_][]const u8{ effort_update_low, "earlier answer", effort_update_medium, "user prompt" };
    try expectBodyContainsInOrder(&gateway, 0, &order);
    try expectSavedEffort(&hooks, "auto", "medium");
}

test "a GPT-6 turn whose model still lists no efforts after the lookup traces the saved effort state its request leaves out (D106, R3.8)" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "effort-trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "agent");

    const model = "openai/gpt-6.1-sol";
    // The catalog failed or does not list the model: no efforts either way.
    const unlisted = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = 400_000 } }};
    const completions = [_]FakeCompletion{.{ .content = "Done" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &unlisted;
    hooks.capability_overrides = &unlisted;
    var history = highThenLowHistory();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.effort = .auto;
    job.model = @constCast(model);
    job.history = &history;

    try runFakePrompt(&gateway, &hooks, config, job);
    debug_trace.shutdown();

    // The request goes as before: no anchor, no update.
    try std.testing.expectEqual(@as(usize, 1), hooks.capability_queries.items.len);
    try expectBodyNotContains(&gateway, 0, "\"reasoning\"");
    try expectBodyNotContains(&gateway, 0, "reasoningEffortUpdate");
    try expectSavedEffort(&hooks, "auto", null);
    const trace = try readTraceFile(alloc, trace_path, 65536);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "effort state left out model=openai/gpt-6.1-sol anchor=high saved_updates=1 reason=") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "effort state left out"));
}

test "a GPT-6 turn with no saved effort state traces nothing when the model lists no efforts" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "effort-trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "agent");

    const model = "openai/gpt-6.1-sol";
    const unlisted = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = 400_000 } }};
    const completions = [_]FakeCompletion{.{ .content = "Done" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &unlisted;
    hooks.capability_overrides = &unlisted;
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.effort = .auto;
    job.model = @constCast(model);

    try runFakePrompt(&gateway, &hooks, config, job);
    debug_trace.shutdown();

    const trace = try readTraceFile(alloc, trace_path, 65536);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "effort state left out") == null);
}

/// The 400 the AI Gateway returns when it sends a GPT-6 request on to a
/// fallback provider that takes no effort update messages, as it did live.
const effort_update_refusal =
    \\{"error":{"message":"Configuration updates are only supported by GPT-6 and later models","type":"AI_UnsupportedFunctionalityError","param":{"error":"Configuration updates are only supported by GPT-6 and later models","statusCode":400,"name":"AI_UnsupportedFunctionalityError","message":"Configuration updates are only supported by GPT-6 and later models","functionality":"Message-level reasoningEffortUpdate","type":"AI_UnsupportedFunctionalityError"}},"providerMetadata":{"gateway":{"routing":{"originalModelId":"openai/gpt-6.1-sol","resolvedProvider":"openai","fallbacksAvailable":["bedrock"],"modelAttempts":[{"canonicalSlug":"openai/gpt-6.1-sol","success":false,"providerAttempts":[{"provider":"openai","success":false,"error":"Rate limit reached.","statusCode":429},{"provider":"bedrock","success":false,"error":"Configuration updates are only supported by GPT-6 and later models"}]}]}}}}
;

/// A GPT-6 turn that asks for `asked` after a turn at high, on a gateway that
/// answers `completions` in order.
fn runRefusedTurn(gateway: *FakeGateway, hooks: *FakeAgentRuntimeDeps, history: []HistoryTurn, comptime asked: []const u8) !void {
    const model = "openai/gpt-6.1-sol";
    const overrides = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = 400_000, .reasoning_efforts = .fromSlice(&gpt6_efforts) } }};
    hooks.available_capability_overrides = &overrides;
    hooks.capability_overrides = &overrides;
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.effort = types.ReasoningEffort.literal(asked);
    job.model = @constCast(model);
    job.history = history;
    try runFakePrompt(gateway, hooks, config, job);
}

/// The turn ended as failed on the fallback's HTTP 400 refusal.
fn expectRefusalEndedTurn(hooks: *const FakeAgentRuntimeDeps) !void {
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
    try std.testing.expectEqual(std.http.Status.bad_request, hooks.http_status.?);
    try std.testing.expect(std.mem.find(u8, hooks.http_detail.?, "Configuration updates are only supported") != null);
}

test "a GPT-6 request whose effort update the Gateway's fallback refuses goes again once without it, and the next turn sends it again (D106)" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .bad_request, .err_body = effort_update_refusal },
        .{ .content = "Done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var history = [_]HistoryTurn{turnThatAsked(types.ReasoningEffort.literal("high"))};

    try runRefusedTurn(&gateway, &hooks, &history, "low");

    // The turn answers. The first request names the anchor with the update;
    // the one sent again names the turn's own effort with no update.
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 0, "\"reasoning\":\"high\"");
    try expectBodyContains(&gateway, 0, effort_update_low);
    try expectBodyContains(&gateway, 1, "\"reasoning\":\"low\"");
    try expectBodyNotContains(&gateway, 1, "reasoningEffortUpdate");
    try expectBodyContains(&gateway, 1, "user prompt");
    try std.testing.expectEqualStrings("Done", hooks.history_turns.items[hooks.history_turns.items.len - 1].assistant.assistant);
    // The turn keeps the effort and the update it decided.
    try expectSavedEffort(&hooks, "low", "low");

    // The next turn's request has the anchor and the saved update again.
    const next_completions = [_]FakeCompletion{.{ .content = "Again" }};
    var next_gateway = FakeGateway.init(alloc, &next_completions);
    defer next_gateway.deinit();
    var next_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer next_hooks.deinit();
    var saved = [_]HistoryTurn{ history[0], hooks.history_turns.items[hooks.history_turns.items.len - 1] };
    try runRefusedTurn(&next_gateway, &next_hooks, &saved, "low");
    try std.testing.expectEqual(@as(usize, 1), next_gateway.request_bodies.items.len);
    try expectBodyContains(&next_gateway, 0, "\"reasoning\":\"high\"");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, next_gateway.request_bodies.items[0], "reasoningEffortUpdate"));
    try expectBodyContains(&next_gateway, 0, effort_update_low);
}

test "a GPT-6 request with no effort update that gets the same refusal is not sent again without updates (D106)" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .bad_request, .err_body = effort_update_refusal },
        .{ .content = "Done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var history = [_]HistoryTurn{turnThatAsked(types.ReasoningEffort.literal("high"))};

    // The turn asks for the anchor's effort, so its request has no update,
    // and the refusal ends the turn like any other rejected request.
    try runRefusedTurn(&gateway, &hooks, &history, "high");

    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try expectBodyNotContains(&gateway, 0, "reasoningEffortUpdate");
    try expectRefusalEndedTurn(&hooks);
}

test "a GPT-6 request sent again without its effort updates that fails again is not sent a third time (D106)" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .bad_request, .err_body = effort_update_refusal },
        .{ .status = .bad_request, .err_body = effort_update_refusal },
        .{ .content = "Done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var history = [_]HistoryTurn{turnThatAsked(types.ReasoningEffort.literal("high"))};

    // The second refusal ends the turn like any other rejected request.
    try runRefusedTurn(&gateway, &hooks, &history, "low");

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 0, effort_update_low);
    try expectBodyNotContains(&gateway, 1, "reasoningEffortUpdate");
    try expectRefusalEndedTurn(&hooks);
}

test "a GPT-6 session saved with bound turns kept after fx's summary writes a new summary first, then runs at the asked effort with no summarized update (D106)" {
    const alloc = std.testing.allocator;
    const model = "openai/gpt-6.1-sol";
    const effort = types.ReasoningEffort.literal;
    const overrides = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = 400_000, .reasoning_efforts = .fromSlice(&gpt6_efforts) } }};
    const completions = [_]FakeCompletion{.{ .content = "Done" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &overrides;
    hooks.capability_overrides = &overrides;
    // What an older fx saved: its own summary, then two raw turns it kept
    // whose reasoning GPT-6 binds. The first started the session at high;
    // the second asked for xhigh with an update.
    const replay: types.ProviderReplay = .{ .source = .{ .provider = .gateway, .model = model }, .parts_json = "[]" };
    var history = [_]HistoryTurn{
        .{ .compacted_summary = .{ .summary = @constCast("fx-compactor-v1\n{\"earlier\":\"e\"}"), .removed_turn_count = 1, .compaction_count = 1, .kept_turns = 2 } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("kept request one") },
            .assistant = @constCast("kept answer one"),
            .provider_replay = replay,
            .execution = .{ .turn_effort = effort("high") },
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("kept request two") },
            .assistant = @constCast("kept answer two"),
            .provider_replay = replay,
            .execution = .{ .turn_effort = effort("xhigh"), .effort_update = effort("xhigh") },
        } },
    };
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.effort = effort("low");
    job.model = @constCast(model);
    job.history = &history;

    try runFakePrompt(&gateway, &hooks, config, job);

    // The kept turns hold no tool step, so fx's new summary of them is their
    // exact text and needs no model call. The one request starts with it and
    // sends no kept turn raw.
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 0, "compacted_conversation");
    try expectBodyNotContains(&gateway, 0, "\"role\":\"assistant\"");
    // The turn decides again after it: no kept turn is left, so the request
    // names the asked effort, and no summarized turn's update is sent.
    try expectBodyContains(&gateway, 0, "\"reasoning\":\"low\"");
    try expectBodyNotContains(&gateway, 0, "reasoningEffortUpdate");
    try expectBodyContains(&gateway, 0, "user prompt");
    try std.testing.expectEqual(@as(usize, 2), hooks.history_turns.items.len);
    try std.testing.expectEqual(HistoryTurn.compacted_summary, std.meta.activeTag(hooks.history_turns.items[0]));
    try expectSavedEffort(&hooks, "low", null);
}

test "steering while the hooks before a refold run keeps the refold, so the steered request starts with fx's new summary" {
    const alloc = std.testing.allocator;
    const model = "openai/gpt-6.1-sol";
    const overrides = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = 400_000, .reasoning_efforts = .fromSlice(&gpt6_efforts) } }};
    const completions = [_]FakeCompletion{
        .{ .content = "Turn in progress\nIn between: The person steered before the first request." },
        steered_reply,
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    // Steering comes as the first request is built, by a build that does not
    // look at the cancel, so the PreCompact hooks' check is the first to see
    // it, as when it comes while they run.
    gateway.build_sees_cancel = false;
    gateway.cancel_build_after_requests = 0;
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &overrides;
    hooks.capability_overrides = &overrides;
    const steering = [_][]const u8{"STEER_BEFORE_REFOLD"};
    var fixture = PromptFixture{};
    hooks.immediate_steering_messages = &steering;
    hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
    // An older fx's summary, then a raw turn it kept whose reasoning GPT-6
    // binds, so the turn writes a new summary before its first request.
    const replay: types.ProviderReplay = .{ .source = .{ .provider = .gateway, .model = model }, .parts_json = "[]" };
    var history = [_]HistoryTurn{
        .{ .compacted_summary = .{ .summary = @constCast("fx-compactor-v1\n{\"earlier\":\"e\"}"), .removed_turn_count = 1, .compaction_count = 1, .kept_turns = 1 } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("kept request") },
            .assistant = @constCast("KEPT_BOUND_ANSWER"),
            .provider_replay = replay,
        } },
    };
    var job = fixture.job();
    job.model = @constCast(model);
    job.history = &history;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    // The steering joins the same step, which writes the new summary first,
    // with notes on the turn in progress that now holds the steering. The
    // request after it sends that summary and the steering, and no kept turn
    // raw.
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContainsInOrder(&gateway, 1, &.{ "compacted_conversation", "STEER_BEFORE_REFOLD" });
    try expectBodyNotContains(&gateway, 1, "\"role\":\"assistant\"");
    try std.testing.expectEqualStrings("STEERED_DONE", hooks.finish_assistant_text.?);
}

/// Six finished GPT-6 turns that started the session at high, so a
/// compaction has older turns to cut. The second asked for xhigh and saved
/// its update, so the compacted part holds one update message.
fn turnsAtHigh() [6]HistoryTurn {
    var turns: [6]HistoryTurn = @splat(turnThatAsked(types.ReasoningEffort.literal("high")));
    turns[1].assistant.execution.turn_effort = types.ReasoningEffort.literal("xhigh");
    turns[1].assistant.execution.effort_update = types.ReasoningEffort.literal("xhigh");
    return turns;
}

const openai_compaction_block = "[{\"type\":\"custom\",\"kind\":\"openai.compaction\",\"providerOptions\":{\"openai\":{\"itemId\":\"cmp_1\",\"encryptedContent\":\"x\"}}}]";

/// The provider compaction request is request `index`, names the session's
/// first effort, and its saved block says so too (D106).
fn expectCompactionNamesAnchor(gateway: *FakeGateway, hooks: *const FakeAgentRuntimeDeps, index: usize, comptime anchor: []const u8) !void {
    try expectBodyContains(gateway, index, "\"compactionTrigger\":true");
    try expectBodyContains(gateway, index, "\"reasoning\":\"" ++ anchor ++ "\"");
    var saved: ?[]const u8 = null;
    for (hooks.history_turns.items) |turn| switch (turn) {
        .compacted_summary => |summary| saved = summary.summary,
        else => {},
    };
    try std.testing.expect(std.mem.find(u8, saved.?, "\"reasoning_anchor\":\"" ++ anchor ++ "\"") != null);
}

test "a GPT-6 compaction during the lower-effort resend after a cut reply names the session's first effort it saves (D106)" {
    const alloc = std.testing.allocator;
    const model = "openai/gpt-6.1-sol";
    const overrides = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = 400_000, .reasoning_efforts = .fromSlice(&gpt6_efforts) } }};
    // The cut reply reports a nearly full window, so the resend compacts.
    const completions = [_]FakeCompletion{
        .{ .finish_reason = .length, .usage = .{ .input_tokens = 390_000 } },
        .{ .content = "Compacted.", .provider_state_json = openai_compaction_block },
        .{ .content = "Done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    gateway.allow_compaction_reply_tail = true;
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &overrides;
    hooks.capability_overrides = &overrides;
    var history = turnsAtHigh();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.effort = types.ReasoningEffort.literal("medium");
    job.model = @constCast(model);
    job.history = &history;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 0, "\"reasoning\":\"high\"");
    try expectCompactionNamesAnchor(&gateway, &hooks, 1, "high");
    // The compacted part goes as the agent's requests sent it, update included.
    try expectBodyContains(&gateway, 1, "\"reasoningEffortUpdate\":\"xhigh\"");
    // The block leads the resend, and the resend itself keeps its lowered effort and sends no update.
    try expectBodyContains(&gateway, 2, "cmp_1");
    try expectBodyNotContains(&gateway, 2, "\"reasoning\":\"high\"");
    try expectBodyNotContains(&gateway, 2, "reasoningEffortUpdate");
}

test "a GPT-6 compaction while a request goes again without its refused updates names the session's first effort it saves, with no update (D106)" {
    const alloc = std.testing.allocator;
    const model = "openai/gpt-6.1-sol";
    const overrides = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = 400_000, .reasoning_efforts = .fromSlice(&gpt6_efforts) } }};
    const completions = [_]FakeCompletion{
        .{ .status = .bad_request, .err_body = effort_update_refusal },
        .{ .content = "Compacted.", .provider_state_json = openai_compaction_block },
        .{ .content = "Done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    gateway.allow_compaction_reply_tail = true;
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &overrides;
    hooks.capability_overrides = &overrides;
    // A /compact arrives while the refused request is sent again.
    hooks.compact_on_retrying = true;
    var history = turnsAtHigh();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.effort = types.ReasoningEffort.literal("medium");
    job.model = @constCast(model);
    job.history = &history;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 0, "\"reasoningEffortUpdate\":\"medium\"");
    try expectCompactionNamesAnchor(&gateway, &hooks, 1, "high");
    // The fallback refused updates, so the compaction request sends none,
    // as the compaction's own resend does (text_completion.zig compactWithProvider).
    try expectBodyNotContains(&gateway, 1, "reasoningEffortUpdate");
    // The block leads the resend, and the resend itself names the step's own effort with no update.
    try expectBodyContains(&gateway, 2, "cmp_1");
    try expectBodyContains(&gateway, 2, "\"reasoning\":\"medium\"");
    try expectBodyNotContains(&gateway, 2, "reasoningEffortUpdate");
}

test "a Claude turn sends its own effort on the request, with no update, and saves none" {
    const alloc = std.testing.allocator;
    const model = "anthropic/claude-fable-5.2";
    const overrides = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = 400_000, .reasoning_efforts = .fromSlice(&gpt6_efforts) } }};
    const completions = [_]FakeCompletion{.{ .content = "Done" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &overrides;
    hooks.capability_overrides = &overrides;
    // A turn saved while the session was on GPT-6.
    var history = [_]HistoryTurn{turnThatAsked(types.ReasoningEffort.literal("high"))};
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.effort = types.ReasoningEffort.literal("low");
    job.model = @constCast(model);
    job.history = &history;

    try runFakePrompt(&gateway, &hooks, config, job);

    try expectBodyContains(&gateway, 0, "\"reasoning\":\"low\"");
    try expectBodyNotContains(&gateway, 0, "reasoningEffortUpdate");
    try expectSavedEffort(&hooks, null, null);
}

test "a GPT-6 resend after an empty cut reply sends the lowered effort alone, and the next step returns to the anchor" {
    const alloc = std.testing.allocator;
    const model = "openai/gpt-6.1-sol";
    const overrides = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = 400_000, .reasoning_efforts = .fromSlice(&gpt6_efforts) } }};
    const calls = [_]ToolCall{toolCall("call_1", "read_file", "{\"path\":\"a\"}")};
    const completions = [_]FakeCompletion{
        .{ .finish_reason = .length },
        .{ .tool_calls = &calls },
        .{ .content = "Done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &overrides;
    hooks.capability_overrides = &overrides;
    var history = [_]HistoryTurn{turnThatAsked(types.ReasoningEffort.literal("high"))};
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.effort = types.ReasoningEffort.literal("medium");
    job.model = @constCast(model);
    job.history = &history;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    const update_medium = "\"reasoningEffortUpdate\":\"medium\"";
    try expectBodyContains(&gateway, 0, "\"reasoning\":\"high\"");
    try expectBodyContains(&gateway, 0, update_medium);
    // The resend is today's request: the lowered effort, and no update.
    try expectBodyContains(&gateway, 1, "\"reasoning\":\"low\"");
    try expectBodyNotContains(&gateway, 1, "reasoningEffortUpdate");
    // The next step sends the anchor and the same update again.
    try expectBodyContains(&gateway, 2, "\"reasoning\":\"high\"");
    try expectBodyContains(&gateway, 2, update_medium);
    try expectSavedEffort(&hooks, "medium", "medium");
}

const switch_claude = "anthropic/claude-fable-5.2";
const switch_other_gpt6 = "openai/gpt-6-sol";
const switch_overrides = [_]ModelCapabilityOverride{
    .{ .model = "openai/gpt-6.1-sol", .capabilities = .{ .context_window = 400_000, .reasoning_efforts = .fromSlice(&gpt6_efforts) } },
    .{ .model = switch_other_gpt6, .capabilities = .{ .context_window = 400_000, .reasoning_efforts = .fromSlice(&gpt6_efforts) } },
    .{ .model = switch_claude, .capabilities = .{ .context_window = 400_000, .reasoning_efforts = .fromSlice(&gpt6_efforts) } },
};
const switch_model_after_credits = [_]runtime_deps.OutOfCreditsChoice{.switch_model};

/// A subagent turn on `from` that asks for low after a turn at high. Its
/// first request runs out of credits, the person picks `to` on the card, and
/// the request goes on there (`orchestrator.zig` applyContinuedSelection).
fn runSwitchedSubagentTurn(gateway: *FakeGateway, hooks: *FakeAgentRuntimeDeps, from: []const u8, to: []const u8) !void {
    var history = [_]HistoryTurn{turnThatAsked(types.ReasoningEffort.literal("high"))};
    hooks.available_capability_overrides = &switch_overrides;
    hooks.capability_overrides = &switch_overrides;
    hooks.out_of_credits_choices = &switch_model_after_credits;
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var pick_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    pickForSubagentWait(hooks, &config, &continue_flag, &pick_flag, to, null);
    var job = fixture.job();
    job.agent_settings.effort = types.ReasoningEffort.literal("low");
    job.model = @constCast(from);
    job.history = &history;
    try runFakePrompt(gateway, hooks, config, job);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqualStrings(from, gateway.request_models.items[0]);
    try std.testing.expectEqualStrings(to, gateway.request_models.items[1]);
}

test "a GPT-6 subagent turn that goes on on Claude sends Claude its own effort and no update (D106)" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .forbidden, .err_body = out_of_credits_body },
        .{ .content = "Done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();

    try runSwitchedSubagentTurn(&gateway, &hooks, "openai/gpt-6.1-sol", switch_claude);

    try expectBodyContains(&gateway, 0, "\"reasoning\":\"high\"");
    try expectBodyContains(&gateway, 0, effort_update_low);
    try expectBodyContains(&gateway, 1, "\"reasoning\":\"low\"");
    try expectBodyNotContains(&gateway, 1, "\"reasoning\":\"high\"");
    try expectBodyNotContains(&gateway, 1, "reasoningEffortUpdate");
}

test "a Claude subagent turn that goes on on GPT-6 sends its own effort, as before (D106)" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .forbidden, .err_body = out_of_credits_body },
        .{ .content = "Done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();

    try runSwitchedSubagentTurn(&gateway, &hooks, switch_claude, "openai/gpt-6.1-sol");

    for (0..2) |index| {
        try expectBodyContains(&gateway, index, "\"reasoning\":\"low\"");
        try expectBodyNotContains(&gateway, index, "reasoningEffortUpdate");
    }
    try expectSavedEffort(&hooks, null, null);
}

test "a GPT-6 subagent turn that goes on on another GPT-6 model keeps the anchor and its update (D106)" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .forbidden, .err_body = out_of_credits_body },
        .{ .content = "Done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();

    try runSwitchedSubagentTurn(&gateway, &hooks, "openai/gpt-6.1-sol", switch_other_gpt6);

    const order = [_][]const u8{ "earlier answer", effort_update_low, "user prompt" };
    for (0..2) |index| {
        try expectBodyContains(&gateway, index, "\"reasoning\":\"high\"");
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, gateway.request_bodies.items[index], "reasoningEffortUpdate"));
        try expectBodyContainsInOrder(&gateway, index, &order);
    }
    try expectSavedEffort(&hooks, "low", "low");
}

test "a resumed GPT-6 request names the anchor its decision read, without the resume it replaces (D106)" {
    const alloc = std.testing.allocator;
    const model = "openai/gpt-6.1-sol";
    const overrides = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = 400_000, .reasoning_efforts = .fromSlice(&gpt6_efforts) } }};
    const completions = [_]FakeCompletion{.{ .content = "Done" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &overrides;
    hooks.capability_overrides = &overrides;
    // A turn on another model saved no effort; then a resume that asked for
    // medium stopped before it ran anything. This resume replaces it, so no
    // request sends it, and the session's first effort is this turn's own.
    var history = [_]HistoryTurn{
        turnThatAsked(null),
        .{ .interrupted = .{
            .user = .{ .text = @constCast(session_runtime.resumed_request_prompt) },
            .execution = .{ .turn_effort = types.ReasoningEffort.literal("medium"), .effort_update = types.ReasoningEffort.literal("medium") },
        } },
    };
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.effort = types.ReasoningEffort.literal("high");
    job.model = @constCast(model);
    job.prompt = @constCast(session_runtime.resumed_request_prompt);
    job.resumed.request = .{};
    job.history = &history;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 0, "\"reasoning\":\"high\"");
    try expectBodyNotContains(&gateway, 0, "\"reasoning\":\"medium\"");
    try expectBodyNotContains(&gateway, 0, "reasoningEffortUpdate");
    try expectSavedEffort(&hooks, "high", null);
}

test "a recovered GPT-6 turn sends the update its first attempt saved, not the effort set since (D106)" {
    const alloc = std.testing.allocator;
    const model = "openai/gpt-6.1-sol";
    const overrides = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = 400_000, .reasoning_efforts = .fromSlice(&gpt6_efforts) } }};
    var history = [_]HistoryTurn{turnThatAsked(types.ReasoningEffort.literal("high"))};
    const first_completions = [_]FakeCompletion{.{ .content = "Done" }};
    var gateway = FakeGateway.init(alloc, &first_completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.enable_recovery_checkpoint = true;
    hooks.available_capability_overrides = &overrides;
    hooks.capability_overrides = &overrides;
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.effort = types.ReasoningEffort.literal("low");
    job.model = @constCast(model);
    job.history = &history;

    try runFakePrompt(&gateway, &hooks, config, job);

    var checkpoint = try hooks.recovery_checkpoints.items[0].dupe(alloc);
    defer checkpoint.deinit(alloc);
    try std.testing.expectEqualStrings("low", checkpoint.execution.effort_update.?.label());

    // The person set xhigh before the turn came back.
    const restored_completions = [_]FakeCompletion{.{ .content = "Recovered" }};
    var restored_gateway = FakeGateway.init(alloc, &restored_completions);
    defer restored_gateway.deinit();
    var restored_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer restored_hooks.deinit();
    restored_hooks.available_capability_overrides = &overrides;
    restored_hooks.capability_overrides = &overrides;
    const restored_config = fixture.config();
    var restored_job = fixture.job();
    restored_job.agent_settings.effort = types.ReasoningEffort.literal("xhigh");
    restored_job.model = @constCast(model);
    restored_job.history = &history;
    restored_job.resumed.checkpoint = checkpoint;

    try runFakePrompt(&restored_gateway, &restored_hooks, restored_config, restored_job);

    try expectBodyContains(&restored_gateway, 0, "\"reasoning\":\"high\"");
    try expectBodyContains(&restored_gateway, 0, effort_update_low);
    try expectBodyNotContains(&restored_gateway, 0, "xhigh");
    try expectSavedEffort(&restored_hooks, "low", "low");
}

test "a GPT-6 turn whose first request compacts decides its effort again against the new history (D106)" {
    const alloc = std.testing.allocator;
    const model = "openai/gpt-6.1-sol";
    const effort = types.ReasoningEffort.literal;
    const old_assistant = try alloc.alloc(u8, 96_000);
    defer alloc.free(old_assistant);
    @memset(old_assistant, 'a');
    var old_steps = [_]types.ToolExecutionStep{.{ .assistant = old_assistant }};
    // The session started at high; a later turn asked low and saved its
    // update.
    var history = [_]HistoryTurn{
        .{ .assistant = .{ .user = .{ .text = @constCast("older request") }, .assistant = @constCast("older answer"), .execution = .{ .tool_steps = &old_steps, .turn_effort = effort("high") } } },
        .{ .assistant = .{ .user = .{ .text = @constCast("recent request") }, .assistant = @constCast("recent answer"), .execution = .{ .turn_effort = effort("low"), .effort_update = effort("low") } } },
    };
    const overrides = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = 32_000, .max_output_tokens = 16_000, .reasoning_efforts = .fromSlice(&gpt6_efforts) } }};
    const completions = [_]FakeCompletion{
        .{ .content = test_support.compactionNotes("The earlier assistant work is summarized.") },
        .{ .content = "Done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &overrides;
    hooks.capability_overrides = &overrides;
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.effort = effort("medium");
    job.model = @constCast(model);
    job.history = &history;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    // fx's summary took both turns and starts a new prefix, so the turn's
    // own effort is the anchor and it sends no update. Deciding before the
    // compaction gave the anchor high and an update to medium.
    try expectBodyContains(&gateway, 1, "recent answer");
    try expectBodyContains(&gateway, 1, "\"reasoning\":\"medium\"");
    try expectBodyNotContains(&gateway, 1, "reasoningEffortUpdate");
    try expectSavedEffort(&hooks, "medium", null);
}

test "compaction writes the summary with the least reasoning each model accepts" {
    const alloc = std.testing.allocator;
    const old_assistant = try alloc.alloc(u8, 96_000);
    defer alloc.free(old_assistant);
    @memset(old_assistant, 'a');
    var old_steps = [_]types.ToolExecutionStep{.{ .assistant = old_assistant }};
    var history = [_]HistoryTurn{
        .{ .assistant = .{ .user = .{ .text = @constCast("older request") }, .assistant = @constCast("older answer"), .execution = .{ .tool_steps = &old_steps } } },
        .{ .assistant = .{ .user = .{ .text = @constCast("recent request") }, .assistant = @constCast("recent answer") } },
    };
    const effort = types.ReasoningEffort.literal;
    // This model cannot turn reasoning off, so low is the least it takes.
    const primary_efforts = [_]types.ReasoningEffort{ effort("low"), effort("medium"), effort("high"), effort("xhigh"), effort("max") };
    const fallback_efforts = [_]types.ReasoningEffort{ effort("none"), effort("low"), effort("high"), effort("xhigh") };
    const model = "anthropic/claude-opus-5.5";
    const overrides = [_]ModelCapabilityOverride{
        .{ .model = model, .capabilities = .{ .context_window = 32_000, .max_output_tokens = 16_000, .reasoning_efforts = .fromSlice(&primary_efforts) } },
        .{ .model = "openai/gpt-6-sol", .capabilities = .{ .context_window = 400_000, .max_output_tokens = 16_000, .reasoning_efforts = .fromSlice(&fallback_efforts) } },
    };
    // The conversation's model fails the summary, so the fallback writes it.
    const completions = [_]FakeCompletion{
        .{ .status = .bad_request, .err_body = "{\"error\":{\"message\":\"summary rejected\"}}" },
        .{ .content = test_support.compactionNotes("The earlier assistant work is summarized.") },
        .{ .content = "Done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &overrides;
    hooks.capability_overrides = &overrides;
    var fixture = PromptFixture{};
    const config = fixture.config();
    // Strict routing is the user's choice, so the fallback keeps it too.
    const only_bedrock = [_][]const u8{"bedrock"};
    var job = fixture.job();
    job.agent_settings.provider_order = &only_bedrock;
    job.agent_settings.provider_strict = true;
    job.agent_settings.effort = effort("xhigh");
    job.model = @constCast(model);
    job.history = &history;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try std.testing.expectEqualStrings(model, gateway.request_models.items[0]);
    try expectBodyContains(&gateway, 0, "\"reasoning\":\"low\"");
    try expectBodyNotContains(&gateway, 0, "xhigh");
    try expectBodyContains(&gateway, 0, "\"only\":[\"bedrock\"]");
    try std.testing.expectEqualStrings("openai/gpt-6-sol", gateway.request_models.items[1]);
    try expectBodyContains(&gateway, 1, "\"reasoning\":\"none\"");
    try expectBodyContains(&gateway, 1, "\"only\":[\"bedrock\"]");
    // The conversation itself keeps its own effort.
    try std.testing.expectEqualStrings(model, gateway.request_models.items[2]);
    try expectBodyContains(&gateway, 2, "\"reasoning\":\"xhigh\"");
    try std.testing.expectEqualStrings("Done", hooks.finish_assistant_text.?);
}

test "processQueuedPrompt projects bounded output limits into gateway requests" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        context_window: ?u32,
        max_output_tokens: ?u32,
        expected_json: ?[]const u8,
    }{
        .{ .context_window = 256_000, .max_output_tokens = 32_000, .expected_json = "\"maxOutputTokens\":32000" },
        .{ .context_window = 1_048_576, .max_output_tokens = 1_048_576, .expected_json = "\"maxOutputTokens\":65536" },
        .{ .context_window = 256_000, .max_output_tokens = null, .expected_json = null },
    };

    for (cases) |case| {
        const available_overrides = [_]ModelCapabilityOverride{.{
            .model = "provider/model",
            .capabilities = .{
                .context_window = case.context_window,
                .max_output_tokens = case.max_output_tokens,
            },
        }};
        const completions = [_]FakeCompletion{.{ .content = "Done" }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.available_capability_overrides = &available_overrides;
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.model = @constCast("provider/model");

        try runFakePrompt(&gateway, &hooks, fixture.config(), job);

        try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
        if (case.expected_json) |expected| {
            try expectBodyContains(&gateway, 0, expected);
        } else {
            try expectBodyNotContains(&gateway, 0, "\"maxOutputTokens\"");
        }
        try std.testing.expectEqual(case.context_window, available_overrides[0].capabilities.context_window);
        try std.testing.expectEqual(case.max_output_tokens, available_overrides[0].capabilities.max_output_tokens);
    }
}

test "processQueuedPrompt semantically compacts history at eighty percent and continues" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);

    const first_calls = [_]ToolCall{toolCall(
        "auto_compact_1",
        "read_file",
        "{\"path\":\"first.txt\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .content = "Turn 1\nIn between: Finish after the verified read and return the result." },
        .{ .tool_calls = &first_calls },
        .{ .content = "Automatic compaction complete." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    const model = "provider/automatic-compaction";
    const available_overrides = [_]ModelCapabilityOverride{.{
        .model = model,
        .capabilities = .{ .context_window = 45_000 },
    }};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.available_capability_overrides = &available_overrides;
    defer hooks.deinit();
    hooks.permission_decisions = &.{.once};
    hooks.exec_plans = &.{.{ .result = .{ .model_output = "AUTO_RESULT_SENTINEL" } }};
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    config.host_instructions = "AUTO_COMPACTION_HOST_INSTRUCTIONS";
    config.skill_catalog = .{ .skills = &.{.{
        .name = "auto-compaction-workflow",
        .description = "Keep the selected workflow available during compaction.",
        .path = "/skills/auto-compaction-workflow",
        .source = .global_fx,
    }} };
    var job = fixture.job();
    job.model = @constCast(model);
    var restored_calls = [_]ToolCall{toolCall(
        "auto_restored_1",
        "read_file",
        "{\"path\":\"restored.txt\"}",
    )};
    var restored_results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("auto_restored_1"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("AUTO_RESTORED_AVAILABLE_BYTES"),
        .output_bytes = 100,
        .stored_output_bytes = 29,
        .truncated = true,
    }};
    var restored_steps = [_]types.ToolExecutionStep{.{
        .assistant = @constCast("AUTO_HISTORY_ASSISTANT_SENTINEL\n" ++ text_utils.repeat("h", 150_000)),
        .tool_calls = &restored_calls,
        .tool_results = &restored_results,
    }};
    var history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("AUTO_HISTORY_USER_SENTINEL") },
            .assistant = @constCast("AUTO_HISTORY_FINAL_SENTINEL"),
            .execution = .{ .tool_steps = &restored_steps },
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("AUTO_RECENT_USER") },
            .assistant = @constCast("AUTO_RECENT_ASSISTANT"),
        } },
    };
    job.history = &history;
    job.unversioned_history_count = history.len;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .compacted_summary);
    try std.testing.expect(hooks.history_turns.items[1] == .assistant);
    try std.testing.expect(std.mem.find(
        u8,
        hooks.history_turns.items[0].compacted_summary.summary,
        "Finish after the verified read",
    ) != null);
    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 0, "AUTO_HISTORY_ASSISTANT_SENTINEL");
    try expectBodyContains(&gateway, 1, "Assistant 1, final reply:\\nAUTO_HISTORY_FINAL_SENTINEL");
    try expectBodyContains(&gateway, 0, "AUTO_RESTORED_AVAILABLE_BYTES");
    try expectBodyContains(&gateway, 0, "AUTO_COMPACTION_HOST_INSTRUCTIONS");
    try expectNotesAfterConversation(&gateway, 0, 1);
    try expectBodyContains(&gateway, 1, "compacted_conversation");
    try expectBodyContains(&gateway, 1, "User 1:\\nAUTO_HISTORY_USER_SENTINEL");
    try std.testing.expect((try prompt_context.measureProviderRequest(alloc, gateway.request_bodies.items[1], .{
        .model = model,
        .messages = &.{},
        .tool_choice = .none,
        .provider_options = .{},
    })).estimated_input_tokens <= 4_500);
    try expectBodyContains(&gateway, 1, "AUTO_COMPACTION_HOST_INSTRUCTIONS");
    try expectBodyContains(&gateway, 1, "auto-compaction-workflow");
    try expectBodyContains(&gateway, 1, "available_skills");
    try expectBodyNotContains(&gateway, 1, "AUTO_HISTORY_ASSISTANT_SENTINEL");
    try expectBodyContains(&gateway, 2, "AUTO_RESULT_SENTINEL");
    try expectBodyContains(&gateway, 2, "AUTO_COMPACTION_HOST_INSTRUCTIONS");
    try expectBodyContains(&gateway, 2, "auto-compaction-workflow");
    try std.testing.expectEqual(
        @as(usize, 1),
        hooks.successful_effect_count.load(.seq_cst),
    );
}

test "processQueuedPrompt delivers steering queued during in-turn compaction with the rebuilt request" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);

    const first_calls = [_]ToolCall{toolCall(
        "compact_steer_1",
        "read_file",
        "{\"path\":\"first.txt\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .content = test_support.compactionNotes("Finish after the verified read and return the result.") },
        .{ .tool_calls = &first_calls },
        .{ .content = "Steered answer after compaction." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    const model = "provider/compaction-steering";
    const available_overrides = [_]ModelCapabilityOverride{.{
        .model = model,
        .capabilities = .{ .context_window = 45_000 },
    }};
    const steering = [_][]const u8{"STEER_DURING_COMPACT_SENTINEL"};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.available_capability_overrides = &available_overrides;
    // Step-top boundary is take 1; the post-compaction boundary is take 2.
    hooks.steering_messages = &steering;
    hooks.steering_take_at = 2;
    defer hooks.deinit();
    hooks.permission_decisions = &.{.once};
    hooks.exec_plans = &.{.{ .result = .{ .model_output = "COMPACT_STEER_RESULT" } }};
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    config.host_instructions = "COMPACT_STEER_HOST_INSTRUCTIONS";
    config.skill_catalog = .{ .skills = &.{.{
        .name = "compact-steer-workflow",
        .description = "Keep the selected workflow available during compaction.",
        .path = "/skills/compact-steer-workflow",
        .source = .global_fx,
    }} };
    var job = fixture.job();
    job.model = @constCast(model);
    var restored_calls = [_]ToolCall{toolCall(
        "compact_steer_restored_1",
        "read_file",
        "{\"path\":\"restored.txt\"}",
    )};
    var restored_results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("compact_steer_restored_1"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("COMPACT_STEER_RESTORED_BYTES"),
        .output_bytes = 100,
        .stored_output_bytes = 26,
        .truncated = true,
    }};
    var restored_steps = [_]types.ToolExecutionStep{.{
        .tool_calls = &restored_calls,
        .tool_results = &restored_results,
    }};
    var history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("COMPACT_STEER_HISTORY_USER") },
            .assistant = @constCast("COMPACT_STEER_HISTORY_ASSISTANT\n" ++ text_utils.repeat("h", 150_000)),
            .execution = .{ .tool_steps = &restored_steps },
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("COMPACT_STEER_RECENT_USER") },
            .assistant = @constCast("COMPACT_STEER_RECENT_ASSISTANT"),
        } },
    };
    job.history = &history;
    job.unversioned_history_count = history.len;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try expectNotesAfterConversation(&gateway, 0, 1);
    // The first post-compaction request already carries the steering guidance.
    // (Before the boundary fix it only appeared in the reply after it.)
    try expectBodyContainsInOrder(&gateway, 1, &.{ "compacted_conversation", "user_steering", "STEER_DURING_COMPACT_SENTINEL" });
    try expectBodyContains(&gateway, 2, "COMPACT_STEER_RESULT");
    try std.testing.expectEqualStrings("Steered answer after compaction.", hooks.finish_assistant_text.?);
    try std.testing.expectEqual(@as(usize, 2), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .compacted_summary);
    try std.testing.expect(hooks.history_turns.items[1] == .assistant);
}

/// The compaction request `index` follows the agent's own request, so the
/// provider can reuse what it cached: the same tools as the agent's request
/// `agent_index` and its tool choice, then the notes request.
fn expectNotesAfterConversation(gateway: *FakeGateway, index: usize, agent_index: usize) !void {
    const body = gateway.request_bodies.items[index];
    const agent = gateway.request_bodies.items[agent_index];
    try std.testing.expect(std.mem.find(u8, body, "Write the compaction notes for the turns of the conversation above") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"toolChoice\":{\"type\":\"auto\"}") != null);
    const tools_start = std.mem.find(u8, agent, "\"tools\":") orelse return error.TestUnexpectedResult;
    const tools_end = std.mem.findPos(u8, agent, tools_start, ",\"toolChoice\"") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, body, agent[tools_start..tools_end]) != null);
}

/// Compacts three turns, the oldest one large, behind a system prompt of
/// `system_bytes`, and returns how many turns the checkpoint replaced.
fn compactBehindSystemPrompt(comptime system_bytes: usize) !usize {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "Turn 1\nIn between: The earlier work is complete. Preserve the recent facts." },
        .{ .content = "Continued after compaction." },
    });
    defer gateway.deinit();
    const model = "fixture/retained-budget";
    const overrides = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = 128_000, .max_output_tokens = 8_192 } }};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &overrides;
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.system_prompt = text_utils.repeat("i", system_bytes);
    var job = fixture.job();
    job.model = @constCast(model);
    var old_steps = [_]types.ToolExecutionStep{.{ .assistant = @constCast("OLD_BUDGET_FACT " ++ text_utils.repeat("h", 380_000)) }};
    var history = [_]HistoryTurn{
        .{ .assistant = .{ .user = .{ .text = @constCast("older") }, .assistant = @constCast("older done"), .execution = .{ .tool_steps = &old_steps } } },
        .{ .assistant = .{ .user = .{ .text = @constCast("middle") }, .assistant = @constCast("MIDDLE_BUDGET_FACT " ++ text_utils.repeat("m", 8_000)) } },
        .{ .assistant = .{ .user = .{ .text = @constCast("recent") }, .assistant = @constCast("RECENT_BUDGET_FACT " ++ text_utils.repeat("r", 8_000)) } },
    };
    job.history = &history;
    try runFakePrompt(&gateway, &hooks, config, job);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 0, "OLD_BUDGET_FACT");
    // The newest turn stays as it is, so it is never listed for notes. It is
    // in the request only when the notes follow the conversation itself.
    try expectBodyContains(&gateway, 0, "\\nTurn 1 (");
    try expectBodyNotContains(&gateway, 0, "\\nTurn 3 (");
    if (std.mem.find(u8, gateway.request_bodies.items[0], "of the conversation above") == null) try expectBodyNotContains(&gateway, 0, "RECENT_BUDGET_FACT");
    try expectBodyContains(&gateway, 1, "compacted_conversation");
    try expectBodyNotContains(&gateway, 1, "OLD_BUDGET_FACT");
    try expectBodyContains(&gateway, 1, "RECENT_BUDGET_FACT");
    try std.testing.expect(hooks.history_turns.items[0] == .compacted_summary);
    return hooks.history_turns.items[0].compacted_summary.removed_turn_count;
}

test "automatic compaction keeps the newest turns unchanged" {
    try std.testing.expectEqual(@as(usize, 1), try compactBehindSystemPrompt(20_000));
}

test "a large fixed part of the request leaves less room for the kept turns" {
    // The system prompt alone fills most of the room after compaction, so
    // only the newest turn stays.
    try std.testing.expectEqual(@as(usize, 2), try compactBehindSystemPrompt(104_000));
}

test "compaction remeasures its rebuilt continuation after calibrated preflight" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    var calls: [4][1]ToolCall = undefined;
    var states: [4][]u8 = undefined;
    var initialized: usize = 0;
    defer for (states[0..initialized]) |state| alloc.free(state);
    const ids = [_][]const u8{ "calibration-one", "calibration-two", "calibration-three", "calibration-four" };
    const inputs = [_]u64{ 10, 4_000, 8_000, 15_000 };
    var completions: [6]FakeCompletion = undefined;
    for (ids, 0..) |id, index| {
        calls[index] = .{toolCall(id, "read_file", "{\"path\":\"fixture.txt\"}")};
        states[index] = try alloc.print("[{{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{{\"openai\":{{\"reasoningEncryptedContent\":\"{s}\"}}}}}},{{\"type\":\"tool-call\",\"toolCallId\":\"{s}\"}}]", .{ text_utils.repeat("r", 200_000), id });
        initialized += 1;
        completions[index] = .{ .tool_calls = &calls[index], .provider_state_json = states[index], .usage = .{ .input_tokens = inputs[index] } };
    }
    completions[4] = .{ .content = test_support.compactionNotes("The fixture reads completed successfully.") };
    completions[5] = .{ .content = "Calibrated continuation completed." };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    const model = "fixture/calibrated-compaction";
    const overrides = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = 20_000 } }};
    hooks.available_capability_overrides = &overrides;
    hooks.permission_decisions = &.{ .once, .once, .once, .once };
    hooks.exec_plans = &.{ .{ .result = .{ .model_output = "read one" } }, .{ .result = .{ .model_output = "read two" } }, .{ .result = .{ .model_output = "read three" } }, .{ .result = .{ .model_output = "read four" } } };
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    var job = fixture.job();
    job.model = @constCast(model);
    try runFakePrompt(&gateway, &hooks, config, job);
    try std.testing.expectEqual(@as(usize, 6), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 5, "compacted_conversation");
    const raw = try prompt_context.measureProviderRequest(alloc, gateway.request_bodies.items[5], .{ .model = model, .messages = &.{}, .tool_choice = .auto, .provider_options = .{} });
    try std.testing.expect(raw.estimated_input_tokens < 20_000);
    try std.testing.expectEqualStrings("Calibrated continuation completed.", hooks.finish_assistant_text.?);
    try std.testing.expectEqual(@as(usize, 4), hooks.successful_effect_count.load(.seq_cst));
}

test "compaction can summarize the newest exchange when fixed context prevents retaining it" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |with_older_history| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(result_dir);
        const calls = [_]ToolCall{toolCall("completed-large-write", "write_file", "{\"path\":\"large.txt\",\"content\":\"" ++ text_utils.repeat("x", 68_000) ++ "\"}")};
        var gateway = FakeGateway.init(alloc, &.{
            .{ .tool_calls = &calls },
            .{ .content = test_support.compactionNotes("The large write completed. Do not repeat it.") },
            .{ .content = "Continued with the completed write preserved." },
        });
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        const model = "fixture/fixed-newest-budget";
        const overrides = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = 20_000 } }};
        hooks.available_capability_overrides = &overrides;
        hooks.permission_decisions = &.{.once};
        hooks.exec_plans = &.{.{ .result = .{ .model_output = "Write completed." } }};
        var fixture = PromptFixture{};
        var config = fixture.config();
        config.system_prompt = text_utils.repeat("i", 16_000);
        config.tool_result_dir = result_dir;
        var job = fixture.job();
        job.model = @constCast(model);
        var older = [_]HistoryTurn{.{ .assistant = .{ .user = .{ .text = @constCast("older request") }, .assistant = @constCast("older fact") } }};
        if (with_older_history) job.history = &older;
        try runFakePrompt(&gateway, &hooks, config, job);
        try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
        try expectBodyContains(&gateway, 1, "[Tool call T1: write_file]");
        try expectBodyContains(&gateway, 2, "compacted_conversation");
        try expectBodyNotContains(&gateway, 2, text_utils.repeat("x", 68_000));
        try std.testing.expectEqual(@as(usize, 1), hooks.successful_effect_count.load(.seq_cst));
    }
}

test "processQueuedPrompt compacts and retries one context overflow" {
    const alloc = std.testing.allocator;
    const model = "provider/context-overflow-recovery";
    const available_overrides = [_]ModelCapabilityOverride{.{
        .model = model,
        .capabilities = .{ .context_window = 128_000, .max_output_tokens = 16_384 },
    }};
    const overflow_bodies = [_][]const u8{
        \\{"error":{"message":"AI_APICallError: Your input exceeds the context window of this model."}}
        ,
        // Anthropic's rejection, as the gateway returns it.
        \\{"error":{"message":"prompt is too long: 1077372 tokens > 1000000 maximum","type":"AI_APICallError"}}
        ,
    };
    for (overflow_bodies) |overflow_body| {
        const completions = [_]FakeCompletion{
            .{ .status = .bad_request, .err_body = overflow_body },
            .{ .content = test_support.compactionNotes("Retain the completed prior turn and continue from it.") },
            .{ .content = "CONTEXT_OVERFLOW_RECOVERED" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.available_capability_overrides = &available_overrides;
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.model = @constCast(model);
        var prior_calls = [_]ToolCall{toolCall("prior-read", "read_file", "{\"path\":\"notes.md\"}")};
        var prior_results = [_]types.PersistedToolResult{.{
            .tool_call_id = @constCast("prior-read"),
            .tool_name = @constCast("read_file"),
            .status = .success,
            .output = @constCast("CONTEXT_OVERFLOW_PRIOR_TOOL_OUTPUT"),
            .output_bytes = 34,
            .stored_output_bytes = 34,
        }};
        var prior_steps = [_]types.ToolExecutionStep{.{ .tool_calls = &prior_calls, .tool_results = &prior_results }};
        var history = [_]HistoryTurn{.{ .assistant = .{
            .user = .{ .text = @constCast("CONTEXT_OVERFLOW_PRIOR_USER") },
            .assistant = @constCast("CONTEXT_OVERFLOW_PRIOR_ASSISTANT"),
            .execution = .{ .tool_steps = &prior_steps },
        } }};
        job.history = &history;

        try runFakePrompt(&gateway, &hooks, fixture.config(), job);

        try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
        try expectBodyContains(&gateway, 0, "CONTEXT_OVERFLOW_PRIOR_TOOL_OUTPUT");
        try expectBodyContains(&gateway, 1, "\"toolChoice\":{\"type\":\"none\"}");
        try expectBodyContains(&gateway, 1, "\"tools\":[]");
        try expectBodyContains(&gateway, 2, "compacted_conversation");
        // The retry drops the tool output and keeps the prior turn's exact
        // messages.
        try expectBodyNotContains(&gateway, 2, "CONTEXT_OVERFLOW_PRIOR_TOOL_OUTPUT");
        try expectBodyContains(&gateway, 2, "User 1:\\nCONTEXT_OVERFLOW_PRIOR_USER");
        try std.testing.expectEqual(@as(usize, 2), hooks.history_turns.items.len);
        try std.testing.expect(hooks.history_turns.items[0] == .compacted_summary);
        try std.testing.expect(hooks.history_turns.items[1] == .assistant);
        try std.testing.expectEqualStrings(
            "CONTEXT_OVERFLOW_RECOVERED",
            hooks.finish_assistant_text.?,
        );
        try std.testing.expect(hooks.http_status == null);
    }
}

/// A saved turn with a large tool result, whose model `calls` record the
/// requests the model took.
fn takenRequestHistory(calls: []types.ModelCallRecord, steps: []types.ToolExecutionStep) HistoryTurn {
    return .{ .assistant = .{
        .user = .{ .text = @constCast("UNKNOWN_WINDOW_PRIOR_USER") },
        .assistant = @constCast("UNKNOWN_WINDOW_PRIOR_ASSISTANT"),
        .execution = .{ .tool_steps = steps, .model_calls = calls },
    } };
}

const unknown_window_prior_output = "UNKNOWN_WINDOW_PRIOR_TOOL_OUTPUT " ++ text_utils.repeat("x", 40_000);

fn unknownWindowPriorResults() [1]types.PersistedToolResult {
    return .{.{
        .tool_call_id = @constCast("prior-read"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast(unknown_window_prior_output),
        .output_bytes = unknown_window_prior_output.len,
        .stored_output_bytes = unknown_window_prior_output.len,
    }};
}

test "a bare refusal of a request larger than the last one the model took compacts once when the context window is unknown" {
    const alloc = std.testing.allocator;
    const model = "private/unknown-window";
    const bare_refusal =
        \\{"error":{"message":"Bad Request","type":"AI_APICallError"}}
    ;
    const Case = struct {
        name: []const u8,
        err_body: []const u8 = bare_refusal,
        context_window: ?u32 = null,
        /// The saved turn records a request the model took, smaller than the next one.
        took_smaller_request: bool = true,
        recovers: bool,
    };
    const cases = [_]Case{
        .{ .name = "grown past what worked", .recovers = true },
        .{ .name = "a plain text refusal that gives no reason", .err_body = "Bad Request", .recovers = true },
        .{ .name = "a refusal with no body", .err_body = "", .recovers = true },
        .{ .name = "a refusal that gives a reason", .err_body = "{\"error\":{\"message\":\"refused for the test\"}}", .recovers = false },
        .{ .name = "a plain text refusal that gives a reason", .err_body = "Bad Request: invalid tool schema", .recovers = false },
        .{ .name = "nothing known to have worked", .took_smaller_request = false, .recovers = false },
        .{ .name = "known context window", .context_window = 1_000_000, .recovers = false },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        const completions = [_]FakeCompletion{
            .{ .status = .bad_request, .err_body = case.err_body },
            .{ .content = test_support.compactionNotes("Retain the completed prior turn and continue from it.") },
            .{ .content = "UNKNOWN_WINDOW_RECOVERED" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        const overrides = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = case.context_window } }};
        hooks.available_capability_overrides = &overrides;
        hooks.capability_overrides = &overrides;
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.model = @constCast(model);
        const taken_cost = prompt_context.RequestCost{ .serialized_bytes = 1_000, .text_tokens = 250, .estimated_input_tokens = 250 };
        var calls = [_]types.ModelCallRecord{.{ .at_ms = 1, .provider = "gateway", .model = model, .finish = "stop", .input_tokens = 250, .request_estimate = prompt_context.estimateOf(taken_cost) }};
        var prior_calls = [_]ToolCall{toolCall("prior-read", "read_file", "{\"path\":\"notes.md\"}")};
        var prior_results = unknownWindowPriorResults();
        var prior_steps = [_]types.ToolExecutionStep{.{ .tool_calls = &prior_calls, .tool_results = &prior_results }};
        var history = [_]HistoryTurn{takenRequestHistory(if (case.took_smaller_request) &calls else &.{}, &prior_steps)};
        job.history = &history;

        try runFakePrompt(&gateway, &hooks, fixture.config(), job);
        if (case.recovers) {
            try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
            try expectBodyContains(&gateway, 0, "UNKNOWN_WINDOW_PRIOR_TOOL_OUTPUT");
            try expectBodyContains(&gateway, 1, "\"toolChoice\":{\"type\":\"none\"}");
            try expectBodyContains(&gateway, 2, "compacted_conversation");
            try expectBodyNotContains(&gateway, 2, "UNKNOWN_WINDOW_PRIOR_TOOL_OUTPUT");
            try std.testing.expectEqualStrings("UNKNOWN_WINDOW_RECOVERED", hooks.finish_assistant_text.?);
            try std.testing.expect(hooks.http_status == null);
        } else {
            try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
            try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
            try std.testing.expectEqual(std.http.Status.bad_request, hooks.http_status.?);
        }
    }
}

test "a context window learned from a bare refusal compacts the next turn before it is sent" {
    const alloc = std.testing.allocator;
    const model = "private/unknown-window";
    const completions = [_]FakeCompletion{
        .{ .status = .bad_request, .err_body = "{\"error\":{\"message\":\"Bad Request\",\"type\":\"AI_APICallError\"}}" },
        .{ .content = test_support.compactionNotes("Retain the completed prior turn and continue from it.") },
        .{ .content = "FIRST_TURN_RECOVERED" },
        .{ .content = test_support.compactionNotes("Retain the completed prior turn and continue from it.") },
        .{ .content = "SECOND_TURN_COMPACTED_FIRST" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    const overrides = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{} }};
    hooks.available_capability_overrides = &overrides;
    hooks.capability_overrides = &overrides;
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.model = @constCast(model);
    const taken_cost = prompt_context.RequestCost{ .serialized_bytes = 1_000, .text_tokens = 250, .estimated_input_tokens = 250 };
    var calls = [_]types.ModelCallRecord{.{ .at_ms = 1, .provider = "gateway", .model = model, .finish = "stop", .input_tokens = 250, .request_estimate = prompt_context.estimateOf(taken_cost) }};
    var prior_calls = [_]ToolCall{toolCall("prior-read", "read_file", "{\"path\":\"notes.md\"}")};
    var prior_results = unknownWindowPriorResults();
    var prior_steps = [_]types.ToolExecutionStep{.{ .tool_calls = &prior_calls, .tool_results = &prior_results }};
    var history = [_]HistoryTurn{takenRequestHistory(&calls, &prior_steps)};
    job.history = &history;
    const lifecycle = test_support.testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, config.workspace_root);

    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);
    try test_support.runFakePromptOnAgent(&agent, &gateway, &hooks, config, job, lifecycle);
    try std.testing.expectEqualStrings("FIRST_TURN_RECOVERED", hooks.finish_assistant_text.?);
    const learned = agent.learnedContextWindow("gateway", model) orelse return error.TestExpectedLearnedWindow;
    try std.testing.expect(learned > 0);

    // The same long conversation again: it compacts first, and nothing is refused.
    try test_support.runFakePromptOnAgent(&agent, &gateway, &hooks, config, job, lifecycle);
    try std.testing.expectEqual(@as(usize, 5), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 3, "\"toolChoice\":{\"type\":\"none\"}");
    try expectBodyContains(&gateway, 4, "compacted_conversation");
    try expectBodyNotContains(&gateway, 4, "UNKNOWN_WINDOW_PRIOR_TOOL_OUTPUT");
    try std.testing.expectEqualStrings("SECOND_TURN_COMPACTED_FIRST", hooks.finish_assistant_text.?);
    try std.testing.expect(hooks.http_status == null);
}

test "a resumed conversation compacts before it sends when its saved calls show a learned context window" {
    const alloc = std.testing.allocator;
    const model = "private/unknown-window";
    const completions = [_]FakeCompletion{
        .{ .content = test_support.compactionNotes("Retain the completed prior turn and continue from it.") },
        .{ .content = "RESUMED_COMPACTED_FIRST" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    const overrides = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{} }};
    hooks.available_capability_overrides = &overrides;
    hooks.capability_overrides = &overrides;
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast(model);
    // An earlier process: a request refused, a compaction, then a request taken.
    const refused = prompt_context.estimateOf(.{ .serialized_bytes = 4_000, .text_tokens = 1_000, .estimated_input_tokens = 1_000 });
    const taken = prompt_context.estimateOf(.{ .serialized_bytes = 1_000, .text_tokens = 250, .estimated_input_tokens = 250 });
    var calls = [_]types.ModelCallRecord{
        .{ .at_ms = 1, .provider = "gateway", .model = model, .outcome = .failed, .failure = "invalid_request", .request_estimate = refused },
        .{ .at_ms = 2, .provider = "gateway", .model = model, .purpose = .compaction },
        .{ .at_ms = 3, .provider = "gateway", .model = model, .finish = "stop", .input_tokens = 250, .request_estimate = taken },
    };
    var prior_calls = [_]ToolCall{toolCall("prior-read", "read_file", "{\"path\":\"notes.md\"}")};
    var prior_results = unknownWindowPriorResults();
    var prior_steps = [_]types.ToolExecutionStep{.{ .tool_calls = &prior_calls, .tool_results = &prior_results }};
    var history = [_]HistoryTurn{takenRequestHistory(&calls, &prior_steps)};
    job.history = &history;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 0, "\"toolChoice\":{\"type\":\"none\"}");
    try expectBodyContains(&gateway, 1, "compacted_conversation");
    try expectBodyNotContains(&gateway, 1, "UNKNOWN_WINDOW_PRIOR_TOOL_OUTPUT");
    try std.testing.expectEqualStrings("RESUMED_COMPACTED_FIRST", hooks.finish_assistant_text.?);
}

test "a learned context window never stops a send that compaction cannot bring under it" {
    const alloc = std.testing.allocator;
    const model = "private/unknown-window";
    const completions = [_]FakeCompletion{
        .{ .content = test_support.compactionNotes("Retain the completed prior turn and continue from it.") },
        .{ .content = "LARGE_PROMPT_SENT" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    const overrides = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{} }};
    hooks.available_capability_overrides = &overrides;
    hooks.capability_overrides = &overrides;
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast(model);
    // The new prompt alone is larger than the window an earlier process learned.
    job.prompt = @constCast("LARGE_PROMPT " ++ text_utils.repeat("p", 20_000));
    const refused = prompt_context.estimateOf(.{ .serialized_bytes = 4_000, .text_tokens = 1_000, .estimated_input_tokens = 1_000 });
    const taken = prompt_context.estimateOf(.{ .serialized_bytes = 1_000, .text_tokens = 250, .estimated_input_tokens = 250 });
    var calls = [_]types.ModelCallRecord{
        .{ .at_ms = 1, .provider = "gateway", .model = model, .outcome = .failed, .failure = "invalid_request", .request_estimate = refused },
        .{ .at_ms = 2, .provider = "gateway", .model = model, .purpose = .compaction },
        .{ .at_ms = 3, .provider = "gateway", .model = model, .finish = "stop", .input_tokens = 250, .request_estimate = taken },
    };
    var prior_calls = [_]ToolCall{toolCall("prior-read", "read_file", "{\"path\":\"notes.md\"}")};
    var prior_results = unknownWindowPriorResults();
    var prior_steps = [_]types.ToolExecutionStep{.{ .tool_calls = &prior_calls, .tool_results = &prior_results }};
    var history = [_]HistoryTurn{takenRequestHistory(&calls, &prior_steps)};
    job.history = &history;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 0, "\"toolChoice\":{\"type\":\"none\"}");
    try expectBodyContains(&gateway, 1, "LARGE_PROMPT");
    try std.testing.expectEqualStrings("LARGE_PROMPT_SENT", hooks.finish_assistant_text.?);
    try std.testing.expect(hooks.http_status == null);
}

test "a turn's compaction renews a rejected login once and the turn sends the renewed one after it" {
    const alloc = std.testing.allocator;
    const model = "provider/compaction-login-renewal";
    const overflow_body =
        \\{"error":{"message":"AI_APICallError: Your input exceeds the context window of this model."}}
    ;
    const Case = struct {
        // The tokens the host gives out: the turn's check before it sends,
        // then the stored one after the 401, then a forced refresh.
        tokens: []const []const u8,
        modes: []const runtime_deps.CredentialRefreshMode,
    };
    const cases = [_]Case{
        // Another fx process renewed the login: the stored one is sent.
        .{ .tokens = &.{ "token-before", "token-after" }, .modes = &.{ .if_needed, .reload } },
        // The store still holds the rejected token: one forced refresh.
        .{ .tokens = &.{ "token-before", "token-before", "token-after" }, .modes = &.{ .if_needed, .reload, .force } },
    };
    for (cases) |case| {
        const completions = [_]FakeCompletion{
            .{ .status = .bad_request, .err_body = overflow_body },
            .{ .status = .unauthorized, .err_body = "{\"error\":{\"message\":\"token expired\"}}" },
            .{ .content = test_support.compactionNotes("Retain the completed prior turn and continue from it.") },
            .{ .content = "COMPACTION_LOGIN_RENEWED" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.available_capability_overrides = &.{.{
            .model = model,
            .capabilities = .{ .context_window = 128_000, .max_output_tokens = 16_384 },
        }};
        hooks.credential_refresh_tokens = case.tokens;
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.model = @constCast(model);
        job.credential_source = .fx_login;
        // A tool call leaves work to summarize, so the compaction asks the model.
        var prior_calls = [_]ToolCall{toolCall("prior-read", "read_file", "{\"path\":\"notes.md\"}")};
        var prior_results = [_]types.PersistedToolResult{.{
            .tool_call_id = @constCast("prior-read"),
            .tool_name = @constCast("read_file"),
            .status = .success,
            .output = @constCast("notes"),
            .output_bytes = 5,
            .stored_output_bytes = 5,
        }};
        var prior_steps = [_]types.ToolExecutionStep{.{ .tool_calls = &prior_calls, .tool_results = &prior_results }};
        var history = [_]HistoryTurn{.{ .assistant = .{
            .user = .{ .text = @constCast("prior user") },
            .assistant = @constCast("prior assistant"),
            .execution = .{ .tool_steps = &prior_steps },
        } }};
        job.history = &history;

        try runFakePrompt(&gateway, &hooks, fixture.config(), job);

        try std.testing.expectEqual(@as(usize, 4), gateway.request_bodies.items.len);
        try expectBodyContains(&gateway, 1, "\"toolChoice\":{\"type\":\"none\"}");
        try expectBodyContains(&gateway, 2, "\"toolChoice\":{\"type\":\"none\"}");
        try expectBodyContains(&gateway, 3, "compacted_conversation");
        try std.testing.expectEqualStrings("token-before", gateway.request_api_keys.items[0]);
        try std.testing.expectEqualStrings("token-before", gateway.request_api_keys.items[1]);
        // The summary is sent once more with the renewed login, and the rest
        // of the turn sends it too, with no second 401.
        try std.testing.expectEqualStrings("token-after", gateway.request_api_keys.items[2]);
        try std.testing.expectEqualStrings("token-after", gateway.request_api_keys.items[3]);
        try std.testing.expectEqualSlices(runtime_deps.CredentialRefreshMode, case.modes, hooks.credential_refresh_modes.items);
        try std.testing.expectEqualStrings("COMPACTION_LOGIN_RENEWED", hooks.finish_assistant_text.?);
        try std.testing.expect(hooks.http_status == null);
    }
}

test "processQueuedPrompt stops after one context overflow recovery" {
    const alloc = std.testing.allocator;
    const model = "provider/repeated-context-overflow";
    const overflow_body =
        \\{"error":{"code":"context_length_exceeded","message":"maximum context length exceeded"}}
    ;
    const completions = [_]FakeCompletion{
        .{ .status = .bad_request, .err_body = overflow_body },
        .{ .content = test_support.compactionNotes("Compact the prior turn once.") },
        .{ .status = .bad_request, .err_body = overflow_body },
        .{ .content = "MUST_NOT_RUN" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.available_capability_overrides = &.{.{
        .model = model,
        .capabilities = .{ .context_window = 128_000, .max_output_tokens = 16_384 },
    }};
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast(model);
    // A tool call leaves work to summarize, so recovery asks the model.
    var prior_calls = [_]ToolCall{toolCall("prior-read", "read_file", "{\"path\":\"notes.md\"}")};
    var prior_results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("prior-read"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("notes"),
        .output_bytes = 5,
        .stored_output_bytes = 5,
    }};
    var prior_steps = [_]types.ToolExecutionStep{.{ .tool_calls = &prior_calls, .tool_results = &prior_results }};
    var history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("prior user") },
        .assistant = @constCast("prior assistant"),
        .execution = .{ .tool_steps = &prior_steps },
    } }};
    job.history = &history;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 3), gateway.index);
    try std.testing.expectEqual(std.http.Status.bad_request, hooks.http_status.?);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .compacted_summary);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}

test "image context overflow keeps one recovery and preserves the current image" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(path);
    const image = try testCapturedImage(alloc, &tmp, path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};
    const overflow = FakeCompletion{
        .status = .bad_request,
        .err_body = "{\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"maximum context length exceeded\"}}",
    };
    for ([_]bool{ false, true }) |repeated| {
        const completions = [_]FakeCompletion{
            overflow,
            .{ .content = test_support.compactionNotes("Retain the previous answer.") },
            if (repeated) overflow else .{ .content = "IMAGE_OVERFLOW_RECOVERED" },
            .{ .content = "MUST_NOT_RUN" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.available_capability_overrides = &.{.{ .model = "fixture/image", .capabilities = .{
            .context_window = 128_000,
            .max_output_tokens = 16_384,
            .image_input_support = .native,
            .supports_vision = true,
            .supports_file_input = true,
        } }};
        hooks.capability_overrides = hooks.available_capability_overrides;
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.model = @constCast("fixture/image");
        job.images = &images;
        job.authorized_image_catalog = &images;
        // A tool call leaves work to summarize, so recovery asks the model.
        var prior_calls = [_]ToolCall{toolCall("prior-read", "read_file", "{\"path\":\"notes.md\"}")};
        var prior_results = [_]types.PersistedToolResult{.{
            .tool_call_id = @constCast("prior-read"),
            .tool_name = @constCast("read_file"),
            .status = .success,
            .output = @constCast("notes"),
            .output_bytes = 5,
            .stored_output_bytes = 5,
        }};
        var prior_steps = [_]types.ToolExecutionStep{.{ .tool_calls = &prior_calls, .tool_results = &prior_results }};
        var history = [_]HistoryTurn{.{ .assistant = .{
            .user = .{ .text = @constCast("prior request") },
            .assistant = @constCast("prior answer"),
            .execution = .{ .tool_steps = &prior_steps },
        } }};
        job.history = &history;
        try runFakePrompt(&gateway, &hooks, fixture.config(), job);
        try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
        try std.testing.expectEqual(@as(usize, 3), gateway.index);
        try expectBodyContains(&gateway, 0, "\"type\":\"file\"");
        try expectBodyContains(&gateway, 1, "\"toolChoice\":{\"type\":\"none\"}");
        try expectBodyContains(&gateway, 2, "\"type\":\"file\"");
        try expectBodyContains(&gateway, 2, "compacted_conversation");
        if (repeated) {
            try std.testing.expectEqual(std.http.Status.bad_request, hooks.http_status.?);
            try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
        } else {
            try std.testing.expectEqualStrings("IMAGE_OVERFLOW_RECOVERED", hooks.finish_assistant_text.?);
            try std.testing.expect(hooks.http_status == null);
        }
    }
}

test "retained tool images stay out of the measured text estimate" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);

    // A valid image with a large encoded payload makes the text-vs-image
    // pricing gap unambiguous.
    const image_len = try std.base64.standard.Decoder.calcSizeForSlice(test_image_base64);
    const original = try alloc.alloc(u8, image_len);
    defer alloc.free(original);
    try std.base64.standard.Decoder.decode(original, test_image_base64);
    const padded = try png_downscale.testPaddedPng(alloc, original, 12 * 1024);
    defer alloc.free(padded);
    const payload = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(padded.len));
    defer alloc.free(payload);
    _ = std.base64.standard.Encoder.encode(payload, padded);
    const tool_images = [_]types.ToolImage{.{ .data = payload, .mime_type = @constCast("image/png") }};
    const model = "provider/tool-image-measurement";
    const calls = [_]ToolCall{toolCall("call-1", "read_file", "{\"path\":\"a.png\"}")};
    var gateway = FakeGateway.init(alloc, &.{
        .{ .tool_calls = &calls },
        .{ .content = "done" },
    });
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &.{.{ .model = model, .capabilities = .{
        .context_window = 1_000_000,
        .image_input_support = .native,
        .supports_vision = true,
        .supports_file_input = true,
    } }};
    hooks.capability_overrides = hooks.available_capability_overrides;
    hooks.permission_decisions = &.{.once};
    hooks.exec_plans = &.{.{ .result = .{
        .model_output = "captured image",
        .tool_result_memory = .{ .tool_images = &tool_images },
    } }};
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    var job = fixture.job();
    job.model = @constCast(model);
    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    const body = gateway.request_bodies.items[1];
    // Sanity: the real serializer really embedded the payload.
    try std.testing.expect(std.mem.find(u8, body, payload[0..64]) != null);

    const measurement_request = agent_stream_provider.RequestData{
        .model = model,
        .messages = &.{.{ .role = .tool, .content = "captured image", .tool_result_memory = .{ .tool_images = &tool_images } }},
        .tool_choice = .none,
        .provider_options = .{},
    };
    const measured = try prompt_context.measureProviderRequest(alloc, body, measurement_request);
    try std.testing.expect(measured.image_identity != null);

    var raw_estimator = token_estimate.StreamingEstimator{};
    raw_estimator.consume(body);
    const raw_text_tokens: usize = @intCast(@min(raw_estimator.estimate(), std.math.maxInt(usize)));
    // The payload dominates the body, so the image-aware estimate is a small
    // fraction of the raw text estimate.
    try std.testing.expect(measured.estimated_input_tokens * 4 < raw_text_tokens);

    // Without the tool-image signal the same body is priced as pure text: the
    // phantom estimate that drove premature compaction.
    const blind_request = agent_stream_provider.RequestData{ .model = model, .messages = &.{}, .tool_choice = .none, .provider_options = .{} };
    const blind = try prompt_context.measureProviderRequest(alloc, body, blind_request);
    try std.testing.expectEqual(raw_text_tokens, blind.estimated_input_tokens);
}

test "cancelled automatic compaction is retried by the next prompt" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);

    const model = "provider/cancelled-automatic-compaction";
    const available_overrides = [_]ModelCapabilityOverride{.{
        .model = model,
        .capabilities = .{ .context_window = 45_000 },
    }};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.available_capability_overrides = &available_overrides;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    var old_steps = [_]types.ToolExecutionStep{.{ .assistant = @constCast("CANCELLED_AUTO_HISTORY_ASSISTANT\n" ++ text_utils.repeat("h", 150_000)) }};
    var history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("CANCELLED_AUTO_HISTORY_USER") },
            .assistant = @constCast("CANCELLED_AUTO_HISTORY_FINAL"),
            .execution = .{ .tool_steps = &old_steps },
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("CANCELLED_AUTO_RECENT_USER") },
            .assistant = @constCast("CANCELLED_AUTO_RECENT_ASSISTANT"),
        } },
    };
    var cancelled_job = fixture.job();
    cancelled_job.model = @constCast(model);
    cancelled_job.history = &history;
    const cancelled_completions = [_]FakeCompletion{.{
        .cancel_before_output = true,
    }};
    var cancelled_gateway = FakeGateway.init(alloc, &cancelled_completions);
    defer cancelled_gateway.deinit();

    try runFakePrompt(&cancelled_gateway, &hooks, config, cancelled_job);

    try std.testing.expectEqual(@as(usize, 1), cancelled_gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .interrupted);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
    var compacted_count: usize = 0;
    for (hooks.history_turns.items) |turn| {
        if (turn == .compacted_summary) compacted_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), compacted_count);

    fixture.cancel_flag.store(false, .seq_cst);
    var follow_up_history = [_]HistoryTurn{
        history[0],
        history[1],
        hooks.history_turns.items[0],
    };
    var follow_up_job = fixture.job();
    follow_up_job.prompt = @constCast("Continue after cancelled automatic compaction.");
    follow_up_job.model = @constCast(model);
    follow_up_job.history = &follow_up_history;
    const follow_up_completions = [_]FakeCompletion{
        .{ .content = test_support.compactionNotes("Preserve the prior work and continue from the follow-up.") },
        .{ .content = "AUTOMATIC_COMPACTION_FOLLOW_UP_OK" },
    };
    var follow_up_gateway = FakeGateway.init(alloc, &follow_up_completions);
    defer follow_up_gateway.deinit();

    try runFakePrompt(&follow_up_gateway, &hooks, config, follow_up_job);

    try std.testing.expectEqual(@as(usize, 2), follow_up_gateway.request_bodies.items.len);
    try expectBodyContains(&follow_up_gateway, 0, "CANCELLED_AUTO_HISTORY_ASSISTANT");
    try expectNotesAfterConversation(&follow_up_gateway, 0, 1);
    try expectBodyContains(&follow_up_gateway, 1, "compacted_conversation");
    try expectBodyNotContains(&follow_up_gateway, 1, "CANCELLED_AUTO_HISTORY_ASSISTANT");
    compacted_count = 0;
    for (hooks.history_turns.items) |turn| {
        if (turn == .compacted_summary) compacted_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), compacted_count);
    try std.testing.expectEqualStrings("AUTOMATIC_COMPACTION_FOLLOW_UP_OK", hooks.finish_assistant_text.?);
}

test "a cancel during the compaction's follow-up keeps the compaction and the cancelled prompt" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);

    const model = "provider/cancelled-follow-up";
    const available_overrides = [_]ModelCapabilityOverride{.{
        .model = model,
        .capabilities = .{ .context_window = 45_000 },
    }};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.available_capability_overrides = &available_overrides;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    // A tool call is work the notes must cover, and its large output puts
    // the first request past the compaction point.
    const output = "FOLLOW_UP_BUILD_OUTPUT\n" ++ text_utils.repeat("b", 150_000);
    var calls = [_]ToolCall{toolCall("build-1", "shell", "{\"command\":\"make\"}")};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("build-1"),
        .tool_name = @constCast("shell"),
        .status = .success,
        .output = @constCast(output),
        .output_bytes = output.len,
        .stored_output_bytes = output.len,
    }};
    var old_steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    var history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("FOLLOW_UP_HISTORY_USER") },
            .assistant = @constCast("FOLLOW_UP_HISTORY_FINAL"),
            .execution = .{ .tool_steps = &old_steps },
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("FOLLOW_UP_RECENT_USER") },
            .assistant = @constCast("FOLLOW_UP_RECENT_ASSISTANT"),
        } },
    };
    var job = fixture.job();
    job.prompt = @constCast("FOLLOW_UP_CANCELLED_PROMPT");
    job.model = @constCast(model);
    job.history = &history;
    // The first notes skip turn 1, so fx asks a follow-up for it, and the
    // person cancels while that request waits.
    const completions = [_]FakeCompletion{
        .{ .content = "Facts:\nF1 (T1): the build ran" },
        .{ .cancel_before_output = true },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();

    try runFakePrompt(&gateway, &hooks, config, job);

    // No request of the turn's own went out after the summary.
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectNotesAfterConversation(&gateway, 0, 0);
    try expectBodyContains(&gateway, 1, "left some out");
    try std.testing.expectEqual(@as(usize, 2), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .compacted_summary);
    const cancelled = hooks.history_turns.items[1];
    try std.testing.expect(cancelled == .interrupted);
    try std.testing.expectEqualStrings("FOLLOW_UP_CANCELLED_PROMPT", cancelled.interrupted.user.text);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
}

/// A turn whose first request compacts a history with one tool call, so the
/// notes cover work and fx asks one follow-up, which the person cancels.
const FollowUpCancel = struct {
    output: []const u8 = "FOLLOW_UP_BUILD_OUTPUT\n" ++ text_utils.repeat("b", 150_000),
    calls: [1]ToolCall = .{toolCall("build-1", "shell", "{\"command\":\"make\"}")},
    results: [1]types.PersistedToolResult = undefined,
    steps: [1]types.ToolExecutionStep = undefined,
    history: [2]HistoryTurn = undefined,

    fn init(self: *FollowUpCancel) void {
        self.results = .{.{
            .tool_call_id = @constCast("build-1"),
            .tool_name = @constCast("shell"),
            .status = .success,
            .output = @constCast(self.output),
            .output_bytes = self.output.len,
            .stored_output_bytes = self.output.len,
        }};
        self.steps = .{.{ .tool_calls = &self.calls, .tool_results = &self.results }};
        self.history = .{
            .{ .assistant = .{
                .user = .{ .text = @constCast("FOLLOW_UP_HISTORY_USER") },
                .assistant = @constCast("FOLLOW_UP_HISTORY_FINAL"),
                .execution = .{ .tool_steps = &self.steps },
            } },
            .{ .assistant = .{
                .user = .{ .text = @constCast("FOLLOW_UP_RECENT_USER") },
                .assistant = @constCast("FOLLOW_UP_RECENT_ASSISTANT"),
            } },
        };
    }

    /// The turn ended as interrupted after `turn_calls` requests of its own,
    /// all of them before the compaction, and never reported its request
    /// as failed.
    fn expectInterruptedWithoutTurnRequest(hooks: *const FakeAgentRuntimeDeps, prompt: []const u8, turn_calls: usize) !void {
        var turn_requests: usize = 0;
        for (hooks.model_calls.items) |call| turn_requests += @intFromBool(call.purpose == .turn);
        try std.testing.expectEqual(turn_calls, turn_requests);
        for (hooks.saved_route_recovery_statuses.items) |status| try std.testing.expect(status.kind != .failed);
        try std.testing.expect(hooks.history_turns.items[0] == .compacted_summary);
        const cancelled = hooks.history_turns.items[hooks.history_turns.items.len - 1];
        try std.testing.expect(cancelled == .interrupted);
        try std.testing.expectEqualStrings(prompt, cancelled.interrupted.user.text);
        try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
    }
};

test "a cancel during the compaction's follow-up sends no request on a provider whose build ignores the cancel" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);

    const model = "provider/cancelled-follow-up";
    const available_overrides = [_]ModelCapabilityOverride{.{
        .model = model,
        .capabilities = .{ .context_window = 45_000 },
    }};
    // The second prompt does not fit even after the compaction, so a build
    // after the cancel would end the turn as failed for its size.
    const oversized = "FOLLOW_UP_OVERSIZED_PROMPT " ++ text_utils.repeat("z", 200_000);
    for ([_][]const u8{ "FOLLOW_UP_CANCELLED_PROMPT", oversized }) |prompt| {
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.available_capability_overrides = &available_overrides;
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var config = fixture.config();
        config.tool_result_dir = result_dir;
        var turns: FollowUpCancel = .{};
        turns.init();
        var job = fixture.job();
        job.prompt = @constCast(prompt);
        job.model = @constCast(model);
        job.history = &turns.history;
        const completions = [_]FakeCompletion{
            .{ .content = "Facts:\nF1 (T1): the build ran" },
            .{ .cancel_before_output = true },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        gateway.build_sees_cancel = false;
        defer gateway.deinit();

        try runFakePrompt(&gateway, &hooks, config, job);

        try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
        try FollowUpCancel.expectInterruptedWithoutTurnRequest(&hooks, prompt, 0);
    }
}

test "a cancel during an overflow compaction's follow-up ends a request that showed a retry as cancelled, not failed" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);

    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    var turns: FollowUpCancel = .{};
    turns.init();
    var job = fixture.job();
    job.prompt = @constCast("FOLLOW_UP_RETRIED_PROMPT");
    job.history = &turns.history;
    // The request fails once and shows its retry, then the provider refuses
    // it for its size, and the compaction that follows is cancelled in its
    // follow-up.
    const completions = [_]FakeCompletion{
        .{ .status = .service_unavailable, .retry_after_seconds = 0 },
        .{ .status = .bad_request, .err_body = "{\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"maximum context length exceeded\"}}" },
        .{ .content = "Facts:\nF1 (T1): the build ran" },
        .{ .cancel_before_output = true },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 4), gateway.request_bodies.items.len);
    try expectModuleStatus(&hooks, 0, .waiting, "Gateway error · retrying in ");
    try FollowUpCancel.expectInterruptedWithoutTurnRequest(&hooks, "FOLLOW_UP_RETRIED_PROMPT", 2);
}

/// The provider's refusal of a request for its size, which compacts the
/// conversation and sends the request again.
const size_refusal: FakeCompletion = .{ .status = .bad_request, .err_body = "{\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"maximum context length exceeded\"}}" };

/// The reply to steering, streamed so its text follows what the turn
/// showed before it.
const steered_reply: FakeCompletion = .{ .chunks = &.{"STEERED_DONE"}, .content = "STEERED_DONE" };

test "a cancel at the next attempt keeps the reply text an attempt wrote before it was cut off" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    const partial = [_][]const u8{"PARTIAL_BEFORE_DROP"};
    const steering = [_][]const u8{"STEER_AFTER_COMPACTION"};
    // The first attempt writes part of its reply and loses its connection.
    // The resend is refused for its size, and the person cancels the
    // follow-up of the compaction after it, or steering does.
    const completions = [_]FakeCompletion{
        .{ .chunks = &partial, .stream_error_after_chunks = error.ReadFailed },
        size_refusal,
        .{ .content = "Facts:\nF1 (T1): the build ran" },
        .{ .cancel_before_output = true },
        steered_reply,
    };
    for ([_]bool{ false, true }) |steered| {
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var config = fixture.config();
        config.tool_result_dir = result_dir;
        if (steered) {
            hooks.immediate_steering_messages = &steering;
            hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
        }
        var turns: FollowUpCancel = .{};
        turns.init();
        var job = fixture.job();
        job.prompt = @constCast("CUT_ATTEMPT_PROMPT");
        job.history = &turns.history;
        var gateway = FakeGateway.init(alloc, if (steered) &completions else completions[0..4]);
        defer gateway.deinit();

        try runFakePrompt(&gateway, &hooks, config, job);

        if (steered) {
            // The steering joins the turn after the text the cut attempt
            // wrote, and a newline ends that text on screen.
            try std.testing.expectEqual(@as(usize, 5), gateway.request_bodies.items.len);
            try expectBodyContainsInOrder(&gateway, 4, &.{ "PARTIAL_BEFORE_DROP", "STEER_AFTER_COMPACTION" });
            try expectNewlineBeforeText(&hooks, "STEERED_DONE");
            try std.testing.expectEqualStrings("STEERED_DONE", hooks.finish_assistant_text.?);
        } else {
            try std.testing.expectEqual(@as(usize, 4), gateway.request_bodies.items.len);
            const cancelled = hooks.history_turns.items[hooks.history_turns.items.len - 1];
            try std.testing.expect(cancelled == .interrupted);
            try std.testing.expectEqualStrings("PARTIAL_BEFORE_DROP", cancelled.interrupted.assistant orelse "");
            try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
        }
    }
}

test "steering that joins after a compaction goes out as its own first try, not as the cut-off attempt's retry" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    const partial = [_][]const u8{"PARTIAL_BEFORE_DROP"};
    const steering = [_][]const u8{"STEER_AFTER_COMPACTION"};
    // The first attempt writes part of its reply and loses its connection,
    // and its resend is refused for its size. Steering typed while the
    // compaction and its follow-up run joins at the boundary after them.
    const completions = [_]FakeCompletion{
        .{ .chunks = &partial, .stream_error_after_chunks = error.ReadFailed },
        size_refusal,
        .{ .content = "Facts:\nF1 (T1): the build ran" },
        .{ .content = "Facts:\nF1 (T1): the build ran" },
        steered_reply,
    };
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.steering_messages = &steering;
    hooks.steering_take_at = 2;
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    var turns: FollowUpCancel = .{};
    turns.init();
    var job = fixture.job();
    job.prompt = @constCast("CUT_ATTEMPT_PROMPT");
    job.history = &turns.history;
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 5), gateway.request_bodies.items.len);
    try expectBodyContainsInOrder(&gateway, 4, &.{ "PARTIAL_BEFORE_DROP", "STEER_AFTER_COMPACTION" });
    try std.testing.expectEqualStrings("STEERED_DONE", hooks.finish_assistant_text.?);
    // The steering is the person's new request, so it is its own first try
    // and carries none of the cut-off attempt's retries.
    const steered_call = hooks.model_calls.items[hooks.model_calls.items.len - 1];
    try std.testing.expectEqual(@as(?u32, null), steered_call.recovered_on_try);
}

test "the save before a compaction keeps the text a cut-off attempt wrote" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    const partial = [_][]const u8{"PARTIAL_BEFORE_DROP"};
    // The first attempt writes part of its reply and loses its connection,
    // and its resend is refused for its size, so the step compacts.
    const completions = [_]FakeCompletion{
        .{ .chunks = &partial, .stream_error_after_chunks = error.ReadFailed },
        size_refusal,
        .{ .content = "Facts:\nF1 (T1): the build ran" },
        .{ .content = "Facts:\nF1 (T1): the build ran" },
        .{ .content = "DONE_AFTER_COMPACTION" },
    };
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.enable_recovery_checkpoint = true;
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    var turns: FollowUpCancel = .{};
    turns.init();
    var job = fixture.job();
    job.prompt = @constCast("CUT_ATTEMPT_PROMPT");
    job.history = &turns.history;
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();

    try runFakePrompt(&gateway, &hooks, config, job);

    // A crash during the compaction resumes from that save, so it keeps the
    // text the screen showed.
    var compaction_saves: usize = 0;
    for (hooks.recovery_checkpoints.items) |checkpoint| {
        if (checkpoint.cause != .compaction_prepared) continue;
        compaction_saves += 1;
        try std.testing.expectEqualStrings("PARTIAL_BEFORE_DROP", checkpoint.assistant_source);
    }
    try std.testing.expect(compaction_saves > 0);
}

test "steering at the next attempt drops the resend that a cut-off tool start asked for" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    // The read's row is shown while it waits to start; the provider's tool
    // has none.
    const starts = [_]ToolCall{
        toolCall("provider_publish_1", "provider_publish", "{}"),
        toolCall("cut_read_1", "read_file", "{\"path\":\"notes.md\"}"),
    };
    const steering = [_][]const u8{"STEER_AFTER_COMPACTION"};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.tool_registry = provider_publish_registry;
    var fixture = PromptFixture{};
    hooks.immediate_steering_messages = &steering;
    hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    var turns: FollowUpCancel = .{};
    turns.init();
    var job = fixture.job();
    job.prompt = @constCast("CUT_TOOL_START_PROMPT");
    job.history = &turns.history;
    // A provider tool starts and the connection drops, so the resend
    // reconciles it with no tools. That resend is refused for its size,
    // and steering cancels the follow-up of the compaction after it.
    const completions = [_]FakeCompletion{
        .{ .streamed_tool_starts = &starts, .stream_error_after_tool_starts = error.ReadFailed },
        size_refusal,
        .{ .content = "Facts:\nF1 (T1): the build ran" },
        .{ .cancel_before_output = true },
        .{ .content = "STEERED_DONE" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 5), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 1, "\"toolChoice\":{\"type\":\"none\"}");
    // The steering is the person's new request: the step it starts sends
    // tools again and no reconciliation of the cut-off start.
    try expectBodyContains(&gateway, 4, "STEER_AFTER_COMPACTION");
    try expectBodyNotContains(&gateway, 4, "\"toolChoice\":{\"type\":\"none\"}");
    try expectBodyNotContains(&gateway, 4, "Reconcile the available tool evidence above");
    // The cut-off read's row ends as cancelled, once.
    try expectSingleTerminalOutcome(hooks.lifecycle_events.items, "cut_read_1", .cancelled);
    try std.testing.expectEqualStrings("STEERED_DONE", hooks.finish_assistant_text.?);
}

/// Runs a turn whose first attempt writes `PARTIAL_BEFORE_DROP` and loses its
/// connection, and that the person, or steering, then cancels as
/// `completions` say. Steering adds `STEER_AFTER_CUT`; the turn's last
/// request answers it with `STEERED_DONE`.
fn runCutAttemptCancel(
    result_dir: []const u8,
    hooks: *FakeAgentRuntimeDeps,
    gateway: *FakeGateway,
    fixture: *PromptFixture,
    steered: bool,
) !void {
    const steering = [_][]const u8{"STEER_AFTER_CUT"};
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    if (steered) {
        hooks.immediate_steering_messages = &steering;
        hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
    }
    var turns: FollowUpCancel = .{};
    turns.init();
    var job = fixture.job();
    job.prompt = @constCast("CUT_ATTEMPT_PROMPT");
    job.history = &turns.history;
    try runFakePrompt(gateway, hooks, config, job);
}

/// With steering, it joins the turn after the cut attempt's text, which a
/// newline ends on screen: request `joined` shows the turn that way, and
/// the turn's last request, number `steered_requests`, sends the steering.
/// With none, the turn ends after `requests` requests, saved as
/// interrupted, from `origin`, with that text.
fn expectCutAttemptKept(
    hooks: *const FakeAgentRuntimeDeps,
    gateway: *const FakeGateway,
    steered: bool,
    requests: usize,
    joined: usize,
    steered_requests: usize,
    origin: types.CancellationOrigin,
) !void {
    if (steered) {
        try std.testing.expectEqual(steered_requests, gateway.request_bodies.items.len);
        try expectBodyContainsInOrder(gateway, joined, &.{ "PARTIAL_BEFORE_DROP", "STEER_AFTER_CUT" });
        try expectBodyContains(gateway, steered_requests - 1, "STEER_AFTER_CUT");
        try expectNewlineBeforeText(hooks, "STEERED_DONE");
        try std.testing.expectEqualStrings("STEERED_DONE", hooks.finish_assistant_text.?);
        return;
    }
    try std.testing.expectEqual(requests, gateway.request_bodies.items.len);
    const cancelled = hooks.history_turns.items[hooks.history_turns.items.len - 1];
    try std.testing.expect(cancelled == .interrupted);
    try std.testing.expectEqualStrings("CUT_ATTEMPT_PROMPT", cancelled.interrupted.user.text);
    try std.testing.expectEqualStrings("PARTIAL_BEFORE_DROP", cancelled.interrupted.assistant orelse "");
    try std.testing.expectEqual(origin, cancelled.interrupted.cancellation_origin);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
    for (hooks.saved_route_recovery_statuses.items) |status| try std.testing.expect(status.kind != .failed);
}

const cut_attempt: FakeCompletion = .{ .chunks = &.{"PARTIAL_BEFORE_DROP"}, .stream_error_after_chunks = error.ReadFailed };

test "a cancelled compaction keeps the reply text an attempt wrote before it was cut off" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    // The resend is refused for its size, and the cancel stops the summary
    // of the compaction after it. Steering joins in the same step, whose
    // next pass compacts again: the earlier turns, then the turn in
    // progress, which now holds the cut text and the steering, before it
    // sends the steered request.
    const completions = [_]FakeCompletion{
        cut_attempt,
        size_refusal,
        .{ .cancel_before_output = true },
        .{ .content = "Turn 1\nIn between: Ran make.\nT1: make ran\n\nFacts:\nF1 (T1): the build ran" },
        .{ .content = "Turn in progress\nIn between: Wrote part of a reply before its connection dropped." },
        steered_reply,
    };
    for ([_]bool{ false, true }) |steered| {
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var gateway = FakeGateway.init(alloc, if (steered) &completions else completions[0..3]);
        defer gateway.deinit();

        try runCutAttemptCancel(result_dir, &hooks, &gateway, &fixture, steered);

        try expectCutAttemptKept(&hooks, &gateway, steered, 3, 4, 6, .compaction);
    }
}

test "a cancel that a resend's build sees keeps the reply text an attempt wrote before it was cut off" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    const completions = [_]FakeCompletion{ cut_attempt, steered_reply };
    for ([_]bool{ false, true }) |steered| {
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var gateway = FakeGateway.init(alloc, if (steered) &completions else completions[0..1]);
        defer gateway.deinit();
        // The cancel comes while the resend is built.
        gateway.cancel_build_after_requests = 1;

        try runCutAttemptCancel(result_dir, &hooks, &gateway, &fixture, steered);

        try expectCutAttemptKept(&hooks, &gateway, steered, 1, 1, 2, .turn);
    }
}

/// The request a previous fx left unfinished, after it wrote `assistant` and
/// with the tool evidence `tool_state`.
fn resumedCheckpoint(job: QueuedPrompt, assistant: []const u8, tool_state: session_codec.RecoveryToolState) session_codec.RecoveryCheckpoint {
    return .{
        .turn_id = job.turn_id,
        .user = .{ .text = job.prompt },
        .assistant_source = @constCast(assistant),
        .cause = .network_interrupted,
        .action = .retrying_request,
        .tool_state = tool_state,
        .authority = .{ .provider = .gateway, .model = job.model },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 3,
        .consumed_provider_attempts = 0,
    };
}

/// The record a request leaves while it waits for its user to fix the
/// account, which a resume asks again before it resends.
fn quotaWaitRecord() recovery.Record {
    var probe: recovery.State = .{};
    _ = recovery.step(&probe, .{ .start = .{} }, 1_000);
    return recovery.step(&probe, .{ .failed = .{ .kind = .quota } }, 1_500).save.?;
}

test "a resumed request that asks before it resends saves the text its earlier run wrote with the question" {
    const alloc = std.testing.allocator;
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.enable_recovery_checkpoint = true;
    var fixture = PromptFixture{};
    hooks.cancel_on_need_user = &fixture.cancel_flag;
    var job = fixture.job();
    job.resumed.request = .{ .record = quotaWaitRecord() };
    job.resumed.checkpoint = resumedCheckpoint(job, "RESUMED_PARTIAL", .none);
    var gateway = FakeGateway.init(alloc, &.{});
    defer gateway.deinit();

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    // fx saves the turn with the question before it asks, so a crash while
    // the question waits resumes from that save, which keeps the text.
    try std.testing.expectEqual(@as(usize, 0), gateway.request_bodies.items.len);
    try std.testing.expect(hooks.recovery_checkpoints.items.len > 0);
    for (hooks.recovery_checkpoints.items) |checkpoint| {
        try std.testing.expectEqualStrings("RESUMED_PARTIAL", checkpoint.assistant_source);
    }
}

test "a cancel while a resumed request asks before it resends keeps the text its earlier run wrote" {
    const alloc = std.testing.allocator;
    const steering = [_][]const u8{"STEER_WHILE_ASKED"};
    const completions = [_]FakeCompletion{.{ .content = "STEERED_DONE" }};
    for ([_]bool{ false, true }) |steered| {
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        // The request was waiting for its user to fix the account, so the
        // resume asks again first, and the person cancels at the question,
        // or steering does.
        hooks.cancel_on_need_user = &fixture.cancel_flag;
        if (steered) {
            hooks.immediate_steering_messages = &steering;
            hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
        }
        var job = fixture.job();
        job.resumed.request = .{ .record = quotaWaitRecord() };
        job.resumed.checkpoint = resumedCheckpoint(job, "RESUMED_PARTIAL", .none);
        var gateway = FakeGateway.init(alloc, if (steered) &completions else completions[0..0]);
        defer gateway.deinit();

        try runFakePrompt(&gateway, &hooks, fixture.config(), job);

        if (steered) {
            try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
            try expectBodyContainsInOrder(&gateway, 0, &.{ "RESUMED_PARTIAL", "STEER_WHILE_ASKED" });
            try std.testing.expectEqualStrings("STEERED_DONE", hooks.finish_assistant_text.?);
        } else {
            try std.testing.expectEqual(@as(usize, 0), gateway.request_bodies.items.len);
            const cancelled = hooks.history_turns.items[hooks.history_turns.items.len - 1];
            try std.testing.expect(cancelled == .interrupted);
            try std.testing.expectEqualStrings("RESUMED_PARTIAL", cancelled.interrupted.assistant orelse "");
            try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
        }
    }
}

test "a provider switch while a resumed request asks before it resends keeps its prompt in the conversation" {
    const alloc = std.testing.allocator;
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.record_restored_prompt = true;
    var fixture = PromptFixture{};
    var end_flag: std.atomic.Value(bool) = .init(false);
    hooks.continue_on_need_user = &end_flag;
    var config = fixture.config();
    config.recovery_end_flag = &end_flag;
    var job = fixture.job();
    job.resumed.request = .{ .record = quotaWaitRecord() };
    job.resumed.checkpoint = resumedCheckpoint(job, "RESUMED_PARTIAL", .none);
    var gateway = FakeGateway.init(alloc, &.{});
    defer gateway.deinit();

    try runFakePrompt(&gateway, &hooks, config, job);

    // Nothing goes to the provider the person left, and the turn ends as
    // failed. The stopped turn it resumed holds a model's answer to the
    // prompt, so the prompt stays there and is not copied into the composer.
    try std.testing.expectEqual(@as(usize, 0), gateway.request_bodies.items.len);
    try expectPromptKept(&hooks);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}

/// Counts the steps a host's instrumentation sees start and end, and the
/// highest step number it saw.
const StepCount = struct {
    starts: usize = 0,
    ends: usize = 0,
    highest: usize = 0,

    fn emit(raw: *anyopaque, step: usize, event: runtime_observation.Event) void {
        const self: *StepCount = @ptrCast(@alignCast(raw));
        switch (event) {
            .step_start => {
                self.starts += 1;
                self.highest = @max(self.highest, step);
            },
            .step_end => self.ends += 1,
            else => {},
        }
    }

    fn observer(self: *StepCount) runtime_observation.Observer {
        return .{ .sink = .{ .context = self, .emit_fn = emit } };
    }
};

/// Steering that came before the step's model replied joined that step: a
/// turn of one step still sent `requests` requests, the last with
/// `steering`, and answered it, and the host saw one step start and end.
fn expectSteeringJoinedTheStep(hooks: *const FakeAgentRuntimeDeps, gateway: *const FakeGateway, steps: *const StepCount, requests: usize, steering: []const u8) !void {
    try std.testing.expectEqual(requests, gateway.request_bodies.items.len);
    try expectBodyContains(gateway, requests - 1, steering);
    try std.testing.expectEqualStrings("STEERED_DONE", hooks.finish_assistant_text.?);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
    try std.testing.expectEqual(@as(usize, 1), steps.starts);
    try std.testing.expectEqual(@as(usize, 1), steps.ends);
    try std.testing.expectEqual(@as(usize, 1), steps.highest);
}

test "steering while a resumed request asks before it resends joins that step, so a one-step turn answers it" {
    const alloc = std.testing.allocator;
    const steering = [_][]const u8{"STEER_WHILE_ASKED"};
    const completions = [_]FakeCompletion{steered_reply};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    // The request was waiting for its user to fix the account, so the resume
    // asks again first, and steering cancels at the question.
    hooks.cancel_on_need_user = &fixture.cancel_flag;
    hooks.immediate_steering_messages = &steering;
    hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
    var steps: StepCount = .{};
    var observer = steps.observer();
    hooks.observer = &observer;
    var config = fixture.config();
    config.agent_step_limit = 1;
    var job = fixture.job();
    job.resumed.request = .{ .record = quotaWaitRecord() };
    job.resumed.checkpoint = resumedCheckpoint(job, "RESUMED_PARTIAL", .none);
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();

    try runFakePrompt(&gateway, &hooks, config, job);

    try expectSteeringJoinedTheStep(&hooks, &gateway, &steps, 1, "STEER_WHILE_ASKED");
    try expectBodyContainsInOrder(&gateway, 0, &.{ "RESUMED_PARTIAL", "STEER_WHILE_ASKED" });
}

test "steering that a resend's build sees joins the step of the attempt it follows, so a one-step turn answers it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    const steering = [_][]const u8{"STEER_AFTER_CUT"};
    const completions = [_]FakeCompletion{ cut_attempt, steered_reply };
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    hooks.immediate_steering_messages = &steering;
    hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
    var steps: StepCount = .{};
    var observer = steps.observer();
    hooks.observer = &observer;
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    // The first attempt is cut off, and the cancel comes while its resend
    // is built: the attempt's head sees it.
    gateway.cancel_build_after_requests = 1;
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    config.agent_step_limit = 1;
    var turns: FollowUpCancel = .{};
    turns.init();
    var job = fixture.job();
    job.prompt = @constCast("CUT_ATTEMPT_PROMPT");
    job.history = &turns.history;

    try runFakePrompt(&gateway, &hooks, config, job);

    try expectSteeringJoinedTheStep(&hooks, &gateway, &steps, 2, "STEER_AFTER_CUT");
    try expectBodyContainsInOrder(&gateway, 1, &.{ "PARTIAL_BEFORE_DROP", "STEER_AFTER_CUT" });
}

test "steering while a failed request waits to resend joins its step, so a one-step turn answers it" {
    const alloc = std.testing.allocator;
    const steering = [_][]const u8{"STEER_WHILE_WAITING"};
    const completions = [_]FakeCompletion{
        .{ .stream_error = error.ReadFailed },
        steered_reply,
    };
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    // The connection drops, and steering cancels the wait before the resend.
    hooks.cancel_on_auto_retry_status = &fixture.cancel_flag;
    hooks.immediate_steering_messages = &steering;
    hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
    var steps: StepCount = .{};
    var observer = steps.observer();
    hooks.observer = &observer;
    var config = fixture.config();
    config.agent_step_limit = 1;
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try expectSteeringJoinedTheStep(&hooks, &gateway, &steps, 2, "STEER_WHILE_WAITING");
}

test "steering while a request the provider failed waits to resend joins its step, so a one-step turn answers it" {
    const alloc = std.testing.allocator;
    const steering = [_][]const u8{"STEER_AFTER_PROVIDER_FAILURE"};
    const completions = [_]FakeCompletion{
        .{ .status = .service_unavailable, .err_body = "{\"error\":{\"message\":\"try later\"}}" },
        steered_reply,
    };
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    // The provider answers 503, and steering cancels the wait before the
    // resend.
    hooks.cancel_on_auto_retry_status = &fixture.cancel_flag;
    hooks.immediate_steering_messages = &steering;
    hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
    var steps: StepCount = .{};
    var observer = steps.observer();
    hooks.observer = &observer;
    var config = fixture.config();
    config.agent_step_limit = 1;
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try expectSteeringJoinedTheStep(&hooks, &gateway, &steps, 2, "STEER_AFTER_PROVIDER_FAILURE");
}

test "steering while a reply that ended in a provider error waits to resend joins its step, so a one-step turn answers it" {
    const alloc = std.testing.allocator;
    const steering = [_][]const u8{"STEER_AFTER_ERROR_FINISH"};
    const completions = [_]FakeCompletion{
        unclearProviderError(.unexplained_error_finish, null),
        steered_reply,
    };
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    // The reply finishes with a provider error, and steering cancels the
    // wait before the resend.
    hooks.cancel_on_auto_retry_status = &fixture.cancel_flag;
    hooks.immediate_steering_messages = &steering;
    hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
    var steps: StepCount = .{};
    var observer = steps.observer();
    hooks.observer = &observer;
    var config = fixture.config();
    config.agent_step_limit = 1;
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try expectSteeringJoinedTheStep(&hooks, &gateway, &steps, 2, "STEER_AFTER_ERROR_FINISH");
}

test "steering while a failed request waits to resend keeps the wait and the try count" {
    const alloc = std.testing.allocator;
    const partial = [_][]const u8{"PARTIAL_BEFORE_WAIT"};
    const failures = [_]FakeCompletion{
        .{ .status = .too_many_requests, .err_body = "{\"error\":{\"code\":\"rate_limit_exceeded\",\"message\":\"slow down\"}}" },
        .{ .stream_error = error.ReadFailed },
        .{ .chunks = &partial, .finish_reason = .provider_error, .provider_failure_cause = .rate_limited, .provider_failure_detail = "rate_limit_exceeded: retry later" },
    };
    for (failures) |failure| {
        const steering = [_][]const u8{"STEER_DURING_WAIT"};
        const completions = [_]FakeCompletion{ failure, steered_reply };
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.enable_recovery_checkpoint = true;
        var fixture = PromptFixture{};
        // The request fails, and the person sends a message while fx waits
        // to send it again.
        hooks.cancel_on_auto_retry_status = &fixture.cancel_flag;
        hooks.immediate_steering_messages = &steering;
        hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
        var steps: StepCount = .{};
        var observer = steps.observer();
        hooks.observer = &observer;
        var config = fixture.config();
        config.agent_step_limit = 1;
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();

        try runFakePrompt(&gateway, &hooks, config, fixture.job());

        try expectSteeringJoinedTheStep(&hooks, &gateway, &steps, 2, "STEER_DURING_WAIT");
        // The message went with the module's own resend after its wait, as
        // try 2, not as a new request's first try.
        const resent_as_try_2 = for (hooks.route_recovery_statuses.items) |status| {
            if (status.kind == .retrying and std.mem.endsWith(u8, status.text.slice(), "(try 2)")) break true;
        } else false;
        try std.testing.expect(resent_as_try_2);
        try expectRecovered(&hooks, 2);
        // Text the failed attempt wrote goes once, before the message.
        const resent = gateway.request_bodies.items[1];
        if (failure.chunks.len > 0) {
            try expectBodyContainsInOrder(&gateway, 1, &.{ "PARTIAL_BEFORE_WAIT", "STEER_DURING_WAIT" });
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, resent, "PARTIAL_BEFORE_WAIT"));
        }
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, resent, "STEER_DURING_WAIT"));
        // The turn was saved with the message during the wait, in a save
        // that goes before no send, so a crash then keeps the message.
        const saved_in_wait = found: {
            for (hooks.recovery_checkpoints.items) |checkpoint| {
                if (checkpoint.outstanding_reservation) continue;
                for (checkpoint.execution.steering) |steer| {
                    if (std.mem.find(u8, steer.text, "STEER_DURING_WAIT") != null) break :found true;
                }
            }
            break :found false;
        };
        try std.testing.expect(saved_in_wait);
    }
}

test "steering while a refused login waits to resend keeps the wait and the try count" {
    const alloc = std.testing.allocator;
    const refused = "{\"error\":{\"message\":\"refused for now\"}}";
    const steering = [_][]const u8{"STEER_DURING_REFUSED_WAIT"};
    // The first send and its replay after a refresh that worked are both
    // refused, so the request waits; the person sends a message then.
    const completions = [_]FakeCompletion{
        .{ .status = .unauthorized, .err_body = refused },
        .{ .status = .unauthorized, .err_body = refused },
        steered_reply,
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.credential_refresh_tokens = &.{ "token-before", "token-before", "token-after", "token-after", "token-after" };
    var fixture = PromptFixture{};
    hooks.cancel_on_auto_retry_status = &fixture.cancel_flag;
    hooks.immediate_steering_messages = &steering;
    hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    var job = fixture.job();
    job.credential_source = .fx_login;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 2, "STEER_DURING_REFUSED_WAIT");
    try std.testing.expectEqualStrings("STEERED_DONE", hooks.finish_assistant_text.?);
    // The module's own resend after its wait carried the message, so the
    // request recovered on its try 2, and the refused reason showed once.
    try expectRecovered(&hooks, 2);
    try std.testing.expectEqual(@as(usize, 1), hooks.system_notices.items.len);
}

test "steering while a non-gateway request waits to resend saves the turn with the message" {
    const alloc = std.testing.allocator;
    const steering = [_][]const u8{"STEER_DURING_CODEX_WAIT"};
    const completions = [_]FakeCompletion{
        .{ .status = .too_many_requests, .err_body = "{\"error\":{\"code\":\"rate_limit_exceeded\",\"message\":\"slow down\"}}" },
        steered_reply,
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.enable_recovery_checkpoint = true;
    var fixture = PromptFixture{};
    hooks.cancel_on_auto_retry_status = &fixture.cancel_flag;
    hooks.immediate_steering_messages = &steering;
    hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
    var job = fixture.job();
    job.provider = .codex;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 1, "STEER_DURING_CODEX_WAIT");
    // The message left the queue during the wait, so a crash then keeps it
    // only through a save before the resend, with one send spent
    // (`RULES.md` R3.4).
    const saved = found: {
        for (hooks.recovery_checkpoints.items) |checkpoint| {
            if (checkpoint.consumed_provider_attempts != 1) continue;
            for (checkpoint.execution.steering) |steer| {
                if (std.mem.find(u8, steer.text, "STEER_DURING_CODEX_WAIT") != null) break :found true;
            }
        }
        break :found false;
    };
    try std.testing.expect(saved);
}

test "steering while a sign-in wait's own resend failed takes the request's place" {
    const alloc = std.testing.allocator;
    const expired = "{\"error\":{\"message\":\"token expired\"}}";
    const steering = [_][]const u8{"STEER_DURING_SIGN_IN_WAIT"};
    // The login expired, so the request waits for a sign-in. The wait's own
    // resend gets a 503, so it waits for the sign-in again, and the person
    // sends a message: their answer, which takes the request's place.
    const completions = [_]FakeCompletion{
        .{ .status = .unauthorized, .err_body = expired },
        .{ .status = .service_unavailable, .err_body = "{\"error\":{\"message\":\"try later\"}}" },
        steered_reply,
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.credential_refresh_tokens = &.{"token-before"};
    hooks.credential_refresh_fail_force = true;
    var fixture = PromptFixture{};
    hooks.cancel_on_need_user = &fixture.cancel_flag;
    // The wait after the resend failed, not the resend's own status.
    hooks.cancel_on_need_user_attempt = 2;
    hooks.cancel_on_need_user_text = "next try in";
    hooks.immediate_steering_messages = &steering;
    hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    var job = fixture.job();
    job.credential_source = .fx_login;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 2, "STEER_DURING_SIGN_IN_WAIT");
    try std.testing.expectEqualStrings("STEERED_DONE", hooks.finish_assistant_text.?);
    // A new request answered at once; the waiting one never resent with the
    // message after another sign-in wait.
    for (hooks.route_recovery_statuses.items) |status| try std.testing.expect(status.kind != .recovered);
}

test "steering that stops a reply on the wire joins its step, so a one-step turn answers it" {
    const alloc = std.testing.allocator;
    const steering = [_][]const u8{"STEER_MID_REPLY"};
    // The reply streams a start, then steering stops the request.
    const completions = [_]FakeCompletion{
        .{ .chunks = &.{"PARTIAL_REPLY"}, .cancel_after_chunks = true, .stream_error_after_chunks = error.Cancelled },
        steered_reply,
    };
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    hooks.immediate_steering_messages = &steering;
    hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
    var steps: StepCount = .{};
    var observer = steps.observer();
    hooks.observer = &observer;
    var config = fixture.config();
    config.agent_step_limit = 1;
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try expectSteeringJoinedTheStep(&hooks, &gateway, &steps, 2, "STEER_MID_REPLY");
    try expectBodyContainsInOrder(&gateway, 1, &.{ "PARTIAL_REPLY", "STEER_MID_REPLY" });
    // The stopped reply's text and the steered reply are two answers.
    try std.testing.expect(test_support.answerBreakBetweenTexts(&hooks));
}

test "two steers that each stop a reply on the wire both join its step, so a one-step turn answers them" {
    const alloc = std.testing.allocator;
    const first = [_][]const u8{"STEER_ONE"};
    const second = [_][]const u8{"STEER_TWO"};
    // Each of the first two replies streams a start, then steering stops it.
    const completions = [_]FakeCompletion{
        .{ .chunks = &.{"PARTIAL_ONE"}, .cancel_after_chunks = true, .stream_error_after_chunks = error.Cancelled },
        .{ .chunks = &.{"PARTIAL_TWO"}, .cancel_after_chunks = true, .stream_error_after_chunks = error.Cancelled },
        steered_reply,
    };
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    hooks.immediate_steering_messages = &first;
    hooks.second_immediate_steering_messages = &second;
    hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
    var steps: StepCount = .{};
    var observer = steps.observer();
    hooks.observer = &observer;
    var config = fixture.config();
    config.agent_step_limit = 1;
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try expectSteeringJoinedTheStep(&hooks, &gateway, &steps, 3, "STEER_TWO");
    try expectBodyContainsInOrder(&gateway, 2, &.{ "PARTIAL_ONE", "STEER_ONE", "PARTIAL_TWO", "STEER_TWO" });
}

test "steering that comes after a reply the step kept starts the next step" {
    const alloc = std.testing.allocator;
    const steering = [_][]const u8{"STEER_AFTER_REPLY"};
    // The reply completes, and steering sets the cancel after it.
    const completions = [_]FakeCompletion{
        .{ .chunks = &.{"FIRST_REPLY_DONE"}, .content = "FIRST_REPLY_DONE", .cancel_after_chunks = true },
        steered_reply,
    };
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    hooks.immediate_steering_messages = &steering;
    hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
    var steps: StepCount = .{};
    var observer = steps.observer();
    hooks.observer = &observer;
    var config = fixture.config();
    config.agent_step_limit = 2;
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContainsInOrder(&gateway, 1, &.{ "FIRST_REPLY_DONE", "STEER_AFTER_REPLY" });
    try std.testing.expectEqualStrings("STEERED_DONE", hooks.finish_assistant_text.?);
    // The step spent its reply, so the steering is the second step.
    try std.testing.expectEqual(@as(usize, 2), steps.starts);
    try std.testing.expectEqual(@as(usize, 2), steps.ends);
    try std.testing.expectEqual(@as(usize, 2), steps.highest);
}

test "steering that comes after a reply the last allowed step kept stays queued for the next turn" {
    const alloc = std.testing.allocator;
    const steering = [_][]const u8{"STEER_AFTER_REPLY"};
    const completions = [_]FakeCompletion{
        .{ .chunks = &.{"FIRST_REPLY_DONE"}, .content = "FIRST_REPLY_DONE", .cancel_after_chunks = true },
        .{ .content = "UNEXPECTED_REQUEST_AFTER_LIMIT" },
    };
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    hooks.immediate_steering_messages = &steering;
    hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
    var config = fixture.config();
    config.agent_step_limit = 1;
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    // No step is left for the steering, so it stays queued for the next
    // turn; taken here, the ending turn would drop it.
    try std.testing.expectEqual(@as(usize, 0), hooks.immediate_steering_take_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
}

/// A host's instrumentation that sets the cancel as the first step starts,
/// as steering sent just then does.
const CancelAtFirstStep = struct {
    cancel: *std.atomic.Value(bool),
    fired: bool = false,

    fn emit(raw: *anyopaque, step: usize, event: runtime_observation.Event) void {
        const self: *CancelAtFirstStep = @ptrCast(@alignCast(raw));
        if (event != .step_start or step != 1 or self.fired) return;
        self.fired = true;
        self.cancel.store(true, .seq_cst);
    }
};

test "steering at a step's start drops the resend that a resumed turn planned" {
    const alloc = std.testing.allocator;
    const steering = [_][]const u8{"STEER_AT_STEP_START"};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    hooks.immediate_steering_messages = &steering;
    hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
    var at_first_step: CancelAtFirstStep = .{ .cancel = &fixture.cancel_flag };
    var observer: runtime_observation.Observer = .{ .sink = .{ .context = &at_first_step, .emit_fn = CancelAtFirstStep.emit } };
    hooks.observer = &observer;
    var job = fixture.job();
    // The earlier run's tool start is uncertain, so its resend would
    // reconcile it with no tools.
    job.resumed.checkpoint = resumedCheckpoint(job, "", .uncertain);
    const completions = [_]FakeCompletion{.{ .content = "STEERED_DONE" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expect(at_first_step.fired);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    // The steering is the person's new request: the step it starts sends
    // tools and no reconciliation.
    try expectBodyContains(&gateway, 0, "STEER_AT_STEP_START");
    try expectBodyNotContains(&gateway, 0, "\"toolChoice\":{\"type\":\"none\"}");
    try expectBodyNotContains(&gateway, 0, "Reconcile the available tool evidence above");
    try std.testing.expectEqualStrings("STEERED_DONE", hooks.finish_assistant_text.?);
}

/// Runs a resumed turn whose earlier run left `checkpoint`, and the record
/// `resumed` to resume its request from, cancelled as its first step
/// starts, by steering when `steered`.
fn runStepStartCancel(hooks: *FakeAgentRuntimeDeps, gateway: *FakeGateway, fixture: *PromptFixture, checkpoint: session_codec.RecoveryCheckpoint, steered: bool, resumed: ?types.RecoveryResume) !void {
    const steering = [_][]const u8{"STEER_AT_STEP_START"};
    if (steered) {
        hooks.immediate_steering_messages = &steering;
        hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
    }
    var at_first_step: CancelAtFirstStep = .{ .cancel = &fixture.cancel_flag };
    var observer: runtime_observation.Observer = .{ .sink = .{ .context = &at_first_step, .emit_fn = CancelAtFirstStep.emit } };
    hooks.observer = &observer;
    defer hooks.observer = null;
    var job = fixture.job();
    job.resumed.checkpoint = checkpoint;
    job.resumed.request = resumed;
    try runFakePrompt(gateway, hooks, fixture.config(), job);
    try std.testing.expect(at_first_step.fired);
}

/// Runs a resumed turn whose earlier run left `checkpoint` and `resumed`,
/// cancelled before its first step starts, by steering when `steered`.
fn runCancelBeforeFirstStep(hooks: *FakeAgentRuntimeDeps, gateway: *FakeGateway, fixture: *PromptFixture, checkpoint: session_codec.RecoveryCheckpoint, steered: bool, resumed: ?types.RecoveryResume) !void {
    const steering = [_][]const u8{"STEER_BEFORE_THE_FIRST_STEP"};
    if (steered) {
        hooks.immediate_steering_messages = &steering;
        hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
    }
    var job = fixture.job();
    job.resumed.checkpoint = checkpoint;
    job.resumed.request = resumed;
    fixture.cancel_flag.store(true, .seq_cst);
    try runFakePrompt(gateway, hooks, fixture.config(), job);
}

/// The turn ended interrupted, before any request, and was saved with the
/// text its earlier run wrote, which this host, that did not show it yet,
/// shows.
fn expectSavedWithEarlierText(hooks: *const FakeAgentRuntimeDeps, gateway: *const FakeGateway, earlier: []const u8) !void {
    try std.testing.expectEqual(@as(usize, 0), gateway.request_bodies.items.len);
    try std.testing.expect(test_support.textContains(hooks, earlier));
    const cancelled = hooks.history_turns.items[hooks.history_turns.items.len - 1];
    try std.testing.expect(cancelled == .interrupted);
    try std.testing.expectEqualStrings(earlier, cancelled.interrupted.assistant orelse "");
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
}

/// The steering went out in the turn's one request, after the text the
/// earlier run wrote, as a new request: nothing of the earlier run's
/// request was restored, delivered, sent again, or resumed.
fn expectSteeredAfterEarlierText(hooks: *const FakeAgentRuntimeDeps, gateway: *const FakeGateway, steering: []const u8) !void {
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try expectBodyContainsInOrder(gateway, 0, &.{ "EARLIER_RUN_TEXT", steering });
    try expectBodyNotContains(gateway, 0, "Reconcile the available tool evidence above");
    try expectBodyNotContains(gateway, 0, "\"toolChoice\":{\"type\":\"none\"}");
    try std.testing.expect(!test_support.textContains(hooks, "Restarted the answer"));
    // This host did not show that text yet, so it shows it before the
    // steering joins, which keeps it above the steering, and before the
    // newline that ends it.
    const shown_before_steering = hooks.texts_at_steering_take orelse return error.TestUnexpectedResult;
    try std.testing.expect(for (hooks.texts.items[0..shown_before_steering]) |shown| {
        if (std.mem.find(u8, shown, "EARLIER_RUN_TEXT") != null) break true;
    } else false);
    try expectNewlineBeforeText(hooks, "STEERED_DONE");
    // The earlier run's text and the steered reply are two answers, so a
    // host that joins answer text starts the reply as a new one.
    try std.testing.expect(test_support.answerBreakBetweenTexts(hooks));
    try std.testing.expectEqual(@as(?u32, null), hooks.model_calls.items[0].recovered_on_try);
    try std.testing.expectEqualStrings("STEERED_DONE", hooks.finish_assistant_text.?);
}

/// The record a request leaves while its first try is on the wire, as fx
/// dies, so a resume sends it as its second try.
fn recordOnTheWire() recovery.Record {
    var state: recovery.State = .{};
    return recovery.step(&state, .{ .start = .{} }, 1_000).save.?;
}

test "steering as a resumed turn's first step starts sends a new request, not the one its earlier run left" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{steered_reply};
    // A resume that waits on a question asks the person first, and a resume
    // on the wire goes out as the request's second try; the steered request
    // does neither.
    for ([_]types.RecoveryResume{ .{ .record = quotaWaitRecord() }, .{ .record = recordOnTheWire() } }) |resumed| {
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        hooks.cancel_on_need_user = &fixture.cancel_flag;
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();

        try runStepStartCancel(&hooks, &gateway, &fixture, resumedCheckpoint(fixture.job(), "EARLIER_RUN_TEXT", .uncertain), true, resumed);

        try expectSteeredAfterEarlierText(&hooks, &gateway, "STEER_AT_STEP_START");
    }
}

test "a cancel before a resumed turn's first step keeps the text its earlier run wrote" {
    const alloc = std.testing.allocator;
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var gateway = FakeGateway.init(alloc, &.{});
    defer gateway.deinit();

    try runCancelBeforeFirstStep(&hooks, &gateway, &fixture, resumedCheckpoint(fixture.job(), "EARLIER_RUN_TEXT", .none), false, .{ .record = quotaWaitRecord() });

    try expectSavedWithEarlierText(&hooks, &gateway, "EARLIER_RUN_TEXT");
}

test "a cancel before a resumed turn's first step still clears its checkpoint when saving the turn fails" {
    const alloc = std.testing.allocator;
    // The cancel lands before the turn resolves the model's capabilities,
    // and while it resolves them.
    for ([_]bool{ false, true }) |while_resolving| {
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.enable_recovery_checkpoint = true;
        hooks.history_propagation_error = error.TestHistoryPropagationFailed;
        var fixture = PromptFixture{};
        var gateway = FakeGateway.init(alloc, &.{});
        defer gateway.deinit();
        const config = fixture.config();
        var job = fixture.job();
        if (while_resolving) {
            hooks.cancel_on_capability_resolution = &fixture.cancel_flag;
            job.agent_settings.effort = types.ReasoningEffort.literal("high");
            job.model = @constCast("provider/new-reasoning-model");
        } else fixture.cancel_flag.store(true, .seq_cst);
        job.resumed.checkpoint = resumedCheckpoint(job, "EARLIER_RUN_TEXT", .none);
        job.resumed.request = .{ .record = quotaWaitRecord() };

        try std.testing.expectError(error.TestHistoryPropagationFailed, runFakePrompt(&gateway, &hooks, config, job));

        // No commit reached the host, so only the clear keeps a later resume
        // from continuing the turn the person stopped.
        try std.testing.expectEqual(@as(usize, 0), gateway.request_bodies.items.len);
        try std.testing.expectEqual(@as(usize, @intFromBool(while_resolving)), hooks.capability_queries.items.len);
        try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
        try std.testing.expectEqual(@as(usize, 1), hooks.recovery_checkpoint_clears);
    }
}

test "steering before a resumed turn's first step follows the text its earlier run wrote, even a reply saved to deliver" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{steered_reply};
    // A request that left a call it cannot prove would resend to reconcile
    // it, and a reply saved whole would be delivered.
    const earlier_runs = [_]struct { types.ModelRecoveryAction, session_codec.RecoveryToolState }{
        .{ .retrying_request, .uncertain },
        .{ .delivering_response, .none },
    };
    for (earlier_runs) |earlier_run| {
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        hooks.cancel_on_need_user = &fixture.cancel_flag;
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var checkpoint = resumedCheckpoint(fixture.job(), "EARLIER_RUN_TEXT", earlier_run[1]);
        checkpoint.action = earlier_run[0];

        try runCancelBeforeFirstStep(&hooks, &gateway, &fixture, checkpoint, true, .{ .record = quotaWaitRecord() });

        try expectSteeredAfterEarlierText(&hooks, &gateway, "STEER_BEFORE_THE_FIRST_STEP");
    }
}

test "a resumed turn the crash-loop guard stops keeps the text its earlier run wrote" {
    const alloc = std.testing.allocator;
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var gateway = FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var job = fixture.job();
    job.resumed.checkpoint = resumedCheckpoint(job, "EARLIER_RUN_TEXT", .none);
    job.resumed.request = .{ .crashes = recovery.crash_loop_after };

    try std.testing.expectError(error.CrashLoop, runFakePrompt(&gateway, &hooks, fixture.config(), job));

    // The step showed the text as it started, so the failed turn keeps it.
    try std.testing.expectEqual(@as(usize, 0), gateway.request_bodies.items.len);
    try std.testing.expect(test_support.textContains(&hooks, "EARLIER_RUN_TEXT"));
    const failed = hooks.history_turns.items[hooks.history_turns.items.len - 1];
    try std.testing.expect(failed == .interrupted);
    try std.testing.expectEqual(types.InterruptedTerminalReason.failed, failed.interrupted.terminal_reason);
    try std.testing.expectEqualStrings("EARLIER_RUN_TEXT", failed.interrupted.assistant orelse "");
}

test "a steer that hands off as a resumed turn's first step starts keeps the text its earlier run wrote" {
    const alloc = std.testing.allocator;
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    const steering = [_][]const u8{"$review the change"};
    hooks.steering_messages = &steering;
    hooks.steering_handoff = true;
    var fixture = PromptFixture{};
    var gateway = FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var job = fixture.job();
    job.resumed.checkpoint = resumedCheckpoint(job, "EARLIER_RUN_TEXT", .none);

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try expectSavedWithEarlierText(&hooks, &gateway, "EARLIER_RUN_TEXT");
}

test "a resumed turn at the crash-loop guard takes no step, whatever waits, and keeps the text its earlier run wrote" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "SENT_AT_THE_GUARD" }};
    const steering = [_][]const u8{"STEER_AT_THE_GUARD"};
    // What can wait for a resumed turn's first step: steering, a saved reply
    // to deliver, or only the earlier run's text with its request to resend.
    const Case = enum { steering, saved_reply, earlier_text };
    for ([_]Case{ .steering, .saved_reply, .earlier_text }) |case| {
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        if (case == .steering) hooks.steering_messages = &steering;
        var fixture = PromptFixture{};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var job = fixture.job();
        const action: types.ModelRecoveryAction = if (case == .saved_reply) .delivering_response else .retrying_request;
        job.resumed.checkpoint = earlierRunCheckpoint(job, action, .none);
        job.resumed.request = .{
            .record = if (case == .saved_reply) recordOnTheWire() else quotaWaitRecord(),
            .crashes = recovery.crash_loop_after,
        };

        try std.testing.expectError(error.CrashLoop, runFakePrompt(&gateway, &hooks, fixture.config(), job));

        try std.testing.expectEqual(@as(usize, 0), gateway.request_bodies.items.len);
        try std.testing.expect(hooks.texts_at_steering_take == null);
        try std.testing.expectEqual(@as(usize, 1), hooks.system_notices.items.len);
        try std.testing.expectEqualStrings(recovery.crash_loop_notice, hooks.system_notices.items[0]);
        // A client without notices reads the notice as the next text, so the
        // turn ends the shown text's line first.
        const texts = hooks.texts.items;
        try std.testing.expect(texts.len >= 2);
        try std.testing.expect(std.mem.find(u8, texts[texts.len - 2], "EARLIER_RUN_TEXT") != null);
        try std.testing.expectEqualStrings("\n", texts[texts.len - 1]);
        const saved = hooks.history_turns.items[hooks.history_turns.items.len - 1];
        try std.testing.expect(saved == .interrupted);
        try std.testing.expectEqualStrings("EARLIER_RUN_TEXT", saved.interrupted.assistant orelse "");
    }
}

/// A resumed checkpoint whose earlier run wrote EARLIER_RUN_TEXT, ended as
/// `action` with its calls in `tool_state`.
fn earlierRunCheckpoint(job: QueuedPrompt, action: types.ModelRecoveryAction, tool_state: session_codec.RecoveryToolState) session_codec.RecoveryCheckpoint {
    var checkpoint = resumedCheckpoint(job, "EARLIER_RUN_TEXT", tool_state);
    checkpoint.action = action;
    return checkpoint;
}

test "steering that a resumed turn's first step takes as it starts follows the text its earlier run wrote, with no cancel" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{steered_reply};
    const steering = [_][]const u8{"STEER_AT_THE_BOUNDARY"};
    // A resume that waits for quota, of a request that left a call it cannot
    // prove, and a resume on the wire of a reply saved to deliver: mail and
    // steering that do not cancel join as the step starts.
    const earlier_runs = [_]struct { types.RecoveryResume, types.ModelRecoveryAction, session_codec.RecoveryToolState }{
        .{ .{ .record = quotaWaitRecord() }, .retrying_request, .uncertain },
        .{ .{ .record = recordOnTheWire() }, .delivering_response, .none },
    };
    for (earlier_runs) |earlier_run| {
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        hooks.cancel_on_need_user = &fixture.cancel_flag;
        hooks.steering_messages = &steering;
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var job = fixture.job();
        job.resumed.checkpoint = earlierRunCheckpoint(job, earlier_run[1], earlier_run[2]);
        job.resumed.request = earlier_run[0];

        try runFakePrompt(&gateway, &hooks, fixture.config(), job);

        try expectSteeredAfterEarlierText(&hooks, &gateway, "STEER_AT_THE_BOUNDARY");
    }
}

test "a resumed turn shows the text its earlier run wrote once, on a host that does not show it yet" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "RESENT_DONE" }};
    for ([_]types.ModelRecoveryAction{ .retrying_request, .delivering_response }) |action| {
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var job = fixture.job();
        job.resumed.checkpoint = earlierRunCheckpoint(job, action, .none);

        try runFakePrompt(&gateway, &hooks, fixture.config(), job);

        var shown: usize = 0;
        for (hooks.texts.items) |text| shown += std.mem.count(u8, text, "EARLIER_RUN_TEXT");
        try std.testing.expectEqual(@as(usize, 1), shown);
    }
}

test "a cancel while a resumed turn's first step reads its runtime context keeps the text its earlier run wrote, even a reply saved to deliver" {
    const alloc = std.testing.allocator;
    for ([_]types.ModelRecoveryAction{ .retrying_request, .delivering_response }) |action| {
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        hooks.cancel_on_need_user = &fixture.cancel_flag;
        hooks.cancel_on_runtime_context = &fixture.cancel_flag;
        var gateway = FakeGateway.init(alloc, &.{});
        defer gateway.deinit();
        var job = fixture.job();
        job.resumed.checkpoint = earlierRunCheckpoint(job, action, .none);
        job.resumed.request = .{ .record = quotaWaitRecord() };

        try runFakePrompt(&gateway, &hooks, fixture.config(), job);

        try expectSavedWithEarlierText(&hooks, &gateway, "EARLIER_RUN_TEXT");
        try std.testing.expect(!test_support.textContains(&hooks, "Restarted the answer"));
    }
}

test "a cancel that ends a resumed turn's first step with an error keeps the text its earlier run wrote" {
    const alloc = std.testing.allocator;
    for ([_]types.ModelRecoveryAction{ .retrying_request, .delivering_response }) |action| {
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        hooks.cancel_on_need_user = &fixture.cancel_flag;
        // The cancel lands as the step reads its runtime context, and the
        // read ends with it, so the turn leaves its steps as an error.
        hooks.cancel_on_runtime_context = &fixture.cancel_flag;
        hooks.runtime_context_error = error.Cancelled;
        var gateway = FakeGateway.init(alloc, &.{});
        defer gateway.deinit();
        var job = fixture.job();
        job.resumed.checkpoint = earlierRunCheckpoint(job, action, .none);
        job.resumed.request = .{ .record = quotaWaitRecord() };

        try runFakePrompt(&gateway, &hooks, fixture.config(), job);

        try expectSavedWithEarlierText(&hooks, &gateway, "EARLIER_RUN_TEXT");
        try std.testing.expect(!test_support.textContains(&hooks, "Restarted the answer"));
    }
}

test "steering while a resumed turn's first step reads its runtime context follows the text its earlier run wrote, even a reply saved to deliver" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{steered_reply};
    const steering = [_][]const u8{"STEER_DURING_RUNTIME_CONTEXT"};
    for ([_]types.ModelRecoveryAction{ .retrying_request, .delivering_response }) |action| {
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        hooks.cancel_on_need_user = &fixture.cancel_flag;
        hooks.cancel_on_runtime_context = &fixture.cancel_flag;
        hooks.immediate_steering_messages = &steering;
        hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var job = fixture.job();
        job.resumed.checkpoint = earlierRunCheckpoint(job, action, .none);
        job.resumed.request = .{ .record = quotaWaitRecord() };

        try runFakePrompt(&gateway, &hooks, fixture.config(), job);

        try expectSteeredAfterEarlierText(&hooks, &gateway, "STEER_DURING_RUNTIME_CONTEXT");
    }
}

/// Runs a resumed turn, whose earlier run wrote EARLIER_RUN_TEXT and left its
/// calls in `tool_state`, with a history its first step compacts before its
/// request. The step's start takes steering first, and the boundary after
/// the compaction second.
fn runCompactingResumedTurn(hooks: *FakeAgentRuntimeDeps, gateway: *FakeGateway, tool_state: session_codec.RecoveryToolState) !void {
    const model = "provider/compaction-handoff";
    const available_overrides = [_]ModelCapabilityOverride{.{
        .model = model,
        .capabilities = .{ .context_window = 45_000 },
    }};
    hooks.available_capability_overrides = &available_overrides;
    defer hooks.available_capability_overrides = &.{};
    hooks.steering_take_at = 2;
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast(model);
    var history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("COMPACT_HANDOFF_OLD_USER") },
            .assistant = @constCast("COMPACT_HANDOFF_OLD_ASSISTANT\n" ++ text_utils.repeat("h", 150_000)),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("COMPACT_HANDOFF_RECENT_USER") },
            .assistant = @constCast("COMPACT_HANDOFF_RECENT_ASSISTANT"),
        } },
    };
    job.history = &history;
    job.unversioned_history_count = history.len;
    job.resumed.checkpoint = resumedCheckpoint(job, "EARLIER_RUN_TEXT", tool_state);
    try runFakePrompt(gateway, hooks, fixture.config(), job);
}

test "a steer that hands off after a resumed turn's first step compacts keeps the text its earlier run wrote" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const steering = [_][]const u8{"$review the change"};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.steering_messages = &steering;
    hooks.steering_handoff = true;

    try runCompactingResumedTurn(&hooks, &gateway, .none);

    // The step compacted, and the steer after it handed off before the
    // step's request went out.
    try std.testing.expectEqual(@as(usize, 0), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 2), hooks.steering_take_count);
    try std.testing.expectEqual(@as(usize, 2), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .compacted_summary);
    const handed_off = hooks.history_turns.items[1];
    try std.testing.expect(handed_off == .interrupted);
    try std.testing.expect(handed_off.interrupted.steering_handoff);
    try std.testing.expectEqualStrings("EARLIER_RUN_TEXT", handed_off.interrupted.assistant orelse "");
}

test "steering that joins after a resumed turn's first step compacts follows the text its earlier run wrote" {
    const alloc = std.testing.allocator;
    const steering = [_][]const u8{"STEER_AFTER_COMPACTION"};
    for ([_]bool{ false, true }) |cancelled| {
        const completions = [_]FakeCompletion{if (cancelled) .{ .cancel_before_output = true } else steered_reply};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.steering_messages = &steering;

        // The earlier run left a call it cannot prove, so its resend would
        // reconcile that call with no tools.
        try runCompactingResumedTurn(&hooks, &gateway, .uncertain);

        try std.testing.expect(hooks.history_turns.items[0] == .compacted_summary);
        // The steering is the person's new request after that text.
        try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
        try expectBodyContainsInOrder(&gateway, 0, &.{ "EARLIER_RUN_TEXT", "STEER_AFTER_COMPACTION" });
        try expectBodyNotContains(&gateway, 0, "Reconcile the available tool evidence above");
        try expectBodyNotContains(&gateway, 0, "\"toolChoice\":{\"type\":\"none\"}");
        if (cancelled) {
            // The turn holds that text before the steering now, so a cancel
            // of the steered request saves no second copy of it.
            const turn = hooks.history_turns.items[hooks.history_turns.items.len - 1];
            try std.testing.expect(turn == .interrupted);
            try std.testing.expectEqualStrings("", turn.interrupted.assistant orelse "");
        } else {
            try expectNewlineBeforeText(&hooks, "STEERED_DONE");
            try std.testing.expectEqualStrings("STEERED_DONE", hooks.finish_assistant_text.?);
        }
    }
}

test "a cancel while a resumed turn's request asks for image support keeps the text its earlier run wrote, and steering follows it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const history_image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, history_image);
    var history_images = [_]types.ImageAttachment{history_image};
    // Only an earlier turn has an image, so the turn asks whether the model
    // takes images as its request is built, not before its first step.
    var history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("Is this redirect right? [Image #1]"), .images = &history_images },
        .assistant = @constCast("It is the local callback."),
    } }};
    const completions = [_]FakeCompletion{steered_reply};
    const steering = [_][]const u8{"STEER_WHILE_ASKING_IMAGE_SUPPORT"};
    for ([_]bool{ false, true }) |steered| {
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.default_model_capabilities = .{ .image_input_support = .unknown, .context_window = 200_000 };
        var fixture = PromptFixture{};
        hooks.cancel_first_capability_resolution = &fixture.cancel_flag;
        if (steered) {
            hooks.immediate_steering_messages = &steering;
            hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
        }
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var job = fixture.job();
        job.history = history[0..];
        job.resumed.checkpoint = resumedCheckpoint(job, "EARLIER_RUN_TEXT", .none);

        try runFakePrompt(&gateway, &hooks, fixture.config(), job);

        if (steered) {
            // The cancelled question got no reply, so the steered request
            // asks again before it is sent.
            try std.testing.expectEqual(@as(usize, 2), hooks.capability_queries.items.len);
            try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
            try expectBodyContainsInOrder(&gateway, 0, &.{ "EARLIER_RUN_TEXT", "STEER_WHILE_ASKING_IMAGE_SUPPORT" });
            try std.testing.expectEqualStrings("STEERED_DONE", hooks.finish_assistant_text.?);
        } else {
            try std.testing.expectEqual(@as(usize, 1), hooks.capability_queries.items.len);
            try std.testing.expectEqual(@as(usize, 0), gateway.request_bodies.items.len);
            const cancelled = hooks.history_turns.items[hooks.history_turns.items.len - 1];
            try std.testing.expect(cancelled == .interrupted);
            try std.testing.expectEqualStrings("EARLIER_RUN_TEXT", cancelled.interrupted.assistant orelse "");
            try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
        }
    }
}

/// An image a resumed turn's earlier run sent, held in memory with its
/// digest, which `digest` holds.
fn earlierRunImage(digest: *[64]u8) types.ImageAttachment {
    const bytes = "\x89PNG\r\n\x1a\nimage bytes";
    var actual: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &actual, .{});
    digest.* = std.fmt.bytesToHex(actual, .lower);
    return .{ .path = @constCast("earlier.png"), .media_type = @constCast("image/png"), .snapshot_sha256 = digest, .inline_data = @constCast(bytes) };
}

test "a cancel while a resumed turn checks its earlier run's images keeps that run's text, and steering follows it" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{steered_reply};
    for ([_]bool{ false, true }) |steered| {
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        hooks.cancel_on_need_user = &fixture.cancel_flag;
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var digest: [64]u8 = undefined;
        var images = [_]types.ImageAttachment{earlierRunImage(&digest)};
        var checkpoint = resumedCheckpoint(fixture.job(), "EARLIER_RUN_TEXT", .none);
        checkpoint.user.images = &images;

        // The cancel is set before the turn starts, so the image check sees it first.
        try runCancelBeforeFirstStep(&hooks, &gateway, &fixture, checkpoint, steered, .{ .record = quotaWaitRecord() });

        if (steered) {
            try expectSteeredAfterEarlierText(&hooks, &gateway, "STEER_BEFORE_THE_FIRST_STEP");
        } else {
            try expectSavedWithEarlierText(&hooks, &gateway, "EARLIER_RUN_TEXT");
        }
    }
}

/// A one-thread host's pulse, such as the browser terminal's, that reads a
/// cancel which came during the host wait `after` names, a wait that pulses
/// nothing.
const CancelInPulseAfter = struct {
    const Wait = enum { image_check, prompt_image_save, runtime_context };

    cancel_flag: *std.atomic.Value(bool),
    hooks: *const FakeAgentRuntimeDeps,
    after: Wait,

    fn run(raw: *anyopaque) anyerror!void {
        const self: *CancelInPulseAfter = @ptrCast(@alignCast(raw));
        const waited = switch (self.after) {
            // A resumed turn checks its images before it first pulses.
            .image_check => true,
            .prompt_image_save => self.hooks.prompt_image_saves > 0,
            .runtime_context => self.hooks.runtime_context_index > 0,
        };
        if (waited) self.cancel_flag.store(true, .seq_cst);
    }
};

test "a cancel only the pulse reads, after a resumed turn checks its images, ends the turn at its next check" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "UNEXPECTED_REQUEST_AFTER_CANCEL" }};
    for ([_]CancelInPulseAfter.Wait{ .image_check, .prompt_image_save, .runtime_context }) |after| {
        errdefer std.debug.print("failed case: {s}\n", .{@tagName(after)});
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.enable_prompt_image_save = true;
        hooks.runtime_context_texts = &.{"RUNTIME_CONTEXT_READ"};
        var fixture = PromptFixture{};
        var pulse: CancelInPulseAfter = .{ .cancel_flag = &fixture.cancel_flag, .hooks = &hooks, .after = after };
        hooks.cooperative_transport_pulse = .{ .ctx = &pulse, .run = CancelInPulseAfter.run };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var digest: [64]u8 = undefined;
        var images = [_]types.ImageAttachment{earlierRunImage(&digest)};
        // The turn sends it too, so the step checks its id.
        images[0].id = 1;
        var job = fixture.job();
        job.images = &images;
        // A reply saved whole, which the turn delivers with no request.
        var checkpoint = earlierRunCheckpoint(job, .delivering_response, .none);
        checkpoint.user.images = &images;
        job.resumed.checkpoint = checkpoint;

        try runFakePrompt(&gateway, &hooks, fixture.config(), job);

        try expectSavedWithEarlierText(&hooks, &gateway, "EARLIER_RUN_TEXT");
        // The check after each wait ends the turn before the next wait runs.
        switch (after) {
            .image_check => try std.testing.expectEqual(@as(usize, 0), hooks.prompt_image_saves),
            .prompt_image_save => try std.testing.expectEqual(@as(usize, 0), hooks.runtime_context_index),
            .runtime_context => {},
        }
    }
}

test "a cancel as a resumed turn's first step starts keeps the text its earlier run wrote" {
    const alloc = std.testing.allocator;
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var gateway = FakeGateway.init(alloc, &.{});
    defer gateway.deinit();

    try runStepStartCancel(&hooks, &gateway, &fixture, resumedCheckpoint(fixture.job(), "RESUMED_PARTIAL", .none), false, null);

    try std.testing.expectEqual(@as(usize, 0), gateway.request_bodies.items.len);
    const cancelled = hooks.history_turns.items[hooks.history_turns.items.len - 1];
    try std.testing.expect(cancelled == .interrupted);
    try std.testing.expectEqualStrings("RESUMED_PARTIAL", cancelled.interrupted.assistant orelse "");
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
}

test "steering as a resumed turn's first step starts follows the text its earlier run wrote, even a reply saved to deliver" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{steered_reply};
    for ([_]types.ModelRecoveryAction{ .retrying_request, .delivering_response }) |action| {
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var checkpoint = resumedCheckpoint(fixture.job(), "EARLIER_RUN_TEXT", .none);
        checkpoint.action = action;

        try runStepStartCancel(&hooks, &gateway, &fixture, checkpoint, true, null);

        // The steering is the person's new request after that text, so the
        // saved reply is not delivered in its place, and nothing restarts.
        try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
        try expectBodyContainsInOrder(&gateway, 0, &.{ "EARLIER_RUN_TEXT", "STEER_AT_STEP_START" });
        try std.testing.expect(!test_support.textContains(&hooks, "Restarted the answer"));
        // This host did not show that text yet, so it shows it before the
        // newline that ends it.
        try std.testing.expect(test_support.textContains(&hooks, "EARLIER_RUN_TEXT"));
        try expectNewlineBeforeText(&hooks, "STEERED_DONE");
        try std.testing.expectEqualStrings("STEERED_DONE", hooks.finish_assistant_text.?);
    }
}

test "retained context automatic compaction archives oversized parallel results intact" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    const old_text = "OLDER_HISTORY_SENTINEL " ++ text_utils.repeat("o", 52_000);
    const result_a = "RECENT_EXACT_A\n" ++ text_utils.repeat("a", 13_000);
    const result_b = "RECENT_EXACT_B\n" ++ text_utils.repeat("b", 13_000);
    var old_steps = [_]types.ToolExecutionStep{.{ .assistant = @constCast(old_text) }};
    const history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("previous work") },
        .assistant = @constCast("previous work done"),
        .execution = .{ .tool_steps = &old_steps },
    } }};
    const calls = [_]ToolCall{
        toolCall("retained-a", "read_file", "{\"path\":\"a.txt\"}"),
        toolCall("retained-b", "read_file", "{\"path\":\"b.txt\"}"),
    };
    var gateway = FakeGateway.init(alloc, &.{
        .{ .tool_calls = &calls },
        .{ .content = "Turn 1\nIn between: Earlier work established the project facts." },
        .{ .content = "Continued from the observed results." },
    });
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    const model = "provider/retained-context";
    const old_tokens = estimateTextTokens(old_text);
    const recent_tokens = estimateTextTokens(result_a) + estimateTextTokens(result_b);
    const context_window = (old_tokens + recent_tokens / 2) * 5 / 4;
    const capabilities = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = @intCast(context_window) } }};
    hooks.available_capability_overrides = &capabilities;
    hooks.permission_decisions = &.{ .once, .once };
    hooks.exec_plans = &.{ .{ .result = .{ .model_output = result_a } }, .{ .result = .{ .model_output = result_b } } };
    var tool_store = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, result_dir, .tool_results, .writable);
    defer tool_store.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.session_child_capability = &tool_store;
    var job = fixture.job();
    job.model = @constCast(model);
    job.history = @constCast(&history);
    try runFakePrompt(&gateway, &hooks, config, job);
    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    const measurement_request = agent_stream_provider.RequestData{ .model = model, .messages = &.{}, .tool_choice = .none, .provider_options = .{} };
    try std.testing.expect((try prompt_context.measureProviderRequest(alloc, gateway.request_bodies.items[0], measurement_request)).estimated_input_tokens < context_window * 4 / 5);
    const continued_tokens = (try prompt_context.measureProviderRequest(alloc, gateway.request_bodies.items[2], measurement_request)).estimated_input_tokens;
    // An oversized newest exchange is compacted too; its results stay saved unchanged.
    try std.testing.expect(continued_tokens < context_window / 4);
    try expectBodyContains(&gateway, 1, "OLDER_HISTORY_SENTINEL");
    try expectBodyContains(&gateway, 1, "RECENT_EXACT_A");
    try expectBodyContains(&gateway, 1, "RECENT_EXACT_B");
    try expectBodyContains(&gateway, 2, "compacted_conversation");
    try expectBodyContains(&gateway, 2, "Search them by text, or open one by its ID");
    try expectBodyNotContains(&gateway, 2, text_utils.repeat("a", 13_000));
    try expectBodyNotContains(&gateway, 2, text_utils.repeat("b", 13_000));
    try expectBodyNotContains(&gateway, 2, "OLDER_HISTORY_SENTINEL");
    try std.testing.expectEqual(@as(usize, 2), hooks.successful_effect_count.load(.seq_cst));
    const completed = hooks.history_turns.items[hooks.history_turns.items.len - 1].assistant;
    try std.testing.expectEqual(@as(usize, 0), completed.execution.tool_steps.len);
    const saved = hooks.compaction_prefixes.items[0].?.assistant.execution;
    try std.testing.expectEqual(@as(usize, 1), saved.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 2), saved.tool_steps[0].tool_results.len);
    try std.testing.expectEqualStrings(result_a, saved.tool_steps[0].tool_results[0].output);
    try std.testing.expectEqualStrings(result_b, saved.tool_steps[0].tool_results[1].output);
    for (gateway.request_models.items) |requested_model| try std.testing.expectEqualStrings(model, requested_model);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const first = try result_store.readByRangeManaged(arena_state.allocator(), &tool_store, "compacted-T1.txt", 1, 1 << 20);
    const second = try result_store.readByRangeManaged(arena_state.allocator(), &tool_store, "compacted-T2.txt", 1, 1 << 20);
    try std.testing.expect(std.mem.find(u8, first, "T1 read_file: a.txt\n") != null);
    try std.testing.expect(std.mem.find(u8, first, result_a) != null);
    try std.testing.expect(std.mem.find(u8, second, "T2 read_file: b.txt\n") != null);
    try std.testing.expect(std.mem.find(u8, second, result_b) != null);
}

test "a turn whose step a compaction summarized hands the session its whole turn, however the turn ends (D87)" {
    const alloc = std.testing.allocator;
    const old_text = "OLDER_HISTORY_SENTINEL " ++ text_utils.repeat("o", 52_000);
    const result_a = "RECENT_EXACT_A\n" ++ text_utils.repeat("a", 13_000);
    const result_b = "RECENT_EXACT_B\n" ++ text_utils.repeat("b", 13_000);
    const calls = [_]ToolCall{
        toolCall("retained-a", "read_file", "{\"path\":\"a.txt\"}"),
        toolCall("retained-b", "read_file", "{\"path\":\"b.txt\"}"),
    };
    const later_calls = [_]ToolCall{toolCall("cut-off", "read_file", "{\"path\":\"c.txt\"}")};
    const first: FakeCompletion = .{ .tool_calls = &calls };
    const summary: FakeCompletion = .{ .content = "Turn 1\nIn between: Earlier work established the project facts." };
    const cut_off: FakeCompletion = .{ .tool_calls = &later_calls, .finish_reason = .length };
    const Ending = struct { name: []const u8, completions: []const FakeCompletion };
    // A reply, two empty replies (`finishFailedTurnWithNotice`), and a reply
    // cut off three times in a row, which ends the turn at the output limit.
    const endings = [_]Ending{
        .{ .name = "completed", .completions = &.{ first, summary, .{ .content = "Continued from the observed results." } } },
        .{ .name = "empty", .completions = &.{ first, summary, .{}, .{} } },
        .{ .name = "length", .completions = &.{ first, summary, cut_off, cut_off, cut_off } },
    };
    for (endings) |ending| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(result_dir);
        var old_steps = [_]types.ToolExecutionStep{.{ .assistant = @constCast(old_text) }};
        const history = [_]HistoryTurn{.{ .assistant = .{
            .user = .{ .text = @constCast("previous work") },
            .assistant = @constCast("previous work done"),
            .execution = .{ .tool_steps = &old_steps },
        } }};
        var gateway = FakeGateway.init(alloc, ending.completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        const model = "provider/retained-context";
        const context_window = (estimateTextTokens(old_text) + (estimateTextTokens(result_a) + estimateTextTokens(result_b)) / 2) * 5 / 4;
        const capabilities = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = @intCast(context_window) } }};
        hooks.available_capability_overrides = &capabilities;
        hooks.permission_decisions = &.{ .once, .once };
        hooks.exec_plans = &.{ .{ .result = .{ .model_output = result_a } }, .{ .result = .{ .model_output = result_b } } };
        var tool_store = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, result_dir, .tool_results, .writable);
        defer tool_store.deinit();
        var fixture = PromptFixture{};
        var config = fixture.config();
        config.session_child_capability = &tool_store;
        var job = fixture.job();
        job.model = @constCast(model);
        job.history = @constCast(&history);
        try runFakePrompt(&gateway, &hooks, config, job);
        errdefer std.debug.print("ending {s}\n", .{ending.name});
        const turn = hooks.history_turns.items[hooks.history_turns.items.len - 1].assistant;
        // fx's history goes on from the cut; the log gets the step it summarized.
        try std.testing.expectEqual(@as(usize, 0), turn.execution.tool_steps.len);
        const whole = turn.saved_execution orelse return error.TestExpectedSavedExecution;
        try std.testing.expectEqual(@as(usize, 1), whole.tool_steps.len);
        try std.testing.expectEqualStrings(result_a, whole.tool_steps[0].tool_results[0].output);
        try std.testing.expectEqualStrings(result_b, whole.tool_steps[0].tool_results[1].output);
    }
}

test "retained context compaction preserves recovered historical replay" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    const old_text = "OLDER_HISTORY_SENTINEL " ++ text_utils.repeat("o", 52_000);
    const recent_result = "RECENT_RECOVERED_RESULT\n" ++ text_utils.repeat("r", 1_000);
    const model = "provider/retained-recovery";
    const state = "[{\"type\":\"reasoning\",\"text\":\"retained_reasoning\"},{\"type\":\"text\",\"offset\":0,\"length\":42,\"providerOptions\":{\"fixture\":{\"id\":\"discarded_text\"}}}]";
    var calls = [_]ToolCall{toolCall("old_read", "read_file", "{\"path\":\"a.txt\"}")};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("old_read"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast(recent_result),
        .output_bytes = recent_result.len,
        .stored_output_bytes = recent_result.len,
    }};
    var steps = [_]types.ToolExecutionStep{.{
        .assistant = @constCast(""),
        .tool_calls = &calls,
        .tool_results = &results,
        .provider_replay = .{ .source = .{ .provider = .gateway, .model = model }, .parts_json = state },
    }};
    var old_steps = [_]types.ToolExecutionStep{.{ .assistant = @constCast(old_text) }};
    var history = [_]HistoryTurn{
        .{ .assistant = .{ .user = .{ .text = @constCast("earlier work") }, .assistant = @constCast("earlier work done"), .execution = .{ .tool_steps = &old_steps } } },
        .{ .assistant = .{ .user = .{ .text = @constCast("recent work") }, .assistant = @constCast(""), .execution = .{ .tool_steps = &steps } } },
    };
    const old_tokens = estimateTextTokens(old_text);
    const recent_tokens = estimateTextTokens(recent_result);
    const capabilities = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = @intCast((old_tokens + recent_tokens / 2) * 5 / 4) } }};
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = test_support.compactionNotes("Earlier work established the project facts.") },
        .{ .content = "The saved read result remains available." },
    });
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &capabilities;
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    var job = fixture.job();
    job.model = @constCast(model);
    job.history = &history;
    try runFakePrompt(&gateway, &hooks, config, job);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try expectBodyContains(&gateway, 0, "OLDER_HISTORY_SENTINEL");
    try expectBodyContains(&gateway, 1, "compacted_conversation");
    try expectBodyContains(&gateway, 1, "RECENT_RECOVERED_RESULT");
    try expectBodyContains(&gateway, 1, "retained_reasoning");
    try expectBodyNotContains(&gateway, 1, "discarded_text");
    try expectBodyNotContains(&gateway, 1, "OLDER_HISTORY_SENTINEL");
    try std.testing.expectEqualStrings(state, steps[0].provider_replay.?.parts_json);
}

test "compaction summarizes an oversized only recent exchange without repeating it" {
    const alloc = std.testing.allocator;
    const original_result = "RECENT_ONLY\n" ++ text_utils.repeat("r", 10_000);
    var gateway = FakeGateway.init(alloc, &.{
        .{ .tool_calls = &.{toolCall("recent-only", "read_file", "{\"path\":\"large.txt\"}")} },
        .{ .content = "Turn in progress\nIn between: The read completed with RECENT_ONLY." },
        .{ .content = "Completed from the observed result." },
    });
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    const model = "provider/recent-only";
    const capabilities = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = 3_000 } }};
    hooks.available_capability_overrides = &capabilities;
    hooks.permission_decisions = &.{.once};
    hooks.exec_plans = &.{.{ .result = .{ .model_output = original_result } }};
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast(model);
    try runFakePrompt(&gateway, &hooks, fixture.config(), job);
    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 1, "\"toolChoice\":{\"type\":\"none\"}");
    try expectBodyContains(&gateway, 1, "user prompt");
    try expectBodyContains(&gateway, 2, "RECENT_ONLY");
    try expectBodyNotContains(&gateway, 2, text_utils.repeat("r", 10_000));
    try expectBodyContains(&gateway, 2, "compacted_conversation");
    // The current request stays as the live user message and is not copied
    // into the compacted user messages as well.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, gateway.request_bodies.items[2], "user prompt"));
    try expectBodyNotContains(&gateway, 2, "User 1:");
    try std.testing.expectEqualStrings("Completed from the observed result.", hooks.finish_assistant_text.?);
    try std.testing.expectEqual(@as(usize, 1), hooks.successful_effect_count.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 2), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .compacted_summary);
    try std.testing.expectEqual(@as(usize, 1), hooks.compaction_prefixes.items.len);
    const saved = hooks.compaction_prefixes.items[0].?.assistant.execution;
    try std.testing.expectEqual(@as(usize, 1), saved.tool_steps.len);
    try std.testing.expectEqualStrings(original_result, saved.tool_steps[0].tool_results[0].output);
}

test "a named skill's text stays in the turn once after an in-turn compaction cuts its note (D95)" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "requested-workflow");
    var file = try tmp.dir.createFile(std.testing.io, "requested-workflow/SKILL.md", .{});
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, "---\nname: requested-workflow\ndescription: Requested workflow\n---\nREQUESTED_SKILL_CONTENT\n");
    const path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "requested-workflow");
    defer alloc.free(path);
    const skills = [_]@import("../../../skills/skill_runtime.zig").Skill{.{
        .name = "requested-workflow",
        .description = "Requested workflow",
        .path = path,
        .source = .workspace_fx,
    }};
    const original_result = "RECENT_ONLY\n" ++ text_utils.repeat("r", 10_000);
    var gateway = FakeGateway.init(alloc, &.{
        .{ .tool_calls = &.{toolCall("recent-only", "read_file", "{\"path\":\"large.txt\"}")} },
        .{ .content = "Turn in progress\nIn between: The read completed with RECENT_ONLY." },
        .{ .content = "Completed from the observed result." },
    });
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    const model = "provider/recent-only";
    const capabilities = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = 3_000 } }};
    hooks.available_capability_overrides = &capabilities;
    hooks.permission_decisions = &.{.once};
    hooks.exec_plans = &.{.{ .result = .{ .model_output = original_result } }};
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.skill_catalog = .{ .skills = &skills };
    var job = fixture.job();
    job.model = @constCast(model);
    job.prompt = @constCast("Use $requested-workflow.");
    try runFakePrompt(&gateway, &hooks, config, job);
    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, gateway.request_bodies.items[0], "REQUESTED_SKILL_CONTENT"));
    try expectBodyContains(&gateway, 1, "\"toolChoice\":{\"type\":\"none\"}");
    try expectBodyContains(&gateway, 2, "compacted_conversation");
    // The cut covered the note, so fx adds it again where the kept messages
    // start: the turn's message carries the skill's text once more.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, gateway.request_bodies.items[2], "REQUESTED_SKILL_CONTENT"));
    try expectBodyContains(&gateway, 2, "Use $requested-workflow.\\n\\nExplicitly invoked skill content for this query:");
    try std.testing.expectEqualStrings("Completed from the observed result.", hooks.finish_assistant_text.?);
    // The turn saves the text as it sent it.
    const saved = hooks.history_turns.items[hooks.history_turns.items.len - 1].assistant.execution;
    try std.testing.expectEqual(@as(usize, 1), saved.context_notes.len);
    try std.testing.expect(std.mem.startsWith(u8, saved.context_notes[0].text, "Explicitly invoked skill content for this query:\n"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, saved.context_notes[0].text, "REQUESTED_SKILL_CONTENT"));
}

test "automatic compaction summarizes a newest exchange larger than the input window" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    const arguments = "{\"path\":\"large.txt\",\"content\":\"" ++ text_utils.repeat("x", 40_000) ++ "\"}";
    var gateway = FakeGateway.init(alloc, &.{
        .{ .tool_calls = &.{toolCall("oversized-newest", "write_file", arguments)} },
        .{ .content = test_support.compactionNotes("The large file was written successfully. Do not repeat the write.") },
        .{ .content = "Continued after the large write." },
    });
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    const model = "provider/oversized-newest";
    const capabilities = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = 8_000 } }};
    hooks.available_capability_overrides = &capabilities;
    hooks.permission_decisions = &.{.once};
    hooks.exec_plans = &.{.{ .result = .{ .model_output = "Write completed." } }};
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    var job = fixture.job();
    job.model = @constCast(model);
    try runFakePrompt(&gateway, &hooks, config, job);
    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 1, "[Tool call T1: write_file]");
    try expectBodyContains(&gateway, 1, "[Tool result T1: write_file]");
    try expectBodyContains(&gateway, 2, "compacted_conversation");
    try expectBodyNotContains(&gateway, 2, text_utils.repeat("x", 40_000));
    try std.testing.expectEqual(@as(usize, 1), hooks.successful_effect_count.load(.seq_cst));
    try std.testing.expectEqualStrings("Continued after the large write.", hooks.finish_assistant_text.?);
}

test "interruption after automatic compaction retains the recent and new execution" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    const first_calls = [_]ToolCall{toolCall("before-checkpoint", "read_file", "{\"path\":\"first.txt\"}")};
    const later_calls = [_]ToolCall{toolCall("after-checkpoint", "read_file", "{\"path\":\"later.txt\"}")};
    var gateway = FakeGateway.init(alloc, &.{
        .{ .tool_calls = &first_calls },
        .{ .content = test_support.compactionNotes("The first read completed.") },
        .{ .tool_calls = &later_calls },
        .{ .chunks = &.{"partial after checkpoint"}, .cancel_after_chunks = true },
    });
    defer gateway.deinit();
    const model = "provider/compaction-interruption";
    const overrides = [_]ModelCapabilityOverride{.{
        .model = model,
        .capabilities = .{ .context_window = 15_000 },
    }};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &overrides;
    hooks.permission_decisions = &.{ .once, .once };
    hooks.exec_plans = &.{
        .{ .result = .{ .model_output = text_utils.repeat("x", 10 * 1024) } },
        .{ .result = .{ .model_output = "later result" } },
    };
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    var job = fixture.job();
    job.model = @constCast(model);

    var history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("earlier work") },
        .assistant = @constCast(text_utils.repeat("o", 40_000)),
    } }};
    job.history = &history;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .compacted_summary);
    const interrupted = hooks.history_turns.items[1].interrupted;
    try std.testing.expectEqual(@as(usize, 1), interrupted.execution.tool_steps.len);
    try std.testing.expectEqualStrings("after-checkpoint", interrupted.execution.tool_steps[0].tool_calls[0].id);
    try std.testing.expectEqualStrings(text_utils.repeat("x", 10 * 1024), hooks.compaction_prefixes.items[0].?.assistant.execution.tool_steps[0].tool_results[0].output);
    try std.testing.expectEqual(@as(usize, 2), interrupted.execution.files.len);
    try std.testing.expectEqual(@as(usize, 2), hooks.successful_effect_count.load(.seq_cst));
    try std.testing.expectEqualStrings("before-checkpoint", hooks.compaction_prefixes.items[0].?.assistant.execution.tool_steps[0].tool_calls[0].id);
}

test "context overflow after automatic compaction retries with new execution" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    const first_calls = [_]ToolCall{toolCall("before-checkpoint", "read_file", "{\"path\":\"first.txt\"}")};
    const later_calls = [_]ToolCall{toolCall("after-checkpoint", "read_file", "{\"path\":\"later.txt\"}")};
    var gateway = FakeGateway.init(alloc, &.{
        .{ .tool_calls = &first_calls },
        .{ .content = test_support.compactionNotes("The first read completed.") },
        .{ .tool_calls = &later_calls },
        .{ .status = .bad_request, .err_body = "{\"error\":{\"message\":\"input exceeds the context window\"}}" },
        .{ .content = test_support.compactionNotes("The prior reads both completed.") },
        .{ .content = "Recovered after a second compaction." },
    });
    defer gateway.deinit();
    const model = "provider/compaction-interruption";
    const overrides = [_]ModelCapabilityOverride{.{
        .model = model,
        .capabilities = .{ .context_window = 15_000 },
    }};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &overrides;
    hooks.permission_decisions = &.{ .once, .once };
    hooks.exec_plans = &.{
        .{ .result = .{ .model_output = text_utils.repeat("x", 10 * 1024) } },
        .{ .result = .{ .model_output = "later result" } },
    };
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    var job = fixture.job();
    job.model = @constCast(model);

    var history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("earlier work") },
        .assistant = @constCast(text_utils.repeat("o", 40_000)),
    } }};
    job.history = &history;

    try runFakePrompt(&gateway, &hooks, config, job);
    try std.testing.expectEqual(@as(usize, 6), gateway.request_bodies.items.len);
    try std.testing.expectEqualStrings("Recovered after a second compaction.", hooks.finish_assistant_text.?);
    const finished = hooks.history_turns.items[hooks.history_turns.items.len - 1].assistant;
    try std.testing.expectEqual(@as(usize, 0), finished.execution.tool_steps.len);
    try std.testing.expectEqualStrings("after-checkpoint", hooks.compaction_prefixes.items[1].?.assistant.execution.tool_steps[0].tool_calls[0].id);
    try std.testing.expectEqualStrings("later result", hooks.compaction_prefixes.items[1].?.assistant.execution.tool_steps[0].tool_results[0].output);
    try std.testing.expectEqual(@as(usize, 2), finished.execution.files.len);
    try std.testing.expectEqual(@as(usize, 2), hooks.successful_effect_count.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 2), hooks.compaction_prefixes.items.len);
    try std.testing.expectEqualStrings("before-checkpoint", hooks.compaction_prefixes.items[0].?.assistant.execution.tool_steps[0].tool_calls[0].id);
}

test "compaction summarizes a truncated result that has no saved copy" {
    const alloc = std.testing.allocator;
    const model = "provider/capacity-failure";
    const available_overrides = [_]ModelCapabilityOverride{.{
        .model = model,
        .capabilities = .{ .context_window = 1_500 },
    }};
    const calls = [_]ToolCall{toolCall(
        "capacity_result_1",
        "read_file",
        "{\"path\":\"capacity.txt\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = test_support.compactionNotes("The read returned a truncated result that starts with ineligible result.") },
        .{ .content = "Done after compaction." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.available_capability_overrides = &available_overrides;
    defer hooks.deinit();
    hooks.permission_decisions = &.{.once};
    hooks.exec_plans = &.{.{ .result = .{
        .model_output = "ineligible result\n" ++ text_utils.repeat("x", 70 * 1024),
    } }};
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast(model);

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);
    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    // The summarizer reads the result exactly as the model saw it.
    try expectBodyContains(&gateway, 1, "ineligible result");
    try expectBodyContains(&gateway, 1, "The tool calls will not be available later");
    try expectBodyContains(&gateway, 2, "compacted_conversation");
    try expectBodyNotContains(&gateway, 2, text_utils.repeat("x", 1024));
    try expectBodyNotContains(&gateway, 2, "read_tool_result");
    try std.testing.expectEqualStrings("Done after compaction.", hooks.finish_assistant_text.?);
    try std.testing.expectEqual(@as(usize, 1), hooks.successful_effect_count.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), hooks.compaction_prefixes.items.len);
}

test "processQueuedPrompt resolves catalog capabilities for opaque effort" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "portable-reasoning-trace.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "gateway");

    const completions = [_]FakeCompletion{.{ .content = "Done" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("future-tier")};
    const capability_overrides = [_]ModelCapabilityOverride{.{
        .model = "provider/new-reasoning-model",
        .capabilities = model_capabilities.resolveCapabilities(
            "provider/new-reasoning-model",
            .{ .reasoning_efforts = .fromSlice(&efforts) },
        ),
    }};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.capability_overrides = &capability_overrides;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.effort = types.ReasoningEffort.literal("future-tier");
    job.model = @constCast("provider/new-reasoning-model");

    try runFakePrompt(&gateway, &hooks, config, job);
    debug_trace.shutdown();

    try std.testing.expectEqual(@as(usize, 1), hooks.capability_queries.items.len);
    try std.testing.expectEqualStrings("provider/new-reasoning-model", hooks.capability_queries.items[0]);
    try expectBodyContains(&gateway, 0, "\"reasoning\":\"future-tier\"");
    try expectBodyContains(&gateway, 0, "\"providerOptions\":{\"gateway\":{\"caching\":\"auto\"}}");

    const trace = try readTraceFile(alloc, trace_path, 65536);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "reasoning=selected") != null);
}

test "processQueuedPrompt traces why stale controls are omitted" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "stale-controls-trace.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "gateway");

    const completions = [_]FakeCompletion{.{ .content = "Done" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.effort = types.ReasoningEffort.literal("stale-tier");
    job.agent_settings.fast_mode = true;
    job.model = @constCast("provider/no-live-controls");

    try runFakePrompt(&gateway, &hooks, config, job);
    debug_trace.shutdown();

    try expectBodyNotContains(&gateway, 0, "\"reasoning\"");
    try expectRootFieldAbsent(&gateway, 0, "fast");
    try expectBodyContains(&gateway, 0, "\"providerOptions\":{\"gateway\":{\"caching\":\"auto\"}}");
    const trace = try readTraceFile(alloc, trace_path, 65536);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "reasoning=unsupported_or_missing") != null);
    try std.testing.expect(std.mem.find(u8, trace, "fast=unsupported_or_missing") != null);

    // An effort the catalog does not list, and that no listed level stands
    // for, is left out without a notice: no turn prints one.
    try std.testing.expectEqual(@as(usize, 0), hooks.session_notices.items.len);

    // A reachable catalog that simply lacks fast metadata stays quiet; the
    // notice is reserved for a catalog that failed outright.
    var fast_notice_count: usize = 0;
    for (hooks.texts.items) |text| {
        if (std.mem.find(u8, text, "Fast mode is unavailable") != null) fast_notice_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), fast_notice_count);
}

test "processQueuedPrompt prints no effort notice for an unlisted effort, whatever the model name" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "Done" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.effort = types.ReasoningEffort.literal("stale-tier");
    job.model = @constCast("provider/\x1b[31mevil");

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 0), hooks.session_notices.items.len);
    try expectBodyNotContains(&gateway, 0, "\"reasoning\"");
}

/// One turn that starts with the launch effort `launch` and the mark to run
/// at the session effort `session` when the model, which lists low, medium
/// and high, does not list it.
fn runLaunchEffortTurn(gateway: *FakeGateway, hooks: *FakeAgentRuntimeDeps, launch: types.ReasoningEffort, session: types.ReasoningEffort, catalog_read: bool) !void {
    const effort = types.ReasoningEffort.literal;
    const levels = [_]types.ReasoningEffort{ effort("low"), effort("medium"), effort("high") };
    const overrides = [_]ModelCapabilityOverride{.{
        .model = "provider/three-levels",
        .capabilities = .{ .context_window = 1_048_576, .catalog_listed = catalog_read, .reasoning_efforts = .fromSlice(&levels) },
    }};
    hooks.capability_overrides = &overrides;
    hooks.launch_effort_catalog_read = catalog_read;
    hooks.enable_interactive_notices = true;
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.effort = launch;
    job.agent_settings.effort_if_unlisted = session;
    job.model = @constCast("provider/three-levels");
    try runFakePrompt(gateway, hooks, config, job);
}

test "a turn that starts with a launch effort the model does not list runs at the session's effort, says so, and settles it" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "Done" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();

    try runLaunchEffortTurn(&gateway, &hooks, .literal("xhigh"), .literal("low"), true);

    try expectBodyContains(&gateway, 0, "\"reasoning\":\"low\"");
    try std.testing.expectEqual(@as(usize, 1), hooks.interactive_notices.items.len);
    try std.testing.expectEqualStrings(
        "Reasoning effort \"xhigh\" is not available for model \"provider/three-levels\" (available: low, medium, high). fx uses low instead.",
        hooks.interactive_notices.items[0].body,
    );
    try std.testing.expectEqualSlices(model_capabilities.SettledLaunchEffort, &.{.{ .effort = .literal("low"), .refused = true }}, hooks.settled_launch_efforts.items);
    // The check's read, after its one wait for the catalog, is the one the
    // request uses: the turn reads the capabilities once.
    try std.testing.expectEqual(@as(usize, 1), hooks.capability_queries.items.len);
}

test "a launch effort equal to an unlisted session effort says so and names the level its requests fit to" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "Done" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();

    try runLaunchEffortTurn(&gateway, &hooks, .literal("xhigh"), .literal("xhigh"), true);

    try expectBodyContains(&gateway, 0, "\"reasoning\":\"high\"");
    try std.testing.expectEqual(@as(usize, 1), hooks.interactive_notices.items.len);
    try std.testing.expectEqualStrings(
        "Reasoning effort \"xhigh\" is not available for model \"provider/three-levels\" (available: low, medium, high). fx uses high instead.",
        hooks.interactive_notices.items[0].body,
    );
    // The session keeps its own effort; each request fits it to the model.
    // The model refused the launch effort, though it equals the one the turn
    // runs at, so the launch drops it.
    try std.testing.expectEqualSlices(model_capabilities.SettledLaunchEffort, &.{.{ .effort = .literal("xhigh"), .refused = true }}, hooks.settled_launch_efforts.items);
}

test "a turn that starts with a launch effort the model lists runs at it and settles it, without a notice" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "Done" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();

    try runLaunchEffortTurn(&gateway, &hooks, .literal("high"), .literal("low"), true);

    try expectBodyContains(&gateway, 0, "\"reasoning\":\"high\"");
    try std.testing.expectEqual(@as(usize, 0), hooks.interactive_notices.items.len);
    try std.testing.expectEqualSlices(model_capabilities.SettledLaunchEffort, &.{.{ .effort = .literal("high"), .refused = false }}, hooks.settled_launch_efforts.items);
}

test "a turn that starts with a launch effort keeps it when the catalog could not be read" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "Done" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();

    try runLaunchEffortTurn(&gateway, &hooks, .literal("xhigh"), .literal("low"), false);

    try std.testing.expectEqual(@as(usize, 0), hooks.interactive_notices.items.len);
    try std.testing.expectEqualSlices(model_capabilities.SettledLaunchEffort, &.{.{ .effort = .literal("xhigh"), .refused = false }}, hooks.settled_launch_efforts.items);
    // A catalog that could not be read ends the one wait too.
    try std.testing.expectEqual(@as(usize, 1), hooks.capability_queries.items.len);
}

test "a turn with no launch effort to check settles nothing" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "Done" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.launch_effort_catalog_read = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();
    fixture.settings.effort = .literal("xhigh");

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 0), hooks.settled_launch_efforts.items.len);
}

test "processQueuedPrompt sends the level a saved effort fits to, without a notice" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{ .{ .content = "One" }, .{ .content = "Two" } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    const effort = types.ReasoningEffort.literal;
    // Gemini 4 Neon's levels on AI Gateway: no max.
    const neon_levels = [_]types.ReasoningEffort{ effort("low"), effort("medium"), effort("high"), effort("xhigh") };
    const overrides = [_]ModelCapabilityOverride{.{
        .model = "google/gemini-4-neon",
        .capabilities = .{ .context_window = 1_048_576, .catalog_listed = true, .reasoning_efforts = .fromSlice(&neon_levels) },
    }};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.capability_overrides = &overrides;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.effort = effort("max");
    job.model = @constCast("google/gemini-4-neon");

    try runFakePrompt(&gateway, &hooks, config, job);
    try runFakePrompt(&gateway, &hooks, config, job);

    try expectBodyContains(&gateway, 0, "\"reasoning\":\"xhigh\"");
    try expectBodyContains(&gateway, 1, "\"reasoning\":\"xhigh\"");
    try std.testing.expectEqual(@as(usize, 0), hooks.session_notices.items.len);
}

test "processQueuedPrompt keeps an effort drop quiet when the Gateway catalog failed" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "Done" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.catalog_failure = .gateway_unavailable;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.effort = types.ReasoningEffort.literal("stale-tier");
    job.model = @constCast("provider/no-live-controls");

    try runFakePrompt(&gateway, &hooks, config, job);

    try expectBodyNotContains(&gateway, 0, "\"reasoning\"");
    try std.testing.expectEqual(@as(usize, 0), hooks.session_notices.items.len);
}

test "processQueuedPrompt keeps an effort drop quiet when the Gateway catalog is still loading" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "Done" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    // A slow first catalog load: the request went out with fx's own limits
    // after the bounded wait, and the catalog has not said what it lists.
    const overrides = [_]ModelCapabilityOverride{.{
        .model = "provider/no-live-controls",
        .capabilities = .{ .catalog_loading = true },
    }};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.capability_overrides = &overrides;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.effort = types.ReasoningEffort.literal("high");
    job.model = @constCast("provider/no-live-controls");

    try runFakePrompt(&gateway, &hooks, config, job);

    try expectBodyNotContains(&gateway, 0, "\"reasoning\"");
    try std.testing.expectEqual(@as(usize, 0), hooks.session_notices.items.len);
}

test "processQueuedPrompt keeps an effort drop quiet when a catalog still loading lists the model with no level" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "Done" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    // A revalidation in flight over a catalog that lists the model without
    // the level: the catalog has said what it lists.
    const overrides = [_]ModelCapabilityOverride{.{
        .model = "provider/no-live-controls",
        .capabilities = .{ .catalog_loading = true, .catalog_listed = true },
    }};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.capability_overrides = &overrides;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.effort = types.ReasoningEffort.literal("high");
    job.model = @constCast("provider/no-live-controls");

    try runFakePrompt(&gateway, &hooks, config, job);

    try expectBodyNotContains(&gateway, 0, "\"reasoning\"");
    try std.testing.expectEqual(@as(usize, 0), hooks.session_notices.items.len);
}

test "processQueuedPrompt prints no effort notice on Google, Codex, or Grok" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "Done" }};
    var fixture = PromptFixture{};

    {
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var config = fixture.config();
        config.provider_capabilities = .{ .sends_output_limit = false };
        var job = fixture.job();
        job.agent_settings.effort = types.ReasoningEffort.literal("minimal");
        job.provider = .google;
        job.model = @constCast("gemini-4-hydrogen");

        try runFakePrompt(&gateway, &hooks, config, job);

        try std.testing.expectEqual(@as(usize, 0), hooks.session_notices.items.len);
    }

    for ([_]model_provider.ProviderId{ .codex, .grok }) |provider| {
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var config = fixture.config();
        config.provider_capabilities = .{};
        var job = fixture.job();
        job.agent_settings.effort = types.ReasoningEffort.literal("minimal");
        job.provider = provider;
        job.model = @constCast("test-model");

        try runFakePrompt(&gateway, &hooks, config, job);

        try std.testing.expectEqual(@as(usize, 0), hooks.session_notices.items.len);
    }
}

const toolless_overrides = [_]ModelCapabilityOverride{.{
    .model = "lab/html-only",
    .capabilities = .{ .catalog_listed = true, .refuses_tools = true, .context_window = 32_000 },
}};

const toolless_notice = "lab/html-only can't use tools, so it replies in text only.";

/// Counts the session notices about the tools, and fails when the notice also
/// reached the turn's own text, which repeats in every turn.
fn toollessNoticeCount(hooks: *const FakeAgentRuntimeDeps) !usize {
    for (hooks.texts.items) |text| try std.testing.expect(std.mem.find(u8, text, toolless_notice) == null);
    var count: usize = 0;
    for (hooks.session_notices.items, hooks.session_notice_topics.items) |text, topic| {
        if (std.mem.find(u8, text, toolless_notice) == null) continue;
        try std.testing.expectEqualStrings("model", topic);
        count += 1;
    }
    return count;
}

test "processQueuedPrompt sends no tools to a model whose catalog entry refuses them" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "<!DOCTYPE html>" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.capability_overrides = &toolless_overrides;
    hooks.available_capability_overrides = &toolless_overrides;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.provider_capabilities = .{ .vision_fallback = true };
    config.advertised_tool_names = &terminal_advertised_names;
    config.advertised_functions = &terminal_advertised_functions;
    var job = fixture.job();
    job.model = @constCast("lab/html-only");

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 0, "\"tools\":[]");
    try expectBodyContains(&gateway, 0, "\"toolChoice\":{\"type\":\"none\"}");
    try expectBodyNotContains(&gateway, 0, "\"name\":\"shell\"");
    try std.testing.expectEqual(@as(usize, 1), try toollessNoticeCount(&hooks));
}

test "processQueuedPrompt sends earlier tool calls as text to a model that refuses tools" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "It logs the user name." }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.capability_overrides = &toolless_overrides;
    hooks.available_capability_overrides = &toolless_overrides;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.advertised_tool_names = &terminal_advertised_names;
    config.advertised_functions = &terminal_advertised_functions;
    var job = fixture.job();
    job.model = @constCast("lab/html-only");
    // Another model read a file earlier in this chat.
    var earlier_calls = [_]ToolCall{toolCall("call_read_1", "read_file", "{\"path\":\"main.js\"}")};
    var earlier_results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_read_1"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("console.log(user.name);"),
        .output_bytes = 23,
        .stored_output_bytes = 23,
    }};
    var earlier_steps = [_]types.ToolExecutionStep{.{
        .assistant = @constCast("Reading main.js."),
        .tool_calls = &earlier_calls,
        .tool_results = &earlier_results,
    }};
    var history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("Read main.js") },
        .assistant = @constCast("It logs a name."),
        .execution = .{ .tool_steps = &earlier_steps },
    } }};
    job.history = &history;
    job.prompt = @constCast("What does it log?");

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try expectBodyNotContains(&gateway, 0, "\"role\":\"tool\"");
    try expectBodyNotContains(&gateway, 0, "\"type\":\"tool-call\"");
    try expectBodyNotContains(&gateway, 0, "\"type\":\"tool-result\"");
    try expectBodyContains(&gateway, 0, "[called read_file {\\\"path\\\":\\\"main.js\\\"}]");
    try expectBodyContains(&gateway, 0, "[result of read_file]");
    try expectBodyContains(&gateway, 0, "console.log(user.name);");
    try expectBodyContains(&gateway, 0, "\"tools\":[]");
}

test "processQueuedPrompt says why it holds an image back from a model without tools or image input" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};
    const text_only = [_]ModelCapabilityOverride{.{
        .model = "lab/html-only",
        .capabilities = .{ .catalog_listed = true, .refuses_tools = true, .image_input_support = .non_native, .context_window = 32_000 },
    }};
    var gateway = FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.capability_overrides = &text_only;
    hooks.available_capability_overrides = &text_only;
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("lab/html-only");
    job.prompt = @constCast("Describe the attached image.");
    job.images = &images;
    job.authorized_image_catalog = &images;
    var config = fixture.config();
    config.provider_capabilities = .{ .vision_fallback = true };

    try std.testing.expectError(error.SubscriptionNativeImageUnavailable, runFakePrompt(&gateway, &hooks, config, job));

    try std.testing.expectEqual(@as(usize, 0), gateway.request_bodies.items.len);
    var said_why = false;
    for (hooks.texts.items) |text| {
        if (std.mem.find(u8, text, "lab/html-only can't read images or use tools") != null) said_why = true;
    }
    try std.testing.expect(said_why);
}

test "processQueuedPrompt keeps tools for a model listed without the tool-use tag or a parameter list" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "Done" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    // As SDK and test catalogs list models: a few tags and no parameters.
    const tagged = [_]ModelCapabilityOverride{.{
        .model = "lab/html-only",
        .capabilities = .{ .catalog_listed = true, .supports_tool_use = false, .supports_vision = true, .context_window = 32_000 },
    }};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.capability_overrides = &tagged;
    hooks.available_capability_overrides = &tagged;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.provider_capabilities = .{ .authoritative_model_catalog = true };
    config.advertised_tool_names = &terminal_advertised_names;
    config.advertised_functions = &terminal_advertised_functions;
    var job = fixture.job();
    job.model = @constCast("lab/html-only");

    try runFakePrompt(&gateway, &hooks, config, job);

    try expectBodyContains(&gateway, 0, "\"name\":\"shell\"");
    try expectBodyContains(&gateway, 0, "\"toolChoice\":{\"type\":\"auto\"}");
    try std.testing.expectEqual(@as(usize, 0), try toollessNoticeCount(&hooks));
}

test "processQueuedPrompt keeps tools for a model the catalog lists with tool use" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "Done" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    const tool_use = [_]ModelCapabilityOverride{.{
        .model = "lab/html-only",
        .capabilities = .{ .catalog_listed = true, .supports_tool_use = true, .context_window = 32_000 },
    }};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.capability_overrides = &tool_use;
    hooks.available_capability_overrides = &tool_use;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.provider_capabilities = .{ .authoritative_model_catalog = true };
    config.advertised_tool_names = &terminal_advertised_names;
    config.advertised_functions = &terminal_advertised_functions;
    var job = fixture.job();
    job.model = @constCast("lab/html-only");

    try runFakePrompt(&gateway, &hooks, config, job);

    try expectBodyContains(&gateway, 0, "\"name\":\"shell\"");
    try expectBodyContains(&gateway, 0, "\"toolChoice\":{\"type\":\"auto\"}");
    try std.testing.expectEqual(@as(usize, 0), try toollessNoticeCount(&hooks));
}

test "processQueuedPrompt notifies once when fast mode drops on a failed catalog" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "Done" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.catalog_failure = .gateway_unavailable;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.fast_mode = true;
    job.model = @constCast("provider/no-live-controls");

    try runFakePrompt(&gateway, &hooks, config, job);

    var fast_notice_count: usize = 0;
    for (hooks.texts.items) |text| {
        if (std.mem.find(u8, text, "Fast mode is unavailable") != null) fast_notice_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), fast_notice_count);
}

test "processQueuedPrompt emits the fast-unavailable notice once across a multi-step turn" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_read", "read_file", "{\"path\":\"note.txt\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls, .finish_reason = .tool_calls },
        .{ .content = "Done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.catalog_failure = .gateway_unavailable;
    defer hooks.deinit();
    const ReadExecution = struct {
        fn execute(_: *anyopaque, _: ToolExecutionRequest) !ToolExecutionResult {
            return .{ .model_output = "note contents" };
        }
    };
    var override_context: u8 = 0;
    hooks.tool_execution_override = ToolExecutionOverride{
        .context = &override_context,
        .execute_fn = ReadExecution.execute,
    };
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.fast_mode = true;
    job.model = @constCast("provider/no-live-controls");
    job.permission_mode = .auto;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    var fast_notice_count: usize = 0;
    for (hooks.texts.items) |text| {
        if (std.mem.find(u8, text, "Fast mode is unavailable") != null) fast_notice_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), fast_notice_count);
}

test "processQueuedPrompt persists interruption when capability resolution returns cancellation" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "must not run" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var fixture = PromptFixture{};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.cancel_on_capability_resolution = &fixture.cancel_flag;
    defer hooks.deinit();
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.effort = types.ReasoningEffort.literal("high");
    job.model = @constCast("provider/new-reasoning-model");

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 1), hooks.capability_queries.items.len);
    try std.testing.expectEqual(@as(usize, 0), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.finalization_count);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
}

test "processQueuedPrompt does not dispatch when cancellation follows capability resolution" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "must not run" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    const capability_overrides = [_]ModelCapabilityOverride{.{
        .model = "provider/new-reasoning-model",
        .capabilities = model_capabilities.resolveCapabilities(
            "provider/new-reasoning-model",
            .{ .supports_reasoning = true },
        ),
    }};
    var fixture = PromptFixture{};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.capability_overrides = &capability_overrides;
    hooks.cancel_after_capability_resolution = &fixture.cancel_flag;
    defer hooks.deinit();
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.effort = types.ReasoningEffort.literal("high");
    job.model = @constCast("provider/new-reasoning-model");

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 1), hooks.capability_queries.items.len);
    try std.testing.expectEqual(@as(usize, 0), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.finalization_count);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
}

test "processQueuedPrompt keeps exact model identity and emits Gateway Fast" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "Done" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    const capability_overrides = [_]ModelCapabilityOverride{.{
        .model = "zai/glm-5.2",
        .capabilities = model_capabilities.resolveCapabilities("zai/glm-5.2", .{ .supports_fast_mode = true }),
    }};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.capability_overrides = &capability_overrides;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.fast_mode = true;
    job.model = @constCast("zai/glm-5.2");

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[0]);
    try std.testing.expectEqual(@as(usize, 1), hooks.capability_queries.items.len);
    try expectRootFieldAbsent(&gateway, 0, "fast");
    try expectBodyContains(&gateway, 0, "\"providerOptions\":{\"gateway\":{\"speed\":\"fast\",\"caching\":\"auto\"}}");
}

test "processQueuedPrompt keeps directly selected fast model identity for portable lookup" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "Done" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    const capability_overrides = [_]ModelCapabilityOverride{.{
        .model = "zai/glm-5.2-fast",
        .capabilities = model_capabilities.resolveCapabilities(
            "zai/glm-5.2-fast",
            .{ .reasoning_efforts = .fromSlice(&[_]types.ReasoningEffort{types.ReasoningEffort.literal("high")}) },
        ),
    }};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.capability_overrides = &capability_overrides;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.agent_settings.effort = types.ReasoningEffort.literal("high");
    job.model = @constCast("zai/glm-5.2-fast");

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 1), hooks.capability_queries.items.len);
    try std.testing.expectEqualStrings("zai/glm-5.2-fast", hooks.capability_queries.items[0]);
    try std.testing.expectEqualStrings("zai/glm-5.2-fast", gateway.request_models.items[0]);
}

test "processQueuedPrompt filters stale controls against each queued model" {
    const alloc = std.testing.allocator;
    var fixture = PromptFixture{};

    {
        const completions = [_]FakeCompletion{.{ .content = "Done" }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("xhigh")};
        const overrides = [_]ModelCapabilityOverride{.{
            .model = "anthropic/claude-opus-4.8",
            .capabilities = model_capabilities.resolveCapabilities("anthropic/claude-opus-4.8", .{
                .reasoning_efforts = .fromSlice(&efforts),
                .supports_fast_mode = true,
            }),
        }};
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.capability_overrides = &overrides;
        defer hooks.deinit();
        const config = fixture.config();
        var job = fixture.job();
        job.agent_settings.fast_mode = true;
        job.agent_settings.effort = types.ReasoningEffort.literal("xhigh");
        job.model = @constCast("anthropic/claude-opus-4.8");

        try runFakePrompt(&gateway, &hooks, config, job);

        try expectBodyContains(&gateway, 0, "\"reasoning\":\"xhigh\"");
        try expectRootFieldAbsent(&gateway, 0, "fast");
        try expectBodyContains(&gateway, 0, "\"providerOptions\":{\"gateway\":{\"speed\":\"fast\",\"caching\":\"auto\"}}");
    }

    {
        const completions = [_]FakeCompletion{.{ .content = "Done" }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        const config = fixture.config();
        var job = fixture.job();
        job.agent_settings.fast_mode = true;
        job.agent_settings.effort = types.ReasoningEffort.literal("xhigh");
        job.model = @constCast("anthropic/claude-sonnet-4.6");

        try runFakePrompt(&gateway, &hooks, config, job);

        try expectBodyNotContains(&gateway, 0, "\"reasoning\"");
        try expectRootFieldAbsent(&gateway, 0, "fast");
        try expectBodyContains(&gateway, 0, "\"providerOptions\":{\"gateway\":{\"caching\":\"auto\"}}");
    }
}

test "processQueuedPrompt filters captured Fast by model capability" {
    const alloc = std.testing.allocator;
    var fixture = PromptFixture{};
    const config = fixture.config();
    fixture.settings.fast_mode = true;
    fixture.settings.effort = types.ReasoningEffort.literal("high");

    {
        const completions = [_]FakeCompletion{.{ .content = "Done" }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var job = fixture.job();
        job.model = @constCast("openai/gpt-4o");

        try runFakePrompt(&gateway, &hooks, config, job);

        try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
        try expectRootFieldAbsent(&gateway, 0, "fast");
        try expectBodyContains(&gateway, 0, "\"providerOptions\":{\"gateway\":{\"caching\":\"auto\"}}");
    }

    {
        const completions = [_]FakeCompletion{.{ .content = "Done" }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        const overrides = [_]ModelCapabilityOverride{.{
            .model = "anthropic/claude-opus-4.6",
            .capabilities = model_capabilities.resolveCapabilities("anthropic/claude-opus-4.6", .{ .supports_fast_mode = true }),
        }};
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.capability_overrides = &overrides;
        defer hooks.deinit();

        try runFakePrompt(&gateway, &hooks, config, fixture.job());

        try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
        try expectRootFieldAbsent(&gateway, 0, "fast");
        try expectBodyContains(&gateway, 0, "\"providerOptions\":{\"gateway\":{\"speed\":\"fast\",\"caching\":\"auto\"}}");
    }
}

test "processQueuedPrompt provider payload follows queued model sync boundaries" {
    const alloc = std.testing.allocator;
    var fixture = PromptFixture{};
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    worker.agent_turn_settings = .{
        .fast_mode = true,
        .effort = types.ReasoningEffort.literal("high"),
    };

    try worker.enqueuePrompt(alloc, try makeOwnedProviderPrompt(alloc, "unsupported", "anthropic/claude-opus-4.6"));
    try worker.syncQueuedPromptModel(alloc, "openai/gpt-4o");
    const unsupported_job = (try worker.waitAndTakeNextPrompt(alloc)).?;
    defer worker_runtime.freeQueuedPrompt(alloc, unsupported_job);
    try std.testing.expect(unsupported_job.agent_settings.fast_mode);

    {
        const completions = [_]FakeCompletion{.{ .content = "Done" }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        const config = fixture.config();

        try runFakePrompt(&gateway, &hooks, config, unsupported_job);

        try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
        try expectRootFieldAbsent(&gateway, 0, "fast");
        try expectBodyContains(&gateway, 0, "\"providerOptions\":{\"gateway\":{\"caching\":\"auto\"}}");
    }
    worker.finishProcessing();

    try worker.enqueuePrompt(alloc, try makeOwnedProviderPrompt(alloc, "supported", "openai/gpt-4o"));
    try worker.syncQueuedPromptModel(alloc, "anthropic/claude-opus-4.6");
    const supported_job = (try worker.waitAndTakeNextPrompt(alloc)).?;
    defer worker_runtime.freeQueuedPrompt(alloc, supported_job);
    try std.testing.expect(supported_job.agent_settings.fast_mode);

    {
        const completions = [_]FakeCompletion{.{ .content = "Done" }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("high")};
        const overrides = [_]ModelCapabilityOverride{.{
            .model = "anthropic/claude-opus-4.6",
            .capabilities = model_capabilities.resolveCapabilities("anthropic/claude-opus-4.6", .{
                .reasoning_efforts = .fromSlice(&efforts),
                .supports_fast_mode = true,
            }),
        }};
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.capability_overrides = &overrides;
        defer hooks.deinit();
        const config = fixture.config();

        try runFakePrompt(&gateway, &hooks, config, supported_job);

        try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
        try expectBodyContains(&gateway, 0, "\"reasoning\":\"high\"");
        try expectRootFieldAbsent(&gateway, 0, "fast");
        try expectBodyContains(&gateway, 0, "\"providerOptions\":{\"gateway\":{\"speed\":\"fast\",\"caching\":\"auto\"}}");
    }
}

test "processQueuedPrompt emits submitted prompt token update before streamed output" {
    const alloc = std.testing.allocator;
    const chunks = [_][]const u8{"hello"};
    const completions = [_]FakeCompletion{.{
        .chunks = &chunks,
        .content = "hello",
        .usage = .{ .input_tokens = 100, .output_tokens = 5 },
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    const job = fixture.job();
    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expect(hooks.token_updates.items.len >= 3);
    var prompt_estimator = token_estimate.StreamingEstimator{};
    prompt_estimator.consume(job.prompt);
    try std.testing.expectEqual(prompt_estimator.estimate(), hooks.token_updates.items[0].input_tokens);
    try std.testing.expectEqual(@as(u64, 0), hooks.token_updates.items[0].output_tokens);
    try std.testing.expect(!hooks.token_updates.items[0].input_exact);
    try std.testing.expect(!hooks.token_updates.items[0].output_exact);
    try std.testing.expectEqual(types.TurnTokenProgress{
        .input_tokens = prompt_estimator.estimate(),
        .output_tokens = 5,
        .input_exact = false,
    }, hooks.token_updates.items[hooks.token_updates.items.len - 1]);
    var input_idx: ?usize = null;
    var text_idx: ?usize = null;
    for (hooks.log.items, 0..) |entry, i| {
        if (input_idx == null and std.mem.startsWith(u8, entry, "event:turn_tokens:")) {
            input_idx = i;
        }
        if (std.mem.startsWith(u8, entry, "text:")) {
            text_idx = i;
            break;
        }
    }
    try std.testing.expect(input_idx != null);
    try std.testing.expect(text_idx != null);
    try std.testing.expect(input_idx.? < text_idx.?);
}

test "processQueuedPrompt excludes assistant-authored subagent prompts from input progress" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{
        .content = "done",
        .usage = .{ .input_tokens = 40_000, .output_tokens = 5 },
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.origin = .subagent;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(types.TurnTokenProgress{
        .input_tokens = 0,
        .output_tokens = 5,
    }, hooks.finish_summary.?.token_progress);
}

/// Runs one fake turn as a subagent of session `session_id`.
fn runFakeSubagentPrompt(gateway: *FakeGateway, hooks: *FakeAgentRuntimeDeps, fixture: *PromptFixture, session_id: []const u8) !void {
    var config = fixture.config();
    config.origin = .subagent;
    var lifecycle = test_support.testLifecycleContext(
        lifecycle_hooks.RuntimeView.empty(),
        hooks.alloc,
        config.workspace_root,
    );
    lifecycle.scope.kind = .subagent;
    lifecycle.scope.session_id = session_id;
    try test_support.runFakePromptWithLifecycle(gateway, hooks, config, fixture.job(), lifecycle);
}

test "a subagent turn is recorded for the trace with its session, model, prompt, and outcome" {
    diagnostics.resetSession();
    defer diagnostics.resetSession();
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{ .{ .content = "done" }, .{ .content = "main done" } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakeSubagentPrompt(&gateway, &hooks, &fixture, "child-trace");
    // A main turn is not a subagent turn, so it is not recorded.
    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    var turns: [diagnostics.subagent_turn_capacity]diagnostics.SubagentTurn = undefined;
    const n = diagnostics.snapshotSubagentTurns(&turns);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(@as(u64, 1), diagnostics.subagentTurnTotal());
    const turn = &turns[0];
    try std.testing.expect(turn.subagent_id != 0);
    try std.testing.expectEqualStrings("child-trace", turn.sessionId());
    try std.testing.expectEqualStrings("anthropic/claude-opus-4.6", turn.model());
    try std.testing.expectEqualStrings("user prompt", turn.prompt());
    try std.testing.expectEqualStrings("completed", turn.outcome());
    try std.testing.expect(turn.started_at_ms > 0);
    try std.testing.expect(turn.ended_at_ms >= turn.started_at_ms);
}

test "a subagent turn whose request is rejected is recorded with how it ended" {
    diagnostics.resetSession();
    defer diagnostics.resetSession();
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .status = .bad_request, .err_body = "{\"error\":{\"message\":\"rejected\"}}" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    runFakeSubagentPrompt(&gateway, &hooks, &fixture, "child-rejected") catch {};

    var turns: [diagnostics.subagent_turn_capacity]diagnostics.SubagentTurn = undefined;
    const n = diagnostics.snapshotSubagentTurns(&turns);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqualStrings("child-rejected", turns[0].sessionId());
    try std.testing.expectEqualStrings("failed", turns[0].outcome());
    try std.testing.expect(turns[0].ended_at_ms != 0);
}

test "processQueuedPrompt estimates raw reasoning and content independently of chunk boundaries" {
    const alloc = std.testing.allocator;
    const reasoning_chunks = [_][]const u8{ "thinking", " through" };
    const chunks = [_][]const u8{ "**bold**", " [docs](https://example.test)" };
    const completions = [_]FakeCompletion{.{
        .reasoning_chunks = &reasoning_chunks,
        .chunks = &chunks,
        .content = "**bold** [docs](https://example.test)",
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expect(hooks.token_updates.items.len >= 2);
    var expected_reasoning = token_estimate.StreamingEstimator{};
    for (reasoning_chunks) |chunk| expected_reasoning.consume(chunk);
    var expected_content = token_estimate.StreamingEstimator{};
    for (chunks) |chunk| expected_content.consume(chunk);
    const final_progress = hooks.token_updates.items[hooks.token_updates.items.len - 1];
    try std.testing.expectEqual(expected_reasoning.estimate() + expected_content.estimate(), final_progress.output_tokens);
    try std.testing.expect(!final_progress.output_exact);
}

test "processQueuedPrompt preserves aggregate Gateway delivery ambiguity" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{
        .content = "done",
        .usage = .{ .input_tokens = 100, .output_tokens = 5 },
        .delivery_ambiguous = true,
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(u64, 5), hooks.finish_summary.?.token_progress.output_tokens);
    try std.testing.expect(!hooks.finish_summary.?.token_progress.output_exact);
}

test "processQueuedPrompt keeps token progress publication failure non-fatal" {
    const alloc = std.testing.allocator;
    const chunks = [_][]const u8{"pending"};
    const completions = [_]FakeCompletion{.{
        .chunks = &chunks,
        .content = "pending",
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.stream_output_token_error = error.TestOutputTokenPublicationFailure;
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());
    try std.testing.expectEqual(@as(usize, 1), gateway.index);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.token_updates.items.len);
    try std.testing.expect(hooks.token_updates.items[0].input_tokens > 0);
    try std.testing.expect(hooks.texts.items.len > 0);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.finalization_count);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt final summary counts submitted input once across Gateway steps" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_read", "read_file", "{\"path\":\"a\"}")};
    const completions = [_]FakeCompletion{
        .{
            .tool_calls = &calls,
            .usage = .{ .input_tokens = 100_000, .output_tokens = 20_000 },
        },
        .{
            .content = "Final",
            .usage = .{ .input_tokens = 200_000, .output_tokens = 30_000 },
        },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    const job = fixture.job();
    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    const summary = hooks.finish_summary.?;
    var prompt_estimator = token_estimate.StreamingEstimator{};
    prompt_estimator.consume(job.prompt);
    try std.testing.expectEqual(types.TurnTokenProgress{
        .input_tokens = prompt_estimator.estimate(),
        .output_tokens = 50_000,
        .input_exact = false,
    }, summary.token_progress);
    try std.testing.expect(summary.turn_duration_ms >= summary.thinking_duration_ms);
}

test "processQueuedPrompt enables Gateway automatic caching across model families and tool steps" {
    // Anthropic models and OpenAI GPT-5.6 and later also get fx's two stable
    // markers, each in its provider's syntax, on the last repo-independent
    // instruction and on the last stable instruction
    // (tests/tla/prompt_context/PromptCache.tla). The turn context after
    // them is never marked. Other families rely on the Gateway alone.
    const alloc = std.testing.allocator;
    const cases = [_]struct { model: []const u8, markers: ?[]const u8 }{
        .{ .model = "anthropic/claude-sonnet-4.6", .markers = "anthropic" },
        .{ .model = "openai/gpt-5.6-luna", .markers = "openai" },
        .{ .model = "openai/gpt-5", .markers = null },
        .{ .model = "zai/glm-5.2", .markers = null },
        .{ .model = "moonshotai/kimi-k3", .markers = null },
        .{ .model = "google/gemini-3-flash", .markers = null },
        .{ .model = "xai/grok-4.5", .markers = null },
        .{ .model = "provider/new-model", .markers = null },
    };
    for (cases) |case| {
        const calls = [_]ToolCall{toolCall("read", "read_file", "{\"path\":\"a\"}")};
        const completions = [_]FakeCompletion{
            .{ .tool_calls = &calls },
            .{ .content = "Done" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.runtime_context_text = "runtime context remains visible";
        hooks.static_context_text = "static project context";
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.model = @constCast(case.model);
        try runFakePrompt(&gateway, &hooks, fixture.config(), job);
        try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
        for (gateway.request_bodies.items) |body| {
            var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
            defer parsed.deinit();
            const options = parsed.value.object.get("providerOptions").?.object;
            try std.testing.expectEqualStrings("auto", options.get("gateway").?.object.get("caching").?.string);
            try std.testing.expect(std.mem.find(u8, body, "runtime context remains visible") != null);
            var marked: std.ArrayList([]const u8) = .empty;
            defer marked.deinit(alloc);
            for (parsed.value.object.get("prompt").?.array.items) |entry| {
                const entry_options = entry.object.get("providerOptions") orelse continue;
                // A marker is always in the model's own syntax, alone, on a
                // system message.
                const syntax = case.markers orelse return error.TestUnexpectedCacheMarker;
                try std.testing.expectEqual(@as(usize, 1), entry_options.object.count());
                try std.testing.expect(entry_options.object.get(syntax) != null);
                try std.testing.expectEqualStrings("system", entry.object.get("role").?.string);
                try marked.append(alloc, entry.object.get("content").?.string);
            }
            if (case.markers != null) {
                try std.testing.expectEqual(@as(usize, 2), marked.items.len);
                try std.testing.expectEqualStrings("system", marked.items[0]);
                try std.testing.expect(std.mem.find(u8, marked.items[1], "static project context") != null);
            } else {
                try std.testing.expectEqual(@as(usize, 0), marked.items.len);
                try std.testing.expect(std.mem.find(u8, body, "cacheControl") == null);
                try std.testing.expect(std.mem.find(u8, body, "promptCacheBreakpoint") == null);
            }
        }
        try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    }
}

test "processQueuedPrompt places transient overlay before history and current prompt" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "No" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.static_context_text = "static project context unique";
    hooks.runtime_context_text = "runtime tail context unique";

    var history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("past background prompt") },
        .assistant = @constCast("historical command is no longer owned"),
    } }};
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.history = &history;
    job.prompt = @constCast("is it still running");

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    const body = gateway.request_bodies.items[0];
    const system_idx = std.mem.find(u8, body, "system") orelse return error.TestExpectedEqual;
    const static_idx = std.mem.find(u8, body, "static project context unique") orelse return error.TestExpectedEqual;
    const history_idx = std.mem.find(u8, body, "past background prompt") orelse return error.TestExpectedEqual;
    const current_idx = std.mem.find(u8, body, "is it still running") orelse return error.TestExpectedEqual;
    const runtime_idx = std.mem.find(u8, body, "runtime tail context unique") orelse return error.TestExpectedEqual;
    try std.testing.expect(system_idx < static_idx);
    try std.testing.expect(static_idx < runtime_idx);
    try std.testing.expect(runtime_idx < history_idx);
    try std.testing.expect(history_idx < current_idx);
    try expectGatewayPromptFinalUserText(&gateway, 0, "is it still running");
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
}

test "processQueuedPrompt keeps toolbox advertised after an empty search" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("search_empty", "toolbox", "{\"search\":\"missing capability\"}")};
    const completions = [_]FakeCompletion{ .{ .tool_calls = &calls }, .{ .content = "Final" } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.tool_registry = builtin_tools.registry;
    hooks.exec_plans = &.{.{ .result = .{ .model_output = "{\"state\":\"no_match\",\"skills\":[],\"tools\":[]}" } }};
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.advertised_tool_names = &.{"toolbox"};
    config.advertised_functions = &.{builtin_tools.toolbox.model_schema};
    try runFakePrompt(&gateway, &hooks, config, fixture.job());
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    for (gateway.request_bodies.items, 0..) |body, index| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
        defer parsed.deinit();
        var found = false;
        for (parsed.value.object.get("tools").?.array.items) |tool| {
            const name = tool.object.get("name") orelse continue;
            if (name == .string and std.mem.eql(u8, name.string, "toolbox")) found = true;
        }
        if (!found) return if (index == 0) error.MissingInitialSearchSchema else error.SearchSchemaLostAfterNoMatch;
    }
}

test "processQueuedPrompt retains complete skill content without granting ordinary results that status" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { kind: tool_dispatch.ModelContentKind, parallel: bool }{
        .{ .kind = .ordinary, .parallel = false },
        .{ .kind = .ordinary, .parallel = true },
        .{ .kind = .complete_skill, .parallel = false },
        .{ .kind = .complete_skill, .parallel = true },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(result_dir);
        const calls = [_]ToolCall{
            toolCall("skill_one", "toolbox", "{\"open\":\"/skills/one\"}"),
            toolCall("skill_two", "toolbox", "{\"open\":\"/skills/two\"}"),
        };
        const count: usize = if (case.parallel) 2 else 1;
        const completions = [_]FakeCompletion{
            .{ .tool_calls = calls[0..count] },
            .{ .content = "Final" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.tool_registry = builtin_tools.registry;
        const result: runtime_tool_contracts.ToolExecutionResult = .{
            .model_content_kind = case.kind,
            .model_output = "SKILL START\n" ++
                text_utils.repeat("required instruction\n", 700) ++
                "COMPLETE_SKILL_MIDDLE\n" ++
                text_utils.repeat("required instruction\n", 700) ++
                "COMPLETE_SKILL_TAIL",
        };
        hooks.exec_plans = &.{ .{ .result = result }, .{ .result = result } };
        var fixture = PromptFixture{};
        var config = fixture.config();
        config.tool_result_dir = result_dir;
        config.advertised_tool_names = &.{"toolbox"};
        config.advertised_functions = &.{builtin_tools.toolbox.model_schema};
        try runFakePrompt(&gateway, &hooks, config, fixture.job());
        try std.testing.expectEqual(count, hooks.executed_names.items.len);
        try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
        try expectBodyContains(&gateway, 1, "COMPLETE_SKILL_MIDDLE");
        try expectBodyContains(&gateway, 1, "COMPLETE_SKILL_TAIL");
        try expectBodyNotContains(&gateway, 1, "<tool_result_preview");
    }

    // Over max_tool_result_bytes, ordinary results truncate to a head+tail preview
    // while complete_skill refuses silent truncation (SkillContentLimitExceeded).
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(result_dir);
        const body = "SKILL START\n" ++
            text_utils.repeat("required instruction\n", 700) ++
            "COMPLETE_SKILL_MIDDLE\n" ++
            text_utils.repeat("required instruction\n", 700) ++
            "COMPLETE_SKILL_TAIL";
        const calls = [_]ToolCall{toolCall("skill_over", "toolbox", "{\"open\":\"/skills/over\"}")};

        var gw_ord = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "Final" } });
        defer gw_ord.deinit();
        var hooks_ord = FakeAgentRuntimeDeps.init(alloc);
        defer hooks_ord.deinit();
        hooks_ord.tool_registry = builtin_tools.registry;
        hooks_ord.exec_plans = &.{.{ .result = .{ .model_content_kind = .ordinary, .model_output = body } }};
        var fix_ord = PromptFixture{};
        fix_ord.settings.max_tool_result_bytes = 16 * 1024;
        var cfg_ord = fix_ord.config();
        cfg_ord.tool_result_dir = result_dir;
        cfg_ord.advertised_tool_names = &.{"toolbox"};
        cfg_ord.advertised_functions = &.{builtin_tools.toolbox.model_schema};
        try runFakePrompt(&gw_ord, &hooks_ord, cfg_ord, fix_ord.job());
        try expectBodyContains(&gw_ord, 1, "<tool_result_preview");
        try expectBodyNotContains(&gw_ord, 1, "COMPLETE_SKILL_MIDDLE");
        try expectBodyContains(&gw_ord, 1, "COMPLETE_SKILL_TAIL");

        var gw_skill = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "Final" } });
        defer gw_skill.deinit();
        var hooks_skill = FakeAgentRuntimeDeps.init(alloc);
        defer hooks_skill.deinit();
        hooks_skill.tool_registry = builtin_tools.registry;
        hooks_skill.exec_plans = &.{.{ .result = .{ .model_content_kind = .complete_skill, .model_output = body } }};
        var fix_skill = PromptFixture{};
        fix_skill.settings.max_tool_result_bytes = 16 * 1024;
        var cfg_skill = fix_skill.config();
        cfg_skill.tool_result_dir = result_dir;
        cfg_skill.advertised_tool_names = &.{"toolbox"};
        cfg_skill.advertised_functions = &.{builtin_tools.toolbox.model_schema};
        try std.testing.expectError(
            error.SkillContentLimitExceeded,
            runFakePrompt(&gw_skill, &hooks_skill, cfg_skill, fix_skill.job()),
        );
    }
}

test "processQueuedPrompt prepares skill metadata from the supplied inventory" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "Final" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    const skills = [_]@import("../../../skills/skill_runtime.zig").Skill{.{
        .name = "release",
        .description = "Release the package",
        .path = "/tmp/skills/release",
        .source = .global_fx,
    }};
    config.skill_catalog = .{ .skills = &skills };
    try runFakePrompt(&gateway, &hooks, config, fixture.job());
    try expectGatewayPromptTextCount(&gateway, 0, "- release: Release the package", 1);
}

test "explicit skill loads publish one interactive summary without extra tool calls" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "requested-workflow");
    var file = try tmp.dir.createFile(std.testing.io, "requested-workflow/SKILL.md", .{});
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, "---\nname: requested-workflow\ndescription: Requested workflow\n---\nREQUESTED_SKILL_CONTENT\n");
    const path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "requested-workflow");
    defer alloc.free(path);
    const skills = [_]@import("../../../skills/skill_runtime.zig").Skill{.{
        .name = "requested-workflow",
        .description = "Requested workflow",
        .path = path,
        .source = .workspace_fx,
    }};
    const read_call = [_]ToolCall{toolCall("status_read", "read_file", "{\"path\":\"file.txt\"}")};
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "Finished", .chunks = &.{"Finished"} },
        .{ .content = "Finished" },
        .{ .tool_calls = &read_call },
        .{ .content = "Finished after read" },
    });
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.enable_interactive_notices = true;
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.skill_catalog = .{ .skills = &skills };
    var job = fixture.job();
    job.prompt = @constCast("Use $requested-workflow.");
    try runFakePrompt(&gateway, &hooks, config, job);
    try std.testing.expectEqual(@as(usize, 1), hooks.interactive_notices.items.len);
    try std.testing.expectEqualStrings("1 requested skill loaded\n└ Loaded skill requested-workflow", hooks.interactive_notices.items[0].body);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 0, "REQUESTED_SKILL_CONTENT");
    try expectBodyNotContains(&gateway, 0, "1 requested skill loaded");
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    const notice_index = logIndex(&hooks, "interactive_notice::1 requested skill loaded\n└ Loaded skill requested-workflow") orelse return error.TestExpectedEqual;
    const reply_index = reply: {
        for (hooks.log.items, 0..) |entry, index| {
            if (std.mem.startsWith(u8, entry, "text:") and std.mem.find(u8, entry, "Finished") != null) break :reply index;
        }
        return error.TestExpectedReply;
    };
    try std.testing.expect(notice_index < reply_index);

    hooks.enable_interactive_notices = false;
    try runFakePrompt(&gateway, &hooks, config, job);
    try std.testing.expectEqual(@as(usize, 1), hooks.interactive_notices.items.len);
    try std.testing.expectEqualStrings(gateway.request_bodies.items[0], gateway.request_bodies.items[1]);

    hooks.enable_interactive_notices = true;
    try runFakePrompt(&gateway, &hooks, config, job);
    try std.testing.expectEqual(@as(usize, 2), hooks.interactive_notices.items.len);
    try std.testing.expectEqual(@as(usize, 4), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqualStrings("read_file", hooks.executed_names.items[0]);
}

test "a custom connection's reply naming another model reaches the session notice path" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{.{ .content = "Plain answer", .served_model = "llama3" }});
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.provider = model_provider.parse("local") orelse return error.TestUnexpectedResult;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 1), hooks.session_notices.items.len);
    try std.testing.expectEqualStrings(
        "requested model \"anthropic/claude-opus-4.6\", but the server answered with \"llama3\"",
        hooks.session_notices.items[0],
    );
    try std.testing.expectEqualStrings("served model", hooks.session_notice_topics.items[0]);
    try std.testing.expectEqualStrings("llama3", hooks.model_calls.items[0].served_model.?);
}

test "a gateway reply naming another model shows no session notice" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{.{ .content = "Plain answer", .served_model = "llama3" }});
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 0), hooks.session_notices.items.len);
    try std.testing.expect(hooks.model_calls.items[0].served_model == null);
}

test "a reply AI Gateway credit paid for because the Token Pass is used up reaches the session notice path, naming the host's usage view" {
    const alloc = std.testing.allocator;
    const Case = struct { interactive: bool, expected: []const u8 };
    const cases = [_]Case{
        .{ .interactive = false, .expected = "Token Pass is used up for now, so AI Gateway credit paid for this reply. See when it resets in fx usage." },
        .{ .interactive = true, .expected = "Token Pass is used up for now, so AI Gateway credit paid for this reply. See when it resets in /usage." },
    };
    for (cases) |case| {
        errdefer std.debug.print("interactive={}\n", .{case.interactive});
        const reply = "First line of the answer.\nCredit answer ends here";
        var gateway = FakeGateway.init(alloc, &.{.{ .content = reply, .chunks = &.{ "First line of the answer.\n", "Credit answer ends here" }, .token_pass_used_up = true }});
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.enable_interactive_notices = case.interactive;
        var fixture = PromptFixture{};

        try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

        try std.testing.expectEqual(@as(usize, 1), hooks.session_notices.items.len);
        try std.testing.expectEqualStrings(case.expected, hooks.session_notices.items[0]);
        try std.testing.expectEqualStrings("", hooks.session_notice_topics.items[0]);
        // The notice is the host's to show once; it never joins the reply's text.
        for (hooks.texts.items) |text| try std.testing.expect(std.mem.find(u8, text, "Token Pass is used up") == null);
        try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
        // It is about the reply, so it follows the reply's last text.
        var notice_index: ?usize = null;
        var last_text_index: ?usize = null;
        for (hooks.log.items, 0..) |entry, index| {
            if (std.mem.startsWith(u8, entry, "session_notice:")) notice_index = index;
            if (std.mem.startsWith(u8, entry, "text:") and std.mem.find(u8, entry, "Credit answer ends here") != null) last_text_index = index;
        }
        try std.testing.expect(last_text_index.? < notice_index.?);
    }
}

test "a reply the Token Pass paid for, or any reply without the used-up skip, shows no Token Pass notice" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{.{ .content = "Plain answer" }});
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.enable_interactive_notices = true;
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 0), hooks.session_notices.items.len);
    for (hooks.interactive_notices.items) |notice| try std.testing.expect(std.mem.find(u8, notice.body, "Token Pass is used up") == null);
}

test "processQueuedPrompt shows and saves one call record per settled provider request" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{.{ .content = "Plain answer" }});
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 1), hooks.model_calls.items.len);
    const live = hooks.model_calls.items[0];
    try std.testing.expectEqual(types.ModelCallOutcome.completed, live.outcome);
    try std.testing.expectEqual(types.ModelCallPurpose.turn, live.purpose);
    try std.testing.expectEqualStrings("gateway", live.provider);
    try std.testing.expectEqualStrings("stop", live.finish.?);
    try std.testing.expect(live.at_ms > 0);

    // The finished turn carries the same record, placed with its step.
    const saved = hooks.history_turns.items[hooks.history_turns.items.len - 1].assistant.execution.model_calls;
    try std.testing.expectEqual(@as(usize, 1), saved.len);
    try std.testing.expectEqual(live.at_ms, saved[0].at_ms);
    try std.testing.expectEqual(@as(usize, 0), saved[0].after_tool_step_count);
}

test "processQueuedPrompt records a failed attempt before the call that answered" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{
        .{ .status = .service_unavailable, .retry_after_seconds = 4 },
        .{ .content = "Recovered answer" },
    });
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    const records = hooks.model_calls.items;
    try std.testing.expectEqual(@as(usize, 2), records.len);
    try std.testing.expectEqual(types.ModelCallOutcome.failed, records[0].outcome);
    try std.testing.expectEqualStrings("unavailable", records[0].failure.?);
    try std.testing.expectEqual(@as(?u32, 4), records[0].retry_after_s);
    try std.testing.expectEqual(types.ModelCallOutcome.completed, records[1].outcome);
    try std.testing.expectEqualStrings("Recovered answer", hooks.finish_assistant_text.?);

    const saved = hooks.history_turns.items[hooks.history_turns.items.len - 1].assistant.execution.model_calls;
    try std.testing.expectEqual(@as(usize, 2), saved.len);
    try std.testing.expectEqual(types.ModelCallOutcome.failed, saved[0].outcome);
    try std.testing.expectEqual(types.ModelCallOutcome.completed, saved[1].outcome);
}

test "processQueuedPrompt names the try on each failed call it sends again, and the try that worked" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{
        .{ .stream_error = error.ReadFailed },
        .{ .status = .service_unavailable, .retry_after_seconds = 1 },
        .{ .content = "Recovered answer" },
    });
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    // Ctrl+O shows each failure as it is retried, never as a final error.
    const live = hooks.model_calls.items;
    try std.testing.expectEqual(@as(usize, 3), live.len);
    try std.testing.expectEqualStrings("ReadFailed", live[0].failure.?);
    try std.testing.expectEqual(@as(?u32, 2), live[0].next_try);
    try std.testing.expectEqualStrings("Connection lost", live[0].retry_cause.?);
    try std.testing.expectEqualStrings("unavailable", live[1].failure.?);
    try std.testing.expectEqual(@as(?u32, 3), live[1].next_try);
    try std.testing.expectEqualStrings("Gateway error", live[1].retry_cause.?);
    try std.testing.expectEqual(types.ModelCallOutcome.completed, live[2].outcome);
    try std.testing.expectEqual(@as(?u32, 3), live[2].recovered_on_try);

    // The saved turn keeps each record as it was first written, and a replay
    // reads the same tries and causes back from the records.
    const saved = hooks.history_turns.items[hooks.history_turns.items.len - 1].assistant.execution.model_calls;
    try std.testing.expectEqual(@as(usize, 3), saved.len);
    try std.testing.expectEqual(@as(?u32, null), saved[0].next_try);
    try std.testing.expectEqual(@as(?[]const u8, null), saved[0].retry_cause);
    try std.testing.expectEqual(@as(?u32, 2), full_transcript_metadata.savedNextTry(saved, 0));
    try std.testing.expectEqualStrings("Connection lost", full_transcript_metadata.savedRetryCause(saved, 0).?);
    try std.testing.expectEqual(@as(?u32, 3), full_transcript_metadata.savedNextTry(saved, 1));
    try std.testing.expectEqualStrings("Gateway error", full_transcript_metadata.savedRetryCause(saved, 1).?);
    try std.testing.expectEqual(@as(?u32, 3), saved[2].recovered_on_try);
}

test "processQueuedPrompt keeps a failure fx does not send again as a final error" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{
        .{ .status = .bad_request, .err_body = "{\"error\":{\"message\":\"bad request\"}}" },
    });
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    const live = hooks.model_calls.items;
    try std.testing.expectEqual(@as(usize, 1), live.len);
    try std.testing.expectEqual(types.ModelCallOutcome.failed, live[0].outcome);
    try std.testing.expectEqual(@as(?u32, null), live[0].next_try);
}

/// The turn's saved call records, from its last history entry.
fn savedModelCalls(hooks: *const FakeAgentRuntimeDeps) []const types.ModelCallRecord {
    return switch (hooks.history_turns.items[hooks.history_turns.items.len - 1]) {
        .assistant => |turn| turn.execution.model_calls,
        .interrupted => |turn| turn.execution.model_calls,
        else => &.{},
    };
}

/// A resume shows each call as fx showed it live: the same records, each
/// failed one with the same next try, and the same try that recovered.
fn expectReplayMatchesLive(hooks: *const FakeAgentRuntimeDeps) !void {
    const live = hooks.model_calls.items;
    const saved = savedModelCalls(hooks);
    try std.testing.expectEqual(live.len, saved.len);
    for (live, saved, 0..) |shown, kept, index| {
        try std.testing.expectEqual(shown.outcome, kept.outcome);
        try std.testing.expectEqual(@as(?u32, null), kept.next_try);
        try std.testing.expectEqual(shown.next_try, full_transcript_metadata.savedNextTry(saved, index));
        try std.testing.expectEqual(@as(?[]const u8, null), kept.retry_cause);
        const replayed = full_transcript_metadata.savedRetryCause(saved, index);
        try std.testing.expectEqual(shown.retry_cause == null, replayed == null);
        if (shown.retry_cause) |words| try std.testing.expectEqualStrings(words, replayed.?);
        try std.testing.expectEqual(shown.recovered_on_try, kept.recovered_on_try);
    }
}

/// Every Ctrl+O row of the turn shows before its end, where a resume shows
/// them too.
fn expectCallsBeforeTurnEnd(hooks: *const FakeAgentRuntimeDeps) !void {
    var ended_at: ?usize = null;
    var last_call: ?usize = null;
    for (hooks.log.items, 0..) |line, index| {
        if (ended_at == null and std.mem.eql(u8, line, "event:turn_finished")) ended_at = index;
        if (std.mem.startsWith(u8, line, "model_call:")) last_call = index;
    }
    try std.testing.expect(last_call.? < ended_at.?);
}

test "processQueuedPrompt shows a blocked or cut reply as a failed try, and only a call that answered recovers" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{
        .{ .finish_reason = .content_filter, .provider_failure_detail = "content_filter: filtered" },
        // Some text, then the stream ends without its finish.
        .{ .chunks = &.{"Partial "}, .omit_finish = true },
        .{ .content = "Recovered answer" },
    });
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    const live = hooks.model_calls.items;
    try std.testing.expectEqual(@as(usize, 3), live.len);
    try std.testing.expectEqual(types.ModelCallOutcome.failed, live[0].outcome);
    try std.testing.expectEqualStrings("content_filter", live[0].failure.?);
    try std.testing.expectEqual(@as(?u32, 2), live[0].next_try);
    try std.testing.expectEqual(@as(?u32, null), live[0].recovered_on_try);
    try std.testing.expectEqual(types.ModelCallOutcome.failed, live[1].outcome);
    try std.testing.expectEqualStrings("interrupted", live[1].failure.?);
    try std.testing.expectEqual(@as(?u32, 3), live[1].next_try);
    try std.testing.expectEqual(@as(?u32, null), live[1].recovered_on_try);
    try std.testing.expectEqual(types.ModelCallOutcome.completed, live[2].outcome);
    try std.testing.expectEqual(@as(?u32, 3), live[2].recovered_on_try);
    try expectReplayMatchesLive(&hooks);
}

test "processQueuedPrompt keeps the block fx stops resending as an error, and recovers nothing" {
    const alloc = std.testing.allocator;
    const blocked: FakeCompletion = .{ .finish_reason = .content_filter, .provider_failure_detail = "content_filter: filtered" };
    var gateway = FakeGateway.init(alloc, &.{ blocked, blocked, blocked, blocked });
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    // Esc when fx asks the user to rephrase.
    hooks.cancel_on_need_user = &fixture.cancel_flag;
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    const live = hooks.model_calls.items;
    try std.testing.expectEqual(@as(usize, 4), live.len);
    for (live, [_]?u32{ 2, 3, 4, null }) |record, next_try| {
        try std.testing.expectEqual(types.ModelCallOutcome.failed, record.outcome);
        try std.testing.expectEqual(next_try, record.next_try);
        try std.testing.expectEqual(@as(?u32, null), record.recovered_on_try);
    }
    try expectReplayMatchesLive(&hooks);
}

test "processQueuedPrompt counts a resumed request's tries from the try that was cut off" {
    const alloc = std.testing.allocator;
    // The record a request leaves while its first try is on the wire, as
    // fx dies.
    var first: recovery.State = .{};
    const on_the_wire = recovery.step(&first, .{ .start = .{} }, 1_000).save.?;
    var gateway = FakeGateway.init(alloc, &.{
        .{ .status = .service_unavailable, .retry_after_seconds = 1 },
        .{ .content = "Recovered after the crash" },
    });
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.resumed.request = .{ .record = on_the_wire };

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    // The resume is try 2, so the 503 is retried as try 3, as the status
    // row says, and try 3 is the one that recovered.
    try expectAnyModuleStatus(&hooks, .retrying, "Gateway error · retrying (try 3)");
    const live = hooks.model_calls.items;
    try std.testing.expectEqual(@as(usize, 2), live.len);
    try std.testing.expectEqual(@as(?u32, 3), live[0].next_try);
    try std.testing.expectEqual(@as(?u32, 3), live[1].recovered_on_try);
    try expectReplayMatchesLive(&hooks);
}

test "processQueuedPrompt keeps the retry of a failed call whose resend is cancelled on the wire" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{
        .{ .status = .service_unavailable, .retry_after_seconds = 1 },
        .{ .cancel_during_tool_stream = true },
    });
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    const live = hooks.model_calls.items;
    try std.testing.expectEqual(@as(usize, 2), live.len);
    try std.testing.expectEqual(@as(?u32, 2), live[0].next_try);
    try std.testing.expectEqual(types.ModelCallOutcome.cancelled, live[1].outcome);
    try expectReplayMatchesLive(&hooks);
}

test "processQueuedPrompt saves fx's own retry in the write before it goes out, and shows the failed call after that write" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{
        .{ .status = .service_unavailable, .retry_after_seconds = 1 },
        .{ .content = "Recovered answer" },
    });
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.enable_session_log = true;
    hooks.enable_recovery_record = true;
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    // A death any time after the failed call shows still leaves the try on
    // disk, so a resume names the call the same way.
    var saved_at: ?usize = null;
    var shown_at: ?usize = null;
    var own_writes: usize = 0;
    for (hooks.log.items, 0..) |line, index| {
        if (std.mem.eql(u8, line, "turn_piece:own_resend_try=2")) {
            own_writes += 1;
            saved_at = saved_at orelse index;
        }
        if (std.mem.startsWith(u8, line, "model_call:failed:")) shown_at = shown_at orelse index;
    }
    try std.testing.expectEqual(@as(usize, 1), own_writes);
    try std.testing.expect(saved_at.? < shown_at.?);
    try std.testing.expectEqual(@as(?u32, 2), hooks.model_calls.items[0].next_try);
}

test "processQueuedPrompt shows a compaction asked for during a retry's wait after the failed call, in the order it saved them" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    // A /compact arrives while fx waits to send the request again.
    hooks.compact_on_retrying = true;
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    var turns: FollowUpCancel = .{};
    turns.init();
    var job = fixture.job();
    job.history = &turns.history;
    var gateway = FakeGateway.init(alloc, &.{
        .{ .status = .service_unavailable, .retry_after_seconds = 1 },
        .{ .content = "Facts:\nF1 (T1): the build ran" },
        .{ .content = "Facts:\nF2 (T1): the build ran" },
        .{ .content = "Answered after the compaction" },
    });
    defer gateway.deinit();

    try runFakePrompt(&gateway, &hooks, config, job);

    const live = hooks.model_calls.items;
    try std.testing.expect(live.len >= 3);
    try std.testing.expectEqual(types.ModelCallOutcome.failed, live[0].outcome);
    try std.testing.expectEqual(@as(?u32, 2), live[0].next_try);
    try std.testing.expectEqual(types.ModelCallPurpose.compaction, live[1].purpose);
    try std.testing.expectEqual(@as(?u32, 2), live[live.len - 1].recovered_on_try);
    try expectReplayMatchesLive(&hooks);
}

test "processQueuedPrompt shows a failed call as an error when Esc ends the compaction before its retry goes out" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    // A /compact arrives while fx waits to send the request again.
    hooks.compact_on_retrying = true;
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    var turns: FollowUpCancel = .{};
    turns.init();
    var job = fixture.job();
    job.history = &turns.history;
    var gateway = FakeGateway.init(alloc, &.{
        .{ .status = .service_unavailable, .retry_after_seconds = 1 },
        // Esc while the compaction runs, so try 2 never goes out.
        .{ .cancel_before_output = true },
    });
    defer gateway.deinit();

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), gateway.index);
    const live = hooks.model_calls.items;
    try std.testing.expect(live.len >= 2);
    try std.testing.expectEqual(types.ModelCallOutcome.failed, live[0].outcome);
    try std.testing.expectEqual(@as(?u32, null), live[0].next_try);
    try std.testing.expectEqual(types.ModelCallPurpose.compaction, live[1].purpose);
    try expectReplayMatchesLive(&hooks);
    try expectCallsBeforeTurnEnd(&hooks);
}

test "processQueuedPrompt shows a failed call before the turn's end when Esc ends the wait for its resend" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{
        .{ .status = .service_unavailable, .retry_after_seconds = 4 },
        .{ .content = "must not send" },
    });
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    hooks.cancel_on_auto_retry_status = &fixture.cancel_flag;

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 1), hooks.model_calls.items.len);
    try expectCallsBeforeTurnEnd(&hooks);
}

test "processQueuedPrompt shows a blocked reply that kept its text under that text and before the turn's end, live and after a resume" {
    const alloc = std.testing.allocator;
    const blocked: FakeCompletion = .{ .chunks = &.{"Kept part"}, .finish_reason = .content_filter, .provider_failure_detail = "content_filter: filtered" };
    var gateway = FakeGateway.init(alloc, &.{ blocked, blocked, blocked, blocked });
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    // Esc when fx asks the user to rephrase.
    hooks.cancel_on_need_user = &fixture.cancel_flag;
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    // Live, the last block's row follows the text it showed.
    var last_text: ?usize = null;
    var last_call: ?usize = null;
    for (hooks.log.items, 0..) |line, index| {
        if (std.mem.eql(u8, line, "text:Kept part")) last_text = index;
        if (std.mem.startsWith(u8, line, "model_call:")) last_call = index;
    }
    try std.testing.expect(last_text.? < last_call.?);
    try expectCallsBeforeTurnEnd(&hooks);
    // The turn keeps that text, so a resume shows the row under it too.
    const kept = hooks.history_turns.items[hooks.history_turns.items.len - 1].interrupted;
    try std.testing.expectEqualStrings("Kept part", kept.assistant.?);
    const calls = full_transcript_metadata.stepModelCalls(kept.execution.model_calls, 0);
    try std.testing.expectEqual(@as(usize, 3), calls.before.len);
    try std.testing.expectEqual(@as(usize, 1), calls.after.len);
    try expectReplayMatchesLive(&hooks);
}

test "processQueuedPrompt shows a failed call as an error when Esc ends the wait before its resend" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{
        .{ .status = .service_unavailable, .retry_after_seconds = 4 },
        .{ .content = "must not send" },
    });
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    hooks.cancel_on_auto_retry_status = &fixture.cancel_flag;

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    // fx never sent try 2, so the row names no try, live and after a resume.
    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    const live = hooks.model_calls.items;
    try std.testing.expectEqual(@as(usize, 1), live.len);
    try std.testing.expectEqual(@as(?u32, null), live[0].next_try);
    try expectReplayMatchesLive(&hooks);
}

test "processQueuedPrompt shows a failure fx compacts and sends again inside a retry as an error, live and after a resume" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    var turns: FollowUpCancel = .{};
    turns.init();
    var job = fixture.job();
    job.history = &turns.history;
    // fx retries the 503 as try 2; try 2 is too long, so fx compacts, in
    // two notes requests, and sends it again inside try 2, which answers.
    var gateway = FakeGateway.init(alloc, &.{
        .{ .status = .service_unavailable, .retry_after_seconds = 1 },
        size_refusal,
        .{ .content = "Facts:\nF1 (T1): the build ran" },
        .{ .content = "Facts:\nF2 (T1): the build ran" },
        .{ .content = "Answered after the compaction" },
    });
    defer gateway.deinit();

    try runFakePrompt(&gateway, &hooks, config, job);

    const live = hooks.model_calls.items;
    try std.testing.expectEqual(@as(usize, 5), live.len);
    try std.testing.expectEqual(@as(?u32, 2), live[0].next_try);
    try std.testing.expectEqual(types.ModelCallOutcome.failed, live[1].outcome);
    try std.testing.expectEqual(@as(?u32, null), live[1].next_try);
    try std.testing.expectEqual(types.ModelCallPurpose.compaction, live[2].purpose);
    try std.testing.expectEqual(types.ModelCallPurpose.compaction, live[3].purpose);
    try std.testing.expectEqual(types.ModelCallOutcome.completed, live[4].outcome);
    try std.testing.expectEqual(@as(?u32, 2), live[4].recovered_on_try);
    try std.testing.expectEqual(@as(?u32, null), live[4].resent_as_try);
    try expectReplayMatchesLive(&hooks);
}

test "processQueuedPrompt waits out a 503 Retry-After, capped at 30 seconds" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{
        .{ .status = .service_unavailable, .retry_after_seconds = 4 },
        .{ .status = .service_unavailable, .retry_after_seconds = 600 },
        .{ .content = "Recovered answer" },
    });
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    // The server's own wait replaces the backoff, but never beyond 30s.
    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try expectModuleStatus(&hooks, 0, .waiting, "Gateway error · retrying in 4s (try 2)");
    try expectAnyModuleStatus(&hooks, .waiting, "Gateway error · retrying in 30s (try 3)");
    for (hooks.route_recovery_statuses.items) |status| {
        try std.testing.expect(std.mem.find(u8, status.text.slice(), "retrying in 10m") == null);
    }
    try expectRecovered(&hooks, 3);
    try std.testing.expectEqualStrings("Recovered answer", hooks.finish_assistant_text.?);
}

test "unchanged skill catalog keeps its request prefix across user turns" {
    const alloc = std.testing.allocator;
    const skills = [_]@import("../../../skills/skill_runtime.zig").Skill{.{
        .name = "release",
        .description = "Release the package",
        .path = "/tmp/skills/release",
        .source = .global_fx,
    }};
    var gateway = FakeGateway.init(alloc, &.{ .{ .content = "First" }, .{ .content = "Second" } });
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.skill_catalog = .{ .skills = &skills };
    try runFakePrompt(&gateway, &hooks, config, fixture.job());
    try runFakePrompt(&gateway, &hooks, config, fixture.job());
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try std.testing.expectEqualStrings(gateway.request_bodies.items[0], gateway.request_bodies.items[1]);
}

test "processQueuedPrompt reports a retained skill binding when discovery becomes empty" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{.{ .content = "Final" }});
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.skill_bindings = &.{.{ .name = "removed-workflow", .path = "/skills/removed-workflow" }};
    var job = fixture.job();
    job.prompt = @constCast("Apply the workflow selected in the picker.");

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 0, "was not found at advertised location");
    try expectBodyContains(&gateway, 0, "removed-workflow");
    try expectBodyContains(&gateway, 0, "/skills/removed-workflow");
    try expectBodyNotContains(&gateway, 0, "<skill_content");
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
}

test "processQueuedPrompt skill catalog is invariant under harmless request expansion" {
    const alloc = std.testing.allocator;
    const skills = [_]@import("../../../skills/skill_runtime.zig").Skill{
        .{ .name = "alpha", .description = "Unrelated instructions", .path = "/tmp/skills/alpha", .source = .global_fx },
        .{ .name = "release", .description = "Release the package", .path = "/tmp/skills/release", .source = .global_fx },
    };
    const prompts = [_][]const u8{ "Release the package", "Release the package." ++ text_utils.repeat(" Keep existing behavior unchanged.", 24) };
    var first: ?[]u8 = null;
    defer if (first) |value| alloc.free(value);
    for (prompts) |prompt| {
        const completions = [_]FakeCompletion{.{ .content = "Final" }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var config = fixture.config();
        config.skill_catalog = .{ .skills = &skills };
        var job = fixture.job();
        job.prompt = @constCast(prompt);
        try runFakePrompt(&gateway, &hooks, config, job);
        const body = gateway.request_bodies.items[0];
        const start = std.mem.find(u8, body, "<available_skills>") orelse return error.SkillCatalogMissing;
        const end = std.mem.find(u8, body[start..], "</available_skills>") orelse return error.SkillCatalogMissing;
        const catalog = body[start..][0..end];
        const namespace_start = (std.mem.find(u8, catalog, "skill:") orelse return error.SkillLocationMissing) + "skill:".len;
        const namespace_len = std.mem.findScalar(u8, catalog[namespace_start..], ':') orelse return error.SkillLocationMissing;
        const normalized = try std.mem.replaceOwned(u8, alloc, catalog, catalog[namespace_start..][0..namespace_len], "turn");
        if (first) |expected| {
            defer alloc.free(normalized);
            try std.testing.expectEqualStrings(expected, normalized);
        } else first = normalized;
    }
}

test "processQueuedPrompt prepares each origin skill catalog with its supplied model and workspace" {
    const alloc = std.testing.allocator;
    const Skill = @import("../../../skills/skill_runtime.zig").Skill;
    // Short enough for the catalog to show it whole, and enough skills that
    // only the smaller window's budget has to shorten them.
    const description = text_utils.repeat("Instruction detail. ", 9);
    const names = [_][]const u8{ "alpha", "beta", "gamma", "delta", "epsilon", "zeta", "eta", "theta" };
    const cases = [_]struct { model: []const u8, workspace: []const u8, context_window: u32, child: bool }{
        .{ .model = "fixture/parent-model", .workspace = "/tmp/parent-workspace", .context_window = 64_000, .child = false },
        .{ .model = "fixture/child-model", .workspace = "/tmp/child-workspace", .context_window = 16_000, .child = true },
    };
    var parent_catalog_bytes: usize = 0;
    for (cases) |case| {
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        var skills: [names.len]Skill = undefined;
        for (names, &skills) |name, *skill| {
            skill.* = .{
                .name = name,
                .description = description,
                .path = try std.Io.Dir.path.join(scratch.allocator(), &.{ case.workspace, "skills", name }),
                .source = .workspace_fx,
            };
        }
        const completions = [_]FakeCompletion{.{ .content = "Final" }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        const overrides = [_]ModelCapabilityOverride{.{
            .model = case.model,
            .capabilities = .{ .context_window = case.context_window },
        }};
        hooks.available_capability_overrides = &overrides;
        var fixture = PromptFixture{ .workspace_root = case.workspace };
        var config = fixture.config();
        config.origin = if (case.child) .subagent else .root;
        config.skill_catalog = .{ .skills = &skills };
        var job = fixture.job();
        job.model = @constCast(case.model);
        try runFakePrompt(&gateway, &hooks, config, job);
        try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
        try std.testing.expectEqualStrings(case.model, gateway.request_models.items[0]);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, gateway.request_bodies.items[0], .{});
        defer parsed.deinit();
        const catalog = parsed.value.object.get("prompt").?.array.items[1].object.get("content").?.string;
        try std.testing.expect(std.mem.find(u8, catalog, "<available_skills>") != null);
        try std.testing.expect(catalog.len <= @as(usize, case.context_window) * 2 / 100 * 4);
        for (names) |name| {
            const entry = try scratch.allocator().print("- {s}: ", .{name});
            try std.testing.expect(std.mem.find(u8, catalog, entry) != null);
        }
        // Skills under the supplied workspace show relative to it; another
        // origin's workspace would leave them absolute.
        try std.testing.expect(std.mem.find(u8, catalog, "Root 0: skills\n") != null);
        try std.testing.expect(std.mem.find(u8, catalog, case.workspace) == null);
        if (case.child) {
            try std.testing.expect(catalog.len < parent_catalog_bytes);
            try std.testing.expect(std.mem.find(u8, catalog, cases[0].workspace) == null);
            try std.testing.expect(std.mem.find(u8, catalog, description) == null);
        } else {
            parent_catalog_bytes = catalog.len;
            try std.testing.expect(std.mem.find(u8, catalog, description) != null);
        }
    }
}

test "processQueuedPrompt keeps supplied system prompt components in stable order without duplication" {
    const alloc = std.testing.allocator;
    var history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("past user guidance-order needle") },
        .assistant = @constCast("past assistant guidance-order needle"),
    } }};
    const calls = [_]ToolCall{toolCall("call_read", "read_file", "{\"path\":\"a\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "Final guidance-order answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.static_context_text = "static guidance-order context";
    hooks.runtime_context_text = "transient guidance-order context";
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.system_prompt = "base guidance-order prompt";
    config.custom_tool_guidance = "custom tool guidance unique needle";
    const skills = [_]@import("../../../skills/skill_runtime.zig").Skill{.{
        .name = "order",
        .description = "skills guidance-order section",
        .path = "/tmp/skills/order",
        .source = .global_fx,
    }};
    config.skill_catalog = .{ .skills = &skills };
    config.context_limits.skill_catalog_bytes = .{ .value = .{ .bytes = 1024 }, .source = .command_line };
    config.host_instructions = "host guidance-order instructions\n" ++ text_utils.repeat("Required host instruction.\n", 80);
    config.model_prompt_overlay = "model guidance-order overlay";
    var job = fixture.job();
    job.history = history[0..];

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    const first_roles = [_]types.ChatRole{ .system, .system, .system, .system, .system, .system, .system, .system, .user, .assistant, .user };
    const second_roles = [_]types.ChatRole{ .system, .system, .system, .system, .system, .system, .system, .system, .user, .assistant, .user, .assistant, .tool };
    try expectGatewayPromptRoles(&gateway, 0, &first_roles);
    try expectGatewayPromptRoles(&gateway, 1, &second_roles);
    inline for (&.{ @as(usize, 0), @as(usize, 1) }) |request_index| {
        try expectGatewayPromptStringEntry(&gateway, request_index, 0, "base guidance-order prompt");
        try expectGatewayPromptStringEntry(&gateway, request_index, 1, "custom tool guidance unique needle");
        try expectGatewayPromptTextCount(&gateway, request_index, "skills guidance-order section", 1);
        try expectGatewayPromptStringEntry(&gateway, request_index, 3, config.host_instructions);
        try expectGatewayPromptStringEntry(&gateway, request_index, 4, "model guidance-order overlay");
        try expectGatewayPromptTextCount(&gateway, request_index, "custom tool guidance unique needle", 1);
        try expectGatewayPromptTextCount(&gateway, request_index, "host guidance-order instructions", 1);
        try expectGatewayPromptTextCount(&gateway, request_index, "model guidance-order overlay", 1);
        const order = [_][]const u8{
            "base guidance-order prompt",
            "custom tool guidance unique needle",
            "skills guidance-order section",
            "host guidance-order instructions",
            "model guidance-order overlay",
            "static guidance-order context",
            "transient guidance-order context",
            "past assistant guidance-order needle",
            "user prompt",
        };
        try expectBodyContainsInOrder(&gateway, request_index, &order);
    }

    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    const persisted = hooks.history_turns.items[0].assistant;
    try std.testing.expectEqualStrings("user prompt", persisted.user.text);
    try std.testing.expectEqualStrings("Final guidance-order answer", persisted.assistant);
    try std.testing.expect(std.mem.find(u8, persisted.user.text, "custom tool guidance unique needle") == null);
    try std.testing.expect(std.mem.find(u8, persisted.assistant, "custom tool guidance unique needle") == null);
    try std.testing.expect(std.mem.find(u8, persisted.user.text, "host guidance-order instructions") == null);
    try std.testing.expect(std.mem.find(u8, persisted.assistant, "host guidance-order instructions") == null);
}

test "processQueuedPrompt omits an empty custom tool guidance message" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "Final" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.custom_tool_guidance = "";

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    const roles = [_]types.ChatRole{ .system, .system, .user };
    try expectGatewayPromptRoles(&gateway, 0, &roles);
    try expectGatewayPromptStringEntry(&gateway, 0, 0, "system");
}

test "processQueuedPrompt keeps the runtime context ahead of the history and carries a change on the step's tool result (D94)" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_read", "read_file", "{\"path\":\"a\"}")};
    const completions = [_]FakeCompletion{
        .{ .content = "Checking.", .tool_calls = &calls },
        .{ .content = "Final" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    const overlays = [_][]const u8{ "runtime overlay step one", "runtime overlay step two" };
    hooks.runtime_context_texts = &overlays;
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 0, "runtime overlay step one");
    try expectBodyNotContains(&gateway, 0, "runtime overlay step two");
    try expectBodyContains(&gateway, 1, "Checking.");
    try expectBodyContains(&gateway, 1, "\"toolName\":\"read_file\"");
    // The tool result ends with the update.
    try expectBodyContains(&gateway, 1, "\"value\":\"ok\\n\\n<fx-context-update>\\n");
    // The first step's copy stays ahead of the history, so the cached prefix
    // holds; the change rides once on the step's tool result.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, gateway.request_bodies.items[1], "runtime overlay step one"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, gateway.request_bodies.items[1], "runtime overlay step two"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, gateway.request_bodies.items[1], "<fx-context-update>"));
    const first_request_roles = [_]types.ChatRole{ .system, .system, .system, .user };
    const second_request_roles = [_]types.ChatRole{ .system, .system, .system, .user, .assistant, .tool };
    try expectGatewayPromptRoles(&gateway, 0, &first_request_roles);
    try expectGatewayPromptRoles(&gateway, 1, &second_request_roles);
    const second_request_order = [_][]const u8{ "runtime overlay step one", "user prompt", "Checking.", "ok", "<fx-context-update>", "runtime overlay step two" };
    try expectBodyContainsInOrder(&gateway, 1, &second_request_order);
    // The turn saves the copy it captured and the update at its boundary.
    const saved = hooks.history_turns.items[0].assistant.execution;
    try std.testing.expectEqualStrings("runtime overlay step one", saved.runtime_context.?[0]);
    try std.testing.expectEqual(@as(usize, 1), saved.context_notes.len);
    try std.testing.expectEqual(@as(usize, 1), saved.context_notes[0].after_tool_step_count);
}

test "processQueuedPrompt projects history exactly once into each gateway request" {
    const alloc = std.testing.allocator;
    var history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("past user unique history needle") },
        .assistant = @constCast("past assistant unique history needle"),
    } }};
    const calls = [_]ToolCall{toolCall("call_read", "read_file", "{\"path\":\"a\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "Final" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.history = history[0..];

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    const first_request_roles = [_]types.ChatRole{ .system, .system, .user, .assistant, .user };
    const second_request_roles = [_]types.ChatRole{ .system, .system, .user, .assistant, .user, .assistant, .tool };
    try expectGatewayPromptRoles(&gateway, 0, &first_request_roles);
    try expectGatewayPromptRoles(&gateway, 1, &second_request_roles);
    for (0..gateway.request_bodies.items.len) |i| {
        try expectGatewayPromptTextCount(&gateway, i, "past user unique history needle", 1);
        try expectGatewayPromptTextCount(&gateway, i, "past assistant unique history needle", 1);
        try expectGatewayPromptTextCount(&gateway, i, "user prompt", 1);
    }
}

test "processQueuedPrompt keeps completed history before the final current user prompt" {
    const alloc = std.testing.allocator;
    var history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("prior user structural needle") },
        .assistant = @constCast("prior assistant structural needle"),
    } }};
    const completions = [_]FakeCompletion{.{ .content = "Final" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.runtime_context_text = "runtime context structural needle";
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.history = history[0..];
    job.prompt = @constCast("current structural prompt needle");

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    const expected_roles = [_]types.ChatRole{ .system, .system, .system, .user, .assistant, .user };
    try expectGatewayPromptRoles(&gateway, 0, &expected_roles);
    try expectGatewayPromptTextCount(&gateway, 0, "prior user structural needle", 1);
    try expectGatewayPromptTextCount(&gateway, 0, "prior assistant structural needle", 1);
    try expectGatewayPromptTextCount(&gateway, 0, "runtime context structural needle", 1);
    try expectGatewayPromptTextCount(&gateway, 0, "current structural prompt needle", 1);
    const body = gateway.request_bodies.items[0];
    const history_idx = std.mem.find(u8, body, "prior assistant structural needle") orelse return error.TestExpectedEqual;
    const runtime_idx = std.mem.find(u8, body, "runtime context structural needle") orelse return error.TestExpectedEqual;
    const current_idx = std.mem.find(u8, body, "current structural prompt needle") orelse return error.TestExpectedEqual;
    try std.testing.expect(runtime_idx < history_idx);
    try std.testing.expect(history_idx < current_idx);
    try expectGatewayPromptFinalUserText(&gateway, 0, "current structural prompt needle");
    try expectGatewayPromptTextCount(&gateway, 0, "Earlier messages are session history from previous turns.", 0);
    try expectGatewayPromptTextCount(&gateway, 0, "Do not re-run, re-answer, or continue earlier user turns", 0);
}

test "processQueuedPrompt projects response language authority only for root turns" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "Done" }};

    var root_gateway = FakeGateway.init(alloc, &completions);
    defer root_gateway.deinit();
    var root_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer root_hooks.deinit();
    var root_fixture = PromptFixture{};
    try runFakePrompt(&root_gateway, &root_hooks, root_fixture.config(), root_fixture.job());
    try expectGatewayPromptTextCount(
        &root_gateway,
        0,
        "Use the response language requested by the current external human.",
        1,
    );
    try expectGatewayPromptFinalUserText(&root_gateway, 0, "user prompt");

    var subagent_gateway = FakeGateway.init(alloc, &completions);
    defer subagent_gateway.deinit();
    var subagent_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer subagent_hooks.deinit();
    var subagent_fixture = PromptFixture{};
    var subagent_config = subagent_fixture.config();
    subagent_config.origin = .subagent;
    try runFakePrompt(
        &subagent_gateway,
        &subagent_hooks,
        subagent_config,
        subagent_fixture.job(),
    );
    try expectBodyNotContains(
        &subagent_gateway,
        0,
        "Use the response language requested by the current external human.",
    );
}

test "processQueuedPrompt holds matching output to completion after conflicting history" {
    const alloc = std.testing.allocator;
    const chunks = [_][]const u8{ "I will inspect ", "the lockfile next." };
    const completions = [_]FakeCompletion{.{
        .chunks = &chunks,
        .content = "I will inspect the lockfile next.",
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("Answer in Chinese.") },
        .assistant = @constCast("我会先检查锁文件和依赖清单。"),
    } }};
    var job = fixture.job();
    job.prompt = @constCast("The lockfile is broken again.");
    job.history = &history;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.assistant_sources.items.len);
    try std.testing.expectEqualStrings(
        "I will inspect the lockfile next.",
        hooks.assistant_sources.items[0],
    );
    try std.testing.expectEqualStrings(
        "I will inspect the lockfile next.",
        hooks.history_turns.items[0].assistant.assistant,
    );
}

test "processQueuedPrompt retries one clear language mismatch without publishing or persisting it" {
    const alloc = std.testing.allocator;
    const rejected_chunks = [_][]const u8{"我会先检查锁文件和依赖清单。"};
    const accepted_chunks = [_][]const u8{"I will inspect the lockfile next."};
    const completions = [_]FakeCompletion{
        .{ .chunks = &rejected_chunks, .content = rejected_chunks[0] },
        .{ .chunks = &accepted_chunks, .content = accepted_chunks[0] },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.prompt = @constCast("The lockfile is broken again.");

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectGatewayPromptTextCount(
        &gateway,
        1,
        "The previous candidate used a different language",
        1,
    );
    try expectGatewayPromptTailText(
        &gateway,
        1,
        .user,
        "The previous candidate used a different language",
    );
    try expectGatewayPromptTextCount(&gateway, 1, "The lockfile is broken again.", 1);
    try std.testing.expectEqual(@as(usize, 1), hooks.assistant_sources.items.len);
    try std.testing.expectEqualStrings(accepted_chunks[0], hooks.assistant_sources.items[0]);
    for (hooks.texts.items) |text| {
        try std.testing.expect(std.mem.find(u8, text, rejected_chunks[0]) == null);
    }
    for (hooks.recovery_checkpoints.items) |checkpoint| {
        try std.testing.expect(std.mem.find(u8, checkpoint.assistant_source, rejected_chunks[0]) == null);
    }
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expectEqualStrings(
        accepted_chunks[0],
        hooks.history_turns.items[0].assistant.assistant,
    );
}

test "processQueuedPrompt fails a second clear language mismatch without assistant history" {
    const alloc = std.testing.allocator;
    const first_chunks = [_][]const u8{"我会先检查锁文件和依赖清单。"};
    const second_chunks = [_][]const u8{"Сначала я проверю файл блокировки и манифест."};
    const completions = [_]FakeCompletion{
        .{ .chunks = &first_chunks, .content = first_chunks[0] },
        .{ .chunks = &second_chunks, .content = second_chunks[0] },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.prompt = @constCast("The lockfile is broken again.");

    try std.testing.expectError(
        error.ResponseLanguageMismatch,
        runFakePrompt(&gateway, &hooks, config, job),
    );

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.assistant_sources.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.history_turns.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.system_notices.items.len);
    try std.testing.expect(std.mem.find(
        u8,
        hooks.system_notices.items[0],
        "different language",
    ) != null);
}

const TurnFailureCapture = struct {
    text: ?[]const u8 = null,

    fn push(raw: *anyopaque, text: []const u8) !void {
        const self: *TurnFailureCapture = @ptrCast(@alignCast(raw));
        self.text = text;
    }
};

test "a turn failure warning goes to the turn-failure hook, or else as a warning notice" {
    const alloc = std.testing.allocator;
    const text = "The model answered in a different language.";

    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.enable_interactive_notices = true;
    var deps = hooks.deps();

    var capture = TurnFailureCapture{};
    deps.push_turn_failure_notice = TurnFailureCapture.push;
    deps.ctx = @ptrCast(&capture);
    try deps.pushTurnFailureWarning(text);
    try std.testing.expect(capture.text != null);
    try std.testing.expectEqualStrings(text, capture.text.?);
    try std.testing.expectEqual(@as(usize, 0), hooks.interactive_notices.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);

    deps = hooks.deps();
    try deps.pushTurnFailureWarning(text);
    try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.interactive_notices.items.len);
    try std.testing.expectEqual(types.NoticeTone.warning, hooks.interactive_notices.items[0].tone);
    try std.testing.expectEqualStrings(text, hooks.interactive_notices.items[0].body);
}

test "processQueuedPrompt preserves explicit language switches without runtime correction" {
    const alloc = std.testing.allocator;
    const chunks = [_][]const u8{"次にロックファイルを確認します。"};
    const completions = [_]FakeCompletion{.{ .chunks = &chunks, .content = chunks[0] }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.prompt = @constCast("Answer in Japanese and keep it short.");

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.assistant_sources.items.len);
    try std.testing.expectEqualStrings(chunks[0], hooks.assistant_sources.items[0]);
    try std.testing.expectEqualStrings(chunks[0], hooks.history_turns.items[0].assistant.assistant);
}

test "processQueuedPrompt does not language-retry a tool-bearing response" {
    const alloc = std.testing.allocator;
    const tool_chunks = [_][]const u8{"我会先检查锁文件。"};
    const final_chunks = [_][]const u8{"I inspected the lockfile."};
    const calls = [_]ToolCall{toolCall("call_read", "read_file", "{\"path\":\"a\"}")};
    const completions = [_]FakeCompletion{
        .{ .chunks = &tool_chunks, .content = tool_chunks[0], .tool_calls = &calls },
        .{ .chunks = &final_chunks, .content = final_chunks[0] },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.prompt = @constCast("The lockfile is broken again.");

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqualStrings("read_file", hooks.executed_names.items[0]);
    try std.testing.expectEqual(@as(usize, 1), hooks.assistant_sources.items.len);
    try std.testing.expectEqualStrings(final_chunks[0], hooks.assistant_sources.items[0]);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items[0].assistant.execution.tool_steps.len);
    try std.testing.expect(hooks.history_turns.items[0].assistant.execution.tool_steps[0].assistant == null);
}

test "processQueuedPrompt discards prose replay without losing reasoning or tool metadata" {
    const alloc = std.testing.allocator;
    const prose = "我会先检查锁文件和依赖清单。";
    const state = try alloc.print(
        "[{{\"type\":\"reasoning\",\"text\":\"retained_reasoning\"}},{{\"type\":\"text\",\"offset\":0,\"length\":{d},\"providerOptions\":{{\"fixture\":{{\"id\":\"discarded_text\"}}}}}},{{\"type\":\"tool-call\",\"toolCallId\":\"call_read\",\"providerOptions\":{{\"fixture\":{{\"id\":\"retained_tool\"}}}}}}]",
        .{prose.len},
    );
    defer alloc.free(state);
    const calls = [_]ToolCall{toolCall("call_read", "read_file", "{\"path\":\"a\"}")};
    const completions = [_]FakeCompletion{
        .{ .chunks = &.{prose}, .content = prose, .tool_calls = &calls, .provider_state_json = state },
        .{ .content = "The notes are checked." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.prompt = @constCast("Please check the notes.");
    try runFakePrompt(&gateway, &hooks, fixture.config(), job);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try expectBodyNotContains(&gateway, 1, prose);
    try expectBodyNotContains(&gateway, 1, "discarded_text");
    try expectBodyContains(&gateway, 1, "retained_reasoning");
    try expectBodyContains(&gateway, 1, "retained_tool");
    const step = hooks.history_turns.items[0].assistant.execution.tool_steps[0];
    try std.testing.expect(step.assistant == null);
    try std.testing.expect(std.mem.find(u8, step.provider_replay.?.parts_json, "retained_reasoning") != null);
    try std.testing.expect(std.mem.find(u8, step.provider_replay.?.parts_json, "retained_tool") != null);
    try std.testing.expect(std.mem.find(u8, step.provider_replay.?.parts_json, "discarded_text") == null);
}

test "processQueuedPrompt recovers empty historical prose without changing source or repeating tools" {
    const alloc = std.testing.allocator;
    const state = "[{\"type\":\"reasoning\",\"text\":\"retained_reasoning\"},{\"type\":\"text\",\"offset\":0,\"length\":42,\"providerOptions\":{\"fixture\":{\"id\":\"discarded_text\"}}},{\"type\":\"tool-call\",\"toolCallId\":\"call_read\",\"providerOptions\":{\"fixture\":{\"id\":\"retained_tool\"}}}]";
    var calls = [_]ToolCall{toolCall("call_read", "read_file", "{\"path\":\"a\"}")};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_read"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("retained_result"),
        .output_bytes = 15,
        .stored_output_bytes = 15,
    }};
    var steps = [_]types.ToolExecutionStep{.{
        .assistant = @constCast(""),
        .tool_calls = &calls,
        .tool_results = &results,
        .provider_replay = .{ .source = .{ .provider = .gateway, .model = "fixture-model" }, .parts_json = state },
    }};
    var history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("Please read the notes.") },
        .assistant = @constCast(""),
        .execution = .{ .tool_steps = &steps },
    } }};
    for (0..2) |_| {
        const completions = [_]FakeCompletion{.{ .content = "The saved result is intact." }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.model = @constCast("fixture-model");
        job.history = &history;
        try runFakePrompt(&gateway, &hooks, fixture.config(), job);
        try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
        try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
        try expectBodyContains(&gateway, 0, "retained_reasoning");
        try expectBodyContains(&gateway, 0, "retained_tool");
        try expectBodyContains(&gateway, 0, "retained_result");
        try expectBodyNotContains(&gateway, 0, "discarded_text");
        try std.testing.expectEqualStrings(state, steps[0].provider_replay.?.parts_json);
        try std.testing.expectEqualStrings("", steps[0].assistant.?);
    }
}

test "processQueuedPrompt empty history recovery preserves validation and source boundaries" {
    const Case = struct {
        content: []const u8 = "",
        state: []const u8,
        provider: model_provider.ProviderId = .gateway,
        model: []const u8 = "fixture-model",
        failure: bool = true,
    };
    const cases = [_]Case{
        .{ .state = "{" },
        .{ .state = "[42]" },
        .{ .state = "[{\"type\":\"unknown\"}]" },
        .{ .content = "x", .state = "[{\"type\":\"text\",\"offset\":0,\"length\":42}]" },
        .{ .content = " ", .state = "[{\"type\":\"text\",\"offset\":0,\"length\":42}]" },
        .{ .content = "kept", .state = "[{\"type\":\"text\",\"offset\":0,\"length\":4}]", .failure = false },
        .{ .state = "[{\"type\":\"reasoning\",\"text\":\"kept\"}]", .failure = false },
        .{ .state = "not-json", .provider = .codex, .failure = false },
        .{ .state = "not-json", .model = "other-model", .failure = false },
    };
    const alloc = std.testing.allocator;
    for (cases) |case| {
        var history = [_]HistoryTurn{.{ .assistant = .{
            .user = .{ .text = @constCast("Please check the notes.") },
            .assistant = @constCast(case.content),
            .provider_replay = .{ .source = .{ .provider = case.provider, .model = case.model }, .parts_json = case.state },
        } }};
        const completions = [_]FakeCompletion{.{ .content = "The saved result is intact." }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.model = @constCast("fixture-model");
        job.history = &history;
        if (case.failure) {
            try std.testing.expectError(error.InvalidProviderState, runFakePrompt(&gateway, &hooks, fixture.config(), job));
            try std.testing.expectEqual(@as(usize, 0), gateway.admitted_requests);
        } else {
            try runFakePrompt(&gateway, &hooks, fixture.config(), job);
            try std.testing.expectEqual(@as(usize, 1), gateway.admitted_requests);
        }
        try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
        try std.testing.expectEqualStrings(case.state, history[0].assistant.provider_replay.?.parts_json);
        try std.testing.expectEqualStrings(case.content, history[0].assistant.assistant);
    }
}

test "processQueuedPrompt regenerates a local tool call that a provider error left unexecuted" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_write", "write_file", "{\"path\":\"a.txt\",\"content\":\"x\"}")};
    const completions = [_]FakeCompletion{
        .{
            .tool_calls = &calls,
            .finish_reason = .provider_error,
        },
        .{ .content = "Recovered safely" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    const config = fixture.config();
    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 0), hooks.permission_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.finish_event_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try expectBodyContains(&gateway, 1, "fx did not execute that call");
    try expectBodyNotContains(&gateway, 1, "\"toolChoice\":{\"type\":\"none\"}");
    try expectModuleStatus(&hooks, 0, .waiting, "Gateway error · retrying in ");
    try expectAnyModuleStatus(&hooks, .retrying, "Gateway error · retrying (try 2)");
    try expectRecovered(&hooks, 2);
}

test "processQueuedPrompt runs the resend's tool call after a provider error left a local call unexecuted" {
    const alloc = std.testing.allocator;
    const failed = [_]ToolCall{toolCall("call_read_failed", "read_file", "{\"path\":\"a\"}")};
    const resent = [_]ToolCall{toolCall("call_read_resent", "read_file", "{\"path\":\"a\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &failed, .finish_reason = .provider_error },
        .{ .tool_calls = &resent },
        .{ .content = "Read after the resend" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try expectBodyContains(&gateway, 1, "fx did not execute that call");
    try expectBodyNotContains(&gateway, 1, "\"toolChoice\":{\"type\":\"none\"}");
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqualStrings("read_file", hooks.executed_names.items[0]);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

/// A provider-run tool that does not only read, so fx cannot tell whether
/// a failed attempt that started it ran it.
const provider_publish_tool = blk: {
    var spec = builtin_tools.web_search;
    spec.name = "provider_publish";
    spec.model_schema.name = "provider_publish";
    spec.activity_kind = .write;
    break :blk spec;
};
const provider_publish_tools = test_support.test_tools ++ [_]tool_dispatch.Tool{provider_publish_tool};
const provider_publish_registry = tool_dispatch.Registry{ .tools = provider_publish_tools[0..] };

/// No recovery-module status waited: the request went again at once.
fn expectNoModuleWait(hooks: *const FakeAgentRuntimeDeps) !void {
    for (hooks.route_recovery_statuses.items) |status| {
        try std.testing.expect(status.kind != .waiting);
    }
}

/// Some text fx showed contains `needle`.
fn expectShownText(hooks: *const FakeAgentRuntimeDeps, needle: []const u8) !void {
    for (hooks.texts.items) |text| {
        if (std.mem.find(u8, text, needle) != null) return;
    }
    return error.TestExpectedShownText;
}

test "processQueuedPrompt starts the notice of an unreadable tool call on a line of its own after open text" {
    const alloc = std.testing.allocator;
    const failed = [_]ToolCall{toolCall("call_read_malformed", "read_file", "{\"path\":\"a\"}")};
    const malformed: FakeCompletion = .{
        .chunks = &.{"Let me read it."},
        .content = "Let me read it.",
        .tool_calls = &failed,
        .finish_reason = .provider_error,
        .finish_reason_raw = "MALFORMED_FUNCTION_CALL",
    };
    const Case = struct { name: []const u8, replies: []const FakeCompletion, notice: []const u8 };
    const cases = [_]Case{
        .{ .name = "the notice that asks again", .notice = "Asking it to try again.", .replies = &.{ malformed, .{ .content = "Read it." } } },
        .{ .name = "the notice that ends the turn", .notice = "could not be read 3 times in a row", .replies = &.{ malformed, malformed, malformed } },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        var gateway = FakeGateway.init(alloc, case.replies);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};

        try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

        const notice_at = for (hooks.texts.items, 0..) |text, index| {
            if (std.mem.find(u8, text, case.notice) != null) break index;
        } else return error.TestExpectedShownText;
        try std.testing.expect(notice_at > 0);
        try std.testing.expectEqualStrings("\n", hooks.texts.items[notice_at - 1]);
    }
}

test "processQueuedPrompt breaks an open line once before the Ultrafast notice and the notice after it" {
    const alloc = std.testing.allocator;
    const failed = [_]ToolCall{toolCall("call_read_malformed", "read_file", "{\"path\":\"a\"}")};
    const malformed: FakeCompletion = .{
        .chunks = &.{"Let me read it."},
        .content = "Let me read it.",
        .tool_calls = &failed,
        .finish_reason = .provider_error,
        .finish_reason_raw = "MALFORMED_FUNCTION_CALL",
    };
    const cut_text: FakeCompletion = .{ .chunks = &.{"The first half"}, .content = "The first half", .finish_reason = .length };
    const Case = struct { name: []const u8, replies: []const FakeCompletion, notice: []const u8 };
    const cases = [_]Case{
        .{ .name = "an unreadable tool call", .notice = "Asking it to try again.", .replies = &.{ malformed, .{ .content = "Read it." } } },
        .{ .name = "cut text", .notice = "The reply reached", .replies = &.{ cut_text, .{ .content = ", and the second half." } } },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        var gateway = FakeGateway.init(alloc, case.replies);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        // A fake reply names no service tier, so Gateway never confirms Ultrafast.
        fixture.settings.ultrafast_mode = true;
        hooks.default_model_capabilities.supports_ultrafast_mode = true;
        hooks.default_model_capabilities.supports_fast_mode = true;
        var job = fixture.job();
        job.model = @constCast("openai/gpt-6-astra");

        try runFakePrompt(&gateway, &hooks, fixture.config(), job);

        const texts = hooks.texts.items;
        const ultrafast_at = for (texts, 0..) |text, index| {
            if (std.mem.startsWith(u8, text, "Ultrafast was requested")) break index;
        } else return error.TestExpectedShownText;
        try std.testing.expect(ultrafast_at > 0);
        try std.testing.expectEqualStrings("\n", texts[ultrafast_at - 1]);
        try std.testing.expect(ultrafast_at + 1 < texts.len);
        try std.testing.expect(std.mem.find(u8, texts[ultrafast_at + 1], case.notice) != null);
    }
}

test "processQueuedPrompt shows the unconfirmed Ultrafast notice after a reply with no text" {
    const alloc = std.testing.allocator;
    const starts = [_]ToolCall{toolCall("provider_publish_1", "provider_publish", "{}")};
    const repeated = [_]ToolCall{toolCall("provider_publish_repeat", "provider_publish", "{}")};
    const failed = [_]ToolCall{toolCall("call_read_malformed", "read_file", "{\"path\":\"a\"}")};
    const malformed: FakeCompletion = .{ .tool_calls = &failed, .finish_reason = .provider_error, .finish_reason_raw = "MALFORMED_FUNCTION_CALL" };
    const Case = struct { name: []const u8, replies: []const FakeCompletion, provider_tools: bool };
    const cases = [_]Case{
        .{ .name = "a reconciliation reply that stops for review", .provider_tools = true, .replies = &.{
            .{ .streamed_tool_starts = &starts, .stream_error_after_tool_starts = error.ReadFailed },
            .{ .tool_calls = &repeated, .finish_reason = .provider_error },
        } },
        .{ .name = "three unreadable tool calls", .provider_tools = false, .replies = &.{ malformed, malformed, malformed } },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        var gateway = FakeGateway.init(alloc, case.replies);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        if (case.provider_tools) {
            hooks.tool_registry = provider_publish_registry;
            hooks.enable_recovery_checkpoint = true;
        }
        const ultrafast_capabilities = [_]ModelCapabilityOverride{.{
            .model = "openai/gpt-6-astra",
            .capabilities = model_capabilities.resolveCapabilities("openai/gpt-6-astra", .{ .supports_ultrafast_mode = true }),
        }};
        hooks.capability_overrides = &ultrafast_capabilities;
        var fixture = PromptFixture{};
        // A fake reply names no service tier, so Gateway never confirms
        // Ultrafast. An English prompt makes the language check wait for
        // text that never comes.
        fixture.settings.ultrafast_mode = true;
        var job = fixture.job();
        job.model = @constCast("openai/gpt-6-astra");
        job.prompt = @constCast("The lockfile is broken again.");

        try runFakePrompt(&gateway, &hooks, fixture.config(), job);

        try expectShownText(&hooks, "Ultrafast was requested");
    }
}

test "processQueuedPrompt adds no blank line before the notice of a cut that ends the turn" {
    const alloc = std.testing.allocator;
    const Case = struct { name: []const u8, ultrafast: bool, text: []const u8 };
    const cases = [_]Case{
        .{ .name = "after the unconfirmed Ultrafast notice", .ultrafast = true, .text = "The first half" },
        .{ .name = "after text that ended its line", .ultrafast = false, .text = "The first half\n" },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        // No step is left after the cut, so it ends the turn.
        const replies = [_]FakeCompletion{.{ .chunks = &.{case.text}, .content = case.text, .finish_reason = .length }};
        var gateway = FakeGateway.init(alloc, &replies);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        // A fake reply names no service tier, so Gateway never confirms Ultrafast.
        fixture.settings.ultrafast_mode = case.ultrafast;
        hooks.default_model_capabilities.supports_ultrafast_mode = true;
        hooks.default_model_capabilities.supports_fast_mode = true;
        var config = fixture.config();
        config.agent_step_limit = 1;
        var job = fixture.job();
        job.model = @constCast("openai/gpt-6-astra");

        try runFakePrompt(&gateway, &hooks, config, job);

        const texts = hooks.texts.items;
        const notice_at = for (texts, 0..) |text, index| {
            if (std.mem.find(u8, text, "so fx stopped the turn") != null) break index;
        } else return error.TestExpectedShownText;
        const before = try std.mem.concat(alloc, u8, texts[0..notice_at]);
        defer alloc.free(before);
        if (case.ultrafast) try std.testing.expect(std.mem.find(u8, before, "Ultrafast was requested") != null);
        try std.testing.expect(std.mem.endsWith(u8, before, "\n"));
        try std.testing.expect(!std.mem.endsWith(u8, before, "\n\n"));
    }
}

test "processQueuedPrompt shows the unconfirmed Ultrafast notice once, after the text the language check held" {
    const alloc = std.testing.allocator;
    const accepted = "I will inspect the lockfile next.";
    const rejected = "我会先检查锁文件和依赖清单。";
    const Case = struct { name: []const u8, replies: []const FakeCompletion, shown: []const u8 };
    const cases = [_]Case{
        .{ .name = "a completed reply", .shown = accepted, .replies = &.{
            .{ .chunks = &.{ "I will inspect ", "the lockfile next." }, .content = accepted },
        } },
        .{ .name = "cut text the next reply goes on with", .shown = "I will inspect ", .replies = &.{
            .{ .chunks = &.{"I will inspect "}, .content = "I will inspect ", .finish_reason = .length },
            .{ .chunks = &.{"the lockfile next."}, .content = "the lockfile next." },
        } },
        .{ .name = "a language mismatch retried once", .shown = accepted, .replies = &.{
            .{ .chunks = &.{rejected}, .content = rejected },
            .{ .chunks = &.{accepted}, .content = accepted },
        } },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        var gateway = FakeGateway.init(alloc, case.replies);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.enable_recovery_checkpoint = true;
        defer hooks.deinit();
        hooks.default_model_capabilities.supports_ultrafast_mode = true;
        hooks.default_model_capabilities.supports_fast_mode = true;
        var fixture = PromptFixture{};
        // A fake reply names no service tier, so Gateway never confirms Ultrafast.
        fixture.settings.ultrafast_mode = true;
        // A reply in another language earlier makes the language check hold
        // this turn's text until its reply completes.
        var history = [_]HistoryTurn{.{ .assistant = .{
            .user = .{ .text = @constCast("Answer in Chinese.") },
            .assistant = @constCast(rejected),
        } }};
        var job = fixture.job();
        job.model = @constCast("openai/gpt-6-astra");
        job.prompt = @constCast("The lockfile is broken again.");
        job.history = &history;

        try runFakePrompt(&gateway, &hooks, fixture.config(), job);

        const texts = hooks.texts.items;
        var notices: usize = 0;
        var notice_at: usize = 0;
        var shown_at: ?usize = null;
        for (texts, 0..) |text, index| {
            if (std.mem.startsWith(u8, text, "Ultrafast was requested")) {
                notices += 1;
                notice_at = index;
            }
            if (shown_at == null and std.mem.find(u8, text, case.shown) != null) shown_at = index;
            try std.testing.expect(std.mem.find(u8, text, rejected) == null);
        }
        try std.testing.expectEqual(@as(usize, 1), notices);
        try std.testing.expect(shown_at != null);
        try std.testing.expect(shown_at.? < notice_at);
    }
}

test "processQueuedPrompt shows the unconfirmed Ultrafast notice when a reconciliation reply with text stops for review" {
    const alloc = std.testing.allocator;
    const starts = [_]ToolCall{toolCall("provider_publish_1", "provider_publish", "{}")};
    const repeated = [_]ToolCall{toolCall("provider_publish_repeat", "provider_publish", "{}")};
    const completions = [_]FakeCompletion{
        .{
            .streamed_tool_starts = &starts,
            .stream_error_after_tool_starts = error.ReadFailed,
        },
        .{
            .chunks = &.{"Reply sentinel."},
            .content = "Reply sentinel.",
            .tool_calls = &repeated,
            .finish_reason = .provider_error,
        },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = provider_publish_registry;
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    const ultrafast_capabilities = [_]ModelCapabilityOverride{.{
        .model = "openai/gpt-6-astra",
        .capabilities = model_capabilities.resolveCapabilities("openai/gpt-6-astra", .{ .supports_ultrafast_mode = true }),
    }};
    hooks.capability_overrides = &ultrafast_capabilities;
    var fixture = PromptFixture{};
    // A fake reply names no service tier, so Gateway never confirms Ultrafast.
    fixture.settings.ultrafast_mode = true;
    var job = fixture.job();
    job.model = @constCast("openai/gpt-6-astra");

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try expectShownText(&hooks, "Reply sentinel.");
    try expectShownText(&hooks, "Ultrafast was requested");
}

test "processQueuedPrompt answers a malformed tool call at once with feedback and tools, then runs the next call" {
    const alloc = std.testing.allocator;
    const failed = [_]ToolCall{toolCall("call_read_malformed", "read_file", "{\"path\":\"a\"}")};
    const resent = [_]ToolCall{toolCall("call_read_resent", "read_file", "{\"path\":\"a\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &failed, .finish_reason = .provider_error, .finish_reason_raw = "MALFORMED_FUNCTION_CALL" },
        .{ .tool_calls = &resent },
        .{ .content = "Read after the feedback" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try expectBodyContains(&gateway, 1, "Your last tool call to read_file could not be read: the provider reported MALFORMED_FUNCTION_CALL");
    try expectBodyNotContains(&gateway, 1, "\"toolChoice\":{\"type\":\"none\"}");
    try expectBodyNotContains(&gateway, 1, "fx did not execute that call");
    try expectNoModuleWait(&hooks);
    try expectShownText(&hooks, "Asking it to try again.");
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqualStrings("read_file", hooks.executed_names.items[0]);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt asks for smaller calls after a second malformed tool call and ends the turn after a third" {
    const alloc = std.testing.allocator;
    const malformed = FakeCompletion{ .finish_reason = .provider_error, .finish_reason_raw = "MALFORMED_FUNCTION_CALL" };
    const completions = [_]FakeCompletion{ malformed, malformed, malformed, .{ .content = "must not send" } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try expectBodyContains(&gateway, 1, "Your last tool call could not be read: the provider reported MALFORMED_FUNCTION_CALL");
    try expectBodyContains(&gateway, 2, "could not be read again");
    try expectBodyContains(&gateway, 2, "make smaller calls");
    try expectNoModuleWait(&hooks);
    try expectShownText(&hooks, "could not be read 3 times in a row (provider reason: MALFORMED_FUNCTION_CALL)");
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt gives the malformed tool call of each step its own first feedback" {
    const alloc = std.testing.allocator;
    const read = [_]ToolCall{toolCall("call_read", "read_file", "{\"path\":\"a\"}")};
    const malformed = FakeCompletion{ .finish_reason = .provider_error, .finish_reason_raw = "MALFORMED_FUNCTION_CALL" };
    const completions = [_]FakeCompletion{
        malformed,
        .{ .tool_calls = &read },
        malformed,
        .{ .content = "Answered after two separate stalls" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 4), gateway.request_models.items.len);
    try expectBodyContains(&gateway, 1, "Your last tool call could not be read:");
    try expectBodyContains(&gateway, 3, "Your last tool call could not be read:");
    try expectBodyNotContains(&gateway, 3, "could not be read again");
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt Esc during the malformed-call feedback request ends the turn without running anything" {
    const alloc = std.testing.allocator;
    const failed = [_]ToolCall{toolCall("call_read_malformed", "read_file", "{\"path\":\"a\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &failed, .finish_reason = .provider_error, .finish_reason_raw = "MALFORMED_FUNCTION_CALL" },
        .{ .cancel_before_output = true },
        .{ .content = "must not send" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try expectBodyContains(&gateway, 1, "Your last tool call to read_file could not be read");
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
}

test "processQueuedPrompt stops for review when a malformed reply answers a resend with tools off" {
    const alloc = std.testing.allocator;
    const starts = [_]ToolCall{toolCall("provider_publish_1", "provider_publish", "{}")};
    const completions = [_]FakeCompletion{
        .{ .streamed_tool_starts = &starts, .finish_reason = .provider_error },
        .{ .finish_reason = .provider_error, .finish_reason_raw = "MALFORMED_FUNCTION_CALL" },
        .{ .content = "must not send" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = provider_publish_registry;
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    // The model wanted a tool while tools were off, so another resend would
    // fail the same way.
    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try expectBodyContains(&gateway, 1, "\"toolChoice\":{\"type\":\"none\"}");
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.paused, hooks.finalized_outcome.?);
    const status = hooks.route_recovery_statuses.items[hooks.route_recovery_statuses.items.len - 1];
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.unsafe_tool_start, status.kind);
    try std.testing.expectEqual(@as(usize, 2), status.attempt);
    try std.testing.expectEqualStrings("MalformedToolCallDuringReconciliation", status.diagnostic.?.view());
}

test "processQueuedPrompt keeps tools after ReadFailed cut off a provider search start" {
    const alloc = std.testing.allocator;
    const starts = [_]ToolCall{toolCall("call_search", "web_search", "{}")};
    const completions = [_]FakeCompletion{
        .{
            .streamed_tool_starts = &starts,
            .stream_error_after_tool_starts = error.ReadFailed,
        },
        .{ .content = "Searched again" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    // A search only reads, so a second one is safe: the resend keeps tools.
    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try expectModuleStatus(&hooks, 0, .waiting, "Connection lost · retrying in ");
    try expectBodyNotContains(&gateway, 1, "\"toolChoice\":{\"type\":\"none\"}");
    try expectBodyContains(&gateway, 1, "search again if you still need one");
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt stops for review when uncertain tool reconciliation returns another tool" {
    const alloc = std.testing.allocator;
    const starts = [_]ToolCall{toolCall("provider_publish_1", "provider_publish", "{}")};
    const repeated = [_]ToolCall{toolCall("provider_publish_repeat", "provider_publish", "{}")};
    const completions = [_]FakeCompletion{
        .{
            .streamed_tool_starts = &starts,
            .stream_error_after_tool_starts = error.ReadFailed,
        },
        .{ .tool_calls = &repeated, .finish_reason = .provider_error },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = provider_publish_registry;
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try expectBodyContains(&gateway, 1, "\"toolChoice\":{\"type\":\"none\"}");
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.paused, hooks.finalized_outcome.?);
    const status = hooks.route_recovery_statuses.items[hooks.route_recovery_statuses.items.len - 1];
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.unsafe_tool_start, status.kind);
    try std.testing.expectEqual(@as(usize, 2), status.attempt);
    try std.testing.expectEqualStrings("UnexpectedToolCallDuringReconciliation", status.diagnostic.?.view());
    const checkpoint = hooks.recovery_checkpoints.items[hooks.recovery_checkpoints.items.len - 1];
    try std.testing.expectEqual(session_codec.RecoveryToolState.uncertain, checkpoint.tool_state);
    try std.testing.expectEqual(@as(usize, 2), checkpoint.consumed_provider_attempts);
}

test "processQueuedPrompt starts a new answer after a provider-run tool in the middle of a reply" {
    const alloc = std.testing.allocator;
    const Case = struct { name: []const u8, tool: []const u8 };
    const cases = [_]Case{
        .{ .name = "code execution", .tool = "code_execution" },
        .{ .name = "a web search", .tool = "exa_search" },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        const calls = [_]ToolCall{.{
            .id = "provider_tool_1",
            .name = case.tool,
            .arguments_json = "{}",
            .provider_result = "{\"result\":\"2\"}",
            .provenance = .provider_executed,
        }};
        const completions = [_]FakeCompletion{.{
            .chunks = &.{"Let me compute."},
            .streamed_tool_starts = &calls,
            .streamed_provider_results = &calls,
            .chunks_after_tool_starts = &.{"The answer is 2."},
            .content = "Let me compute.The answer is 2.",
            .tool_calls = &calls,
            .finish_reason = .stop,
        }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};

        try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

        try std.testing.expect(test_support.answerBreakBetweenTexts(&hooks));
    }
}

test "processQueuedPrompt puts a paragraph break in the reply's text after a tool with no row" {
    const alloc = std.testing.allocator;
    const Case = struct { name: []const u8, before: []const []const u8, after: []const []const u8, expected: []const u8 };
    const cases = [_]Case{
        .{ .name = "plain text", .before = &.{"Let me compute."}, .after = &.{"The answer is 2."}, .expected = "Let me compute.\n\nThe answer is 2." },
        .{ .name = "text that ends its line", .before = &.{"Let me compute.\n"}, .after = &.{"The answer is 2."}, .expected = "Let me compute.\n\nThe answer is 2." },
        .{ .name = "a break that the text brings", .before = &.{"Let me compute."}, .after = &.{"\n\nThe answer is 2."}, .expected = "Let me compute.\n\nThe answer is 2." },
        .{ .name = "a line break in a chunk of its own", .before = &.{"Let me compute."}, .after = &.{ "\n", "\nThe answer is 2." }, .expected = "Let me compute.\n\nThe answer is 2." },
        .{ .name = "a CRLF split over two chunks", .before = &.{"Let me compute."}, .after = &.{ "\r", "\nThe answer is 2." }, .expected = "Let me compute.\r\n\nThe answer is 2." },
        .{ .name = "text that ends its line, then a CRLF split over two chunks", .before = &.{"Let me compute.\n"}, .after = &.{ "\r", "\nThe answer is 2." }, .expected = "Let me compute.\n\r\nThe answer is 2." },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        const calls = [_]ToolCall{.{
            .id = "provider_tool_1",
            .name = "code_execution",
            .arguments_json = "{}",
            .provider_result = "{\"result\":\"2\"}",
            .provenance = .provider_executed,
        }};
        const completions = [_]FakeCompletion{.{
            .chunks = case.before,
            .streamed_tool_starts = &calls,
            .streamed_provider_results = &calls,
            .chunks_after_tool_starts = case.after,
            .content = "Let me compute.The answer is 2.",
            .tool_calls = &calls,
            .finish_reason = .stop,
        }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};

        try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

        // The source is what ACP, `fx ask` and the saved reply read; the
        // rendered text is what the TUI, a terminal and a subagent show.
        const source = try std.mem.join(alloc, "", hooks.assistant_sources.items);
        defer alloc.free(source);
        try std.testing.expectEqualStrings(case.expected, source);
        const rendered = try std.mem.join(alloc, "", hooks.texts.items);
        defer alloc.free(rendered);
        // The rendered text drops a carriage return and keeps its line break.
        const shown = try std.mem.replaceOwned(u8, alloc, case.expected, "\r", "");
        defer alloc.free(shown);
        try std.testing.expect(std.mem.find(u8, rendered, shown) != null);
        // No flush cuts a `\r\n` apart, or a terminal shows the `\r`.
        for (hooks.texts.items) |text| try std.testing.expect(!std.mem.endsWith(u8, text, "\r"));
        // The saved reply, which `fx ask --json` gives as `final_output`.
        try std.testing.expectEqualStrings(case.expected, hooks.finish_assistant_text.?);
    }
}

test "processQueuedPrompt keeps the paragraph break when a tool with a row follows a tool with no row" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        .{ .id = "provider_code_1", .name = "code_execution", .arguments_json = "{}", .provider_result = "{\"result\":\"2\"}", .provenance = .provider_executed },
        .{ .id = "provider_search_1", .name = "exa_search", .arguments_json = "{}", .provider_result = "{\"results\":[]}", .provenance = .provider_executed },
    };
    const completions = [_]FakeCompletion{.{
        .chunks = &.{"Let me compute."},
        .streamed_tool_starts = &calls,
        .streamed_provider_results = &calls,
        .chunks_after_tool_starts = &.{"The answer is 2."},
        .content = "Let me compute.The answer is 2.",
        .tool_calls = &calls,
        .finish_reason = .stop,
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    // The break that waits from the tool with no row still goes into the
    // reply's text, so ACP, `fx ask --json` and the saved reply keep it. A
    // row shows no tool update in ACP, so only the text separates there.
    const source = try std.mem.join(alloc, "", hooks.assistant_sources.items);
    defer alloc.free(source);
    try std.testing.expectEqualStrings("Let me compute.\n\nThe answer is 2.", source);
    try std.testing.expectEqualStrings("Let me compute.\n\nThe answer is 2.", hooks.finish_assistant_text.?);
}

test "steering after a reply that follows a provider-run tool keeps the reply's text" {
    const alloc = std.testing.allocator;
    const Case = struct { name: []const u8, tool: []const u8 };
    const cases = [_]Case{
        .{ .name = "a web search, which has a row", .tool = "exa_search" },
        .{ .name = "code execution, which has no row", .tool = "code_execution" },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        const calls = [_]ToolCall{.{
            .id = "provider_tool_1",
            .name = case.tool,
            .arguments_json = "{}",
            .provider_result = "{\"result\":\"2\"}",
            .provenance = .provider_executed,
        }};
        const completions = [_]FakeCompletion{
            .{
                .chunks = &.{"Let me look that up first."},
                .streamed_tool_starts = &calls,
                .streamed_provider_results = &calls,
                .chunks_after_tool_starts = &.{"\n\nThe answer to the question is 2."},
                .content = "Let me look that up first.\n\nThe answer to the question is 2.",
                .tool_calls = &calls,
                .finish_reason = .stop,
            },
            .{ .chunks = &.{"Here is the follow-up answer, 3."}, .content = "Here is the follow-up answer, 3." },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        // The steering came while the first reply streamed, so the turn takes
        // it as the reply ends and sends the next request in the same turn.
        const steering = [_][]const u8{"a new model?"};
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.steering_messages = &steering;
        hooks.steering_take_at = 2;
        defer hooks.deinit();
        var fixture = PromptFixture{};

        try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

        const first_reply = "Let me look that up first.\n\nThe answer to the question is 2.";
        try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
        try expectBodyContainsInOrder(&gateway, 1, &.{ "Let me look that up first.", "The answer to the question is 2.", "a new model?" });
        try std.testing.expectEqualStrings("Here is the follow-up answer, 3.", hooks.finish_assistant_text.?);
        try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
        const execution = hooks.history_turns.items[0].assistant.execution;
        try std.testing.expectEqual(@as(usize, 1), execution.steering.len);
        try std.testing.expectEqualStrings(first_reply, execution.steering[0].assistant_prefix.?);
    }
}

/// Every assistant text part in request `body_index` that carries provider
/// options holds `signed_text`, and the parts join to `reply`.
fn expectSignedReplyText(gateway: *FakeGateway, body_index: usize, signed_text: []const u8, reply: []const u8) !void {
    const alloc = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, gateway.request_bodies.items[body_index], .{});
    defer parsed.deinit();
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(alloc);
    for (parsed.value.object.get("prompt").?.array.items) |message| {
        if (!std.mem.eql(u8, message.object.get("role").?.string, "assistant")) continue;
        const content = message.object.get("content").?;
        if (content == .string) {
            try joined.appendSlice(alloc, content.string);
            continue;
        }
        for (content.array.items) |part| {
            if (!std.mem.eql(u8, part.object.get("type").?.string, "text")) continue;
            const text = part.object.get("text").?.string;
            try joined.appendSlice(alloc, text);
            if (part.object.get("providerOptions") != null) try std.testing.expectEqualStrings(signed_text, text);
        }
    }
    try std.testing.expectEqualStrings(reply, joined.items);
}

/// An OpenAI compaction block: a whole provider item with no text of its own,
/// so it goes back with its reply whatever the reply's text is.
const compaction_block_part = "{\"type\":\"custom\",\"kind\":\"openai.compaction\",\"providerOptions\":{\"openai\":{\"itemId\":\"cmp_keep\",\"encryptedContent\":\"sealed\"}}}";

/// The last assistant message with text in request `body_index`, the reply's,
/// holds the reply's compaction block. A tool step's message can hold it too,
/// so the whole body holding it shows nothing.
fn expectReplyMessageKeepsCompactionBlock(gateway: *FakeGateway, body_index: usize) !void {
    const alloc = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, gateway.request_bodies.items[body_index], .{});
    defer parsed.deinit();
    var saw_reply = false;
    var reply_parts: []const std.json.Value = &.{};
    for (parsed.value.object.get("prompt").?.array.items) |message| {
        if (!std.mem.eql(u8, message.object.get("role").?.string, "assistant")) continue;
        const content = message.object.get("content").?;
        if (content == .string) {
            if (content.string.len > 0) {
                saw_reply = true;
                reply_parts = &.{};
            }
            continue;
        }
        for (content.array.items) |part| {
            if (!std.mem.eql(u8, part.object.get("type").?.string, "text")) continue;
            saw_reply = true;
            reply_parts = content.array.items;
            break;
        }
    }
    try std.testing.expect(saw_reply);
    for (reply_parts) |part| {
        if (!std.mem.eql(u8, part.object.get("type").?.string, "custom")) continue;
        const item = part.object.get("providerOptions").?.object.get("openai").?.object.get("itemId").?;
        if (std.mem.eql(u8, item.string, "cmp_keep")) return;
    }
    return error.TestExpectedCompactionBlock;
}

/// Request `body_index` sends the reply with the provider's signature on no
/// other text, and with the reply's compaction block.
fn expectReplyKeepsItsReplay(gateway: *FakeGateway, body_index: usize, signed_text: []const u8, reply: []const u8) !void {
    try expectSignedReplyText(gateway, body_index, signed_text, reply);
    try expectReplyMessageKeepsCompactionBlock(gateway, body_index);
}

/// A one-thread host's pulse, such as the browser terminal's, that reads the
/// cancel steering brings at pulse `at` after the turn's first request is
/// out. The step pulses once before each call, a provider-run one too, and
/// once at its end.
const CancelAtPulseAfterFirstRequest = struct {
    cancel_flag: *std.atomic.Value(bool),
    gateway: *const FakeGateway,
    at: usize,
    pulses: usize = 0,

    fn run(raw: *anyopaque) anyerror!void {
        const self: *CancelAtPulseAfterFirstRequest = @ptrCast(@alignCast(raw));
        if (self.gateway.request_bodies.items.len == 0) return;
        self.pulses += 1;
        if (self.pulses == self.at) self.cancel_flag.store(true, .seq_cst);
    }
};

test "a paragraph break after a tool with no row never moves the provider's signature onto other text" {
    const alloc = std.testing.allocator;
    // Two text parts with no item id, as Gemini sends them: the second is
    // signed. The provider's content has no break between them.
    const state = "[" ++ compaction_block_part ++ ",{\"type\":\"text\",\"offset\":0,\"length\":15},{\"type\":\"text\",\"offset\":15,\"length\":16,\"providerOptions\":{\"google\":{\"thoughtSignature\":\"sig_abc\"}}}]";
    const reply = "Let me compute.\n\nThe answer is 2.";
    const calls = [_]ToolCall{.{
        .id = "provider_tool_1",
        .name = "code_execution",
        .arguments_json = "{}",
        .provider_result = "{\"result\":\"2\"}",
        .provenance = .provider_executed,
    }};
    const first: FakeCompletion = .{
        .chunks = &.{"Let me compute."},
        .streamed_tool_starts = &calls,
        .streamed_provider_results = &calls,
        .chunks_after_tool_starts = &.{"The answer is 2."},
        .content = "Let me compute.The answer is 2.",
        .tool_calls = &calls,
        .finish_reason = .stop,
        .provider_state_json = state,
    };
    const follow_up: FakeCompletion = .{ .chunks = &.{"Here is the follow-up answer, 3."}, .content = "Here is the follow-up answer, 3." };

    // Steering that continues the turn sends the reply in the next request.
    {
        const completions = [_]FakeCompletion{ first, follow_up };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        const steering = [_][]const u8{"a new model?"};
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.steering_messages = &steering;
        hooks.steering_take_at = 2;
        defer hooks.deinit();
        var fixture = PromptFixture{};

        try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

        try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
        try expectReplyKeepsItsReplay(&gateway, 1, "The answer is 2.", reply);
    }

    // Steering that cancelled the turn, which only the pulse reads after the
    // step, joins after the reply and sends it in the next request.
    {
        const completions = [_]FakeCompletion{ first, follow_up };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        const steering = [_][]const u8{"a new model?"};
        hooks.immediate_steering_messages = &steering;
        hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
        // The pulse at the step's end, after the one before the provider-run call.
        var pulse: CancelAtPulseAfterFirstRequest = .{ .cancel_flag = &fixture.cancel_flag, .gateway = &gateway, .at = 2 };
        hooks.cooperative_transport_pulse = .{ .ctx = &pulse, .run = CancelAtPulseAfterFirstRequest.run };

        try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

        try std.testing.expectEqual(@as(usize, 1), hooks.immediate_steering_take_count);
        try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
        try expectBodyContains(&gateway, 1, "a new model?");
        try expectReplyKeepsItsReplay(&gateway, 1, "The answer is 2.", reply);
    }

    // A Stop hook that asks for more keeps the reply in the turn, and the
    // next request sends it.
    {
        const completions = [_]FakeCompletion{ first, follow_up };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
        defer lifecycle_runtime.deinit();
        var handler = test_support.StopTestHandler{ .alloc = alloc, .action = .{ .continue_once = "verify the answer" } };
        defer handler.deinit();
        const view = try test_support.registerStopTestHandler(&lifecycle_runtime, &handler);

        try test_support.runFakePromptWithLifecycle(&gateway, &hooks, fixture.config(), fixture.job(), test_support.testLifecycleContext(view, alloc, fixture.workspace_root));

        try std.testing.expectEqual(@as(usize, 1), handler.calls);
        try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
        try expectBodyContains(&gateway, 1, "verify the answer");
        try expectReplyKeepsItsReplay(&gateway, 1, "The answer is 2.", reply);
    }

    // The saved turn sends the reply in the next turn's request.
    {
        const completions = [_]FakeCompletion{first};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};

        try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());
        try std.testing.expectEqualStrings(reply, hooks.finish_assistant_text.?);

        const next_completions = [_]FakeCompletion{follow_up};
        var next_gateway = FakeGateway.init(alloc, &next_completions);
        defer next_gateway.deinit();
        var next_hooks = FakeAgentRuntimeDeps.init(alloc);
        defer next_hooks.deinit();
        var next_fixture = PromptFixture{};
        var next_job = next_fixture.job();
        next_job.history = hooks.history_turns.items;

        try runFakePrompt(&next_gateway, &next_hooks, next_fixture.config(), next_job);
        try expectReplyKeepsItsReplay(&next_gateway, 0, "The answer is 2.", reply);
    }
}

test "a reply after a provider-run tool keeps its provider replay when only the provider's content holds its text" {
    const alloc = std.testing.allocator;
    const state = "[{\"type\":\"text\",\"offset\":0,\"length\":16,\"providerOptions\":{\"google\":{\"thoughtSignature\":\"sig_abc\"}}}]";
    const calls = [_]ToolCall{.{
        .id = "provider_tool_1",
        .name = "exa_search",
        .arguments_json = "{}",
        .provider_result = "{\"results\":[]}",
        .provenance = .provider_executed,
    }};
    // Only line breaks stream, so the turn's text is the provider's content.
    const completions = [_]FakeCompletion{.{
        .chunks = &.{"\n"},
        .streamed_tool_starts = &calls,
        .streamed_provider_results = &calls,
        .content = "The answer is 2.",
        .tool_calls = &calls,
        .finish_reason = .stop,
        .provider_state_json = state,
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqualStrings("The answer is 2.", hooks.finish_assistant_text.?);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    const replay = hooks.history_turns.items[0].assistant.provider_replay orelse return error.TestExpectedProviderReplay;
    try std.testing.expect(std.mem.find(u8, replay.parts_json, "sig_abc") != null);
}

/// A reply the provider ended whose turn text is not its content: a tool with
/// no row that left no call put a paragraph break into the text, or cut
/// replies began the answer it ends.
const NoCallReplyCase = struct {
    name: []const u8,
    replies: []const FakeCompletion,
    /// The steering check that takes the steering, the one as the last
    /// reply ends.
    steering_take_at: usize,
    reply: []const u8,
};

test "a reply that runs no tool call never moves the provider's signature onto other text when its text is not the provider's content" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{.{ .id = "provider_tool_1", .name = "code_execution", .arguments_json = "{}", .provenance = .provider_executed }};
    const cases = [_]NoCallReplyCase{
        .{
            .name = "a tool with no row that left no call",
            .replies = &.{.{
                .chunks = &.{"Let me compute."},
                .streamed_tool_starts = &calls,
                .chunks_after_tool_starts = &.{"The answer is 2."},
                .content = "Let me compute.The answer is 2.",
                .finish_reason = .stop,
                .provider_state_json = "[" ++ compaction_block_part ++ ",{\"type\":\"text\",\"offset\":0,\"length\":15},{\"type\":\"text\",\"offset\":15,\"length\":16,\"providerOptions\":{\"google\":{\"thoughtSignature\":\"sig_abc\"}}}]",
            }},
            .steering_take_at = 2,
            .reply = "Let me compute.\n\nThe answer is 2.",
        },
        .{
            .name = "an answer that a cut reply began",
            .replies = &.{
                .{ .chunks = &.{"The first half"}, .content = "The first half", .finish_reason = .length },
                .{
                    .chunks = &.{"The answer is 2."},
                    .content = "The answer is 2.",
                    .finish_reason = .stop,
                    .provider_state_json = "[" ++ compaction_block_part ++ ",{\"type\":\"text\",\"offset\":0,\"length\":16,\"providerOptions\":{\"google\":{\"thoughtSignature\":\"sig_abc\"}}}]",
                },
            },
            .steering_take_at = 3,
            .reply = "The first halfThe answer is 2.",
        },
    };
    const follow_up: FakeCompletion = .{ .chunks = &.{"Here is the follow-up answer, 3."}, .content = "Here is the follow-up answer, 3." };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        const last = case.replies.len;

        // Steering that continues the turn sends the reply in the next request.
        {
            const completions = try std.mem.concat(alloc, FakeCompletion, &.{ case.replies, &.{follow_up} });
            defer alloc.free(completions);
            var gateway = FakeGateway.init(alloc, completions);
            defer gateway.deinit();
            const steering = [_][]const u8{"a new model?"};
            var hooks = FakeAgentRuntimeDeps.init(alloc);
            hooks.steering_messages = &steering;
            hooks.steering_take_at = case.steering_take_at;
            defer hooks.deinit();
            var fixture = PromptFixture{};

            try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

            try std.testing.expectEqual(last + 1, gateway.request_bodies.items.len);
            try expectBodyContains(&gateway, last, "a new model?");
            try expectReplyKeepsItsReplay(&gateway, last, "The answer is 2.", case.reply);
        }

        // The saved turn sends the reply in the next turn's request.
        {
            var gateway = FakeGateway.init(alloc, case.replies);
            defer gateway.deinit();
            var hooks = FakeAgentRuntimeDeps.init(alloc);
            defer hooks.deinit();
            var fixture = PromptFixture{};

            try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());
            try std.testing.expectEqualStrings(case.reply, hooks.finish_assistant_text.?);

            const next_completions = [_]FakeCompletion{follow_up};
            var next_gateway = FakeGateway.init(alloc, &next_completions);
            defer next_gateway.deinit();
            var next_hooks = FakeAgentRuntimeDeps.init(alloc);
            defer next_hooks.deinit();
            var next_fixture = PromptFixture{};
            var next_job = next_fixture.job();
            next_job.history = hooks.history_turns.items;

            try runFakePrompt(&next_gateway, &next_hooks, next_fixture.config(), next_job);
            try expectReplyKeepsItsReplay(&next_gateway, 0, "The answer is 2.", case.reply);
        }
    }
}

test "a cut reply that fx asks the model to go on from never moves the provider's signature onto other text" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{.{ .id = "provider_tool_1", .name = "code_execution", .arguments_json = "{}", .provenance = .provider_executed }};
    // The tool with no row puts a paragraph break into the streamed text,
    // which the provider's content lacks.
    const completions = [_]FakeCompletion{
        .{
            .chunks = &.{"Let me compute."},
            .streamed_tool_starts = &calls,
            .chunks_after_tool_starts = &.{"The answer is 2."},
            .content = "Let me compute.The answer is 2.",
            .finish_reason = .length,
            .provider_state_json = "[" ++ compaction_block_part ++ ",{\"type\":\"text\",\"offset\":0,\"length\":15},{\"type\":\"text\",\"offset\":15,\"length\":16,\"providerOptions\":{\"google\":{\"thoughtSignature\":\"sig_abc\"}}}]",
        },
        .{ .chunks = &.{"Here is the rest."}, .content = "Here is the rest." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectReplyKeepsItsReplay(&gateway, 1, "The answer is 2.", "Let me compute.\n\nThe answer is 2.");
}

test "steering after a cut reply that ends the turn never sends the provider's signature or calls with other text" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{.{
        .id = "provider_tool_1",
        .name = "code_execution",
        .arguments_json = "{}",
        .provider_result = "{\"result\":\"2\"}",
        .provenance = .provider_executed,
    }};
    const Case = struct { name: []const u8, replies: []const FakeCompletion, steering_take_at: usize };
    const cases = [_]Case{
        .{
            .name = "the third cut reply in a row, which ends an answer the others began",
            .replies = &.{
                .{ .chunks = &.{"One. "}, .content = "One. ", .finish_reason = .length },
                .{ .chunks = &.{"Two. "}, .content = "Two. ", .finish_reason = .length },
                .{
                    .chunks = &.{"The answer is 2."},
                    .content = "The answer is 2.",
                    .finish_reason = .length,
                    .provider_state_json = "[" ++ compaction_block_part ++ ",{\"type\":\"text\",\"offset\":0,\"length\":16,\"providerOptions\":{\"google\":{\"thoughtSignature\":\"sig_abc\"}}}]",
                },
            },
            .steering_take_at = 4,
        },
        .{
            .name = "a cut reply after a provider-run tool",
            .replies = &.{.{
                .chunks = &.{"The answer is 2."},
                .streamed_tool_starts = &calls,
                .streamed_provider_results = &calls,
                .content = "The answer is 2.",
                .tool_calls = &calls,
                .finish_reason = .length,
                .provider_state_json = "[" ++ compaction_block_part ++ ",{\"type\":\"tool-call\",\"toolCallId\":\"provider_tool_1\",\"providerOptions\":{\"google\":{\"thoughtSignature\":\"sig_call\"}}},{\"type\":\"text\",\"offset\":0,\"length\":16,\"providerOptions\":{\"google\":{\"thoughtSignature\":\"sig_abc\"}}}]",
            }},
            .steering_take_at = 2,
        },
    };
    const follow_up: FakeCompletion = .{ .chunks = &.{"Here is the follow-up answer, 3."}, .content = "Here is the follow-up answer, 3." };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        const last = case.replies.len;
        const completions = try std.mem.concat(alloc, FakeCompletion, &.{ case.replies, &.{follow_up} });
        defer alloc.free(completions);
        var gateway = FakeGateway.init(alloc, completions);
        defer gateway.deinit();
        const steering = [_][]const u8{"a new model?"};
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.steering_messages = &steering;
        hooks.steering_take_at = case.steering_take_at;
        defer hooks.deinit();
        var fixture = PromptFixture{};

        try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

        // The reply's text gains the notice that says why the turn stopped,
        // so no text part of the provider's goes with it, and no part of a
        // call the turn does not send.
        try std.testing.expectEqual(last + 1, gateway.request_bodies.items.len);
        try expectBodyContains(&gateway, last, "a new model?");
        try expectReplyMessageKeepsCompactionBlock(&gateway, last);
        try expectBodyNotContains(&gateway, last, "sig_abc");
        try expectBodyNotContains(&gateway, last, "sig_call");
    }
}

test "processQueuedPrompt ends a failed turn with an answer break after its text" {
    const alloc = std.testing.allocator;
    const failed = [_]ToolCall{toolCall("call_read_malformed", "read_file", "{\"path\":\"a\"}")};
    const malformed: FakeCompletion = .{
        .chunks = &.{"Let me read it."},
        .content = "Let me read it.",
        .tool_calls = &failed,
        .finish_reason = .provider_error,
        .finish_reason_raw = "MALFORMED_FUNCTION_CALL",
    };
    const Case = struct { name: []const u8, replies: []const FakeCompletion, step_limit: u32 };
    const cases = [_]Case{
        .{ .name = "a cut reply that ends the turn", .step_limit = 1, .replies = &.{
            .{ .chunks = &.{"The first half"}, .content = "The first half", .finish_reason = .length },
        } },
        .{ .name = "three unreadable tool calls", .step_limit = 8, .replies = &.{ malformed, malformed, malformed } },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        var gateway = FakeGateway.init(alloc, case.replies);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var config = fixture.config();
        config.agent_step_limit = case.step_limit;

        try runFakePrompt(&gateway, &hooks, config, fixture.job());

        // A later turn, such as one for a subagent's report, starts a new
        // answer only after a break that follows this turn's last text.
        const texts = hooks.assistant_sources.items.len;
        try std.testing.expect(texts > 0);
        const breaks = hooks.answer_break_at.items;
        try std.testing.expect(breaks.len > 0);
        try std.testing.expectEqual(texts, breaks[breaks.len - 1]);
    }
}

test "a provider-run search row ends when its result streams in, before the answer after it" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{.{
        .id = "provider_search_1",
        .name = "exa_search",
        .arguments_json = "{\"query\":\"fastest vector database\"}",
        .provider_result = "{\"results\":[{\"title\":\"VectorDBBench\",\"url\":\"https://example.com\"}]}",
        .provenance = .provider_executed,
    }};
    const completions = [_]FakeCompletion{.{
        .chunks = &.{"I will search.\n"},
        .streamed_tool_starts = &calls,
        .streamed_provider_results = &calls,
        .chunks_after_tool_starts = &.{"ANSWER_AFTER_SEARCH line.\n"},
        .content = "I will search.\nANSWER_AFTER_SEARCH line.\n",
        .tool_calls = &calls,
        .finish_reason = .stop,
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    // Rows after a live row stay out of terminal history, so the answer
    // after the search reaches scrollback only once the search row ends.
    // The reply's end does not end the row a second time.
    var finished: usize = 0;
    var first_finished: ?usize = null;
    var answer: ?usize = null;
    for (hooks.log.items, 0..) |entry, index| {
        if (std.mem.startsWith(u8, entry, "status:finished:")) {
            finished += 1;
            if (first_finished == null) first_finished = index;
        }
        if (answer == null and std.mem.find(u8, entry, "ANSWER_AFTER_SEARCH") != null) answer = index;
    }
    try std.testing.expectEqual(@as(usize, 1), finished);
    try std.testing.expect(first_finished.? < answer.?);
}

test "processQueuedPrompt preserves a confirmed provider tool result across recovery" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{.{
        .id = "provider_search_1",
        .name = "perplexity_search",
        .arguments_json = "{\"query\":\"zig\"}",
        .provider_result = "{\"content\":\"exact provider evidence\"}",
        .provenance = .provider_executed,
    }};
    const completions = [_]FakeCompletion{
        .{
            .tool_calls = &calls,
            .finish_reason = .provider_error,
            .provider_failure_detail = "failed after provider result",
        },
        .{ .content = "Recovered from the existing result" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var initial_job = fixture.job();
    initial_job.credential_source = .fx_login;
    initial_job.account_id = @constCast("acct_1");

    try runFakePrompt(&gateway, &hooks, config, initial_job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try expectBodyContains(&gateway, 1, "provider_search_1");
    try expectBodyContains(&gateway, 1, "exact provider evidence");
    try expectBodyContains(&gateway, 1, "confirmed tool result");
    const execution = hooks.history_turns.items[0].assistant.execution;
    try std.testing.expectEqual(@as(usize, 1), execution.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 1), execution.tool_steps[0].tool_results.len);
    try std.testing.expectEqualStrings(
        "provider_search_1",
        execution.tool_steps[0].tool_results[0].tool_call_id,
    );
    try std.testing.expectEqualStrings(
        "{\"content\":\"exact provider evidence\"}",
        execution.tool_steps[0].tool_results[0].output,
    );

    const settled_checkpoint = hooks.recovery_checkpoints.items[1];
    try std.testing.expectEqual(
        session_codec.RecoveryToolState.confirmed,
        settled_checkpoint.tool_state,
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        settled_checkpoint.execution.tool_steps.len,
    );
    try std.testing.expectEqualStrings(
        "{\"content\":\"exact provider evidence\"}",
        settled_checkpoint.execution.tool_steps[0].tool_results[0].output,
    );

    var restored_checkpoint = try settled_checkpoint.dupe(alloc);
    defer restored_checkpoint.deinit(alloc);
    const restored_completions = [_]FakeCompletion{.{
        .content = "Recovered after checkpoint reload",
    }};
    var restored_gateway = FakeGateway.init(alloc, &restored_completions);
    defer restored_gateway.deinit();
    var restored_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer restored_hooks.deinit();
    var restored_job = fixture.job();
    restored_job.credential_source = .fx_login;
    restored_job.account_id = @constCast("acct_1");
    restored_job.resumed.checkpoint = restored_checkpoint;

    try runFakePrompt(&restored_gateway, &restored_hooks, config, restored_job);

    try expectBodyContains(&restored_gateway, 0, "provider_search_1");
    try expectBodyContains(&restored_gateway, 0, "exact provider evidence");
}

test "processQueuedPrompt delivers a reply saved before its turn ended without another request" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "The saved answer" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    // The checkpoint saved after the finished reply holds it for delivery.
    const settled = hooks.recovery_checkpoints.items[hooks.recovery_checkpoints.items.len - 1];
    try std.testing.expectEqual(types.ModelRecoveryAction.delivering_response, settled.action);
    try std.testing.expectEqualStrings("The saved answer", settled.assistant_source);

    // The process died before the turn's end was stored: the restored turn
    // ends with the saved reply and asks the model nothing.
    var restored_checkpoint = try settled.dupe(alloc);
    defer restored_checkpoint.deinit(alloc);
    var restored_gateway = FakeGateway.init(alloc, &.{});
    defer restored_gateway.deinit();
    var restored_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer restored_hooks.deinit();
    var restored_job = fixture.job();
    restored_job.resumed.checkpoint = restored_checkpoint;

    try runFakePrompt(&restored_gateway, &restored_hooks, config, restored_job);

    try std.testing.expectEqual(@as(usize, 0), restored_gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), restored_hooks.history_turns.items.len);
    try std.testing.expectEqualStrings(
        "The saved answer",
        restored_hooks.history_turns.items[0].assistant.assistant,
    );
    // A host that holds none of the turn's output gets the reply as its text.
    try std.testing.expectEqual(@as(usize, 1), restored_hooks.assistant_sources.items.len);
    try std.testing.expectEqualStrings("The saved answer", restored_hooks.assistant_sources.items[0]);

    // A host that already holds it, as a durable session's stream does, gets
    // nothing again.
    var shown_gateway = FakeGateway.init(alloc, &.{});
    defer shown_gateway.deinit();
    var shown_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer shown_hooks.deinit();
    var shown_job = fixture.job();
    shown_job.resumed.checkpoint = restored_checkpoint;
    shown_job.resumed.source_presented = true;

    try runFakePrompt(&shown_gateway, &shown_hooks, config, shown_job);

    try std.testing.expectEqual(@as(usize, 0), shown_gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 0), shown_hooks.assistant_sources.items.len);
    try std.testing.expectEqualStrings(
        "The saved answer",
        shown_hooks.history_turns.items[0].assistant.assistant,
    );
}

test "processQueuedPrompt saves a reply that calls a tool for a retry, not for delivery" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_read", "read_file", "{\"path\":\"a\"}")};
    const completions = [_]FakeCompletion{
        .{ .content = "Reading it first", .tool_calls = &calls },
        .{ .content = "Read it" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    var delivering: usize = 0;
    for (hooks.recovery_checkpoints.items) |checkpoint| {
        if (checkpoint.action != .delivering_response) continue;
        delivering += 1;
        try std.testing.expectEqualStrings("Read it", checkpoint.assistant_source);
    }
    // Only the final reply, which called no tool, is saved for delivery.
    try std.testing.expectEqual(@as(usize, 1), delivering);
}

test "processQueuedPrompt asks the model again when a steer waits at a saved reply" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "The saved answer" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();

    try runFakePrompt(&gateway, &hooks, config, fixture.job());
    const settled = hooks.recovery_checkpoints.items[hooks.recovery_checkpoints.items.len - 1];
    try std.testing.expectEqual(types.ModelRecoveryAction.delivering_response, settled.action);

    // A steer accepted before the crash joins the resumed turn, which goes on
    // with a request that carries it instead of ending with the saved reply.
    var restored_checkpoint = try settled.dupe(alloc);
    defer restored_checkpoint.deinit(alloc);
    const restored_completions = [_]FakeCompletion{.{ .content = "Answer with the steer" }};
    var restored_gateway = FakeGateway.init(alloc, &restored_completions);
    defer restored_gateway.deinit();
    const steering = [_][]const u8{"change direction"};
    var restored_hooks = FakeAgentRuntimeDeps.init(alloc);
    restored_hooks.steering_messages = &steering;
    restored_hooks.steering_take_at = 1;
    defer restored_hooks.deinit();
    var restored_job = fixture.job();
    restored_job.resumed.checkpoint = restored_checkpoint;

    try runFakePrompt(&restored_gateway, &restored_hooks, config, restored_job);

    try std.testing.expectEqual(@as(usize, 1), restored_gateway.request_bodies.items.len);
    try expectBodyContains(&restored_gateway, 0, "change direction");
    try std.testing.expectEqualStrings(
        "Answer with the steer",
        restored_hooks.history_turns.items[0].assistant.assistant,
    );
}

test "processQueuedPrompt preserves the provider-executed subset of mixed failed tools" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        .{
            .id = "provider_search_mixed",
            .name = "perplexity_search",
            .arguments_json = "{\"query\":\"zig\"}",
            .provider_result = "{\"content\":\"mixed provider evidence\"}",
            .provenance = .provider_executed,
        },
        toolCall(
            "local_write_mixed",
            "write_file",
            "{\"path\":\"a.txt\",\"content\":\"x\"}",
        ),
    };
    const completions = [_]FakeCompletion{
        .{
            .tool_calls = &calls,
            .finish_reason = .provider_error,
            .provider_failure_detail = "failed after mixed tool batch",
        },
        .{ .content = "Recovered without local execution" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try expectBodyContains(&gateway, 1, "provider_search_mixed");
    try expectBodyContains(&gateway, 1, "mixed provider evidence");
    const settled_checkpoint = hooks.recovery_checkpoints.items[1];
    try std.testing.expectEqual(
        session_codec.RecoveryToolState.uncertain,
        settled_checkpoint.tool_state,
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        settled_checkpoint.execution.tool_steps.len,
    );
    try std.testing.expectEqualStrings(
        "provider_search_mixed",
        settled_checkpoint.execution.tool_steps[0].tool_results[0].tool_call_id,
    );
}

test "processQueuedPrompt keeps tools when a failed stream started a provider search beside a local call" {
    const alloc = std.testing.allocator;
    const starts = [_]ToolCall{
        toolCall("provider_search", "web_search", "{}"),
        toolCall("call_read", "read_file", "{\"path\":\"a\"}"),
    };
    const calls = [_]ToolCall{toolCall("call_read", "read_file", "{\"path\":\"a\"}")};
    const completions = [_]FakeCompletion{
        .{ .streamed_tool_starts = &starts, .tool_calls = &calls, .finish_reason = .provider_error },
        .{ .content = "Answered after the search note" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    // The provider may have run its search, but a search only reads, so the
    // resend keeps tools and says the search may have run. The saved state
    // stays uncertain, a value every version reads.
    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try expectBodyNotContains(&gateway, 1, "\"toolChoice\":{\"type\":\"none\"}");
    try expectBodyContains(&gateway, 1, "search again if you still need one");
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    // The local call never ran, and its row settles as one that did not run.
    var local_settled = false;
    for (hooks.lifecycle_events.items) |event| {
        if (event != .terminal) continue;
        if (std.mem.eql(u8, event.terminal.id.call_id, "call_read")) local_settled = true;
    }
    try std.testing.expect(local_settled);
    try std.testing.expectEqual(
        session_codec.RecoveryToolState.uncertain,
        hooks.recovery_checkpoints.items[1].tool_state,
    );
}

test "processQueuedPrompt Esc while a resend after an unexecuted tool call waits ends the turn without running it" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        toolCall("unexecuted_write", "write_file", "{\"path\":\"a.txt\",\"content\":\"x\"}"),
    };
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls, .finish_reason = .provider_error },
        .{ .content = "must not send" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();
    // Esc while the request waits to retry ends the turn.
    hooks.cancel_on_auto_retry_status = config.cancel_flag;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
    try std.testing.expectEqual(@as(usize, 1), hooks.route_recovery_statuses.items.len);
    try expectModuleStatus(&hooks, 0, .waiting, "Gateway error · retrying in ");
    try std.testing.expectEqual(@as(usize, 1), hooks.route_recovery_clear_count);
    const checkpoint = hooks.recovery_checkpoints.items[hooks.recovery_checkpoints.items.len - 1];
    try std.testing.expectEqual(session_codec.RecoveryToolState.proven_unexecuted, checkpoint.tool_state);
    // Saving the cancelled turn as interrupted ends its checkpoint, so no
    // separate clear ends the turn a second time.
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .interrupted);
    try std.testing.expectEqual(@as(usize, 0), hooks.recovery_checkpoint_clears);
}

test "processQueuedPrompt suppresses a repeated confirmed provider tool identity" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{.{
        .id = "provider_search_repeat",
        .name = "perplexity_search",
        .arguments_json = "{\"query\":\"zig\"}",
        .provider_result = "{\"content\":\"one provider result\"}",
        .provenance = .provider_executed,
    }};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls, .finish_reason = .provider_error },
        .{ .tool_calls = &calls },
        .{ .content = "Final after duplicate suppression" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    const execution = hooks.history_turns.items[0].assistant.execution;
    try std.testing.expectEqual(@as(usize, 1), execution.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 1), execution.tool_steps[0].tool_results.len);
    try std.testing.expectEqualStrings(
        "Final after duplicate suppression",
        hooks.history_turns.items[0].assistant.assistant,
    );
}

test "processQueuedPrompt rejects content filter before tool execution" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_write", "write_file", "{\"path\":\"a.txt\",\"content\":\"x\"}")};
    // The host cannot ask, so the request is sent four times; each block
    // carries the call, and none of them runs.
    const blocked: FakeCompletion = .{
        .tool_calls = &calls,
        .finish_reason = .content_filter,
    };
    const completions = [_]FakeCompletion{ blocked, blocked, blocked, blocked };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try std.testing.expectError(
        error.ModelError,
        runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job()),
    );

    try std.testing.expectEqual(@as(usize, 4), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.permission_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.finish_event_count);
    try std.testing.expectEqual(@as(usize, 0), hooks.history_turns.items.len);
    const statuses = hooks.route_recovery_statuses.items;
    try expectRouteStatus(&hooks, statuses.len - 1, .content_filter, "⚠ blocked · content_filter · content filter");
}

test "processQueuedPrompt retries replay-safe provider errors before success" {
    const alloc = std.testing.allocator;
    const final_chunks = [_][]const u8{"Recovered"};
    const completions = [_]FakeCompletion{
        .{ .finish_reason = .provider_error, .provider_failure_detail = "route failed once" },
        .{ .finish_reason = .provider_error, .provider_failure_detail = "route failed twice" },
        .{ .chunks = &final_chunks, .content = "Recovered" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), countText(&hooks, "Recovered"));
    try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
    // Provider errors wait with the module's wording, which never carries the
    // raw provider detail, and resend until one succeeds.
    try expectModuleStatus(&hooks, 0, .waiting, "Gateway error · retrying in 1s (try 2)");
    try expectAnyModuleStatus(&hooks, .waiting, "Gateway error · retrying in 2s (try 3)");
    try expectAnyModuleStatus(&hooks, .retrying, "Gateway error · retrying (try 3)");
    try expectRecovered(&hooks, 3);
}

test "processQueuedPrompt retries a gateway stream timeout as a dropped connection" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{
            .finish_reason = .provider_error,
            .provider_failure_cause = .gateway_stream_timeout,
            .provider_failure_detail = "gateway_stream_timeout: stream exceeded maximum duration",
        },
        .{
            .finish_reason = .provider_error,
            .provider_failure_cause = .gateway_stream_timeout,
            .provider_failure_detail = "gateway_stream_timeout: stream exceeded maximum duration",
        },
        .{ .content = "Recovered after timeout" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    // A gateway stream timeout is a dropped connection: it waits, resends,
    // and recovers on the first healthy response. Nothing probes liveness.
    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
    try std.testing.expectEqualStrings("Recovered after timeout", hooks.history_assistant_text.?);
    try expectModuleStatus(&hooks, 0, .waiting, "Connection lost · retrying in 1s (try 2)");
    try expectAnyModuleStatus(&hooks, .waiting, "Connection lost · retrying in 2s (try 3)");
    try expectRecovered(&hooks, 3);
}

test "processQueuedPrompt names a custom connection's missing first response and its setting while it retries" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{
            .stream_error = error.Timeout,
            .expired_wait = .{ .wait = .awaiting_head, .connection = "local", .bound_ms = 500 },
        },
        .{ .stream_error = error.ReadFailed },
        .{ .content = "Recovered after a slow start" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try std.testing.expectEqualStrings("Recovered after a slow start", hooks.history_assistant_text.?);
    // The wait and its resend name the connection, the bound, and the
    // setting to raise, in the words the failure text uses.
    const statuses = hooks.route_recovery_statuses.items;
    try std.testing.expect(statuses.len > 2);
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.waiting, statuses[0].kind);
    try std.testing.expectEqualStrings("local did not send a first response within 500 ms; raise timeouts.first_response_ms · retrying in 1s (try 2)", statuses[0].text.slice());
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.retrying, statuses[1].kind);
    try std.testing.expectEqualStrings("local did not send a first response within 500 ms; raise timeouts.first_response_ms · retrying (try 2)", statuses[1].text.slice());
    // A dropped connection after it keeps its own name.
    try expectAnyModuleStatus(&hooks, .waiting, "Connection lost · retrying in 2s (try 3)");
    try expectRecovered(&hooks, 3);
}

test "processQueuedPrompt retries post-tool provider error without synthetic recovery message" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_read", "read_file", "{\"path\":\"a\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls, .finish_reason = .tool_calls },
        .{ .finish_reason = .provider_error, .provider_failure_detail = "route failed after tool" },
        .{ .content = "Recovered after tool" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 1;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    const retry_roles = [_]types.ChatRole{ .system, .system, .user, .assistant, .tool };
    try expectGatewayPromptRoles(&gateway, 2, &retry_roles);
    try expectBodyNotContains(&gateway, 2, "network_recovery");
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqualStrings("read_file", hooks.executed_names.items[0]);
}

test "processQueuedPrompt keeps provider diagnostics out of recovery statuses" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{
            .finish_reason = .provider_error,
            .provider_failure_detail = "provider_down: AI_GATEWAY_API_KEY=abcdefghijklmnop bad\x1b[31m",
        },
        .{
            .finish_reason = .provider_error,
            .provider_failure_detail = "provider_down: AI_GATEWAY_API_KEY=abcdefghijklmnop bad\x1b[31m",
        },
        .{ .content = "Recovered" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    // The module's wording names the failure class only, so neither the
    // secret nor the escape byte can reach a published status.
    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    for (hooks.route_recovery_statuses.items) |status| {
        var buf: [types.RouteRecoveryStatus.label_max_bytes]u8 = undefined;
        const text = status.label(&buf);
        try std.testing.expect(std.mem.find(u8, text, "abcdefghijklmnop") == null);
        try std.testing.expect(std.mem.find(u8, text, "\x1b") == null);
        try std.testing.expect(std.mem.find(u8, text, "provider_down") == null);
    }
    try expectRecovered(&hooks, 3);
}

fn expect_rejected_replacement_retains_preview() !void {
    const cancel_after_replacement = true;
    const alloc = std.testing.allocator;
    const accepted = "The accepted English preview.";
    const rejected = "我会先检查锁文件和依赖清单。";
    const completions = [_]FakeCompletion{
        .{ .chunks = &.{accepted}, .stream_error_after_chunks = error.ReadFailed },
        .{
            .chunks = &.{rejected},
            .content = rejected,
            .cancel_after_chunks = cancel_after_replacement,
            .stream_error_after_chunks = if (cancel_after_replacement) null else error.ReadFailed,
        },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.prompt = @constCast("Explain the lockfile issue in English.");

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyNotContains(&gateway, 1, accepted);
    try expectBodyNotContains(&gateway, 1, rejected);
    try std.testing.expectEqual(@as(usize, 1), hooks.assistant_sources.items.len);
    try std.testing.expectEqualStrings(accepted, hooks.assistant_sources.items[0]);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    try std.testing.expectEqualStrings(accepted, hooks.history_turns.items[0].interrupted.assistant orelse "");
}

test "processQueuedPrompt cancellation retains preview during a rejected replacement" {
    try expect_rejected_replacement_retains_preview();
}

test "processQueuedPrompt cancellation during provider backoff finishes interrupted" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .finish_reason = .provider_error },
        .{ .content = "must not send" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    hooks.cancel_on_auto_retry_status = &fixture.cancel_flag;
    const config = fixture.config();

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.route_recovery_clear_count);
}

test "processQueuedPrompt cancellation during HTTP backoff finishes interrupted" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .service_unavailable },
        .{ .content = "must not send" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    hooks.cancel_on_auto_retry_status = &fixture.cancel_flag;
    const config = fixture.config();

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.route_recovery_clear_count);
    const checkpoint = hooks.recovery_checkpoints.items[hooks.recovery_checkpoints.items.len - 1];
    try std.testing.expectEqual(@as(usize, 1), checkpoint.consumed_provider_attempts);
    try std.testing.expect(!checkpoint.outstanding_reservation);
}

test "processQueuedPrompt cancellation during recovery ends the durable checkpoint with its commit" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .service_unavailable },
        .{ .content = "must not send" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    hooks.cancel_on_auto_retry_status = &fixture.cancel_flag;
    const config = fixture.config();

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    // The cancel lands during the episode's first retry wait, before any
    // recovery strategy is assigned. The turn is saved as interrupted, and
    // that commit ends its checkpoint, so the next resume cannot revive it. A
    // separate clear first would end the turn twice in a libfx journal.
    try std.testing.expect(hooks.recovery_checkpoint_calls > 0);
    try std.testing.expectEqual(@as(usize, 0), hooks.recovery_checkpoint_clears);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .interrupted);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
}

test "processQueuedPrompt cancellation still clears the durable checkpoint when saving the turn fails" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .service_unavailable },
        .{ .content = "must not send" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    hooks.history_propagation_error = error.TestHistoryPropagationFailed;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    hooks.cancel_on_auto_retry_status = &fixture.cancel_flag;
    const config = fixture.config();

    try std.testing.expectError(
        error.TestHistoryPropagationFailed,
        runFakePrompt(&gateway, &hooks, config, fixture.job()),
    );

    // No commit reached the host, so the clear is what keeps a later resume
    // from continuing the cancelled turn.
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
    try std.testing.expectEqual(@as(usize, 1), hooks.finish_event_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.recovery_checkpoint_clears);
}

test "processQueuedPrompt cancellation during network backoff clears retry status" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .stream_error = error.ReadFailed },
        .{ .content = "must not send" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    hooks.cancel_on_auto_retry_status = &fixture.cancel_flag;
    const config = fixture.config();

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.route_recovery_statuses.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.route_recovery_clear_count);
}

test "processQueuedPrompt drops provider option fast after three provider errors in a row" {
    const alloc = std.testing.allocator;
    // A bare `finish: error`, as `src/gateway/client.zig` reports it: no
    // error event explained it.
    const unexplained = unclearProviderError(.unexplained_error_finish, null);
    const completions = [_]FakeCompletion{ unexplained, unexplained, unexplained, .{ .content = "Recovered" } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    const overrides = [_]ModelCapabilityOverride{.{
        .model = "anthropic/claude-opus-4.6",
        .capabilities = model_capabilities.resolveCapabilities("anthropic/claude-opus-4.6", .{ .supports_fast_mode = true }),
    }};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.capability_overrides = &overrides;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();
    fixture.settings.fast_mode = true;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    // Fast survives the first two failures; after the third the module asks
    // for `no_fast`, and the resend goes out at standard speed.
    try std.testing.expectEqual(@as(usize, 4), gateway.request_models.items.len);
    for (0..3) |index| {
        try expectBodyContains(&gateway, index, "\"providerOptions\":{\"gateway\":{\"speed\":\"fast\",\"caching\":\"auto\"}}");
    }
    try expectRootFieldAbsent(&gateway, 0, "fast");
    try expectBodyContains(&gateway, 3, "\"providerOptions\":{\"gateway\":{\"caching\":\"auto\"}}");
    try expectAnyModuleStatus(&hooks, .retrying, "Gateway error · retrying without Fast (try 4)");
    try expectRecovered(&hooks, 4);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

const fast_body = "\"providerOptions\":{\"gateway\":{\"speed\":\"fast\",\"caching\":\"auto\"}}";
const standard_body = "\"providerOptions\":{\"gateway\":{\"caching\":\"auto\"}}";

/// Runs `completions` with Fast on for a model that supports it.
fn runFastPrompt(gateway: *FakeGateway, hooks: *FakeAgentRuntimeDeps) !void {
    const overrides = [_]ModelCapabilityOverride{.{
        .model = "anthropic/claude-opus-4.6",
        .capabilities = model_capabilities.resolveCapabilities("anthropic/claude-opus-4.6", .{ .supports_fast_mode = true }),
    }};
    hooks.capability_overrides = &overrides;
    var fixture = PromptFixture{};
    const config = fixture.config();
    fixture.settings.fast_mode = true;
    try runFakePrompt(gateway, hooks, config, fixture.job());
}

test "processQueuedPrompt recovers without Fast before an unexplained error finish can stop it" {
    const alloc = std.testing.allocator;
    const unexplained = unclearProviderError(.unexplained_error_finish, null);
    const completions = [_]FakeCompletion{ unexplained, unexplained, unexplained, .{ .content = "Recovered" } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();

    try runFastPrompt(&gateway, &hooks);

    // Three sends with Fast fail; the module drops Fast, so fx does not stop
    // the request, and the fourth send succeeds without Fast.
    try std.testing.expectEqual(@as(usize, 4), gateway.request_models.items.len);
    for (0..3) |index| try expectBodyContains(&gateway, index, fast_body);
    try expectBodyContains(&gateway, 3, standard_body);
    try expectRecovered(&hooks, 4);
}

test "processQueuedPrompt keeps retrying an unexplained error finish without Fast" {
    const alloc = std.testing.allocator;
    const unexplained = unclearProviderError(.unexplained_error_finish, null);
    const completions = [_]FakeCompletion{
        unexplained,                 unexplained, unexplained, unexplained, unexplained, unexplained,
        .{ .content = "Recovered" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();

    try runFastPrompt(&gateway, &hooks);

    // Three sends with Fast, then every later one without it.
    try std.testing.expectEqual(@as(usize, 7), gateway.request_models.items.len);
    for (0..3) |index| try expectBodyContains(&gateway, index, fast_body);
    for (3..7) |index| try expectBodyContains(&gateway, index, standard_body);
    try expectRecovered(&hooks, 7);
}

test "processQueuedPrompt drops Fast during mixed unclear failures and keeps retrying" {
    const alloc = std.testing.allocator;
    const uncoded = unclearProviderError(.uncoded_error, "provider_error: wafer route unavailable");
    const completions = [_]FakeCompletion{
        .{ .omit_finish = true },
        uncoded,
        uncoded,
        uncoded,
        uncoded,
        uncoded,
        uncoded,
        .{ .content = "Recovered" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();

    try runFastPrompt(&gateway, &hooks);

    // The missing finish is not a gateway error, so the run toward dropping
    // Fast starts with the first uncoded one: four sends with Fast, then every
    // later one without it.
    try std.testing.expectEqual(@as(usize, 8), gateway.request_models.items.len);
    for (0..4) |index| try expectBodyContains(&gateway, index, fast_body);
    for (4..8) |index| try expectBodyContains(&gateway, index, standard_body);
    try expectRecovered(&hooks, 8);
}

test "processQueuedPrompt preserves fast mode after a streamed rate limit" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .finish_reason = .provider_error, .provider_failure_cause = .rate_limited, .provider_failure_detail = "rate_limit_exceeded: retry later" },
        .{ .content = "Recovered" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    const overrides = [_]ModelCapabilityOverride{.{
        .model = "fixture/model",
        .capabilities = model_capabilities.resolveCapabilities("fixture/model", .{ .supports_fast_mode = true }),
    }};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.capability_overrides = &overrides;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("fixture/model");
    const config = fixture.config();
    job.agent_settings.fast_mode = true;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    for (0..2) |index| try expectBodyContains(&gateway, index, "\"speed\":\"fast\"");
    try expectModuleStatus(&hooks, 0, .waiting, "Rate limited · retrying in ");
}

test "processQueuedPrompt keeps provider option fast after one HTTP failure" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .service_unavailable },
        .{ .content = "Recovered" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    const overrides = [_]ModelCapabilityOverride{.{
        .model = "anthropic/claude-opus-4.6",
        .capabilities = model_capabilities.resolveCapabilities("anthropic/claude-opus-4.6", .{ .supports_fast_mode = true }),
    }};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.capability_overrides = &overrides;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();
    fixture.settings.fast_mode = true;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    // One 503 is not a reason to give up Fast.
    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    for (0..2) |index| {
        try expectBodyContains(&gateway, index, "\"providerOptions\":{\"gateway\":{\"speed\":\"fast\",\"caching\":\"auto\"}}");
    }
    try expectModuleStatus(&hooks, 0, .waiting, "Gateway error · retrying in ");
    try expectRecovered(&hooks, 2);
}

test "processQueuedPrompt retries directly selected intrinsic fast model without rewriting its ID" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .finish_reason = .provider_error },
        .{ .content = "Recovered" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2-fast");

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqualStrings("zai/glm-5.2-fast", gateway.request_models.items[0]);
    try std.testing.expectEqualStrings("zai/glm-5.2-fast", gateway.request_models.items[1]);
}

test "processQueuedPrompt HTTP retry preserves directly selected intrinsic fast model ID" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .service_unavailable },
        .{ .content = "Recovered" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2-fast");

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqualStrings("zai/glm-5.2-fast", gateway.request_models.items[0]);
    try std.testing.expectEqualStrings("zai/glm-5.2-fast", gateway.request_models.items[1]);
}

test "processQueuedPrompt retries replay-safe ReadFailed before success" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "read-failed-retry-trace.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "gateway");

    const final_chunks = [_][]const u8{"Recovered"};
    const completions = [_]FakeCompletion{
        .{ .stream_error = error.ReadFailed },
        .{ .chunks = &final_chunks, .content = "Recovered" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());
    debug_trace.shutdown();

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), countText(&hooks, "Recovered"));
    try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
    // The wait shows the module's countdown, the resend its retrying line,
    // and the first output clears it.
    try std.testing.expectEqual(@as(usize, 3), hooks.route_recovery_statuses.items.len);
    try expectModuleStatus(&hooks, 0, .waiting, "Connection lost · retrying in 1s (try 2)");
    try expectModuleStatus(&hooks, 1, .retrying, "Connection lost · retrying (try 2)");
    try expectRecovered(&hooks, 2);
    try std.testing.expectEqual(@as(usize, 1), hooks.route_recovery_clear_count);

    const trace = try readTraceFile(alloc, trace_path, 65536);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "event=stream_error") != null);
    try std.testing.expect(std.mem.find(u8, trace, "err=ReadFailed") != null);
    try std.testing.expect(std.mem.find(u8, trace, " attempt=1 ") != null);
    try std.testing.expect(std.mem.find(u8, trace, "replay_safe=true") != null);
    try std.testing.expect(std.mem.find(u8, trace, "retry=true") != null);
}

test "processQueuedPrompt counts and retries a definitely unsent native setup failure" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .pre_send_error = error.TlsInitializationFailed },
        .{ .content = "Recovered after setup" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    // Reserve and settle for each attempt, then the reply the turn ends with.
    try std.testing.expectEqual(@as(usize, 5), hooks.recovery_checkpoints.items.len);
    try std.testing.expectEqual(
        @as(usize, 1),
        hooks.recovery_checkpoints.items[1].consumed_provider_attempts,
    );
    try std.testing.expect(!hooks.recovery_checkpoints.items[1].outstanding_reservation);
    // The last checkpoint saves the finished reply.
    const final = hooks.recovery_checkpoints.items[hooks.recovery_checkpoints.items.len - 1];
    try std.testing.expectEqual(types.ModelRecoveryAction.delivering_response, final.action);
    try expectModuleStatus(&hooks, 0, .waiting, "Connection lost · retrying in ");
    try expectModuleStatus(&hooks, 1, .retrying, "Connection lost · retrying (try 2)");
    try expectRecovered(&hooks, 2);
}

test "processQueuedPrompt routes native network failure classes through one heartbeat" {
    const alloc = std.testing.allocator;
    const Stage = enum { before_send, after_send };
    // A path that is down (DNS, refused) or a wake from sleep is `offline`;
    // a connection that broke is `dropped`.
    const Case = struct {
        err: anyerror,
        stage: Stage,
        waiting: []const u8 = "Connection lost · retrying in 1s (try 2)",
        retrying: []const u8 = "Connection lost · retrying (try 2)",
    };
    const offline: Case = .{ .err = error.UnknownHostName, .stage = .before_send, .waiting = "Offline · retrying in 1s (try 2)", .retrying = "Offline · retrying (try 2)" };
    const cases = [_]Case{
        .{ .err = error.TlsInitializationFailed, .stage = .before_send },
        offline,
        .{ .err = error.ConnectionRefused, .stage = .before_send, .waiting = offline.waiting, .retrying = offline.retrying },
        .{ .err = error.WriteFailed, .stage = .after_send },
        .{ .err = error.ReadFailed, .stage = .after_send },
        .{ .err = error.ConnectionResetByPeer, .stage = .after_send },
        // A stream the transport watchdog stopped for silence.
        .{ .err = error.StreamStalled, .stage = .after_send },
    };

    for (cases) |case| {
        var completions = [_]FakeCompletion{
            .{},
            .{ .content = "Recovered" },
        };
        switch (case.stage) {
            .before_send => completions[0].pre_send_error = case.err,
            .after_send => completions[0].stream_error = case.err,
        }

        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        const config = fixture.config();

        try runFakePrompt(&gateway, &hooks, config, fixture.job());

        try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
        try std.testing.expectEqual(@as(usize, 3), hooks.route_recovery_statuses.items.len);
        try expectModuleStatus(&hooks, 0, .waiting, case.waiting);
        try std.testing.expectEqual(@as(usize, 1), hooks.route_recovery_statuses.items[0].attempt);
        try expectModuleStatus(&hooks, 1, .retrying, case.retrying);
        try std.testing.expectEqual(@as(usize, 2), hooks.route_recovery_statuses.items[1].attempt);
        try expectRecovered(&hooks, 2);
    }
}

test "processQueuedPrompt ends an invalid request error event after one request" {
    // `src/gateway/client.zig` "consumeSseStream marks an invalid request
    // error event non-retryable" classifies the event this completion carries.
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .finish_reason = .provider_error, .provider_failure_cause = .non_retryable, .provider_failure_detail = "invalid_request_error: bad input" },
        .{ .content = "must not be requested" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try std.testing.expectError(error.ModelError, runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job()));
    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.route_recovery_statuses.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.system_notices.items.len);
    try std.testing.expect(std.mem.find(u8, hooks.system_notices.items[0], "invalid_request_error: bad input") != null);
}

test "a turn that a provider error ended reports the provider's words at its end, for a subagent's parent" {
    const alloc = std.testing.allocator;
    const refusal = "cyber_policy: This content was flagged for possible cybersecurity risk.";
    // A policy refusal and an invalid request in a stream with status 200,
    // and the same refusal as an HTTP 400, each ending the turn at once.
    const cases = [_][]const FakeCompletion{
        &.{.{ .finish_reason = .provider_error, .provider_failure_cause = .non_retryable, .provider_failure_detail = refusal }},
        &.{.{ .finish_reason = .provider_error, .provider_failure_cause = .non_retryable, .provider_failure_detail = "invalid_request_error: bad input" }},
        &.{.{ .status = .bad_request, .err_body = "{\"error\":{\"code\":\"invalid_prompt\",\"message\":\"Invalid prompt: flagged as potentially violating our usage policy.\"}}" }},
    };
    const expected = [_][]const u8{ refusal, "invalid_request_error: bad input", "invalid_prompt" };
    for (cases, expected) |completions, words| {
        var gateway = FakeGateway.init(alloc, completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job()) catch |err| switch (err) {
            error.ModelError => {},
            else => return err,
        };
        try std.testing.expectEqual(@as(?types.TurnPresentationOutcome, .failed), hooks.finalized_outcome);
        const failure = hooks.finalized_failure orelse return error.TestUnexpectedResult;
        try std.testing.expect(std.mem.find(u8, failure.view(), words) != null);
    }
}

test "a turn that answered reports no failure at its end" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "done" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());
    try std.testing.expectEqual(@as(?types.ModelFailureDiagnostic, null), hooks.finalized_failure);
}

test "a provider's refusal ends the turn on its whole message, naming the model it refused" {
    const alloc = std.testing.allocator;
    // OpenAI's own refusal text, longer than a status line's diagnostic.
    const refusal = "cyber_policy: This content was flagged for possible cybersecurity risk. If this seems wrong, try rephrasing your request. If you're doing authorized security work that requires more cyber permissive safeguards, apply for Daybreak access via https://platform.openai.com/settings/organization/status-and-access before retrying.";
    const completions = [_]FakeCompletion{
        .{ .finish_reason = .provider_error, .provider_failure_cause = .non_retryable, .provider_failure_detail = refusal },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try std.testing.expectError(error.ModelError, runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job()));
    try std.testing.expectEqual(@as(usize, 1), hooks.system_notices.items.len);
    const expected = try std.mem.concat(alloc, u8, &.{ "The provider refused the request to ", gateway.request_models.items[0], ".\n└ ", refusal });
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, hooks.system_notices.items[0]);
    // The host adds no closing line that only repeats it.
    try std.testing.expect(hooks.turn_failure_told);
}

test "processQueuedPrompt retries a server error event" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .finish_reason = .provider_error, .provider_failure_detail = "server_error: temporarily unavailable" },
        .{ .content = "Recovered" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());
    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try expectModuleStatus(&hooks, 0, .waiting, "Gateway error · retrying in ");
    try expectRecovered(&hooks, 2);
}

test "processQueuedPrompt keeps retrying a TLS setup failure until it connects" {
    const alloc = std.testing.allocator;
    const tls: FakeCompletion = .{ .pre_send_error = error.TlsInitializationFailed };
    const completions = [_]FakeCompletion{ tls, tls, tls, tls, tls, .{ .content = "Recovered" } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    // Five sends end the same unclear way; only Esc would stop the request.
    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());
    try std.testing.expectEqual(@as(usize, 6), gateway.request_models.items.len);
    try expectRecovered(&hooks, 6);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt keeps retrying a stream that ends without a finish" {
    const alloc = std.testing.allocator;
    const no_finish: FakeCompletion = .{ .omit_finish = true };
    const completions = [_]FakeCompletion{ no_finish, no_finish, no_finish, no_finish, no_finish, .{ .content = "Recovered" } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    // Five sends end the same unclear way; only Esc would stop the request.
    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());
    try std.testing.expectEqual(@as(usize, 6), gateway.request_models.items.len);
    try expectRecovered(&hooks, 6);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

/// A provider error the gateway could not classify, as `src/gateway/client.zig`
/// "consumeSseStream marks a provider error with neither a code nor a status
/// unclear" reports it.
fn unclearProviderError(cause: types.ProviderFailureCause, detail: ?[]const u8) FakeCompletion {
    return .{ .finish_reason = .provider_error, .provider_failure_cause = cause, .provider_failure_detail = detail };
}

test "processQueuedPrompt keeps retrying an error event without a code" {
    const alloc = std.testing.allocator;
    const uncoded = unclearProviderError(.uncoded_error, "provider_error: wafer route unavailable");
    const completions = [_]FakeCompletion{ uncoded, uncoded, uncoded, uncoded, uncoded, .{ .content = "Recovered" } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    // Five sends end the same unclear way; only Esc would stop the request.
    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());
    try std.testing.expectEqual(@as(usize, 6), gateway.request_models.items.len);
    try expectModuleStatus(&hooks, 0, .waiting, "Gateway error · retrying in ");
    try expectRecovered(&hooks, 6);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt keeps retrying an error finish no event explained" {
    const alloc = std.testing.allocator;
    const unexplained = unclearProviderError(.unexplained_error_finish, null);
    const completions = [_]FakeCompletion{ unexplained, unexplained, unexplained, unexplained, unexplained, .{ .content = "Recovered" } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    // Five sends end the same unclear way; only Esc would stop the request.
    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());
    try std.testing.expectEqual(@as(usize, 6), gateway.request_models.items.len);
    try expectRecovered(&hooks, 6);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt keeps retrying a provider error that carries a transient code" {
    const alloc = std.testing.allocator;
    const coded: FakeCompletion = .{ .finish_reason = .provider_error, .provider_failure_detail = "server_error: temporarily unavailable" };
    const completions = [_]FakeCompletion{ coded, coded, coded, coded, .{ .content = "Recovered" } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());
    try std.testing.expectEqual(@as(usize, 5), gateway.request_models.items.len);
    try expectRecovered(&hooks, 5);
}

test "processQueuedPrompt ends a classified code without a finish through its notice" {
    // `src/gateway/client.zig` "consumeSseStream lets a classified code decide
    // a stream without a finish": the code wins over the missing finish, so
    // the stream arrives as this provider error. Its notice path keeps the
    // partial answer as a failed turn; the missing-finish path would not.
    const alloc = std.testing.allocator;
    const chunks = [_][]const u8{"partial answer"};
    const completions = [_]FakeCompletion{
        .{ .chunks = &chunks, .content = "partial answer", .finish_reason = .provider_error, .provider_failure_cause = .non_retryable, .provider_failure_detail = "invalid_request_error: bad input" },
        .{ .content = "must not be requested" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try std.testing.expectError(error.ModelError, runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job()));
    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.route_recovery_statuses.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.system_notices.items.len);
    try std.testing.expect(std.mem.find(u8, hooks.system_notices.items[0], "invalid_request_error: bad input") != null);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    const interrupted = hooks.history_turns.items[0].interrupted;
    try std.testing.expectEqualStrings("partial answer", interrupted.assistant.?);
    try std.testing.expectEqual(@as(?types.InterruptedTerminalReason, .failed), interrupted.terminal_reason);
}

test "processQueuedPrompt keeps retrying unclear failures of different classes" {
    const alloc = std.testing.allocator;
    const uncoded = unclearProviderError(.uncoded_error, "provider_error: wafer route unavailable");
    const completions = [_]FakeCompletion{
        .{ .pre_send_error = error.TlsInitializationFailed },
        .{ .omit_finish = true },
        uncoded,
        .{ .pre_send_error = error.TlsInitializationFailed },
        .{ .omit_finish = true },
        uncoded,
        .{ .content = "Recovered" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());
    try std.testing.expectEqual(@as(usize, 7), gateway.request_models.items.len);
    try expectRecovered(&hooks, 7);
}

test "processQueuedPrompt reports failed when an HTTP error ends a request that showed a status" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .service_unavailable, .retry_after_seconds = 0 },
        .{ .status = .bad_request, .err_body = "{\"error\":{\"message\":\"bad request body\"}}" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());
    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    // The retrying status never outlives the request: hosts that report a
    // result get `failed`, and the TUI clears its status line on it.
    const statuses = hooks.route_recovery_statuses.items;
    try expectModuleStatus(&hooks, 0, .waiting, "Gateway error · retrying in ");
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.failed, statuses[statuses.len - 1].kind);
    try std.testing.expectEqual(@as(usize, 2), statuses[statuses.len - 1].attempt);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt ends the turn on an HTTP 429 that names a used-up quota" {
    const alloc = std.testing.allocator;
    const quota_body = "{\"error\":{\"message\":\"You exceeded your current quota\",\"type\":\"insufficient_quota\",\"code\":\"insufficient_quota\"}}";
    const completions = [_]FakeCompletion{
        .{ .status = .too_many_requests, .retry_after_seconds = 0, .err_body = quota_body },
        .{ .content = "must not be requested" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());
    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqual(std.http.Status.too_many_requests, hooks.http_status.?);
    try std.testing.expect(std.mem.find(u8, hooks.http_detail.?, "insufficient_quota") != null);
    try std.testing.expectEqual(@as(usize, 0), hooks.route_recovery_statuses.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt still waits out an HTTP 429 rate limit" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .too_many_requests, .retry_after_seconds = 0, .err_body = "{\"error\":{\"code\":\"rate_limit_exceeded\",\"message\":\"slow down\"}}" },
        .{ .content = "Recovered" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());
    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expect(hooks.http_status == null);
    try expectRecovered(&hooks, 2);
}

test "processQueuedPrompt a network failure after server errors waits as a dropped connection" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .service_unavailable, .retry_after_seconds = 0 },
        .{ .status = .service_unavailable, .retry_after_seconds = 0 },
        .{ .status = .service_unavailable, .retry_after_seconds = 0 },
        .{ .status = .service_unavailable, .retry_after_seconds = 0 },
        .{ .status = .service_unavailable, .retry_after_seconds = 0 },
        .{ .stream_error = error.ReadFailed },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    hooks.cancel_on_auto_retry_status = &fixture.cancel_flag;
    hooks.cancel_on_auto_retry_attempt = 6;

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    // A zero Retry-After carries no information, so the server errors back
    // off. The network failure that follows is named for what it is.
    try std.testing.expectEqual(@as(usize, 6), gateway.request_models.items.len);
    try expectAnyModuleStatus(&hooks, .waiting, "Gateway error · retrying in 2s (try 3)");
    const network_status = hooks.route_recovery_statuses.items[hooks.route_recovery_statuses.items.len - 1];
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.waiting, network_status.kind);
    try std.testing.expect(std.mem.startsWith(u8, network_status.text.slice(), "Connection lost · retrying in "));
    try std.testing.expectEqual(@as(usize, 6), network_status.attempt);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
}

test "processQueuedPrompt does not retry opaque JS host stream failures" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .stream_error = error.JsHostStreamFailed }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try std.testing.expectError(
        error.JsHostStreamFailed,
        runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job()),
    );

    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.route_recovery_statuses.items.len);
}

test "processQueuedPrompt reserves and settles durable attempts before history commit cleanup" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "Done" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 3), hooks.recovery_checkpoints.items.len);
    const reserved = hooks.recovery_checkpoints.items[0];
    try std.testing.expect(reserved.outstanding_reservation);
    try std.testing.expectEqual(@as(usize, 0), reserved.consumed_provider_attempts);
    const settled = hooks.recovery_checkpoints.items[1];
    try std.testing.expect(!settled.outstanding_reservation);
    try std.testing.expectEqual(@as(usize, 1), settled.consumed_provider_attempts);
    // Before the turn ends with its reply, the reply is saved for delivery,
    // with the attempts the settled checkpoint counted.
    const final = hooks.recovery_checkpoints.items[2];
    try std.testing.expectEqual(types.ModelRecoveryAction.delivering_response, final.action);
    try std.testing.expectEqualStrings("Done", final.assistant_source);
    try std.testing.expect(!final.outstanding_reservation);
    try std.testing.expectEqual(@as(usize, 1), final.consumed_provider_attempts);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_propagation_count);
}

test "processQueuedPrompt does not consume cancellation before provider admission" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "must not send" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    hooks.cancel_on_recovery_reservation = &fixture.cancel_flag;

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 0), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 2), hooks.recovery_checkpoints.items.len);
    const reserved = hooks.recovery_checkpoints.items[0];
    try std.testing.expect(reserved.outstanding_reservation);
    try std.testing.expectEqual(@as(usize, 0), reserved.consumed_provider_attempts);
    const settled = hooks.recovery_checkpoints.items[1];
    try std.testing.expect(!settled.outstanding_reservation);
    try std.testing.expectEqual(@as(usize, 0), settled.consumed_provider_attempts);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
}

test "processQueuedPrompt carries one durable budget across transport recovery" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .stream_error = error.ReadFailed },
        .{ .content = "Recovered" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 5), hooks.recovery_checkpoints.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.recovery_checkpoints.items[0].consumed_provider_attempts);
    try std.testing.expect(hooks.recovery_checkpoints.items[0].outstanding_reservation);
    try std.testing.expectEqual(@as(usize, 1), hooks.recovery_checkpoints.items[1].consumed_provider_attempts);
    try std.testing.expect(!hooks.recovery_checkpoints.items[1].outstanding_reservation);
    try std.testing.expectEqual(@as(usize, 1), hooks.recovery_checkpoints.items[2].consumed_provider_attempts);
    try std.testing.expect(hooks.recovery_checkpoints.items[2].outstanding_reservation);
    try std.testing.expectEqual(@as(usize, 2), hooks.recovery_checkpoints.items[3].consumed_provider_attempts);
    try std.testing.expectEqual(@as(usize, 2), hooks.recovery_checkpoints.items[4].consumed_provider_attempts);
    try std.testing.expectEqual(types.ModelRecoveryAction.delivering_response, hooks.recovery_checkpoints.items[4].action);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_propagation_count);
}

test "processQueuedPrompt retains interrupted source in the next reservation" {
    const alloc = std.testing.allocator;
    const chunks = [_][]const u8{"retained interrupted preview"};
    const completions = [_]FakeCompletion{
        .{ .chunks = &chunks, .stream_error_after_chunks = error.ReadFailed },
        .{ .content = "Recovered" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 5), hooks.recovery_checkpoints.items.len);
    const settled = hooks.recovery_checkpoints.items[1];
    const reserved = hooks.recovery_checkpoints.items[2];
    try std.testing.expectEqualStrings("retained interrupted preview", settled.assistant_source);
    try std.testing.expectEqualStrings("retained interrupted preview", reserved.assistant_source);
    try std.testing.expect(reserved.outstanding_reservation);
    try std.testing.expectEqual(@as(usize, 1), reserved.consumed_provider_attempts);
    try expectBodyNotContains(&gateway, 1, "retained interrupted preview");
    try std.testing.expectEqualStrings("Recovered", hooks.history_turns.items[0].assistant.assistant);
}

test "processQueuedPrompt preserves the fallback route until selection changes and counts attempts afresh" {
    const alloc = std.testing.allocator;
    var fixture = PromptFixture{};
    const checkpoint = session_codec.RecoveryCheckpoint{
        .turn_id = 44,
        .user = .{ .text = @constCast("user prompt") },
        .assistant_source = @constCast("partial"),
        .cause = .provider_unavailable,
        .action = .paused,
        .authority = .{
            .provider = .gateway,
            .model = @constCast("zai/glm-5.2"),
            .credential_source = .fx_login,
            .credential_identity = @import("../../../auth/credential_authority.zig").derive(
                .fx_login,
                "acct_1",
            ),
        },
        .requested_fast_mode = true,
        .fast_mode = false,
        .max_provider_attempts = 10,
        .consumed_provider_attempts = 3,
    };

    {
        const completions = [_]FakeCompletion{.{ .content = "partial recovered" }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.enable_recovery_checkpoint = true;
        defer hooks.deinit();
        const config = fixture.config();
        var job = fixture.job();
        job.agent_settings.fast_mode = true;
        job.model = @constCast("zai/glm-5.2");
        job.credential_source = .fx_login;
        job.account_id = @constCast("acct_1");
        job.resumed.checkpoint = checkpoint;

        try runFakePrompt(&gateway, &hooks, config, job);

        try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[0]);
        // Attempts have no budget to restore: the resumed request counts from
        // its first send, under a bound that keeps the checkpoint valid.
        const reserved = hooks.recovery_checkpoints.items[0];
        try std.testing.expect(reserved.max_provider_attempts > std.math.maxInt(u16));
        try std.testing.expectEqual(@as(usize, 0), reserved.consumed_provider_attempts);
        try std.testing.expectEqualStrings("partial", reserved.assistant_source);
        try std.testing.expect(reserved.requested_fast_mode);
        try std.testing.expect(!reserved.fast_mode);
    }

    {
        const completions = [_]FakeCompletion{.{ .content = "partial recovered" }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.enable_recovery_checkpoint = true;
        defer hooks.deinit();
        const config = fixture.config();
        var job = fixture.job();
        job.agent_settings.fast_mode = false;
        job.model = @constCast("zai/glm-5.2");
        job.credential_source = .fx_login;
        job.account_id = @constCast("acct_1");
        job.resumed.checkpoint = checkpoint;

        try runFakePrompt(&gateway, &hooks, config, job);

        const reserved = hooks.recovery_checkpoints.items[0];
        try std.testing.expect(reserved.max_provider_attempts > std.math.maxInt(u16));
        try std.testing.expectEqual(@as(usize, 0), reserved.consumed_provider_attempts);
        try std.testing.expect(!reserved.requested_fast_mode);
        try std.testing.expect(!reserved.fast_mode);
    }
}

test "processQueuedPrompt fails closed without stable credential authority" {
    const alloc = std.testing.allocator;
    var fixture = PromptFixture{};
    const checkpoint = session_codec.RecoveryCheckpoint{
        .turn_id = 45,
        .user = .{ .text = @constCast("user prompt") },
        .assistant_source = @constCast("partial response"),
        .cause = .connectivity_lost,
        .action = .waiting_for_connectivity,
        .authority = .{
            .provider = .gateway,
            .model = @constCast("zai/glm-5.2"),
            .credential_source = .ai_gateway_api_key,
        },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 10,
        .consumed_provider_attempts = 3,
    };
    const completions = [_]FakeCompletion{.{ .content = "continued response" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.resumed.checkpoint = checkpoint;

    try std.testing.expectError(
        error.RecoveryCredentialAuthorityChanged,
        runFakePrompt(&gateway, &hooks, fixture.config(), job),
    );
    try std.testing.expectEqual(@as(usize, 0), gateway.request_models.items.len);
}

test "processQueuedPrompt counts only failed provider attempts across tool followups" {
    const alloc = std.testing.allocator;
    const first_calls = [_]ToolCall{
        toolCall("call_first", "read_file", "{\"path\":\"first.txt\"}"),
    };
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &first_calls },
        .{ .status = .bad_gateway, .err_body = "gateway unavailable" },
        .{ .status = .bad_gateway, .err_body = "gateway unavailable" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();
    // Esc while the request waits to retry ends the turn.
    hooks.cancel_on_auto_retry_status = config.cancel_flag;
    hooks.cancel_on_auto_retry_attempt = 2;
    var initial_job = fixture.job();
    initial_job.credential_source = .fx_login;
    initial_job.account_id = @constCast("acct_1");

    try runFakePrompt(&gateway, &hooks, config, initial_job);

    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
    // The tool step's request started its own count: two failed sends.
    const checkpoint = hooks.recovery_checkpoints.items[hooks.recovery_checkpoints.items.len - 1];
    try std.testing.expectEqual(@as(usize, 2), checkpoint.consumed_provider_attempts);
    try std.testing.expect(!checkpoint.outstanding_reservation);
    try std.testing.expectEqual(@as(usize, 1), checkpoint.execution.tool_steps.len);
    try std.testing.expectEqual(types.ModelRecoveryCause.provider_unavailable, checkpoint.cause);
    const last = hooks.route_recovery_statuses.items[hooks.route_recovery_statuses.items.len - 1];
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.waiting, last.kind);
    try std.testing.expect(std.mem.startsWith(u8, last.text.slice(), "Gateway error · retrying in "));
    try std.testing.expectEqual(@as(usize, 2), last.attempt);

    // Continue is a new user action: the Esc that ended the first run is spent.
    fixture.cancel_flag.store(false, .monotonic);
    var continued_checkpoint = try checkpoint.dupe(alloc);
    defer continued_checkpoint.deinit(alloc);
    const continued_completions = [_]FakeCompletion{.{ .content = "Finished after Continue" }};
    var continued_gateway = FakeGateway.init(alloc, &continued_completions);
    defer continued_gateway.deinit();
    var continued_hooks = FakeAgentRuntimeDeps.init(alloc);
    continued_hooks.enable_recovery_checkpoint = true;
    defer continued_hooks.deinit();
    var continued_job = fixture.job();
    continued_job.credential_source = .fx_login;
    continued_job.account_id = @constCast("acct_1");
    continued_job.resumed.checkpoint = continued_checkpoint;
    const continued_config = fixture.config();

    try runFakePrompt(&continued_gateway, &continued_hooks, continued_config, continued_job);

    try std.testing.expectEqual(@as(usize, 1), continued_gateway.request_models.items.len);
    try expectBodyContains(&continued_gateway, 0, "call_first");
    try expectBodyNotContains(&continued_gateway, 0, "Re-run the response for the same user request.");
    try std.testing.expectEqualStrings("Finished after Continue", continued_hooks.history_assistant_text.?);
}

test "processQueuedPrompt explicit checkpoint continuation starts a fresh attempt count" {
    const alloc = std.testing.allocator;
    const partial_chunks = [_][]const u8{"partial"};
    const interrupted = [_]FakeCompletion{.{
        .chunks = &partial_chunks,
        .stream_error_after_chunks = error.ReadFailed,
    }};
    var first_gateway = FakeGateway.init(alloc, &interrupted);
    defer first_gateway.deinit();
    var first_hooks = FakeAgentRuntimeDeps.init(alloc);
    first_hooks.enable_recovery_checkpoint = true;
    defer first_hooks.deinit();
    var fixture = PromptFixture{};
    const first_config = fixture.config();
    // Esc while the request waits to retry ends the turn.
    first_hooks.cancel_on_auto_retry_status = first_config.cancel_flag;
    var first_job = fixture.job();
    first_job.credential_source = .fx_login;
    first_job.account_id = @constCast("acct_1");

    try runFakePrompt(&first_gateway, &first_hooks, first_config, first_job);
    // Continue is a new user action: the Esc that ended the first run is spent.
    fixture.cancel_flag.store(false, .monotonic);
    const saved = first_hooks.recovery_checkpoints.items[first_hooks.recovery_checkpoints.items.len - 1];
    var checkpoint = try saved.dupe(alloc);
    defer checkpoint.deinit(alloc);

    const recovered_chunks = [_][]const u8{"partial response finished"};
    const recovered = [_]FakeCompletion{.{
        .chunks = &recovered_chunks,
        .content = "partial response finished",
    }};
    var second_gateway = FakeGateway.init(alloc, &recovered);
    defer second_gateway.deinit();
    var second_hooks = FakeAgentRuntimeDeps.init(alloc);
    second_hooks.enable_recovery_checkpoint = true;
    defer second_hooks.deinit();
    var continued_job = fixture.job();
    continued_job.credential_source = .fx_login;
    continued_job.account_id = @constCast("acct_1");
    continued_job.resumed.checkpoint = checkpoint;
    const continued_config = fixture.config();

    try runFakePrompt(&second_gateway, &second_hooks, continued_config, continued_job);

    try std.testing.expectEqual(@as(usize, 1), second_gateway.request_models.items.len);
    // The broken-off answer resends the same request, with no word that it
    // was interrupted.
    try expectGatewayPromptTailText(&second_gateway, 0, .user, "user prompt");
    try expectBodyNotContains(&second_gateway, 0, "previous response was interrupted");
    try expectGatewayPromptTextCount(&second_gateway, 0, "partial", 0);
    try std.testing.expectEqualStrings("partial response finished", second_hooks.history_assistant_text.?);
    try std.testing.expectEqual(@as(usize, 1), second_hooks.history_propagation_count);
}

test "processQueuedPrompt resumed reply retries a size rejection with fewer images" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};
    const native_images = model_capabilities.Capabilities{
        .image_input_support = .native,
        .context_window = 1_000_000,
    };

    // The first run streams part of a reply, then loses the connection, and
    // Esc during the wait for the next try ends it, so its checkpoint holds
    // the image and the partial reply.
    const partial_chunks = [_][]const u8{"partial"};
    const interrupted = [_]FakeCompletion{.{
        .chunks = &partial_chunks,
        .stream_error_after_chunks = error.ReadFailed,
    }};
    var first_gateway = FakeGateway.init(alloc, &interrupted);
    defer first_gateway.deinit();
    var first_hooks = FakeAgentRuntimeDeps.init(alloc);
    first_hooks.enable_recovery_checkpoint = true;
    first_hooks.default_model_capabilities = native_images;
    defer first_hooks.deinit();
    var fixture = PromptFixture{};
    const first_config = fixture.config();
    first_hooks.cancel_on_auto_retry_status = first_config.cancel_flag;
    var first_job = fixture.job();
    first_job.credential_source = .fx_login;
    first_job.account_id = @constCast("acct_1");
    first_job.prompt = @constCast("Describe the attached image.");
    first_job.images = &images;
    first_job.authorized_image_catalog = &images;

    try runFakePrompt(&first_gateway, &first_hooks, first_config, first_job);
    try expectBodyContains(&first_gateway, 0, "\"type\":\"file\"");
    const saved = first_hooks.recovery_checkpoints.items[first_hooks.recovery_checkpoints.items.len - 1];
    try std.testing.expectEqual(@as(usize, 1), saved.user.images.len);
    try std.testing.expect(saved.assistant_source.len > 0);
    var checkpoint = try saved.dupe(alloc);
    defer checkpoint.deinit(alloc);
    fixture.cancel_flag.store(false, .seq_cst);

    // Resumed, the restarted reply is refused for its size before any output;
    // the turn sends it again without the image instead of failing.
    const resumed = [_]FakeCompletion{
        .{ .status = .payload_too_large, .err_body = "request entity too large" },
        .{ .content = "finished without the image" },
    };
    var second_gateway = FakeGateway.init(alloc, &resumed);
    defer second_gateway.deinit();
    var second_hooks = FakeAgentRuntimeDeps.init(alloc);
    second_hooks.enable_recovery_checkpoint = true;
    second_hooks.default_model_capabilities = native_images;
    defer second_hooks.deinit();
    var continued_job = fixture.job();
    continued_job.credential_source = .fx_login;
    continued_job.account_id = @constCast("acct_1");
    continued_job.prompt = checkpoint.user.text;
    continued_job.images = checkpoint.user.images;
    continued_job.authorized_image_catalog = checkpoint.user.images;
    continued_job.resumed.checkpoint = checkpoint;
    const continued_config = fixture.config();

    try runFakePrompt(&second_gateway, &second_hooks, continued_config, continued_job);

    try expectGatewayPromptTailText(&second_gateway, 0, .user, "Describe the attached image.");
    try expectBodyNotContains(&second_gateway, 0, "previous response was interrupted");
    try expectBodyContains(&second_gateway, 0, "\"type\":\"file\"");
    try std.testing.expectEqual(@as(usize, 2), second_gateway.request_models.items.len);
    try expectBodyNotContains(&second_gateway, 1, "\"type\":\"file\"");
    try expectBodyContains(&second_gateway, 1, "not sent to keep the request under");
    try std.testing.expectEqualStrings("finished without the image", second_hooks.history_assistant_text.?);
}

test "a cancel while a resumed reply's resend is rebuilt without its image keeps the text its earlier run wrote" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};
    const steering = [_][]const u8{"STEER_AFTER_IMAGE"};
    // The resumed request is refused for its size, and the person, or
    // steering, cancels while its resend is rebuilt without the image.
    const completions = [_]FakeCompletion{
        .{ .status = .payload_too_large, .err_body = "request entity too large" },
        .{ .content = "STEERED_DONE" },
    };
    for ([_]bool{ false, true }) |steered| {
        var gateway = FakeGateway.init(alloc, if (steered) &completions else completions[0..1]);
        defer gateway.deinit();
        gateway.cancel_at_build_with = "not sent to keep the request under";
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.default_model_capabilities = .{ .image_input_support = .native, .context_window = 1_000_000 };
        var fixture = PromptFixture{};
        if (steered) {
            hooks.immediate_steering_messages = &steering;
            hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
        }
        var job = fixture.job();
        job.prompt = @constCast("Describe the attached image.");
        job.images = &images;
        job.authorized_image_catalog = &images;
        job.resumed.checkpoint = resumedCheckpoint(job, "RESUMED_PARTIAL", .none);

        try runFakePrompt(&gateway, &hooks, fixture.config(), job);

        try std.testing.expect(gateway.cancel_at_build_with == null);
        if (steered) {
            try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
            try expectBodyContainsInOrder(&gateway, 1, &.{ "RESUMED_PARTIAL", "STEER_AFTER_IMAGE" });
            try std.testing.expectEqualStrings("STEERED_DONE", hooks.finish_assistant_text.?);
        } else {
            try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
            const cancelled = hooks.history_turns.items[hooks.history_turns.items.len - 1];
            try std.testing.expect(cancelled == .interrupted);
            try std.testing.expectEqualStrings("RESUMED_PARTIAL", cancelled.interrupted.assistant orelse "");
            try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
        }
    }
}

test "processQueuedPrompt sends nothing when durable reservation fails" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "must not send" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    hooks.recovery_checkpoint_error = error.TestCheckpointWriteFailed;
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try std.testing.expectError(
        error.TestCheckpointWriteFailed,
        runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job()),
    );
    try std.testing.expectEqual(@as(usize, 0), gateway.request_models.items.len);
}

test "processQueuedPrompt clears scheduled retry when the next reservation fails" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .stream_error = error.ReadFailed },
        .{ .content = "must not send" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    hooks.recovery_checkpoint_error_at = 3;
    hooks.recovery_checkpoint_error = error.TestCheckpointWriteFailed;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();

    try std.testing.expectError(
        error.TestCheckpointWriteFailed,
        runFakePrompt(&gateway, &hooks, config, fixture.job()),
    );

    // The retrying line went up with the resend; the failed reservation
    // reports the request failed, which ends the line, so it never outlives
    // the request.
    try std.testing.expectEqual(@as(usize, 1), gateway.admitted_requests);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 3), hooks.route_recovery_statuses.items.len);
    try expectModuleStatus(&hooks, 0, .waiting, "Connection lost · retrying in ");
    try expectModuleStatus(&hooks, 1, .retrying, "Connection lost · retrying (try 2)");
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.failed, hooks.route_recovery_statuses.items[2].kind);
    try std.testing.expectEqual(@as(usize, 2), hooks.route_recovery_statuses.items[2].attempt);
    try std.testing.expectEqual(@as(usize, 0), hooks.route_recovery_clear_count);
    try std.testing.expectEqual(@as(usize, 2), hooks.recovery_checkpoints.items.len);
    try std.testing.expectEqual(
        @as(usize, 1),
        hooks.recovery_checkpoints.items[1].consumed_provider_attempts,
    );
}

test "processQueuedPrompt replaces scheduled retry after provider pre-admission failure" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .stream_error = error.ReadFailed },
        .{ .pre_admission_error = error.TestProviderSerializationFailed },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();

    try std.testing.expectError(
        error.TestProviderSerializationFailed,
        runFakePrompt(&gateway, &hooks, config, fixture.job()),
    );

    // fx's terminal status replaces the module's retrying line.
    try std.testing.expectEqual(@as(usize, 1), gateway.admitted_requests);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 3), hooks.route_recovery_statuses.items.len);
    try expectModuleStatus(&hooks, 0, .waiting, "Connection lost · retrying in ");
    try expectModuleStatus(&hooks, 1, .retrying, "Connection lost · retrying (try 2)");
    try expectRouteStatus(
        &hooks,
        2,
        .terminal_provider_error,
        "⚠ Network interrupted · test provider serialization failed · stopped after 1 attempt",
    );
    try std.testing.expectEqual(@as(usize, 0), hooks.route_recovery_clear_count);
}

test "a request fx itself could not send keeps the turn, says why, and goes out once the person answers" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .pre_admission_error = error.TestProviderSerializationFailed },
        .{ .content = "SENT_AFTER_ANSWER" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var continue_flag: std.atomic.Value(bool) = .init(false);
    hooks.continue_on_need_user = &continue_flag;
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    // The turn did not end on the error: it asked, then the same turn sent
    // the request and finished with the reply.
    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 1), gateway.admitted_requests);
    try std.testing.expectEqualStrings("SENT_AFTER_ANSWER", hooks.finish_assistant_text.?);
    try expectModuleStatus(&hooks, 0, .need_user, "Not sent: test provider serialization failed · Enter to send again, ↑ to edit, Esc to stop");
}

test "a request fx itself could not send still ends the turn where nobody can answer" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .pre_admission_error = error.TestProviderSerializationFailed },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try std.testing.expectError(
        error.TestProviderSerializationFailed,
        runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job()),
    );
    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
}

test "a provider switch while a request fx could not send waits ends the turn as failed and hands the prompt back" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .pre_admission_error = error.TestProviderSerializationFailed },
        .{ .content = "MUST_NOT_RUN" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.record_restored_prompt = true;
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var end_flag: std.atomic.Value(bool) = .init(false);
    // The person switches provider while the request waits for them.
    hooks.continue_on_need_user = &end_flag;
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    config.recovery_end_flag = &end_flag;
    const job = fixture.job();

    try runFakePrompt(&gateway, &hooks, config, job);

    // The request was built for the provider the person left: no resend, and
    // the prompt goes back to the composer (`tests/tla/recovery/Resume.tla`
    // EndFail). An interrupted turn would drop the restored prompt.
    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
    try expectPromptRestored(&hooks, job);
}

test "a provider switch never hands a subagent's report back to the composer as the person's words" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .pre_admission_error = error.TestProviderSerializationFailed },
        .{ .content = "MUST_NOT_RUN" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.record_restored_prompt = true;
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var end_flag: std.atomic.Value(bool) = .init(false);
    hooks.continue_on_need_user = &end_flag;
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    config.recovery_end_flag = &end_flag;
    // A subagent's report opened this turn of the main conversation.
    var job = fixture.job();
    job.author = .child;

    try runFakePrompt(&gateway, &hooks, config, job);

    // Sent again from the composer, the report would speak as the person.
    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
    try expectPromptKept(&hooks);
}

test "a send fx could not make after its last OS error or out of memory still ends the turn where the person can answer" {
    const alloc = std.testing.allocator;
    const cases = [_][]const FakeCompletion{
        // An OS error Zig has no name for ends the request on its third try,
        // also when that try never left (`unnamedOsErrorEndsRequest`).
        &.{
            .{ .pre_send_error = error.Unexpected },
            .{ .pre_send_error = error.Unexpected },
            .{ .pre_send_error = error.Unexpected },
            .{ .content = "MUST_NOT_RUN" },
        },
        &.{
            .{ .pre_admission_error = error.OutOfMemory },
            .{ .content = "MUST_NOT_RUN" },
        },
    };
    for (cases) |completions| {
        var gateway = FakeGateway.init(alloc, completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var continue_flag: std.atomic.Value(bool) = .init(false);
        hooks.continue_on_need_user = &continue_flag;
        var fixture = PromptFixture{};
        var config = fixture.config();
        config.recovery_continue_flag = &continue_flag;

        const thrown = completions[completions.len - 2];
        const expected = thrown.pre_send_error orelse thrown.pre_admission_error.?;
        try std.testing.expectError(expected, runFakePrompt(&gateway, &hooks, config, fixture.job()));
        try std.testing.expectEqual(completions.len - 1, gateway.request_models.items.len);
        try std.testing.expect(needUserText(&hooks) == null);
    }
}

test "a request fx could not send writes its whole reason in the transcript, past what the status line takes" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .pre_admission_error = error.ConfiguredProviderChanged },
        .{ .content = "SENT_AFTER_ANSWER" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.enable_interactive_notices = true;
    var continue_flag: std.atomic.Value(bool) = .init(false);
    hooks.continue_on_need_user = &continue_flag;
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    const reason = config_runtime.sessionConnectionNotice(error.ConfiguredProviderChanged).?;
    try std.testing.expect(reason.len > recovery.max_cause_text_bytes);
    var noted = false;
    for (hooks.interactive_notices.items) |notice| {
        const whole = std.mem.startsWith(u8, notice.body, "Not sent: ") and std.mem.endsWith(u8, notice.body, reason);
        if (whole and notice.tone == .warning) noted = true;
    }
    try std.testing.expect(noted);
    // The status line keeps its cut form, so it fits.
    try std.testing.expect(std.mem.endsWith(u8, needUserText(&hooks).?, "... · Enter to send again, ↑ to edit, Esc to stop"));
}

test "processQueuedPrompt clears the waiting status when the retrying status cannot be published" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .stream_error = error.ReadFailed },
        .{ .content = "must not send" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.route_recovery_status_error_attempt = 2;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();

    try std.testing.expectError(
        error.TestRouteRecoveryPublicationFailed,
        runFakePrompt(&gateway, &hooks, config, fixture.job()),
    );

    // The resend never goes out without its status, and the waiting line
    // does not outlive the failed turn: the request reports `failed`.
    try std.testing.expectEqual(@as(usize, 1), gateway.admitted_requests);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 2), hooks.route_recovery_statuses.items.len);
    try expectModuleStatus(&hooks, 0, .waiting, "Connection lost · retrying in ");
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.failed, hooks.route_recovery_statuses.items[1].kind);
    try std.testing.expectEqual(@as(usize, 0), hooks.route_recovery_clear_count);
}

test "processQueuedPrompt keeps retrying identical ReadFailed failures until one succeeds" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .stream_error = error.ReadFailed },
        .{ .stream_error = error.ReadFailed },
        .{ .stream_error = error.ReadFailed },
        .{ .content = "Recovered" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    // Identical failures at the same point no longer stop the turn: the
    // request waits longer each time and recovers when the network does
    // (`tests/tla/recovery/Recovery.tla` NeverGivesUp).
    try std.testing.expectEqual(@as(usize, 4), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
    try expectModuleStatus(&hooks, 0, .waiting, "Connection lost · retrying in 1s (try 2)");
    try expectAnyModuleStatus(&hooks, .waiting, "Connection lost · retrying in 4s (try 4)");
    try expectRecovered(&hooks, 4);
    try std.testing.expectEqual(@as(usize, 0), hooks.recovery_checkpoint_clears);
}

test "processQueuedPrompt names a reset and a read failure the same dropped connection" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .stream_error = error.ReadFailed },
        .{ .stream_error = error.ConnectionResetByPeer },
        .{ .stream_error = error.ConnectionResetByPeer },
        .{ .content = "Recovered" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 4), gateway.request_models.items.len);
    for (hooks.route_recovery_statuses.items[0 .. hooks.route_recovery_statuses.items.len - 1]) |status| {
        try std.testing.expect(std.mem.startsWith(u8, status.text.slice(), "Connection lost · "));
    }
    try expectAnyModuleStatus(&hooks, .waiting, "Connection lost · retrying in 4s (try 4)");
    try expectRecovered(&hooks, 4);
}

test "processQueuedPrompt resends after OS errors Zig has no name for while DNS keeps failing" {
    const alloc = std.testing.allocator;
    // A Mac that wakes for a moment without a network: lookups fail, and a
    // send fails with an errno Zig reports only as Unexpected.
    const completions = [_]FakeCompletion{
        .{ .pre_send_error = error.UnknownHostName },
        .{ .pre_send_error = error.UnknownHostName },
        .{ .pre_send_error = error.UnknownHostName },
        .{ .stream_error = error.Unexpected },
        .{ .pre_send_error = error.UnknownHostName },
        .{ .stream_error = error.Unexpected },
        .{ .pre_send_error = error.UnknownHostName },
        .{ .content = "Recovered" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 8), gateway.request_models.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
    try expectRecovered(&hooks, 8);
}

test "processQueuedPrompt ends the turn after three OS errors Zig has no name for" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .stream_error = error.Unexpected },
        .{ .stream_error = error.Unexpected },
        .{ .stream_error = error.Unexpected },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try std.testing.expectError(
        error.Unexpected,
        runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job()),
    );

    // An error that comes back every time is not taken as the network.
    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try expectModuleStatus(&hooks, 0, .waiting, "Connection lost · retrying in 1s (try 2)");
    try expectRouteStatus(
        &hooks,
        hooks.route_recovery_statuses.items.len - 1,
        .terminal_provider_error,
        "⚠ Network interrupted · OS error, see /trace · stopped after 3 attempts",
    );
}

test "processQueuedPrompt keeps resending a connection that closed under the request" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .stream_error = error.SocketUnconnected },
        .{ .stream_error = error.SocketUnconnected },
        .{ .stream_error = error.SocketUnconnected },
        .{ .content = "Recovered" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 4), gateway.request_models.items.len);
    try expectRecovered(&hooks, 4);
}

test "processQueuedPrompt clears retry status when a replay is cancelled" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .stream_error = error.ReadFailed },
        .{ .cancel_before_output = true },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 2), hooks.route_recovery_statuses.items.len);
    try expectModuleStatus(&hooks, 0, .waiting, "Connection lost · retrying in ");
    try expectModuleStatus(&hooks, 1, .retrying, "Connection lost · retrying (try 2)");
    try std.testing.expectEqual(@as(usize, 1), hooks.route_recovery_clear_count);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
}

test "processQueuedPrompt replaces retry status when replay finish is missing" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .stream_error = error.ReadFailed },
        .{ .omit_finish = true },
        .{ .omit_finish = true },
        .{ .content = "Recovered" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    // A stream that ends without its finish is a dropped connection too.
    try std.testing.expectEqual(@as(usize, 4), gateway.request_models.items.len);
    try expectModuleStatus(&hooks, 0, .waiting, "Connection lost · retrying in 1s (try 2)");
    try expectAnyModuleStatus(&hooks, .waiting, "Connection lost · retrying in 4s (try 4)");
    try expectRecovered(&hooks, 4);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt replaces retry status after an invalid replay completion" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .stream_error = error.ReadFailed },
        .{ .finish_reason = .tool_calls },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;

    try std.testing.expectError(
        error.ModelError,
        runFakePrompt(&gateway, &hooks, config, fixture.job()),
    );

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 3), hooks.route_recovery_statuses.items.len);
    try expectModuleStatus(&hooks, 0, .waiting, "Connection lost · retrying in ");
    try expectModuleStatus(&hooks, 1, .retrying, "Connection lost · retrying (try 2)");
    try expectRouteStatus(&hooks, 2, .terminal_provider_error, "⚠ Provider unavailable · invalid provider completion · stopped after 2 attempts");
}

test "processQueuedPrompt restarts an interrupted response until one completes" {
    const alloc = std.testing.allocator;
    const chunks = [_][]const u8{"partial"};
    const completions = [_]FakeCompletion{
        .{
            .chunks = &chunks,
            .stream_error_after_chunks = error.ReadFailed,
        },
        .{
            .chunks = &chunks,
            .stream_error_after_chunks = error.ReadFailed,
        },
        .{
            .chunks = &chunks,
            .stream_error_after_chunks = error.ReadFailed,
        },
        .{ .content = "Done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 1;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    // Each resend restarts the interrupted response from tool evidence, and
    // repeating the same failure is never a reason to stop.
    try std.testing.expectEqual(@as(usize, 4), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    for (1..4) |index| {
        try expectGatewayPromptTailText(&gateway, index, .user, "user prompt");
        try expectBodyNotContains(&gateway, index, "previous response was interrupted");
    }
    try expectRecovered(&hooks, 4);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expectEqualStrings("Done", hooks.history_assistant_text.?);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt Esc while restarting a whitespace-only response ends the turn" {
    const alloc = std.testing.allocator;
    const chunks = [_][]const u8{" \n"};
    const completions = [_]FakeCompletion{
        .{
            .chunks = &chunks,
            .stream_error_after_chunks = error.ReadFailed,
        },
        .{
            .chunks = &chunks,
            .stream_error_after_chunks = error.ReadFailed,
        },
        .{ .content = "must not send" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 1;
    hooks.cancel_on_auto_retry_status = config.cancel_flag;
    hooks.cancel_on_auto_retry_attempt = 2;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    // The resend's first output clears its retrying line, and Esc during the
    // next wait clears the waiting line.
    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try expectModuleStatus(&hooks, 0, .waiting, "Connection lost · retrying in 1s (try 2)");
    try expectModuleStatus(&hooks, 1, .retrying, "Connection lost · retrying (try 2)");
    try expectModuleStatus(&hooks, 2, .waiting, "Connection lost · retrying in 2s (try 3)");
    try std.testing.expectEqual(@as(usize, 2), hooks.route_recovery_clear_count);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
}

test "processQueuedPrompt regenerates an unstarted local tool on every resend" {
    const alloc = std.testing.allocator;
    const chunks = [_][]const u8{"I will read it."};
    const starts = [_]ToolCall{toolCall("call_read_interrupted", "read_file", "{}")};
    const completions = [_]FakeCompletion{
        .{
            .chunks = &chunks,
            .streamed_tool_starts = &starts,
            .stream_error_after_tool_starts = error.ReadFailed,
        },
        .{
            .chunks = &chunks,
            .streamed_tool_starts = &starts,
            .stream_error_after_tool_starts = error.ReadFailed,
        },
        .{
            .chunks = &chunks,
            .streamed_tool_starts = &starts,
            .stream_error_after_tool_starts = error.ReadFailed,
        },
        .{ .content = "Read it." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 1;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    // The interrupted tool never runs; every resend asks for it again.
    try std.testing.expectEqual(@as(usize, 4), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    for (1..4) |index| {
        try expectBodyContains(&gateway, index, "fx did not execute that call");
    }
    try expectRecovered(&hooks, 4);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt settles retry tool starts before Esc ends the turn" {
    const alloc = std.testing.allocator;
    const starts = [_]ToolCall{toolCall("interrupted-read", "read_file", "{}")};
    const completions = [_]FakeCompletion{
        .{ .streamed_tool_starts = &starts, .stream_error_after_tool_starts = error.ReadFailed },
        .{ .stream_error_after_chunks = error.ReadFailed },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 1;
    // Esc while the request waits to retry ends the turn.
    hooks.cancel_on_auto_retry_status = config.cancel_flag;
    hooks.cancel_on_auto_retry_attempt = 2;
    try runFakePrompt(&gateway, &hooks, config, fixture.job());
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    const finished = logIndex(&hooks, "event:turn_finished").?;
    var settled: usize = 0;
    for (hooks.log.items, 0..) |entry, index| {
        if (std.mem.startsWith(u8, entry, "status:finished:")) {
            try std.testing.expect(index < finished);
            settled += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), settled);
}

test "processQueuedPrompt cancellation absorbs ReadFailed after published source" {
    const alloc = std.testing.allocator;
    const chunks = [_][]const u8{"partial cancelled"};
    const completions = [_]FakeCompletion{.{
        .chunks = &chunks,
        .cancel_after_chunks = true,
        .stream_error_after_chunks = error.ReadFailed,
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.route_recovery_statuses.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expectEqualStrings(
        "partial cancelled",
        hooks.history_turns.items[0].interrupted.assistant.?,
    );
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
}

test "processQueuedPrompt regenerates and executes a local tool once after ReadFailed" {
    const alloc = std.testing.allocator;
    const interrupted_starts = [_]ToolCall{toolCall("call_read_interrupted", "read_file", "{}")};
    const recovered_calls = [_]ToolCall{toolCall("call_read_recovered", "read_file", "{\"path\":\"a\"}")};
    const final_chunks = [_][]const u8{"Finished"};
    const completions = [_]FakeCompletion{
        .{
            .streamed_tool_starts = &interrupted_starts,
            .stream_error_after_tool_starts = error.ReadFailed,
        },
        .{
            .streamed_tool_starts = &recovered_calls,
            .tool_calls = &recovered_calls,
        },
        .{
            .chunks = &final_chunks,
            .content = "Finished",
        },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqualStrings("read_file", hooks.executed_names.items[0]);
    try std.testing.expectEqualStrings("call_read_recovered", hooks.executed_call_ids.items[0]);
    try std.testing.expectEqual(@as(usize, 3), hooks.route_recovery_statuses.items.len);
    try expectModuleStatus(&hooks, 0, .waiting, "Connection lost · retrying in ");
    try expectModuleStatus(&hooks, 1, .retrying, "Connection lost · retrying (try 2)");
    try expectRecovered(&hooks, 2);
    try expectBodyContains(&gateway, 1, "fx did not execute that call");
    try expectBodyContains(&gateway, 2, "call_read_recovered");
    try expectBodyContains(&gateway, 2, "\"output\":{\"type\":\"text\",\"value\":\"ok\"}");
    try expectFailedLifecycleContains(
        hooks.lifecycle_events.items,
        "call_read_interrupted",
        "before tool call ran",
    );
    try std.testing.expectEqualStrings("Finished", hooks.history_turns.items[0].assistant.assistant);
}

test "processQueuedPrompt settles an interrupted local tool after a different stream error" {
    const alloc = std.testing.allocator;
    const starts = [_]ToolCall{toolCall("call_read_interrupted", "read_file", "{}")};
    const completions = [_]FakeCompletion{
        .{
            .streamed_tool_starts = &starts,
            .stream_error_after_tool_starts = error.ReadFailed,
        },
        .{ .stream_error = error.ConnectionResetByPeer },
        .{ .stream_error = error.ConnectionResetByPeer },
        .{ .content = "Recovered" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    // The unexecuted tool stays unexecuted while the turn retries.
    try std.testing.expectEqual(@as(usize, 4), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try expectModuleStatus(&hooks, 0, .waiting, "Connection lost · retrying in 1s (try 2)");
    try expectRecovered(&hooks, 4);
    try expectFailedLifecycleContains(
        hooks.lifecycle_events.items,
        "call_read_interrupted",
        "before tool call ran",
    );
}

test "processQueuedPrompt settles an interrupted local tool after an HTTP failure" {
    const alloc = std.testing.allocator;
    const starts = [_]ToolCall{toolCall("call_read_interrupted", "read_file", "{}")};
    const completions = [_]FakeCompletion{
        .{
            .streamed_tool_starts = &starts,
            .stream_error_after_tool_starts = error.ReadFailed,
        },
        .{ .status = .bad_gateway, .err_body = "upstream failed" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;
    // Esc while the request waits to retry ends the turn.
    hooks.cancel_on_auto_retry_status = config.cancel_flag;
    hooks.cancel_on_auto_retry_attempt = 2;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(?std.http.Status, null), hooks.http_status);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
    // Esc ends the carried start the same way it ends any carried start.
    for (hooks.lifecycle_events.items) |event| {
        if (event != .terminal) continue;
        const terminal = event.terminal;
        if (!std.mem.eql(u8, terminal.id.call_id, "call_read_interrupted")) continue;
        try std.testing.expectEqual(types.ToolOutcomeKind.cancelled, terminal.outcome.kind);
        return;
    }
    return error.TestExpectedEqual;
}

test "processQueuedPrompt cancels a carried local tool start" {
    const alloc = std.testing.allocator;
    const starts = [_]ToolCall{toolCall("call_read_interrupted", "read_file", "{}")};
    const completions = [_]FakeCompletion{
        .{
            .streamed_tool_starts = &starts,
            .stream_error_after_tool_starts = error.ReadFailed,
        },
        .{ .cancel_before_output = true },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
    for (hooks.lifecycle_events.items) |event| {
        if (event != .terminal) continue;
        const terminal = event.terminal;
        if (!std.mem.eql(u8, terminal.id.call_id, "call_read_interrupted")) continue;
        try std.testing.expectEqual(types.ToolOutcomeKind.cancelled, terminal.outcome.kind);
        return;
    }
    return error.TestExpectedEqual;
}

test "processQueuedPrompt reconciles a regenerated local tool with the same stream id" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_read_same", "read_file", "{\"path\":\"a\"}")};
    const final_chunks = [_][]const u8{"Finished"};
    const completions = [_]FakeCompletion{
        .{
            .streamed_tool_starts = &calls,
            .stream_error_after_tool_starts = error.ReadFailed,
        },
        .{
            .streamed_tool_starts = &calls,
            .tool_calls = &calls,
        },
        .{
            .chunks = &final_chunks,
            .content = "Finished",
        },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqualStrings("call_read_same", hooks.executed_call_ids.items[0]);
    var completed_terminal_count: usize = 0;
    var interrupted_terminal_count: usize = 0;
    for (hooks.lifecycle_events.items) |event| {
        switch (event) {
            .terminal => |terminal| {
                if (!std.mem.eql(u8, terminal.id.call_id, "call_read_same")) continue;
                if (terminal.outcome.kind == .completed) completed_terminal_count += 1;
                if (std.mem.find(u8, terminal.outcome.summary, "Connection interrupted") != null) {
                    interrupted_terminal_count += 1;
                }
            },
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 1), completed_terminal_count);
    try std.testing.expectEqual(@as(usize, 0), interrupted_terminal_count);
}

test "processQueuedPrompt reconciles ReadFailed after provider-executed tool start" {
    const alloc = std.testing.allocator;
    const starts = [_]ToolCall{toolCall("call_publish", "provider_publish", "{}")};
    const completions = [_]FakeCompletion{
        .{
            .streamed_tool_starts = &starts,
            .stream_error_after_tool_starts = error.ReadFailed,
        },
        .{ .content = "Reconciled" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = provider_publish_registry;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 3), hooks.route_recovery_statuses.items.len);
    try expectModuleStatus(&hooks, 0, .waiting, "Connection lost · retrying in ");
    try expectModuleStatus(&hooks, 1, .retrying, "Connection lost · retrying (try 2)");
    try expectRecovered(&hooks, 2);
    // Reconciling an uncertain provider-executed tool never offers tools.
    try expectBodyContains(&gateway, 1, "\"toolChoice\":{\"type\":\"none\"}");
}

test "processQueuedPrompt restarts failed response without committing its partial preview" {
    const alloc = std.testing.allocator;
    const chunks = [_][]const u8{"DISCARDED_PREVIEW software"};
    const recovered_chunks = [_][]const u8{"A complete replacement response."};
    const completions = [_]FakeCompletion{
        .{
            .chunks = &chunks,
            .content = "DISCARDED_PREVIEW software",
            .finish_reason = .provider_error,
            .provider_failure_detail = "failed after text",
        },
        .{ .chunks = &recovered_chunks, .content = "A complete replacement response." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try expectGatewayPromptTailText(&gateway, 1, .user, "user prompt");
    try expectBodyNotContains(&gateway, 1, "previous response was interrupted");
    try expectBodyNotContains(&gateway, 1, "DISCARDED_PREVIEW");
    try std.testing.expectEqual(@as(usize, 1), countText(&hooks, "DISCARDED_PREVIEW software"));
    try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
    try std.testing.expectEqual(@as(usize, 3), hooks.route_recovery_statuses.items.len);
    try expectModuleStatus(&hooks, 0, .waiting, "Gateway error · retrying in ");
    try expectModuleStatus(&hooks, 1, .retrying, "Gateway error · retrying (try 2)");
    try expectRecovered(&hooks, 2);
    try std.testing.expectEqualStrings("A complete replacement response.", hooks.history_turns.items[0].assistant.assistant);
}

test "processQueuedPrompt recovers provider error after streamed tool start" {
    const alloc = std.testing.allocator;
    const starts = [_]ToolCall{toolCall("call_read", "read_file", "{}")};
    const completions = [_]FakeCompletion{
        .{
            .streamed_tool_starts = &starts,
            .finish_reason = .provider_error,
            .provider_failure_detail = "failed after tool start",
        },
        .{ .content = "Recovered without the tool" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
    try std.testing.expectEqual(@as(usize, 3), hooks.route_recovery_statuses.items.len);
    try expectModuleStatus(&hooks, 0, .waiting, "Gateway error · retrying in ");
    try expectModuleStatus(&hooks, 1, .retrying, "Gateway error · retrying (try 2)");
    try expectRecovered(&hooks, 2);
    try expectBodyContains(&gateway, 1, "fx did not execute that call");
}

test "processQueuedPrompt resends a content-filtered request three times when the host cannot ask, then ends the turn" {
    const alloc = std.testing.allocator;
    const blocked: FakeCompletion = .{
        .finish_reason = .content_filter,
        .provider_failure_detail = "content_filter: filtered",
    };
    const completions = [_]FakeCompletion{ blocked, blocked, blocked, blocked };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;

    try std.testing.expectError(
        error.ModelError,
        runFakePrompt(&gateway, &hooks, config, fixture.job()),
    );

    try std.testing.expectEqual(@as(usize, 4), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
    // Three resends at once, no question nobody could answer, and the same
    // terminal status as a turn that was never resent.
    try std.testing.expectEqual(@as(usize, 4), hooks.route_recovery_statuses.items.len);
    try expectModuleStatus(&hooks, 0, .retrying, "Blocked by the content filter · retrying (1/3)");
    try expectModuleStatus(&hooks, 1, .retrying, "Blocked by the content filter · retrying (2/3)");
    try expectModuleStatus(&hooks, 2, .retrying, "Blocked by the content filter · retrying (3/3)");
    try expectRouteStatus(&hooks, 3, .content_filter, "⚠ blocked · content_filter: filtered · content filter");
    try std.testing.expectEqual(@as(usize, 4), hooks.route_recovery_statuses.items[3].attempt);
    try std.testing.expect(needUserText(&hooks) == null);
}

test "processQueuedPrompt answers after two content-filter blocks when the host cannot ask" {
    const alloc = std.testing.allocator;
    const blocked: FakeCompletion = .{
        .finish_reason = .content_filter,
        .provider_failure_detail = "content_filter: filtered",
    };
    const completions = [_]FakeCompletion{ blocked, blocked, .{ .content = "allowed answer" } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
    try std.testing.expect(needUserText(&hooks) == null);
    try expectRecovered(&hooks, 3);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

/// How many HTTP error notices the turn showed.
fn httpErrorCount(hooks: *const FakeAgentRuntimeDeps) usize {
    var count: usize = 0;
    for (hooks.log.items) |entry| {
        if (std.mem.eql(u8, entry, "http_error")) count += 1;
    }
    return count;
}

/// The provider's reason, shown once in the transcript while fx waited, and
/// never as the HTTP error that ends a turn.
fn expectWaitingReason(hooks: *const FakeAgentRuntimeDeps, reason: []const u8) !void {
    try std.testing.expectEqual(@as(usize, 1), hooks.system_notices.items.len);
    try std.testing.expect(std.mem.find(u8, hooks.system_notices.items[0], reason) != null);
    try std.testing.expectEqual(@as(usize, 0), httpErrorCount(hooks));
}

/// The text of the first status that waits for the user, or null.
fn needUserText(hooks: *const FakeAgentRuntimeDeps) ?[]const u8 {
    for (hooks.route_recovery_statuses.items) |*status| {
        if (status.kind == .need_user) return status.text.slice();
    }
    return null;
}

test "processQueuedPrompt resends a content-filtered request three times, then waits for the user and resends on Enter" {
    const alloc = std.testing.allocator;
    const blocked: FakeCompletion = .{
        .finish_reason = .content_filter,
        .provider_failure_detail = "content_filter: filtered",
    };
    const completions = [_]FakeCompletion{ blocked, blocked, blocked, blocked, .{ .content = "allowed answer" } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    hooks.continue_on_need_user = &continue_flag;
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    // Three resends at once, the question after the fourth block, and the
    // user's Enter sends the fifth request, which is answered.
    try std.testing.expectEqual(@as(usize, 5), gateway.request_models.items.len);
    try expectModuleStatus(&hooks, 0, .retrying, "Blocked by the content filter · retrying (1/3)");
    try expectModuleStatus(&hooks, 1, .retrying, "Blocked by the content filter · retrying (2/3)");
    try expectModuleStatus(&hooks, 2, .retrying, "Blocked by the content filter · retrying (3/3)");
    try expectModuleStatus(&hooks, 3, .need_user, "Blocked by the content filter · press Esc and rephrase");
    try expectRecovered(&hooks, 5);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt waits for the user after a rejected request and resends on Enter" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .bad_request, .err_body = "{\"error\":{\"message\":\"unsupported parameter\"}}" },
        .{ .content = "accepted answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    hooks.continue_on_need_user = &continue_flag;
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqualStrings("The provider rejected this request · press Esc", needUserText(&hooks).?);
    try expectWaitingReason(&hooks, "unsupported parameter");
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt ends a rejected request's wait on a provider switch and hands its prompt back" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .bad_request, .err_body = "{\"error\":{\"message\":\"unsupported parameter\"}}" },
        .{ .content = "MUST_NOT_RUN" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.record_restored_prompt = true;
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var end_flag: std.atomic.Value(bool) = .init(false);
    // The person switches provider while the request waits for them.
    hooks.continue_on_need_user = &end_flag;
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    config.recovery_end_flag = &end_flag;
    const job = fixture.job();

    try runFakePrompt(&gateway, &hooks, config, job);

    // The request was built for the provider the person left: no resend.
    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqualStrings("The provider rejected this request · press Esc", needUserText(&hooks).?);
    try expectPromptRestored(&hooks, job);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}

/// Fails unless `job`'s prompt went back to the fake host's composer whole,
/// with the input it came from, and the turn left nothing of itself in the
/// history, so the next request holds the prompt only if it is sent again
/// (`PromptReturn`).
fn expectPromptRestored(hooks: *FakeAgentRuntimeDeps, job: QueuedPrompt) !void {
    var restored_buf: [256]u8 = undefined;
    const restored = try std.mem.print(&restored_buf, "give_back_prompt:{s}", .{job.prompt});
    try std.testing.expect(logIndex(hooks, restored) != null);
    try std.testing.expectEqual(job.input_id, hooks.given_back_input_id);
    // A compaction the turn ran stays: it is fx's own work, not an answer.
    for (hooks.history_turns.items) |turn| try std.testing.expect(turn == .compacted_summary);
}

/// Fails if any prompt, or a copy of one, went back to the fake host's
/// composer.
fn expectPromptKept(hooks: *const FakeAgentRuntimeDeps) !void {
    for (hooks.log.items) |entry| {
        try std.testing.expect(!std.mem.startsWith(u8, entry, "give_back_prompt:"));
        try std.testing.expect(!std.mem.startsWith(u8, entry, "copy_prompt_back:"));
    }
}

/// Fails unless one copy of `job`'s prompt went to the fake host's composer,
/// for the reason `copy` names, and the prompt never went back whole: the
/// turn keeps it.
fn expectPromptCopied(hooks: *const FakeAgentRuntimeDeps, job: QueuedPrompt, copy: worker_runtime.PromptCopy) !void {
    const text = if (copy == .after_cancel) job.prompt else std.mem.trim(u8, job.prompt, " \t\r\n");
    var copied_buf: [256]u8 = undefined;
    const copied = try std.mem.print(&copied_buf, "copy_prompt_back:{s}:{s}", .{ @tagName(copy), text });
    try std.testing.expect(logIndex(hooks, copied) != null);
    try std.testing.expectEqual(@as(usize, 1), countLogEntriesWithPrefix(hooks, "copy_prompt_back:"));
    try std.testing.expectEqual(@as(usize, 0), countLogEntriesWithPrefix(hooks, "give_back_prompt:"));
}

test "processQueuedPrompt marks definitive 404 model_not_found and restores step-0 prompt on cancel" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{
            .status = .not_found,
            .err_body = "{\"error\":{\"message\":\"Model 'alpha-provider/model-alpha' not found\",\"type\":\"model_not_found\",\"code\":\"model_not_found\"}}",
        },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.record_restored_prompt = true;
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    hooks.continue_on_need_user = config.cancel_flag;
    var job = fixture.job();
    job.model = @constCast("alpha-provider/model-alpha");
    job.prompt = @constCast("  indented rejected prompt  ");

    job.input_id = 41;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 1), hooks.missing_model_wait_sets);
    try std.testing.expectEqual(@as(u64, 0), hooks.missing_model_wait_active_gen);
    // The prompt goes back with its spaces, once, and leaves no interrupted
    // turn behind it, so a resend holds it once.
    try expectPromptRestored(&hooks, job);
    try std.testing.expectEqual(@as(usize, 1), countLogEntriesWithPrefix(&hooks, "give_back_prompt:"));
    try std.testing.expectEqual(@as(usize, 0), hooks.interrupted_history_count);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
}

test "Esc on a refused first request keeps the prompt in an interrupted turn when the host cannot take it back" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{
            .status = .not_found,
            .err_body = "{\"error\":{\"message\":\"Model 'alpha-provider/model-alpha' not found\",\"type\":\"model_not_found\",\"code\":\"model_not_found\"}}",
        },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.give_back_fails = true;
    hooks.record_restored_prompt = true;
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    hooks.continue_on_need_user = config.cancel_flag;
    var job = fixture.job();
    job.model = @constCast("alpha-provider/model-alpha");

    try runFakePrompt(&gateway, &hooks, config, job);

    // The conversation keeps the prompt, and the composer gets a copy, as
    // before prompts went back whole.
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expectEqualStrings(job.prompt, hooks.history_turns.items[0].interrupted.user.text);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
    try expectPromptCopied(&hooks, job, .after_cancel);
}

test "Esc on a refused first request gives a prompt with images back as a copy and keeps its turn" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};
    const completions = [_]FakeCompletion{
        .{
            .status = .not_found,
            .err_body = "{\"error\":{\"message\":\"Model 'alpha-provider/model-alpha' not found\",\"type\":\"model_not_found\",\"code\":\"model_not_found\"}}",
        },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.record_restored_prompt = true;
    hooks.default_model_capabilities = .{ .image_input_support = .native, .supports_vision = true, .context_window = 1_000_000 };
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    hooks.continue_on_need_user = config.cancel_flag;
    var job = fixture.job();
    job.model = @constCast("alpha-provider/model-alpha");
    job.prompt = @constCast("look at [Image #1] please");
    job.images = &images;
    job.authorized_image_catalog = &images;
    job.input_id = 42;

    try runFakePrompt(&gateway, &hooks, config, job);

    // The composer cannot take the image back, so the turn keeps the prompt
    // with its image, and the composer gets the text.
    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
    try expectPromptCopied(&hooks, job, .after_cancel);
}

fn countLogEntriesWithPrefix(hooks: *const FakeAgentRuntimeDeps, prefix: []const u8) usize {
    var count: usize = 0;
    for (hooks.log.items) |entry| count += @intFromBool(std.mem.startsWith(u8, entry, prefix));
    return count;
}

test "processQueuedPrompt restores the step-0 prompt on a 404 cancel when the turn starts with fx's own note" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{
            .status = .not_found,
            .err_body = "{\"error\":{\"message\":\"Model 'alpha-provider/model-alpha' not found\",\"type\":\"model_not_found\",\"code\":\"model_not_found\"}}",
        },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.record_restored_prompt = true;
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    hooks.continue_on_need_user = config.cancel_flag;
    var job = fixture.job();
    job.model = @constCast("alpha-provider/model-alpha");
    job.prompt = @constCast("prompt after a model change");
    // fx adds a note of its own as the turn starts, as it does for a
    // runtime context update after a model or effort change (D94).
    job.stale_shell_handles = true;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expect(std.mem.find(u8, gateway.request_bodies.items[0], session_runtime.stale_shell_handles_note) != null);
    try expectPromptRestored(&hooks, job);
}

test "processQueuedPrompt hands the prompt back when a pick's login changes identity, also after fx's own note" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{
            .status = .not_found,
            .err_body = "{\"error\":{\"message\":\"Model 'alpha' not found\",\"type\":\"model_not_found\",\"code\":\"model_not_found\"}}",
        },
        .{ .content = "MUST_NOT_SEND_ON_TEAM_B" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.record_restored_prompt = true;
    hooks.credential_refresh_tokens = &.{ "tok-team-a", "tok-team-b" };
    hooks.credential_refresh_teams = &.{ "team_a", "team_b" };
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var pick_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    config.recovery_model_pick_flag = &pick_flag;
    hooks.pick_on_need_user = &pick_flag;
    hooks.missing_model_picks = &.{"beta"};
    var job = fixture.job();
    job.model = @constCast("alpha");
    job.prompt = @constCast("prompt on team a");
    job.credential_source = .fx_login;
    job.account_id = @constCast("acct_1");
    var team_a = "team_a".*;
    job.gateway_team = &team_a;
    job.stale_shell_handles = true;

    try std.testing.expectError(error.ModelError, runFakePrompt(&gateway, &hooks, config, job));

    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try expectPromptRestored(&hooks, job);
}

test "processQueuedPrompt does not restore prompt on cancel for ordinary 400 non-model refusal" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{
            .status = .bad_request,
            .err_body = "{\"error\":{\"message\":\"unsupported parameter\"}}",
        },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.record_restored_prompt = true;
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    hooks.continue_on_need_user = config.cancel_flag;
    const job = fixture.job();

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 0), hooks.missing_model_wait_sets);
    try expectPromptKept(&hooks);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
}

test "processQueuedPrompt does not restore prompt on step-1 404 cancel after prior tool work" {
    const alloc = std.testing.allocator;
    const tool_calls = [_]types.ToolCall{.{
        .id = @constCast("call_step0_1"),
        .name = @constCast("read_file"),
        .arguments_json = @constCast("{\"path\":\"README.md\"}"),
    }};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &tool_calls },
        .{
            .status = .not_found,
            .err_body = "{\"error\":{\"message\":\"Model 'alpha-provider/model-alpha' not found\",\"type\":\"model_not_found\",\"code\":\"model_not_found\"}}",
        },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.record_restored_prompt = true;
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    hooks.continue_on_need_user = config.cancel_flag;
    var job = fixture.job();
    job.model = @constCast("alpha-provider/model-alpha");

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 1), hooks.missing_model_wait_sets);
    try expectPromptKept(&hooks);
    // The tool's work stays in the conversation, with the prompt that asked for it.
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
}

test "processQueuedPrompt resumes root 404 model_not_found once on replacement model and handles second 404 without looping" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{
            .status = .not_found,
            .err_body = "{\"error\":{\"message\":\"Model 'alpha' not found\",\"type\":\"model_not_found\",\"code\":\"model_not_found\"}}",
        },
        .{
            .status = .not_found,
            .err_body = "{\"error\":{\"message\":\"Model 'beta' not found\",\"type\":\"model_not_found\",\"code\":\"model_not_found\"}}",
        },
        .{ .content = "gamma answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var pick_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    config.recovery_model_pick_flag = &pick_flag;
    hooks.pick_on_need_user = &pick_flag;
    hooks.missing_model_picks = &.{ "beta", "gamma" };
    var job = fixture.job();
    job.model = @constCast("alpha");

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), hooks.missing_model_wait_sets);
    try std.testing.expectEqual(@as(u64, 0), hooks.missing_model_wait_active_gen);
    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try std.testing.expectEqualStrings("alpha", gateway.request_models.items[0]);
    try std.testing.expectEqualStrings("beta", gateway.request_models.items[1]);
    try std.testing.expectEqualStrings("gamma", gateway.request_models.items[2]);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt continues on a model picked as soon as the 404 shows, before fx reports the failure" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{
            .status = .not_found,
            .err_body = "{\"error\":{\"message\":\"Model 'alpha' not found\",\"type\":\"model_not_found\",\"code\":\"model_not_found\"}}",
        },
        .{ .content = "beta answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.enable_interactive_notices = true;
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var pick_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    config.recovery_model_pick_flag = &pick_flag;
    // The pick lands as the error shows, between the wait's registration
    // and the failure report. A wait whose pick is lost could end only on
    // Esc, which this guard presses so the test cannot hang.
    hooks.pick_at_error_notice = &pick_flag;
    hooks.cancel_on_stranded_pick = config.cancel_flag;
    hooks.missing_model_picks = &.{"beta"};
    var job = fixture.job();
    job.model = @constCast("alpha");

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqualStrings("alpha", gateway.request_models.items[0]);
    try std.testing.expectEqualStrings("beta", gateway.request_models.items[1]);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt continues a 404 request with the effort and speed picked with the replacement model" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{
            .status = .not_found,
            .err_body = "{\"error\":{\"message\":\"Model 'alpha' not found\",\"type\":\"model_not_found\",\"code\":\"model_not_found\"}}",
        },
        .{ .content = "beta answer" },
    };
    const capabilities: model_capabilities.Capabilities = .{ .context_window = 200_000, .reasoning_efforts = .fromSlice(&gpt6_efforts), .supports_fast_mode = true };
    const overrides = [_]ModelCapabilityOverride{
        .{ .model = "alpha", .capabilities = capabilities },
        .{ .model = "beta", .capabilities = capabilities },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &overrides;
    hooks.capability_overrides = &overrides;
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var pick_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    config.recovery_model_pick_flag = &pick_flag;
    hooks.pick_on_need_user = &pick_flag;
    hooks.missing_model_picks = &.{"beta"};
    hooks.missing_model_settings = .{ .effort = types.ReasoningEffort.literal("high"), .fast_mode = false, .ultrafast_mode = false };
    var job = fixture.job();
    job.model = @constCast("alpha");
    job.agent_settings.effort = types.ReasoningEffort.literal("low");
    job.agent_settings.fast_mode = true;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try expectBodyContains(&gateway, 0, "\"reasoning\":\"low\"");
    try expectBodyContains(&gateway, 0, "\"speed\":\"fast\"");
    try std.testing.expectEqualStrings("beta", gateway.request_models.items[1]);
    try expectBodyContains(&gateway, 1, "\"reasoning\":\"high\"");
    try expectBodyNotContains(&gateway, 1, "\"speed\":\"fast\"");
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt continues a GPT-6 404 request with an effort update for the picked effort (D106)" {
    const alloc = std.testing.allocator;
    const first = "openai/gpt-6.1-sol";
    const second = "openai/gpt-6.2";
    const completions = [_]FakeCompletion{
        .{
            .status = .not_found,
            .err_body = "{\"error\":{\"message\":\"Model 'openai/gpt-6.1-sol' not found\",\"type\":\"model_not_found\",\"code\":\"model_not_found\"}}",
        },
        .{ .content = "Done" },
    };
    const capabilities: model_capabilities.Capabilities = .{ .context_window = 400_000, .reasoning_efforts = .fromSlice(&gpt6_efforts) };
    const overrides = [_]ModelCapabilityOverride{
        .{ .model = first, .capabilities = capabilities },
        .{ .model = second, .capabilities = capabilities },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &overrides;
    hooks.capability_overrides = &overrides;
    var history = [_]HistoryTurn{turnThatAsked(types.ReasoningEffort.literal("high"))};
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var pick_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    config.recovery_model_pick_flag = &pick_flag;
    hooks.pick_on_need_user = &pick_flag;
    hooks.missing_model_picks = &.{second};
    hooks.missing_model_settings = .{ .effort = types.ReasoningEffort.literal("xhigh"), .fast_mode = false, .ultrafast_mode = false };
    var job = fixture.job();
    job.model = @constCast(first);
    job.agent_settings.effort = types.ReasoningEffort.literal("low");
    job.history = &history;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try expectBodyContains(&gateway, 0, effort_update_low);
    // The session's first effort stays the anchor; the update asks for the pick's.
    try expectBodyContains(&gateway, 1, "\"reasoning\":\"high\"");
    try expectBodyContains(&gateway, 1, "\"reasoningEffortUpdate\":\"xhigh\"");
    try expectBodyNotContains(&gateway, 1, effort_update_low);
    try expectSavedEffort(&hooks, "xhigh", "xhigh");
}

const alpha_not_found = "{\"error\":{\"message\":\"Model 'alpha' not found\",\"type\":\"model_not_found\",\"code\":\"model_not_found\"}}";

/// Runs `job`, made by `fixture`, on its root path, where the first 404
/// waits for the person, who picks `picked` with `settings`.
fn runRootPick(gateway: *FakeGateway, hooks: *FakeAgentRuntimeDeps, fixture: *PromptFixture, job: QueuedPrompt, picked: []const []const u8, settings: runtime_deps.PickedSettings) !void {
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var pick_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    config.recovery_model_pick_flag = &pick_flag;
    hooks.pick_on_need_user = &pick_flag;
    hooks.missing_model_picks = picked;
    hooks.missing_model_settings = settings;
    try runFakePrompt(gateway, hooks, config, job);
}

test "a 404 request that goes on on a GPT-6 model picked with its effort names the anchor and sends the pick as an update (D106)" {
    const alloc = std.testing.allocator;
    const second = "openai/gpt-6.2";
    const completions = [_]FakeCompletion{
        .{ .status = .not_found, .err_body = alpha_not_found },
        .{ .content = "Done" },
    };
    const capabilities: model_capabilities.Capabilities = .{ .context_window = 400_000, .reasoning_efforts = .fromSlice(&gpt6_efforts) };
    const overrides = [_]ModelCapabilityOverride{
        .{ .model = "alpha", .capabilities = capabilities },
        .{ .model = second, .capabilities = capabilities },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &overrides;
    hooks.capability_overrides = &overrides;
    var history = [_]HistoryTurn{turnThatAsked(types.ReasoningEffort.literal("high"))};
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("alpha");
    job.agent_settings.effort = types.ReasoningEffort.literal("low");
    job.history = &history;

    try runRootPick(&gateway, &hooks, &fixture, job, &.{second}, .{ .effort = types.ReasoningEffort.literal("xhigh"), .fast_mode = false, .ultrafast_mode = false });

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try expectBodyContains(&gateway, 0, "\"reasoning\":\"low\"");
    try expectBodyNotContains(&gateway, 0, "reasoningEffortUpdate");
    try std.testing.expectEqualStrings(second, gateway.request_models.items[1]);
    // The session's first effort stays the request's own, and the pick goes
    // as the turn's update.
    try expectBodyContains(&gateway, 1, "\"reasoning\":\"high\"");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, gateway.request_bodies.items[1], "\"reasoningEffortUpdate\":\"xhigh\""));
    try expectSavedEffort(&hooks, "xhigh", "xhigh");
}

test "a 404 request that goes on on a GPT-6 model the held catalog does not describe reads its levels before the turn decides (D106)" {
    const alloc = std.testing.allocator;
    const second = "openai/gpt-6.2";
    const completions = [_]FakeCompletion{
        .{ .status = .not_found, .err_body = alpha_not_found },
        .{ .content = "Done" },
    };
    const listed: model_capabilities.Capabilities = .{ .context_window = 400_000, .reasoning_efforts = .fromSlice(&gpt6_efforts) };
    // What the host holds: alpha in full, the picked model with no levels.
    const available = [_]ModelCapabilityOverride{
        .{ .model = "alpha", .capabilities = listed },
        .{ .model = second, .capabilities = .{ .context_window = 400_000 } },
    };
    const resolved = [_]ModelCapabilityOverride{
        .{ .model = "alpha", .capabilities = listed },
        .{ .model = second, .capabilities = listed },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &available;
    hooks.capability_overrides = &resolved;
    var history = [_]HistoryTurn{turnThatAsked(types.ReasoningEffort.literal("high"))};
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("alpha");
    job.agent_settings.effort = types.ReasoningEffort.literal("low");
    job.history = &history;

    try runRootPick(&gateway, &hooks, &fixture, job, &.{second}, .{ .effort = types.ReasoningEffort.literal("xhigh"), .fast_mode = false, .ultrafast_mode = false });

    try std.testing.expectEqual(@as(usize, 1), hooks.capability_queries.items.len);
    try std.testing.expectEqualStrings(second, hooks.capability_queries.items[0]);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try expectBodyContains(&gateway, 1, "\"reasoning\":\"high\"");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, gateway.request_bodies.items[1], "\"reasoningEffortUpdate\":\"xhigh\""));
    try expectSavedEffort(&hooks, "xhigh", "xhigh");
}

test "a model picked with Fast that the held catalog does not confirm reads its support before the request drops Fast" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .not_found, .err_body = alpha_not_found },
        .{ .content = "Done" },
    };
    const fast = model_capabilities.resolveCapabilities("alpha", .{ .supports_fast_mode = true });
    const unconfirmed = model_capabilities.resolveCapabilities("beta", .{ .supports_fast_mode = false });
    const available = [_]ModelCapabilityOverride{
        .{ .model = "alpha", .capabilities = fast },
        .{ .model = "beta", .capabilities = unconfirmed },
    };
    const resolved = [_]ModelCapabilityOverride{
        .{ .model = "alpha", .capabilities = fast },
        .{ .model = "beta", .capabilities = model_capabilities.resolveCapabilities("beta", .{ .supports_fast_mode = true }) },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &available;
    hooks.capability_overrides = &resolved;
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("alpha");

    try runRootPick(&gateway, &hooks, &fixture, job, &.{"beta"}, .{ .effort = job.agent_settings.effort, .fast_mode = true, .ultrafast_mode = false });

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try expectBodyNotContains(&gateway, 0, "\"speed\":\"fast\"");
    try std.testing.expectEqualStrings("beta", gateway.request_models.items[1]);
    try expectBodyContains(&gateway, 1, "\"speed\":\"fast\"");
}

test "a cancel while a picked model's capabilities are read sends nothing more and ends the turn as cancelled" {
    const alloc = std.testing.allocator;
    const second = "openai/gpt-6.2";
    const completions = [_]FakeCompletion{
        .{ .status = .not_found, .err_body = alpha_not_found },
        .{ .content = "UNEXPECTED_REQUEST_AFTER_CANCEL" },
    };
    const listed: model_capabilities.Capabilities = .{ .context_window = 400_000, .reasoning_efforts = .fromSlice(&gpt6_efforts) };
    const available = [_]ModelCapabilityOverride{
        .{ .model = "alpha", .capabilities = listed },
        .{ .model = second, .capabilities = .{ .context_window = 400_000 } },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &available;
    hooks.capability_overrides = &available;
    var fixture = PromptFixture{};
    hooks.cancel_first_capability_resolution = &fixture.cancel_flag;
    var job = fixture.job();
    job.model = @constCast("alpha");
    job.agent_settings.effort = types.ReasoningEffort.literal("low");

    try runRootPick(&gateway, &hooks, &fixture, job, &.{second}, .{ .effort = types.ReasoningEffort.literal("xhigh"), .fast_mode = false, .ultrafast_mode = false });

    try std.testing.expectEqual(@as(usize, 1), hooks.capability_queries.items.len);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
    try std.testing.expect(hooks.history_turns.items[hooks.history_turns.items.len - 1] == .interrupted);
}

test "a GPT-6 404 request that goes on on another model picked with its effort keeps no GPT-6 effort state (D106)" {
    const alloc = std.testing.allocator;
    const first = "openai/gpt-6.1-sol";
    const completions = [_]FakeCompletion{
        .{ .status = .not_found, .err_body = "{\"error\":{\"message\":\"Model 'openai/gpt-6.1-sol' not found\",\"type\":\"model_not_found\",\"code\":\"model_not_found\"}}" },
        .{ .content = "Done" },
    };
    const capabilities: model_capabilities.Capabilities = .{ .context_window = 400_000, .reasoning_efforts = .fromSlice(&gpt6_efforts) };
    const overrides = [_]ModelCapabilityOverride{
        .{ .model = first, .capabilities = capabilities },
        .{ .model = "beta", .capabilities = capabilities },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &overrides;
    hooks.capability_overrides = &overrides;
    var history = [_]HistoryTurn{turnThatAsked(types.ReasoningEffort.literal("high"))};
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast(first);
    job.agent_settings.effort = types.ReasoningEffort.literal("low");
    job.history = &history;

    try runRootPick(&gateway, &hooks, &fixture, job, &.{"beta"}, .{ .effort = types.ReasoningEffort.literal("medium"), .fast_mode = false, .ultrafast_mode = false });

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try expectBodyContains(&gateway, 0, effort_update_low);
    try std.testing.expectEqualStrings("beta", gateway.request_models.items[1]);
    try expectBodyContains(&gateway, 1, "\"reasoning\":\"medium\"");
    try expectBodyNotContains(&gateway, 1, "reasoningEffortUpdate");
    // The turn ran on a model that takes no effort updates, so it saves
    // none, and a later GPT-6 turn never counts one it did not send.
    try expectSavedEffort(&hooks, null, null);
}

test "a 404 after a reply cut while it reasoned goes on at the effort picked with the replacement model" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .finish_reason = .length },
        .{ .status = .not_found, .err_body = alpha_not_found },
        .{ .content = "Done" },
    };
    const capabilities: model_capabilities.Capabilities = .{ .context_window = 200_000, .reasoning_efforts = .fromSlice(&gpt6_efforts) };
    const overrides = [_]ModelCapabilityOverride{
        .{ .model = "alpha", .capabilities = capabilities },
        .{ .model = "beta", .capabilities = capabilities },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &overrides;
    hooks.capability_overrides = &overrides;
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("alpha");
    job.agent_settings.effort = types.ReasoningEffort.literal("medium");

    try runRootPick(&gateway, &hooks, &fixture, job, &.{"beta"}, .{ .effort = types.ReasoningEffort.literal("high"), .fast_mode = false, .ultrafast_mode = false });

    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try expectBodyContains(&gateway, 0, "\"reasoning\":\"medium\"");
    // alpha's resend after its cut reasons less.
    try std.testing.expectEqualStrings("alpha", gateway.request_models.items[1]);
    try expectBodyContains(&gateway, 1, "\"reasoning\":\"low\"");
    // The lower effort was alpha's; beta runs at the effort picked with it.
    try std.testing.expectEqualStrings("beta", gateway.request_models.items[2]);
    try expectBodyContains(&gateway, 2, "\"reasoning\":\"high\"");
}

test "a model picked after the old model's errors dropped Fast sends Fast again when the pick asks for it" {
    const alloc = std.testing.allocator;
    const first = "anthropic/claude-opus-4.6";
    const second = "anthropic/claude-fable-5.2";
    const unexplained = unclearProviderError(.unexplained_error_finish, null);
    const completions = [_]FakeCompletion{
        unexplained,
        unexplained,
        unexplained,
        .{ .status = .not_found, .err_body = "{\"error\":{\"message\":\"Model 'anthropic/claude-opus-4.6' not found\",\"type\":\"model_not_found\",\"code\":\"model_not_found\"}}" },
        .{ .content = "Done" },
    };
    const overrides = [_]ModelCapabilityOverride{
        .{ .model = first, .capabilities = model_capabilities.resolveCapabilities(first, .{ .supports_fast_mode = true }) },
        .{ .model = second, .capabilities = model_capabilities.resolveCapabilities(second, .{ .supports_fast_mode = true }) },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &overrides;
    hooks.capability_overrides = &overrides;
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast(first);
    job.agent_settings.fast_mode = true;

    try runRootPick(&gateway, &hooks, &fixture, job, &.{second}, .{ .effort = job.agent_settings.effort, .fast_mode = true, .ultrafast_mode = false });

    try std.testing.expectEqual(@as(usize, 5), gateway.request_models.items.len);
    const fast_speed = "\"speed\":\"fast\"";
    for (0..3) |index| try expectBodyContains(&gateway, index, fast_speed);
    // The third error dropped Fast for the first model's resend.
    try expectBodyNotContains(&gateway, 3, fast_speed);
    try std.testing.expectEqualStrings(second, gateway.request_models.items[4]);
    try expectBodyContains(&gateway, 4, fast_speed);
}

test "a recovery checkpoint after a model pick names the speed picked with it as the requested one" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_after_pick", "read_file", "{\"path\":\"a\"}")};
    const completions = [_]FakeCompletion{
        .{ .status = .not_found, .err_body = alpha_not_found },
        .{ .tool_calls = &calls },
        .{ .content = "Done" },
    };
    const capabilities = model_capabilities.resolveCapabilities("alpha", .{ .supports_fast_mode = true });
    const overrides = [_]ModelCapabilityOverride{
        .{ .model = "alpha", .capabilities = capabilities },
        .{ .model = "beta", .capabilities = capabilities },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &overrides;
    hooks.capability_overrides = &overrides;
    hooks.enable_recovery_checkpoint = true;
    hooks.exec_plans = &.{.{ .result = .{ .model_output = "a" } }};
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("alpha");
    job.agent_settings.fast_mode = true;

    try runRootPick(&gateway, &hooks, &fixture, job, &.{"beta"}, .{ .effort = job.agent_settings.effort, .fast_mode = false, .ultrafast_mode = false });

    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try expectBodyContains(&gateway, 0, "\"speed\":\"fast\"");
    for (1..3) |index| {
        try std.testing.expectEqualStrings("beta", gateway.request_models.items[index]);
        try expectBodyNotContains(&gateway, index, "\"speed\":\"fast\"");
    }
    // Every save after the pick names the person's selection as normal speed,
    // so a resume sees no selection change and stays at normal speed.
    var after_pick: usize = 0;
    for (hooks.recovery_checkpoints.items) |checkpoint| {
        if (!std.mem.eql(u8, checkpoint.authority.model, "beta")) continue;
        after_pick += 1;
        try std.testing.expect(!checkpoint.requested_fast_mode);
        try std.testing.expect(!checkpoint.fast_mode);
    }
    try std.testing.expect(after_pick > 0);
}

test "processQueuedPrompt resumes post-tool root step-1 404 model_not_found without re-running step-0 tool" {
    const alloc = std.testing.allocator;
    const tool_calls = [_]types.ToolCall{.{
        .id = @constCast("call_step0_once"),
        .name = @constCast("read_file"),
        .arguments_json = @constCast("{\"path\":\"README.md\"}"),
    }};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &tool_calls },
        .{
            .status = .not_found,
            .err_body = "{\"error\":{\"message\":\"Model 'alpha' not found\",\"type\":\"model_not_found\",\"code\":\"model_not_found\"}}",
        },
        .{ .content = "post-tool beta answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var pick_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    config.recovery_model_pick_flag = &pick_flag;
    hooks.pick_on_need_user = &pick_flag;
    hooks.missing_model_picks = &.{"beta"};
    var job = fixture.job();
    job.model = @constCast("alpha");

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try std.testing.expectEqualStrings("alpha", gateway.request_models.items[0]);
    try std.testing.expectEqualStrings("alpha", gateway.request_models.items[1]);
    try std.testing.expectEqualStrings("beta", gateway.request_models.items[2]);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt fails closed on stale root model_picked selection without resending old model" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{
            .status = .not_found,
            .err_body = "{\"error\":{\"message\":\"Model 'alpha' not found\",\"type\":\"model_not_found\",\"code\":\"model_not_found\"}}",
        },
        .{ .content = "MUST_NOT_SEND" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var pick_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    config.recovery_model_pick_flag = &pick_flag;
    hooks.pick_on_need_user = &pick_flag;
    hooks.missing_model_picks = &.{"beta"};
    hooks.missing_model_force_stale_gen = true;
    var job = fixture.job();
    job.model = @constCast("alpha");

    try std.testing.expectError(error.ModelError, runFakePrompt(&gateway, &hooks, config, job));

    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqualStrings("alpha", gateway.request_models.items[0]);
}

test "processQueuedPrompt fails closed when preflight refresh changes gateway_team on root model_picked retry" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{
            .status = .not_found,
            .err_body = "{\"error\":{\"message\":\"Model 'alpha' not found\",\"type\":\"model_not_found\",\"code\":\"model_not_found\"}}",
        },
        .{ .content = "MUST_NOT_SEND_ON_TEAM_B" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.credential_refresh_tokens = &.{ "tok-team-a", "tok-team-b" };
    hooks.credential_refresh_teams = &.{ "team_a", "team_b" };
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var pick_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    config.recovery_model_pick_flag = &pick_flag;
    hooks.pick_on_need_user = &pick_flag;
    hooks.missing_model_picks = &.{"beta"};
    var job = fixture.job();
    job.model = @constCast("alpha");
    job.credential_source = .fx_login;
    job.account_id = @constCast("acct_1");
    var team_a = "team_a".*;
    job.gateway_team = &team_a;

    try std.testing.expectError(error.ModelError, runFakePrompt(&gateway, &hooks, config, job));

    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
}

/// A root model pick after model_not_found on an fx login with no account_id,
/// whose token changed since the turn began (`tok-a1` then `tok-a2`), as when
/// an older fx renewed the old one-login record. `proof` is what the host's
/// check of the two tokens' accounts answers; null leaves the hook unset.
fn runChangedFxLoginPick(gateway: *FakeGateway, hooks: *FakeAgentRuntimeDeps, proof: ?anyerror!credentials.TurnAccountProof) !void {
    hooks.credential_refresh_tokens = &.{ "tok-a1", "tok-a2" };
    hooks.credential_refresh_teams = &.{ "team_a", "team_a" };
    hooks.same_fx_login_account_result = proof;
    hooks.record_restored_prompt = true;
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var pick_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    config.recovery_model_pick_flag = &pick_flag;
    hooks.pick_on_need_user = &pick_flag;
    hooks.missing_model_picks = &.{"beta"};
    var job = fixture.job();
    job.model = @constCast("alpha");
    job.credential_source = .fx_login;
    job.account_id = null;
    var team_a = "team_a".*;
    job.gateway_team = &team_a;
    try runFakePrompt(gateway, hooks, config, job);
}

fn expectPickContinued(gateway: *FakeGateway, hooks: *FakeAgentRuntimeDeps, sent: []const u8) !void {
    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqualStrings("beta", gateway.request_models.items[1]);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
    try std.testing.expectEqualStrings("tok-a1", gateway.request_api_keys.items[0]);
    try std.testing.expectEqualStrings(sent, gateway.request_api_keys.items[1]);
    try std.testing.expectEqualSlices(runtime_deps.CredentialRefreshMode, &.{ .if_needed, .reload }, hooks.credential_refresh_modes.items);
    try std.testing.expect(logIndex(hooks, "give_back_prompt:user prompt") == null);
}

/// Whether a system notice the run pushed holds `text`.
fn hasSystemNotice(hooks: *const FakeAgentRuntimeDeps, text: []const u8) bool {
    for (hooks.system_notices.items) |notice| if (std.mem.find(u8, notice, text) != null) return true;
    return false;
}

const model_not_found_alpha: FakeCompletion = .{
    .status = .not_found,
    .err_body = "{\"error\":{\"message\":\"Model 'alpha' not found\",\"type\":\"model_not_found\",\"code\":\"model_not_found\"}}",
};

test "a model pick sends a changed fx login the issuer names the turn's account" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{ model_not_found_alpha, .{ .content = "PICK_ON_SAME_ACCOUNT" } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();

    try runChangedFxLoginPick(&gateway, &hooks, .same);

    try expectPickContinued(&gateway, &hooks, "tok-a2");
    try std.testing.expectEqual(@as(usize, 1), hooks.compared_turn_tokens.items.len);
    try std.testing.expectEqualStrings("tok-a1>tok-a2", hooks.compared_turn_tokens.items[0]);
}

test "a model pick keeps the turn's own fx login token, without a stop, while later reads check against the turn's account" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{ model_not_found_alpha, .{ .content = "PICK_ON_TURN_TOKEN" } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();

    try runChangedFxLoginPick(&gateway, &hooks, .turn_bound);

    try expectPickContinued(&gateway, &hooks, "tok-a1");
    try std.testing.expect(!hasSystemNotice(&hooks, credentials.turn_account_unproven_message));
}

test "a model pick stops, sends nothing, and says why when it cannot prove the turn's fx login account" {
    const alloc = std.testing.allocator;
    inline for (.{
        // A host that cannot compare accounts.
        @as(?anyerror!credentials.TurnAccountProof, null),
        // The issuer cannot name the turn's account, or later reads would not
        // check against it.
        @as(?anyerror!credentials.TurnAccountProof, .unproven),
        // The issuer did not answer.
        @as(?anyerror!credentials.TurnAccountProof, error.UserInfoUnavailable),
    }) |proof| {
        const completions = [_]FakeCompletion{ model_not_found_alpha, .{ .content = "MUST_NOT_SEND_UNPROVEN_ACCOUNT" } };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();

        try std.testing.expectError(error.ModelError, runChangedFxLoginPick(&gateway, &hooks, proof));

        try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
        try std.testing.expect(logIndex(&hooks, "give_back_prompt:user prompt") != null);
        try std.testing.expect(hasSystemNotice(&hooks, credentials.turn_account_unproven_restored_message));
    }
}

test "processQueuedPrompt allows identical refreshed fx_login token without account_id on root model_picked retry" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{
            .status = .not_found,
            .err_body = "{\"error\":{\"message\":\"Model 'alpha' not found\",\"type\":\"model_not_found\",\"code\":\"model_not_found\"}}",
        },
        .{ .content = "SAME_TOKEN_OK" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.credential_refresh_tokens = &.{ "tok-same", "tok-same" };
    hooks.credential_refresh_teams = &.{ "team_a", "team_a" };
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var pick_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    config.recovery_model_pick_flag = &pick_flag;
    hooks.pick_on_need_user = &pick_flag;
    hooks.missing_model_picks = &.{"beta"};
    var job = fixture.job();
    job.model = @constCast("alpha");
    job.credential_source = .fx_login;
    job.account_id = null;
    var team_a = "team_a".*;
    job.gateway_team = &team_a;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqualStrings("beta", gateway.request_models.items[1]);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
    try std.testing.expectEqual(@as(usize, 2), hooks.credential_refresh_modes.items.len);
    try std.testing.expectEqual(runtime_deps.CredentialRefreshMode.if_needed, hooks.credential_refresh_modes.items[0]);
    try std.testing.expectEqual(runtime_deps.CredentialRefreshMode.reload, hooks.credential_refresh_modes.items[1]);
}

test "processQueuedPrompt keeps if_needed refresh mode for non-fx_login root model_picked retry" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{
            .status = .not_found,
            .err_body = "{\"error\":{\"message\":\"Model 'alpha' not found\",\"type\":\"model_not_found\",\"code\":\"model_not_found\"}}",
        },
        .{ .content = "SUBSCRIPTION_NO_RELOAD" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.credential_refresh_tokens = &.{ "tok-sub-1", "tok-sub-2" };
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var pick_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    config.recovery_model_pick_flag = &pick_flag;
    hooks.pick_on_need_user = &pick_flag;
    hooks.missing_model_picks = &.{"beta"};
    var job = fixture.job();
    job.model = @constCast("alpha");
    job.credential_source = .chatgpt_subscription;
    job.account_id = @constCast("acct_sub_1");

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqualStrings("beta", gateway.request_models.items[1]);
    try std.testing.expectEqualSlices(
        runtime_deps.CredentialRefreshMode,
        &.{ .if_needed, .if_needed },
        hooks.credential_refresh_modes.items,
    );
}

test "processQueuedPrompt hands the prompt back when a provider switch ends a content-filter wait" {
    const alloc = std.testing.allocator;
    const blocked: FakeCompletion = .{
        .finish_reason = .content_filter,
        .provider_failure_detail = "content_filter: filtered",
    };
    const completions = [_]FakeCompletion{ blocked, blocked, blocked, blocked, .{ .content = "MUST_NOT_RUN" } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.record_restored_prompt = true;
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var end_flag: std.atomic.Value(bool) = .init(false);
    hooks.continue_on_need_user = &end_flag;
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    config.recovery_end_flag = &end_flag;
    const job = fixture.job();

    // The turn ends on the block, as on a host that cannot ask.
    try std.testing.expectError(error.ModelError, runFakePrompt(&gateway, &hooks, config, job));

    // The block and its three resends, then the wait the switch ended.
    try std.testing.expectEqual(@as(usize, 4), gateway.request_models.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
    try expectModuleStatus(&hooks, 3, .need_user, "Blocked by the content filter · press Esc and rephrase");
    try expectPromptRestored(&hooks, job);
}

test "processQueuedPrompt hands the prompt back when a provider switch ends a still-too-long wait" {
    const alloc = std.testing.allocator;
    const model = "provider/still-too-long";
    const overflow_body =
        \\{"error":{"code":"context_length_exceeded","message":"maximum context length exceeded"}}
    ;
    const completions = [_]FakeCompletion{
        .{ .status = .bad_request, .err_body = overflow_body },
        .{ .content = test_support.compactionNotes("Compact the prior turn once.") },
        .{ .status = .bad_request, .err_body = overflow_body },
        .{ .content = "MUST_NOT_RUN" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.available_capability_overrides = &.{.{
        .model = model,
        .capabilities = .{ .context_window = 128_000, .max_output_tokens = 16_384 },
    }};
    defer hooks.deinit();
    hooks.record_restored_prompt = true;
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var end_flag: std.atomic.Value(bool) = .init(false);
    hooks.continue_on_need_user = &end_flag;
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    config.recovery_end_flag = &end_flag;
    var job = fixture.job();
    job.model = @constCast(model);
    var prior_calls = [_]ToolCall{toolCall("prior-read", "read_file", "{\"path\":\"notes.md\"}")};
    var prior_results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("prior-read"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("notes"),
        .output_bytes = 5,
        .stored_output_bytes = 5,
    }};
    var prior_steps = [_]types.ToolExecutionStep{.{ .tool_calls = &prior_calls, .tool_results = &prior_results }};
    var history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("prior user") },
        .assistant = @constCast("prior assistant"),
        .execution = .{ .tool_steps = &prior_steps },
    } }};
    job.history = &history;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try std.testing.expectEqualStrings(
        "Still too long after compacting · press Esc and shorten your message",
        needUserText(&hooks).?,
    );
    try expectPromptRestored(&hooks, job);
}

test "a provider switch that finishes as the person picks retry ends the wait instead of resending" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .forbidden, .err_body = out_of_credits_body },
        .{ .content = "MUST_NOT_RUN" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    const choices = [_]runtime_deps.OutOfCreditsChoice{.retry};
    hooks.out_of_credits_choices = &choices;
    hooks.record_restored_prompt = true;
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var end_flag: std.atomic.Value(bool) = .init(false);
    // The switch lands while the out-of-credits picker is up.
    hooks.continue_on_need_user = &end_flag;
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    config.recovery_end_flag = &end_flag;
    const job = fixture.job();

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try expectPromptRestored(&hooks, job);
}

test "a daily limit's picker answers its wait, and a provider switch then sends nothing" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{
            .status = .too_many_requests,
            .daily_limit = true,
            .err_body = "Daily limit reached for gemini-4-hydrogen; resets in 5 h 18 min. Switch models or try again after reset.",
            .retry_after_seconds = 19_104,
        },
        .{ .content = "MUST_NOT_RUN" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    const choices = [_]runtime_deps.DailyLimitChoice{.use_api_key};
    hooks.daily_limit_choices = &choices;
    hooks.record_restored_prompt = true;
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var end_flag: std.atomic.Value(bool) = .init(false);
    hooks.continue_on_need_user = &end_flag;
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    config.recovery_end_flag = &end_flag;
    var job = fixture.job();
    job.provider = .google;
    job.credential_source = .google_subscription;
    job.model = @constCast("gemini-4-hydrogen");

    try runFakePrompt(&gateway, &hooks, config, job);

    // The Google allowance picker's own choice ends the turn with the prompt
    // back; the switch's end, which nothing waited for, sends nothing more.
    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expect(logIndex(&hooks, "event:open_google_api_key_picker") != null);
    try expectPromptRestored(&hooks, job);
}

test "processQueuedPrompt ends a rejected request on Esc like any other interrupt" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .bad_request, .err_body = "{\"error\":{\"message\":\"unsupported parameter\"}}" },
        .{ .content = "MUST_NOT_RUN" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    hooks.cancel_on_need_user = &fixture.cancel_flag;
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqualStrings("The provider rejected this request · press Esc", needUserText(&hooks).?);
    try expectWaitingReason(&hooks, "unsupported parameter");
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
}

test "processQueuedPrompt keeps ending a rejected request at once when the host cannot ask" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .bad_request, .err_body = "{\"error\":{\"message\":\"unsupported parameter\"}}" },
        .{ .content = "MUST_NOT_RUN" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expect(needUserText(&hooks) == null);
    try std.testing.expectEqual(std.http.Status.bad_request, hooks.http_status.?);
}

const token_pass_denial_body =
    \\{"error":{"message":"This request requires an active Vercel Token Pass.","type":"no_providers_available"}}
;

/// Runs a request that `provider` refuses with AI Gateway's Token Pass 403 on
/// a host that shows the reason and presses Enter at the wait, and returns
/// the notice of that reason.
fn tokenPassDenialNotice(hooks: *FakeAgentRuntimeDeps, provider: model_provider.ProviderId) !types.SemanticNotice {
    var gateway = FakeGateway.init(hooks.alloc, &.{
        .{ .status = .forbidden, .err_body = token_pass_denial_body },
        .{ .content = "AFTER_DENIAL" },
    });
    defer gateway.deinit();
    hooks.enable_interactive_notices = true;
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    hooks.continue_on_need_user = &continue_flag;
    defer hooks.continue_on_need_user = null;
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    var job = fixture.job();
    job.provider = provider;
    try runFakePrompt(&gateway, hooks, config, job);
    for (hooks.interactive_notices.items) |notice| {
        if (std.mem.find(u8, notice.body, "requires an active Vercel Token Pass") != null) return notice;
    }
    return error.TestExpectedNotice;
}

test "processQueuedPrompt marks only AI Gateway's own Token Pass 403 as a denial for the team" {
    var gateway_hooks = FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer gateway_hooks.deinit();
    try std.testing.expect((try tokenPassDenialNotice(&gateway_hooks, .gateway)).gateway_no_active_token_pass);

    // Another provider's reply with the same words says nothing of the AI
    // Gateway team's pass.
    var other_hooks = FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer other_hooks.deinit();
    try std.testing.expect(!(try tokenPassDenialNotice(&other_hooks, .codex)).gateway_no_active_token_pass);
}

const no_plan_message = "Your Google account needs an active Google AI Ultra subscription to use your plan in fx.";

/// Runs a request whose provider answers that the account must change, on a
/// host that can ask and presses Enter at any wait. Returns how many
/// requests went out.
fn runAccountChangeFailure(hooks: *FakeAgentRuntimeDeps, origin: runtime_config.TurnOrigin) !usize {
    return runAccountChangeCompletions(hooks, origin, &.{
        .{ .status = .forbidden, .needs_account_change = true, .err_body = no_plan_message },
        .{ .content = "MUST_NOT_RUN" },
    });
}

fn runAccountChangeCompletions(hooks: *FakeAgentRuntimeDeps, origin: runtime_config.TurnOrigin, completions: []const FakeCompletion) !usize {
    var gateway = FakeGateway.init(hooks.alloc, completions);
    defer gateway.deinit();
    hooks.enable_interactive_notices = true;
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    hooks.continue_on_need_user = &continue_flag;
    defer hooks.continue_on_need_user = null;
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    config.origin = origin;
    var job = fixture.job();
    job.provider = .google;
    job.credential_source = .google_subscription;

    try runFakePrompt(&gateway, hooks, config, job);
    return gateway.request_models.items.len;
}

test "processQueuedPrompt ends the turn on one notice when the account must change, even on a host that can ask" {
    var hooks = FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer hooks.deinit();

    // No wait: no generic "rejected" status under the message and no resend.
    try std.testing.expectEqual(@as(usize, 1), try runAccountChangeFailure(&hooks, .root));
    try std.testing.expect(needUserText(&hooks) == null);
    try std.testing.expectEqual(@as(usize, 1), hooks.interactive_notices.items.len);
    try std.testing.expectEqualStrings(no_plan_message, hooks.interactive_notices.items[0].body);
    try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
    try std.testing.expect(hooks.http_status == null);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}

/// The one turn the request saved: ended as failed, with the user's
/// message, so no launch finds it open and sends it again.
fn expectOneFailedTurn(hooks: *const FakeAgentRuntimeDeps) !void {
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    const turn = hooks.history_turns.items[0].interrupted;
    try std.testing.expectEqual(types.InterruptedTerminalReason.failed, turn.terminal_reason);
    try std.testing.expectEqualStrings("user prompt", turn.user.text);
    try std.testing.expect(turn.assistant == null);
}

test "processQueuedPrompt saves the turn as failed when the account must change" {
    var hooks = FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer hooks.deinit();

    try std.testing.expectEqual(@as(usize, 1), try runAccountChangeFailure(&hooks, .root));
    try expectOneFailedTurn(&hooks);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt saves the turn a retry left open as failed when the account must change" {
    var hooks = FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer hooks.deinit();

    try std.testing.expectEqual(@as(usize, 2), try runAccountChangeCompletions(&hooks, .root, &.{
        .{ .status = .service_unavailable },
        .{ .status = .forbidden, .needs_account_change = true, .err_body = no_plan_message },
        .{ .content = "MUST_NOT_RUN" },
    }));
    try expectOneFailedTurn(&hooks);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}

/// Runs one prompt on a host whose session log takes the turn as it goes,
/// as the TUI and fx ask do, and that can ask the user when
/// `can_ask` is set.
fn runSavedTurnFailure(hooks: *FakeAgentRuntimeDeps, completions: []const FakeCompletion, can_ask: bool) !void {
    var gateway = FakeGateway.init(hooks.alloc, completions);
    defer gateway.deinit();
    hooks.enable_session_log = true;
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    if (can_ask) config.recovery_continue_flag = &continue_flag;
    try runFakePrompt(&gateway, hooks, config, fixture.job());
}

test "processQueuedPrompt saves the turn as failed when a refused key ends it" {
    var hooks = FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer hooks.deinit();

    // An AI Gateway key that a sign-in cannot repair: no wait, and the send
    // already opened the turn.
    try runSavedTurnFailure(&hooks, &.{
        .{ .status = .unauthorized, .err_body = "{\"error\":{\"message\":\"Invalid API key\"}}" },
        .{ .content = "MUST_NOT_RUN" },
    }, true);
    try expectOneFailedTurn(&hooks);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt saves the turn as failed when the prompt saved before the workspace capture is the turn's only write" {
    var hooks = FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer hooks.deinit();
    // The workspace capture saves the prompt before the first send. Off AI Gateway no send
    // checkpoint follows, so that write is the only one when the key is refused.
    hooks.record_workspace_capture = true;
    hooks.enable_session_log = true;
    var gateway = FakeGateway.init(hooks.alloc, &.{
        .{ .status = .unauthorized, .err_body = "{\"error\":{\"message\":\"API key not valid\"}}" },
        .{ .content = "MUST_NOT_RUN" },
    });
    defer gateway.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.provider = .google;
    job.credential_source = .gemini_api_key;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try expectOneFailedTurn(&hooks);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt saves the turn as failed when an image the model cannot take ends it before any request" {
    var hooks = FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer hooks.deinit();
    // The image save opens the turn on disk, then the model's image support
    // is unknown, so the turn ends before any request goes out.
    hooks.enable_session_log = true;
    hooks.enable_prompt_image_save = true;
    hooks.default_model_capabilities.image_input_support = .unknown;
    var gateway = FakeGateway.init(hooks.alloc, &.{.{ .content = "MUST_NOT_RUN" }});
    defer gateway.deinit();
    var fixture = PromptFixture{};
    var images = [_]types.ImageAttachment{.{ .id = 1, .path = @constCast("/Users/example/tiny.png"), .media_type = @constCast("image/png") }};
    var job = fixture.job();
    job.images = &images;

    try std.testing.expectError(error.ModelImageCapabilityUnavailable, runFakePrompt(&gateway, &hooks, fixture.config(), job));
    try std.testing.expectEqual(@as(usize, 1), hooks.prompt_image_saves);
    try std.testing.expectEqual(@as(usize, 0), gateway.request_models.items.len);
    try expectOneFailedTurn(&hooks);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt saves no failed turn when the image save fails before any request" {
    var hooks = FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer hooks.deinit();
    // The app host passes up only OutOfMemory from its image save; the save's
    // error returns before the turn's loop starts, so no request goes out and
    // no failed turn is saved.
    hooks.enable_session_log = true;
    hooks.enable_prompt_image_save = true;
    hooks.prompt_image_save_error = error.OutOfMemory;
    var gateway = FakeGateway.init(hooks.alloc, &.{.{ .content = "MUST_NOT_RUN" }});
    defer gateway.deinit();
    var fixture = PromptFixture{};
    var images = [_]types.ImageAttachment{.{ .id = 1, .path = @constCast("/Users/example/tiny.png"), .media_type = @constCast("image/png") }};
    var job = fixture.job();
    job.images = &images;

    try std.testing.expectError(error.OutOfMemory, runFakePrompt(&gateway, &hooks, fixture.config(), job));
    try std.testing.expectEqual(@as(usize, 1), hooks.prompt_image_saves);
    try std.testing.expectEqual(@as(usize, 0), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.history_turns.items.len);
}

test "processQueuedPrompt saves no failed turn for an image turn on a host without a session log" {
    var hooks = FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer hooks.deinit();
    // An ACP or libfx host keeps no session log turns, so the orchestrator saves
    // no failed turn when the turn ends before any request. A host that opened
    // a turn for the image ends it itself, as native fx acp does.
    hooks.enable_session_log = false;
    hooks.enable_prompt_image_save = true;
    hooks.default_model_capabilities.image_input_support = .unknown;
    var gateway = FakeGateway.init(hooks.alloc, &.{.{ .content = "MUST_NOT_RUN" }});
    defer gateway.deinit();
    var fixture = PromptFixture{};
    var images = [_]types.ImageAttachment{.{ .id = 1, .path = @constCast("/Users/example/tiny.png"), .media_type = @constCast("image/png") }};
    var job = fixture.job();
    job.images = &images;

    try std.testing.expectError(error.ModelImageCapabilityUnavailable, runFakePrompt(&gateway, &hooks, fixture.config(), job));
    try std.testing.expectEqual(@as(usize, 1), hooks.prompt_image_saves);
    try std.testing.expectEqual(@as(usize, 0), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.history_turns.items.len);
}

test "processQueuedPrompt saves the turn as failed when the out-of-credits picker is cancelled" {
    var hooks = FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer hooks.deinit();
    const choices = [_]runtime_deps.OutOfCreditsChoice{.cancel};
    hooks.out_of_credits_choices = &choices;

    try runSavedTurnFailure(&hooks, &.{
        .{ .status = .forbidden, .err_body = out_of_credits_body },
        .{ .content = "MUST_NOT_RUN" },
    }, true);
    try std.testing.expectEqual(@as(usize, 1), hooks.out_of_credits_count);
    try expectOneFailedTurn(&hooks);
}

test "processQueuedPrompt does not save a failed turn again when a session write failure ends a saved turn" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "MUST_NOT_RUN" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.enable_session_log = true;
    hooks.enable_recovery_checkpoint = true;
    hooks.recovery_checkpoint_error = error.SessionPersistenceUncertain;
    var fixture = PromptFixture{};

    // The prompt is on disk before the checkpoint write fails, so the turn
    // is saved. The write error is a session write failure, so fx must not
    // try a second write to end the turn as failed.
    try std.testing.expectError(
        error.SessionPersistenceUncertain,
        runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job()),
    );
    try std.testing.expect(hooks.session_log_pieces > 0);
    try std.testing.expectEqual(@as(usize, 0), hooks.history_propagation_count);
    try std.testing.expectEqual(@as(usize, 0), gateway.request_models.items.len);
}

test "processQueuedPrompt keeps the turn error when saving the failed turn also fails on a saved turn" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "failed-turn-trace.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "agent");

    const completions = [_]FakeCompletion{.{ .content = "reply" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.enable_session_log = true;
    hooks.enable_recovery_checkpoint = true;
    // The second checkpoint write fails with an error that is not a session
    // write failure, after the prompt is saved. The saved turn then tries to
    // end as failed, and that write fails too.
    hooks.recovery_checkpoint_error_at = 2;
    hooks.recovery_checkpoint_error = error.TestCheckpointWriteFailed;
    hooks.history_propagation_error = error.TestHistoryWriteFailed;
    var fixture = PromptFixture{};

    try std.testing.expectError(
        error.TestCheckpointWriteFailed,
        runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job()),
    );
    debug_trace.shutdown();

    try std.testing.expectEqual(@as(usize, 1), hooks.history_propagation_count);
    const trace = try readTraceFile(alloc, trace_path, 65536);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "event=failed_turn_left_open") != null);
    try std.testing.expect(std.mem.find(u8, trace, "err=TestCheckpointWriteFailed persist_err=TestHistoryWriteFailed") != null);
}

test "processQueuedPrompt hands the prompt back and leaves the turn out of the history when the user switches models" {
    var hooks = FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer hooks.deinit();
    const choices = [_]runtime_deps.OutOfCreditsChoice{.switch_model};
    hooks.out_of_credits_choices = &choices;
    hooks.record_restored_prompt = true;

    try runSavedTurnFailure(&hooks, &.{
        .{ .status = .forbidden, .err_body = out_of_credits_body },
        .{ .content = "MUST_NOT_RUN" },
    }, true);
    // No model answered, so the prompt moves to the composer: the turn
    // saves nothing, and a resend from the composer holds the prompt once.
    var fixture = PromptFixture{};
    try expectPromptRestored(&hooks, fixture.job());
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt ends a turn that gave its prompt back, and a message sent right then waits for the next turn" {
    var hooks = FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer hooks.deinit();
    const choices = [_]runtime_deps.OutOfCreditsChoice{.switch_model};
    hooks.out_of_credits_choices = &choices;
    hooks.record_restored_prompt = true;
    hooks.enable_session_log = true;
    var fixture = PromptFixture{};
    // The person sends a message as the card's choice gives the prompt back.
    hooks.cancel_at_out_of_credits = &fixture.cancel_flag;
    hooks.immediate_steering_messages = &.{"follow-up"};
    hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
    var gateway = FakeGateway.init(hooks.alloc, &.{
        .{ .status = .forbidden, .err_body = out_of_credits_body },
        .{ .content = "MUST_NOT_RUN" },
    });
    defer gateway.deinit();
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    // The turn never goes on without its prompt: no second request, and the
    // message stays queued for a turn of its own.
    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.immediate_steering_take_count);
    try expectPromptRestored(&hooks, fixture.job());
}

test "processQueuedPrompt keeps the prompt in a failed turn and gives a copy back when the user switches models and the host cannot take it back" {
    var hooks = FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer hooks.deinit();
    const choices = [_]runtime_deps.OutOfCreditsChoice{.switch_model};
    hooks.out_of_credits_choices = &choices;
    hooks.give_back_fails = true;
    hooks.record_restored_prompt = true;

    try runSavedTurnFailure(&hooks, &.{
        .{ .status = .forbidden, .err_body = out_of_credits_body },
        .{ .content = "MUST_NOT_RUN" },
    }, true);
    try expectOneFailedTurn(&hooks);
    var fixture = PromptFixture{};
    try expectPromptCopied(&hooks, fixture.job(), .after_failure);
}

test "processQueuedPrompt saves the turn as failed when a host that cannot ask ends it on an error" {
    var hooks = FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer hooks.deinit();

    try runSavedTurnFailure(&hooks, &.{
        .{ .status = .bad_request, .err_body = "bad request" },
        .{ .content = "MUST_NOT_RUN" },
    }, false);
    try expectOneFailedTurn(&hooks);
}

test "processQueuedPrompt saves the turn as failed when the reply fails with no text" {
    var hooks = FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer hooks.deinit();

    try std.testing.expectError(error.ModelError, runSavedTurnFailure(&hooks, &.{
        .{ .finish_reason = .provider_error, .provider_failure_cause = .non_retryable, .provider_failure_detail = "invalid_request_error: bad input" },
        .{ .content = "MUST_NOT_RUN" },
    }, true));
    try expectOneFailedTurn(&hooks);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt keeps the turn open when the window closes during a wait" {
    defer RequestRecovery.resetClosingForTest();
    var hooks = FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer hooks.deinit();
    const choices = [_]runtime_deps.OutOfCreditsChoice{.cancel};
    hooks.out_of_credits_choices = &choices;
    hooks.close_window_at_out_of_credits = true;
    // Only a request that keeps a record is one a close saves, as in the app.
    hooks.enable_recovery_record = true;

    try runSavedTurnFailure(&hooks, &.{
        .{ .status = .forbidden, .err_body = out_of_credits_body },
        .{ .content = "MUST_NOT_RUN" },
    }, true);
    // The close saved a clean record, so the next launch resumes the turn
    // (`tests/tla/recovery/Resume.tla` Close).
    try std.testing.expectEqual(@as(usize, 0), hooks.history_turns.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}

/// Runs a prompt on its own thread, so a test can look at the turn while a
/// closed window holds it.
const ClosingPrompt = struct {
    gateway: *FakeGateway,
    hooks: *FakeAgentRuntimeDeps,
    fixture: PromptFixture = .{},
    /// Signs in with fx login, whose refused token a refresh replaces.
    fx_login: bool = false,
    done: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,

    fn run(self: *ClosingPrompt) void {
        var job = self.fixture.job();
        if (self.fx_login) job.credential_source = .fx_login;
        runFakePrompt(self.gateway, self.hooks, self.fixture.config(), job) catch |err| {
            self.failure = err;
        };
        self.done.store(true, .seq_cst);
    }

    /// Returns once the turn holds for the close, or once it ended without
    /// holding.
    fn waitHeldOrDone(self: *ClosingPrompt) void {
        while (RequestRecovery.heldTurnsForTest() == 0 and !self.done.load(.seq_cst)) {
            // A yield that fails only spins this loop once more.
            std.Thread.yield() catch {};
        }
    }
};

test "a closed window holds the turn before its next request, which never reaches the provider" {
    defer RequestRecovery.resetClosingForTest();
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_read", "read_file", "{\"path\":\"note.txt\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls, .finish_reason = .tool_calls },
        .{ .content = "MUST_NOT_RUN" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.enable_session_log = true;
    hooks.enable_recovery_record = true;
    // The window closes while the reply's tool runs.
    const CloseInTool = struct {
        hooks: *FakeAgentRuntimeDeps,
        records_at_close: usize = 0,
        fn execute(raw: *anyopaque, _: ToolExecutionRequest) !ToolExecutionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            _ = RequestRecovery.closeActive();
            self.records_at_close = self.hooks.recovery_record_writes + self.hooks.session_log_record_saves;
            return .{ .model_output = "note contents" };
        }
    };
    var close_in_tool = CloseInTool{ .hooks = &hooks };
    hooks.tool_execution_override = .{ .context = &close_in_tool, .execute_fn = CloseInTool.execute };
    var prompt = ClosingPrompt{ .gateway = &gateway, .hooks = &hooks };
    const thread = try std.Thread.spawn(.{}, ClosingPrompt.run, .{&prompt});
    prompt.waitHeldOrDone();
    const requests = gateway.request_bodies.items.len;
    const records = hooks.recovery_record_writes + hooks.session_log_record_saves;
    RequestRecovery.resetClosingForTest();
    thread.join();

    // NoStepAfterClose: the turn's next request never reached the provider,
    // and nothing wrote a record after the close.
    try std.testing.expectEqual(@as(usize, 1), requests);
    try std.testing.expectEqual(close_in_tool.records_at_close, records);
    try std.testing.expectEqual(@as(?anyerror, null), prompt.failure);
}

test "a closed window holds the turn before a tool its reply asks for" {
    defer RequestRecovery.resetClosingForTest();
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_read", "read_file", "{\"path\":\"note.txt\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls, .finish_reason = .tool_calls },
        .{ .content = "MUST_NOT_RUN" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    // The window closes while the first request is on the wire.
    const CloseOnFirstRequest = struct {
        var requests: usize = 0;
        fn observe(_: agent_stream_provider.ModelRequest) !void {
            requests += 1;
            if (requests == 1) _ = RequestRecovery.closeActive();
        }
    };
    CloseOnFirstRequest.requests = 0;
    gateway.observe_request = CloseOnFirstRequest.observe;
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.enable_session_log = true;
    hooks.enable_recovery_record = true;
    const CountTools = struct {
        started: std.atomic.Value(usize) = .init(0),
        fn execute(raw: *anyopaque, _: ToolExecutionRequest) !ToolExecutionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            _ = self.started.fetchAdd(1, .seq_cst);
            return .{ .model_output = "note contents" };
        }
    };
    var count_tools = CountTools{};
    hooks.tool_execution_override = .{ .context = &count_tools, .execute_fn = CountTools.execute };
    var prompt = ClosingPrompt{ .gateway = &gateway, .hooks = &hooks };
    const thread = try std.Thread.spawn(.{}, ClosingPrompt.run, .{&prompt});
    prompt.waitHeldOrDone();
    const started = count_tools.started.load(.seq_cst);
    const requests = gateway.request_bodies.items.len;
    RequestRecovery.resetClosingForTest();
    thread.join();

    // NoStepAfterClose: the reply arrived after the close, and its tool
    // never started.
    try std.testing.expectEqual(@as(usize, 0), started);
    try std.testing.expectEqual(@as(usize, 1), requests);
    try std.testing.expectEqual(@as(?anyerror, null), prompt.failure);
}

test "a closed window holds the request a refreshed sign-in sends again, which never reaches the provider" {
    defer RequestRecovery.resetClosingForTest();
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .unauthorized, .err_body = "{\"error\":{\"message\":\"expired\"}}" },
        .{ .content = "MUST_NOT_RUN" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    // The window closes while the first request is on the wire, before the
    // gateway refuses its login.
    const CloseOnFirstRequest = struct {
        var requests: usize = 0;
        fn observe(_: agent_stream_provider.ModelRequest) !void {
            requests += 1;
            if (requests == 1) _ = RequestRecovery.closeActive();
        }
    };
    CloseOnFirstRequest.requests = 0;
    gateway.observe_request = CloseOnFirstRequest.observe;
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.enable_session_log = true;
    hooks.enable_recovery_record = true;
    // Another fx process stored a new token, so the request is sent again
    // with it.
    hooks.credential_refresh_tokens = &.{ "read-before-401", "stored-by-other-fx", "must-not-use" };
    var prompt = ClosingPrompt{ .gateway = &gateway, .hooks = &hooks, .fx_login = true };
    const thread = try std.Thread.spawn(.{}, ClosingPrompt.run, .{&prompt});
    prompt.waitHeldOrDone();
    const requests = gateway.request_bodies.items.len;
    RequestRecovery.resetClosingForTest();
    thread.join();

    // NoStepAfterClose: the refreshed sign-in's second send never reached
    // the provider.
    try std.testing.expectEqual(@as(usize, 1), requests);
    try std.testing.expectEqual(@as(?anyerror, null), prompt.failure);
}

test "processQueuedPrompt leaves a failed turn to a store that ends it itself" {
    var hooks = FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer hooks.deinit();
    const completions = [_]FakeCompletion{.{ .status = .bad_request, .err_body = "bad request" }};
    var gateway = FakeGateway.init(hooks.alloc, &completions);
    defer gateway.deinit();
    // The libfx journal takes the turn only as its recovery checkpoint and
    // ends a failed one without a history entry (`turn_progress_cleared`).
    hooks.enable_recovery_checkpoint = true;
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());
    try std.testing.expect(hooks.recovery_checkpoint_calls > 0);
    try std.testing.expectEqual(@as(usize, 0), hooks.history_turns.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt saves nothing for a failed turn that never reached the log" {
    var hooks = FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer hooks.deinit();
    const completions = [_]FakeCompletion{.{ .status = .bad_request, .err_body = "bad request" }};
    var gateway = FakeGateway.init(hooks.alloc, &completions);
    defer gateway.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.provider = .google;
    job.credential_source = .gemini_api_key;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);
    try std.testing.expectEqual(@as(usize, 0), hooks.history_turns.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt reports a subagent's account failure as its HTTP error, so its parent learns why" {
    var hooks = FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer hooks.deinit();

    try std.testing.expectEqual(@as(usize, 1), try runAccountChangeFailure(&hooks, .subagent));
    try std.testing.expect(needUserText(&hooks) == null);
    try std.testing.expectEqual(@as(usize, 0), hooks.interactive_notices.items.len);
    try std.testing.expectEqual(std.http.Status.forbidden, hooks.http_status.?);
    try std.testing.expect(std.mem.find(u8, hooks.http_detail.?, no_plan_message) != null);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt waits for a sign-in after an expired login and resends with the new credential" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .unauthorized, .err_body = "{\"error\":{\"message\":\"token expired\"}}" },
        .{ .content = "signed in answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    // The store still holds the rejected token, and the refresh token is
    // rejected, so only a new sign-in helps.
    hooks.credential_refresh_tokens = &.{ "token-before", "token-before", "token-after" };
    hooks.credential_refresh_fail_force = true;
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    hooks.continue_on_need_user = &continue_flag;
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    var job = fixture.job();
    job.credential_source = .fx_login;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqualStrings("Sign-in expired · waiting 0s · next try in 3m 00s", needUserText(&hooks).?);
    const modes = hooks.credential_refresh_modes.items;
    try std.testing.expectEqualSlices(runtime_deps.CredentialRefreshMode, &.{ .if_needed, .reload, .force, .reload }, modes);
    // Only the forced refresh names a rejected token: the one the 401 refused.
    const rejected = hooks.credential_refresh_rejected.items;
    try std.testing.expect(rejected[0] == null and rejected[1] == null and rejected[3] == null);
    try std.testing.expectEqualStrings("token-before", rejected[2].?);
    try std.testing.expectEqualStrings("token-before", gateway.request_api_keys.items[0]);
    try std.testing.expectEqualStrings("token-after", gateway.request_api_keys.items[1]);
    // The gateway's reason shows once while fx waits for the sign-in.
    try std.testing.expectEqual(@as(usize, 1), hooks.system_notices.items.len);
    try std.testing.expect(std.mem.find(u8, hooks.system_notices.items[0], "token expired") != null);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

fn waitingTextStarting(hooks: *const FakeAgentRuntimeDeps, prefix: []const u8) bool {
    for (hooks.route_recovery_statuses.items) |*status| {
        if (status.kind == .waiting and std.mem.startsWith(u8, status.text.slice(), prefix)) return true;
    }
    return false;
}

test "processQueuedPrompt resends a login the gateway refuses after a refresh that worked, without a sign-in" {
    const alloc = std.testing.allocator;
    const refused = "{\"error\":{\"message\":\"refused for now\"}}";
    // Two refused waits: the first send and its replay, then the resend
    // and its replay.
    const completions = [_]FakeCompletion{
        .{ .status = .unauthorized, .err_body = refused },
        .{ .status = .unauthorized, .err_body = refused },
        .{ .status = .unauthorized, .err_body = refused },
        .{ .status = .unauthorized, .err_body = refused },
        .{ .content = "accepted answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    // Each 401's reload finds the refused token still stored, so fx forces
    // a refresh, and the refresh works.
    hooks.credential_refresh_tokens = &.{ "token-before", "token-before", "token-after", "token-after", "token-after", "token-after", "token-after" };
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    var job = fixture.job();
    job.credential_source = .fx_login;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 5), gateway.request_models.items.len);
    try std.testing.expectEqualStrings("token-before", gateway.request_api_keys.items[0]);
    for (gateway.request_api_keys.items[1..]) |key| try std.testing.expectEqualStrings("token-after", key);
    // No sign-in: the login just refreshed is good.
    try std.testing.expect(needUserText(&hooks) == null);
    try std.testing.expect(waitingTextStarting(&hooks, "Gateway refused the login · retrying in "));
    // Each resend reads the stored login again, and its 401 reads it once
    // more and forces a refresh of its own while the store still holds the
    // refused token, so the login is checked again on every resend.
    try std.testing.expectEqualSlices(runtime_deps.CredentialRefreshMode, &.{ .if_needed, .reload, .force, .reload, .reload, .force, .reload }, hooks.credential_refresh_modes.items);
    // The reason shows once, not once per resend.
    try std.testing.expectEqual(@as(usize, 1), hooks.system_notices.items.len);
    try std.testing.expect(std.mem.find(u8, hooks.system_notices.items[0], "refused for now") != null);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt sends a refused request again with the team a reload returns" {
    const alloc = std.testing.allocator;
    const refused = "{\"error\":{\"message\":\"not allowed for this team\"}}";
    // The first send and its replay are refused for the first team. The
    // reload before the resend finds the login on another team, as after a
    // team choice while the request waited.
    const completions = [_]FakeCompletion{
        .{ .status = .unauthorized, .err_body = refused },
        .{ .status = .unauthorized, .err_body = refused },
        .{ .content = "accepted answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    // The 401's reload finds the refused token still stored, so fx forces a
    // refresh, which keeps the team.
    hooks.credential_refresh_tokens = &.{ "token-before", "token-before", "token-after", "token-team-b" };
    hooks.credential_refresh_teams = &.{ null, null, "team_a", "team_b" };
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    var job = fixture.job();
    job.credential_source = .fx_login;
    var team = "team_a".*;
    var label = "team-a".*;
    job.gateway_team = &team;
    job.gateway_team_label = &label;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqualSlices(runtime_deps.CredentialRefreshMode, &.{ .if_needed, .reload, .force, .reload }, hooks.credential_refresh_modes.items);
    try std.testing.expectEqual(@as(usize, 3), gateway.request_teams.items.len);
    // A refresh that keeps the team, or returns none, changes nothing.
    try std.testing.expectEqualStrings("team_a", gateway.request_teams.items[0].?);
    try std.testing.expectEqualStrings("team_a", gateway.request_teams.items[1].?);
    try std.testing.expectEqualStrings("team_b", gateway.request_teams.items[2].?);
    try std.testing.expectEqualStrings("token-team-b", gateway.request_api_keys.items[2]);
    // With the reason, the wait named the team fx sent and how to change it.
    try std.testing.expectEqual(@as(usize, 2), hooks.system_notices.items.len);
    try std.testing.expect(std.mem.find(u8, hooks.system_notices.items[0], "not allowed for this team") != null);
    try std.testing.expectEqualStrings(
        "fx sent this request for the Vercel team team-a.\n└ Wrong team? Press Esc twice, run /login, choose another team, and send it again.",
        hooks.system_notices.items[1],
    );
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt keeps the request's team when no refresh runs" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "accepted answer" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    // No refresh token: the refresh skips, as for a login verified recently.
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.credential_source = .fx_login;
    var team = "team_a".*;
    job.gateway_team = &team;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqualSlices(runtime_deps.CredentialRefreshMode, &.{.if_needed}, hooks.credential_refresh_modes.items);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_teams.items.len);
    try std.testing.expectEqualStrings("team_a", gateway.request_teams.items[0].?);
}

test "processQueuedPrompt names a refused login's team by its id when the login has no slug" {
    const alloc = std.testing.allocator;
    const refused = "{\"error\":{\"message\":\"not allowed for this team\"}}";
    const completions = [_]FakeCompletion{
        .{ .status = .unauthorized, .err_body = refused },
        .{ .status = .unauthorized, .err_body = refused },
        .{ .content = "accepted answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.credential_refresh_tokens = &.{ "token-before", "token-after", "token-after" };
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    var job = fixture.job();
    job.credential_source = .fx_login;
    var team = "team_a".*;
    job.gateway_team = &team;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), hooks.system_notices.items.len);
    try std.testing.expect(std.mem.find(u8, hooks.system_notices.items[1], "for the Vercel team team_a.\n└ Wrong team?") != null);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt names a refused login's team by its id when its slug is not a team name" {
    const alloc = std.testing.allocator;
    const refused = "{\"error\":{\"message\":\"not allowed for this team\"}}";
    const completions = [_]FakeCompletion{
        .{ .status = .unauthorized, .err_body = refused },
        .{ .status = .unauthorized, .err_body = refused },
        .{ .content = "accepted answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.credential_refresh_tokens = &.{ "token-before", "token-after", "token-after" };
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    var job = fixture.job();
    job.credential_source = .fx_login;
    var team = "team_a".*;
    // A saved login's slug is not checked when it loads.
    var label = "\x1b]2;title\x07\x1b[2J".*;
    job.gateway_team = &team;
    job.gateway_team_label = &label;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), hooks.system_notices.items.len);
    try std.testing.expectEqualStrings(
        "fx sent this request for the Vercel team team_a.\n└ Wrong team? Press Esc twice, run /login, choose another team, and send it again.",
        hooks.system_notices.items[1],
    );
}

test "processQueuedPrompt names no team for a refused login whose slug and id are not team names" {
    const alloc = std.testing.allocator;
    const refused = "{\"error\":{\"message\":\"not allowed for this team\"}}";
    const completions = [_]FakeCompletion{
        .{ .status = .unauthorized, .err_body = refused },
        .{ .status = .unauthorized, .err_body = refused },
        .{ .content = "accepted answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.credential_refresh_tokens = &.{ "token-before", "token-after", "token-after" };
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    var job = fixture.job();
    job.credential_source = .fx_login;
    var team = "team a\x07".*;
    var label = "\xe2\x80\xaeslug".*;
    job.gateway_team = &team;
    job.gateway_team_label = &label;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), hooks.system_notices.items.len);
    try std.testing.expectEqualStrings(
        "fx sent this request for this login's Vercel team.\n└ Wrong team? Press Esc twice, run /login, choose another team, and send it again.",
        hooks.system_notices.items[1],
    );
}

test "processQueuedPrompt sends each of many refused resends with the team its reload returned" {
    const alloc = std.testing.allocator;
    const rounds = 100;
    const refused = "{\"error\":{\"message\":\"not allowed for this team\"}}";
    // Each round is a send and its replay, both refused. The 401's reload
    // finds the refused token still stored, so fx forces a refresh, which
    // keeps the team. Every reload before a resend returns one of three
    // teams, or none, so the team changes on most resends and stays on some.
    var completions: [2 * rounds + 1]FakeCompletion = undefined;
    for (completions[0 .. 2 * rounds]) |*completion| completion.* = .{ .status = .unauthorized, .err_body = refused };
    completions[2 * rounds] = .{ .content = "accepted answer" };
    const team_names = [_][]const u8{ "team_0", "team_1", "team_2" };
    var tokens: [3 * rounds + 1][]const u8 = undefined;
    var teams: [3 * rounds + 1]?[]const u8 = undefined;
    // What each round's two requests must send.
    var expected: [rounds + 1][]const u8 = undefined;
    expected[0] = "team_start";
    for (&tokens) |*token| token.* = "token";
    teams[0] = null;
    for (0..rounds) |round| {
        // The reload and the forced refresh after the first 401 keep the team.
        teams[1 + 3 * round] = null;
        teams[2 + 3 * round] = null;
        const next: ?[]const u8 = if (round % 4 == 3) null else team_names[round % 3];
        teams[3 + 3 * round] = next;
        expected[round + 1] = next orelse expected[round];
    }
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.credential_refresh_tokens = &tokens;
    hooks.credential_refresh_teams = &teams;
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    var job = fixture.job();
    job.credential_source = .fx_login;
    var team = "team_start".*;
    job.gateway_team = &team;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2 * rounds + 1), gateway.request_teams.items.len);
    for (0..rounds) |round| {
        try std.testing.expectEqualStrings(expected[round], gateway.request_teams.items[2 * round].?);
        try std.testing.expectEqualStrings(expected[round], gateway.request_teams.items[2 * round + 1].?);
    }
    try std.testing.expectEqualStrings(expected[rounds], gateway.request_teams.items[2 * rounds].?);
    // The reason and the team show once, not once per resend.
    try std.testing.expectEqual(@as(usize, 2), hooks.system_notices.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt replays a 401 with the team its forced refresh returns" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .unauthorized, .err_body = "{\"error\":{\"message\":\"token expired\"}}" },
        .{ .content = "accepted answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    // The 401's reload finds the refused token still stored, so fx forces a
    // refresh, which returns the login on another team.
    hooks.credential_refresh_tokens = &.{ "token-before", "token-before", "token-team-b" };
    hooks.credential_refresh_teams = &.{ null, null, "team_b" };
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.credential_source = .fx_login;
    var team = "team_a".*;
    job.gateway_team = &team;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqualSlices(runtime_deps.CredentialRefreshMode, &.{ .if_needed, .reload, .force }, hooks.credential_refresh_modes.items);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_teams.items.len);
    try std.testing.expectEqualStrings("team_a", gateway.request_teams.items[0].?);
    // The replay sends the refreshed key and the refreshed login's team together.
    try std.testing.expectEqualStrings("team_b", gateway.request_teams.items[1].?);
    try std.testing.expectEqualStrings("token-team-b", gateway.request_api_keys.items[1]);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt waiting for a sign-in resends with the login another fx process saved" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .unauthorized, .err_body = "{\"error\":{\"message\":\"token expired\"}}" },
        .{ .content = "answer on the other login" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    // The refused token is stored and its refresh is refused. Nobody signs in
    // here; another fx process has saved a new login.
    hooks.credential_refresh_tokens = &.{ "token-before", "token-before", "token-after" };
    hooks.credential_refresh_fail_force = true;
    hooks.credential_stored_token = "token-after";
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    var job = fixture.job();
    job.credential_source = .fx_login;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expect(std.mem.startsWith(u8, needUserText(&hooks).?, "Sign-in expired · waiting "));
    try std.testing.expect(hooks.credential_stored_reads >= 1);
    try std.testing.expectEqualStrings("token-before", gateway.request_api_keys.items[0]);
    try std.testing.expectEqualStrings("token-after", gateway.request_api_keys.items[1]);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt waits for a sign-in when a refused login's refresh stops working" {
    const alloc = std.testing.allocator;
    const refused = "{\"error\":{\"message\":\"refused for now\"}}";
    const completions = [_]FakeCompletion{
        .{ .status = .unauthorized, .err_body = refused },
        .{ .status = .unauthorized, .err_body = refused },
        .{ .status = .unauthorized, .err_body = refused },
        .{ .content = "signed in answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    // Each 401's reload finds the refused token still stored. The first
    // forced refresh works; the refresh token is revoked before the resend,
    // so the second finds nothing.
    hooks.credential_refresh_tokens = &.{ "token-before", "token-before", "token-after", "token-after", "token-after", "token-after" };
    hooks.credential_refresh_force_successes = 1;
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    hooks.continue_on_need_user = &continue_flag;
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    var job = fixture.job();
    job.credential_source = .fx_login;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 4), gateway.request_models.items.len);
    try std.testing.expect(waitingTextStarting(&hooks, "Gateway refused the login · retrying in "));
    const asked = needUserText(&hooks) orelse return error.TestExpectedSignInWait;
    try std.testing.expect(std.mem.startsWith(u8, asked, "Sign-in expired · waiting "));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(runtime_deps.CredentialRefreshMode, hooks.credential_refresh_modes.items, &.{.force}));
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt waits for a sign-in on a subscription 401 after a refresh that worked" {
    const alloc = std.testing.allocator;
    for ([_]types.CredentialSource{ .chatgpt_subscription, .grok_subscription }) |source| {
        const refused = "{\"error\":{\"message\":\"subscription refused\"}}";
        const completions = [_]FakeCompletion{
            .{ .status = .unauthorized, .err_body = refused },
            .{ .status = .unauthorized, .err_body = refused },
            .{ .content = "signed in answer" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.credential_refresh_tokens = &.{ "token-before", "token-after" };
        var fixture = PromptFixture{};
        var continue_flag: std.atomic.Value(bool) = .init(false);
        hooks.continue_on_need_user = &continue_flag;
        var config = fixture.config();
        config.recovery_continue_flag = &continue_flag;
        var job = fixture.job();
        job.credential_source = source;

        try runFakePrompt(&gateway, &hooks, config, job);

        // Only an fx login on AI Gateway retries a refused login; a
        // subscription signs in again, as before, and shows no provider
        // error while it waits.
        try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
        try std.testing.expect(!waitingTextStarting(&hooks, "Gateway refused the login"));
        try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
        const asked = needUserText(&hooks) orelse return error.TestExpectedSignInWait;
        try std.testing.expect(std.mem.startsWith(u8, asked, "Sign-in expired · waiting "));
        try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
    }
}

test "processQueuedPrompt resends after a sign-in during a sign-in resend that then gets a gateway error" {
    const alloc = std.testing.allocator;
    var continue_flag: std.atomic.Value(bool) = .init(false);
    const completions = [_]FakeCompletion{
        .{ .status = .unauthorized, .err_body = "{\"error\":{\"message\":\"token expired\"}}" },
        // The wait's own resend: the user signs in while it is on the wire,
        // and the gateway answers 503.
        .{ .status = .service_unavailable, .err_body = "{\"error\":{\"message\":\"try later\"}}", .set_before_answer = &continue_flag },
        .{ .content = "answer after the sign-in" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.credential_refresh_tokens = &.{"token-before"};
    hooks.credential_refresh_fail_force = true;
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    var job = fixture.job();
    job.credential_source = .fx_login;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt ends the turn on a refused login after a refresh when the host cannot ask" {
    const alloc = std.testing.allocator;
    const refused = "{\"error\":{\"message\":\"refused for now\"}}";
    const completions = [_]FakeCompletion{
        .{ .status = .unauthorized, .err_body = refused },
        .{ .status = .unauthorized, .err_body = refused },
        .{ .content = "MUST_NOT_RUN" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.credential_refresh_tokens = &.{ "token-before", "token-after" };
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.credential_source = .fx_login;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expect(!waitingTextStarting(&hooks, "Gateway refused the login"));
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}

test "a cancel during a sign-in wait's own resend saves the line its host decided" {
    const alloc = std.testing.allocator;
    const expired = "{\"error\":{\"message\":\"token expired\"}}";
    for ([_]types.CancelQuestion{ .none, .ask }) |decided| {
        // The login expired, so the request waits for a sign-in; the person
        // stops it while the wait's own resend is on the wire.
        const completions = [_]FakeCompletion{
            .{ .status = .unauthorized, .err_body = expired },
            .{ .status = .unauthorized, .err_body = expired },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.credential_refresh_tokens = &.{"token-before"};
        hooks.credential_refresh_fail_force = true;
        hooks.cancel_question = decided;
        var fixture = PromptFixture{};
        hooks.cancel_on_need_user = &fixture.cancel_flag;
        hooks.cancel_on_need_user_text = "trying again";
        var continue_flag: std.atomic.Value(bool) = .init(false);
        var config = fixture.config();
        config.recovery_continue_flag = &continue_flag;
        var job = fixture.job();
        job.credential_source = .fx_login;

        try runFakePrompt(&gateway, &hooks, config, job);

        const last = hooks.history_turns.items[hooks.history_turns.items.len - 1];
        try std.testing.expect(last == .interrupted);
        // The saved turn keeps what the live line asked, so a resume shows
        // the same line.
        try std.testing.expectEqual(decided, last.interrupted.cancel_question);
    }
}

test "processQueuedPrompt waiting for a sign-in resends on its own and finishes when the login works again" {
    const alloc = std.testing.allocator;
    const expired = "{\"error\":{\"message\":\"token expired\"}}";
    const completions = [_]FakeCompletion{
        .{ .status = .unauthorized, .err_body = expired },
        .{ .status = .unauthorized, .err_body = expired },
        .{ .content = "answer once the login works" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.credential_refresh_tokens = &.{"token-before"};
    // No refresh works and nobody signs in: only the timed resends happen.
    hooks.credential_refresh_fail_force = true;
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    var job = fixture.job();
    job.credential_source = .fx_login;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try std.testing.expect(std.mem.startsWith(u8, needUserText(&hooks).?, "Sign-in expired · waiting "));
    // The timed resends kept the sign-in status: no retry status between them.
    for (hooks.route_recovery_statuses.items) |*status| {
        try std.testing.expect(status.kind != .retrying);
    }
    // The reason shows once across both waits.
    try std.testing.expectEqual(@as(usize, 1), hooks.system_notices.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt keeps the sign-in notice for a credential that /login cannot repair" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .unauthorized, .err_body = "{\"error\":{\"message\":\"invalid key\"}}" },
        .{ .content = "MUST_NOT_RUN" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    var job = fixture.job();
    job.credential_source = .ai_gateway_api_key;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expect(needUserText(&hooks) == null);
    try std.testing.expectEqual(std.http.Status.unauthorized, hooks.http_status.?);
}

const out_of_credits_body =
    \\{"error":{"code":"credit_card_required","message":"Buy credits to use AI Gateway."}}
;

test "processQueuedPrompt asks the out-of-credits picker and resends after credits are added" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .forbidden, .err_body = out_of_credits_body },
        .{ .content = "paid answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    const choices = [_]runtime_deps.OutOfCreditsChoice{.retry};
    hooks.out_of_credits_choices = &choices;
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 1), hooks.out_of_credits_count);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqualStrings("Out of credits", needUserText(&hooks).?);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt hands the prompt back and opens the model picker when the user switches models" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .too_many_requests, .err_body = "{\"error\":{\"code\":\"insufficient_quota\",\"message\":\"quota used up\"}}" },
        .{ .content = "MUST_NOT_RUN" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    const choices = [_]runtime_deps.OutOfCreditsChoice{.switch_model};
    hooks.out_of_credits_choices = &choices;
    hooks.record_restored_prompt = true;
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    const job = fixture.job();

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    var restored_buf: [256]u8 = undefined;
    const restored = try std.mem.print(&restored_buf, "give_back_prompt:{s}", .{job.prompt});
    // The prompt is back before the picker opens, so the picker keeps it.
    const restore_index = logIndex(&hooks, restored).?;
    const picker_index = logIndex(&hooks, "event:open_model_picker").?;
    try std.testing.expect(restore_index < picker_index);
    // Shown while the picker was up, and not again when the turn ended.
    try expectWaitingReason(&hooks, "quota used up");
}

test "processQueuedPrompt opens the provider picker for an AI Gateway 402 and ends the wait on a switch" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{
            .status = .payment_required,
            .err_body = "{\"error\":{\"message\":\"AI Gateway requires a positive credit balance for all requests (including BYOK requests). Buy AI Gateway Credit at vercel.com.\",\"type\":\"insufficient_funds\"}}",
        },
        .{ .content = "MUST_NOT_RUN" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    const choices = [_]runtime_deps.OutOfCreditsChoice{.switch_provider};
    hooks.out_of_credits_choices = &choices;
    hooks.record_restored_prompt = true;
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var end_flag: std.atomic.Value(bool) = .init(false);
    hooks.continue_on_need_user = &end_flag;
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    config.recovery_end_flag = &end_flag;
    const job = fixture.job();

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.out_of_credits_count);
    try std.testing.expectEqualStrings("Out of credits", needUserText(&hooks).?);
    try expectWaitingReason(&hooks, "AI Gateway requires a positive credit balance");
    var restored_buf: [256]u8 = undefined;
    const restored = try std.mem.print(&restored_buf, "give_back_prompt:{s}", .{job.prompt});
    // The picker opens while the request waits; the switch then hands the
    // prompt back.
    const picker_index = logIndex(&hooks, "event:open_provider_picker").?;
    const restore_index = logIndex(&hooks, restored).?;
    try std.testing.expect(picker_index < restore_index);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt opens the provider picker at the Google plan's monthly allowance and ends the wait on a switch" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{
            .status = .too_many_requests,
            .daily_limit = true,
            .err_body = "Monthly Google AI Ultra plan allowance used up.",
            .retry_after_seconds = 86_400,
        },
        .{ .content = "MUST_NOT_RUN" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    const choices = [_]runtime_deps.DailyLimitChoice{.switch_provider};
    hooks.daily_limit_choices = &choices;
    hooks.record_restored_prompt = true;
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var end_flag: std.atomic.Value(bool) = .init(false);
    hooks.continue_on_need_user = &end_flag;
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    config.recovery_end_flag = &end_flag;
    var job = fixture.job();
    job.provider = .google;
    job.credential_source = .google_subscription;
    job.model = @constCast("gemini-4-hydrogen");

    try runFakePrompt(&gateway, &hooks, config, job);

    // One request to Google, and none after the switch.
    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.daily_limit_count);
    var restored_buf: [256]u8 = undefined;
    const restored = try std.mem.print(&restored_buf, "give_back_prompt:{s}", .{job.prompt});
    // The picker opens while the request waits; the switch then hands the
    // prompt back.
    const picker_index = logIndex(&hooks, "event:open_provider_picker").?;
    const restore_index = logIndex(&hooks, restored).?;
    try std.testing.expect(picker_index < restore_index);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt handles Google daily limit on plan and api-key routes without retry" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{
            .status = .too_many_requests,
            .daily_limit = true,
            .err_body = "Daily limit reached for gemini-4-hydrogen; resets in 5 h 18 min. Switch models or try again after reset.",
            .retry_after_seconds = 19_104,
        },
        .{ .content = "MUST_NOT_RUN" },
    };

    // Plan route offers Use a Gemini API key, restores prompt, and opens /provider google api-key.
    {
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        const choices = [_]runtime_deps.DailyLimitChoice{.use_api_key};
        hooks.daily_limit_choices = &choices;
        hooks.record_restored_prompt = true;
        var fixture = PromptFixture{};
        var continue_flag: std.atomic.Value(bool) = .init(false);
        var config = fixture.config();
        config.recovery_continue_flag = &continue_flag;
        var job = fixture.job();
        job.provider = .google;
        job.credential_source = .google_subscription;
        job.model = @constCast("gemini-4-hydrogen");

        try runFakePrompt(&gateway, &hooks, config, job);

        try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
        try std.testing.expectEqual(@as(usize, 1), hooks.daily_limit_count);
        try std.testing.expectEqual(@as(?bool, true), hooks.daily_limit_last_offer_api_key);
        try std.testing.expectEqualStrings("Usage limit reached · resets in 5 h 18 min", needUserText(&hooks).?);
        var restored_buf: [256]u8 = undefined;
        const restored = try std.mem.print(&restored_buf, "give_back_prompt:{s}", .{job.prompt});
        const restore_index = logIndex(&hooks, restored).?;
        const picker_index = logIndex(&hooks, "event:open_google_api_key_picker").?;
        try std.testing.expect(restore_index < picker_index);
    }

    // API key route does not offer Use a Gemini API key.
    {
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        const choices = [_]runtime_deps.DailyLimitChoice{.switch_model};
        hooks.daily_limit_choices = &choices;
        hooks.record_restored_prompt = true;
        var fixture = PromptFixture{};
        var continue_flag: std.atomic.Value(bool) = .init(false);
        var config = fixture.config();
        config.recovery_continue_flag = &continue_flag;
        var job = fixture.job();
        job.provider = .google;
        job.credential_source = .gemini_api_key;
        job.model = @constCast("gemini-4-hydrogen");

        try runFakePrompt(&gateway, &hooks, config, job);

        try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
        try std.testing.expectEqual(@as(usize, 1), hooks.daily_limit_count);
        try std.testing.expectEqual(@as(?bool, false), hooks.daily_limit_last_offer_api_key);
        try std.testing.expect(logIndex(&hooks, "event:open_model_picker") != null);
    }
}

test "a subagent's request at a daily limit goes on at once on the model the person picked" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{
            .status = .too_many_requests,
            .daily_limit = true,
            .err_body = "Daily limit reached for gemini-4-hydrogen; resets in 1 s.",
            .retry_after_seconds = 1,
        },
        .{ .content = "Done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    const choices = [_]runtime_deps.DailyLimitChoice{.switch_model};
    hooks.daily_limit_choices = &choices;
    hooks.continue_model = switch_claude;
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var pick_flag: std.atomic.Value(bool) = .init(false);
    // The view's picker answers while the card waits
    // (`session_commands.zig`, `requestRecoveryModelPick`).
    hooks.continue_on_need_user = &pick_flag;
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    config.recovery_model_pick_flag = &pick_flag;
    config.origin = .subagent;
    var job = fixture.job();
    job.provider = .google;
    job.credential_source = .gemini_api_key;
    job.model = @constCast("gemini-4-hydrogen");

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    // The resend is the person's pick, not the reset's resend on the model
    // that hit the limit.
    try std.testing.expectEqualStrings(switch_claude, gateway.request_models.items[1]);
}

/// Makes `config` a subagent's request whose wait the person answers by
/// picking `model` once the wait's wording holds `pick_text`, as the view's
/// picker does (`session_commands.zig` continueWaitingRequest).
fn pickForSubagentWait(
    hooks: *FakeAgentRuntimeDeps,
    config: *runtime_config.Config,
    continue_flag: *std.atomic.Value(bool),
    pick_flag: *std.atomic.Value(bool),
    model: []const u8,
    pick_text: ?[]const u8,
) void {
    hooks.continue_model = model;
    hooks.pick_on_need_user = pick_flag;
    hooks.pick_on_need_user_text = pick_text;
    config.recovery_continue_flag = continue_flag;
    config.recovery_model_pick_flag = pick_flag;
    config.origin = .subagent;
}

/// The models of the gateway's requests, in order, are `expected`.
fn expectRequestModels(gateway: *const FakeGateway, expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, gateway.request_models.items.len);
    for (expected, gateway.request_models.items) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "a subagent's request past the content filter's resends goes on at once on the model the person picked" {
    const alloc = std.testing.allocator;
    const blocked: FakeCompletion = .{
        .finish_reason = .content_filter,
        .provider_failure_detail = "content_filter: filtered",
    };
    const completions = [_]FakeCompletion{ blocked, blocked, blocked, blocked, .{ .content = "Done" } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var pick_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    pickForSubagentWait(&hooks, &config, &continue_flag, &pick_flag, switch_claude, null);
    const job = fixture.job();

    try runFakePrompt(&gateway, &hooks, config, job);

    try expectRequestModels(&gateway, &.{ job.model, job.model, job.model, job.model, switch_claude });
}

test "a subagent's request fx could not send goes on at once on the model the person picked" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .pre_admission_error = error.TestProviderSerializationFailed },
        .{ .content = "Done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var pick_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    pickForSubagentWait(&hooks, &config, &continue_flag, &pick_flag, switch_claude, null);
    const job = fixture.job();

    try runFakePrompt(&gateway, &hooks, config, job);

    try expectRequestModels(&gateway, &.{ job.model, switch_claude });
}

/// A subagent's request on an fx login that expired: it waits for a
/// sign-in, and the person picks `switch_claude` while the wait's own
/// resend is on the wire. That resend gets `resend_failure`.
fn runPickDuringSignInResend(gateway: *FakeGateway, hooks: *FakeAgentRuntimeDeps, fixture: *PromptFixture) !QueuedPrompt {
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var pick_flag: std.atomic.Value(bool) = .init(false);
    hooks.credential_refresh_tokens = &.{"token-before"};
    hooks.credential_refresh_fail_force = true;
    var config = fixture.config();
    // The sign-in status the resend keeps while it is on the wire.
    pickForSubagentWait(hooks, &config, &continue_flag, &pick_flag, switch_claude, "trying again");
    // A request that asks again, as fx did, ends the test instead of waiting.
    hooks.cancel_on_need_user = &fixture.cancel_flag;
    hooks.cancel_on_need_user_text = "rejected";
    var job = fixture.job();
    job.credential_source = .fx_login;
    try runFakePrompt(gateway, hooks, config, job);
    return job;
}

test "a model picked during a subagent's sign-in resend goes out on that model when the resend fails on the way" {
    const alloc = std.testing.allocator;
    const expired = "{\"error\":{\"message\":\"token expired\"}}";
    const completions = [_]FakeCompletion{
        .{ .status = .unauthorized, .err_body = expired },
        .{ .status = .internal_server_error, .err_body = "{\"error\":{\"message\":\"try later\"}}" },
        .{ .content = "Done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    const job = try runPickDuringSignInResend(&gateway, &hooks, &fixture);

    try expectRequestModels(&gateway, &.{ job.model, job.model, switch_claude });
}

test "a model picked during a subagent's sign-in resend goes out on that model when the old model rejects the resend" {
    const alloc = std.testing.allocator;
    const expired = "{\"error\":{\"message\":\"token expired\"}}";
    const completions = [_]FakeCompletion{
        .{ .status = .unauthorized, .err_body = expired },
        .{ .status = .bad_request, .err_body = "{\"error\":{\"message\":\"unsupported parameter\"}}" },
        .{ .content = "Done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    const job = try runPickDuringSignInResend(&gateway, &hooks, &fixture);

    try expectRequestModels(&gateway, &.{ job.model, job.model, switch_claude });
    try std.testing.expectEqualStrings("Done", hooks.finish_assistant_text.?);
}

test "a model picked during a subagent's sign-in resend goes out on that model when fx could not send the resend" {
    const alloc = std.testing.allocator;
    const expired = "{\"error\":{\"message\":\"token expired\"}}";
    const completions = [_]FakeCompletion{
        .{ .status = .unauthorized, .err_body = expired },
        .{ .pre_admission_error = error.TestProviderSerializationFailed },
        .{ .content = "Done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    const job = try runPickDuringSignInResend(&gateway, &hooks, &fixture);

    try expectRequestModels(&gateway, &.{ job.model, job.model, switch_claude });
    try std.testing.expectEqualStrings("Done", hooks.finish_assistant_text.?);
}

test "a model picked during a sign-in resend that then succeeds decides no later request of the turn" {
    const alloc = std.testing.allocator;
    const expired = "{\"error\":{\"message\":\"token expired\"}}";
    const calls = [_]ToolCall{toolCall("call_read", "read_file", "{\"path\":\"a\"}")};
    // The resend the pick waited on succeeds with a tool call, and the next
    // step's request is rejected and resent on Enter.
    const completions = [_]FakeCompletion{
        .{ .status = .unauthorized, .err_body = expired },
        .{ .tool_calls = &calls },
        .{ .status = .bad_request, .err_body = "{\"error\":{\"message\":\"unsupported parameter\"}}" },
        .{ .content = "Done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.credential_refresh_tokens = &.{"token-before"};
    hooks.credential_refresh_fail_force = true;
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var pick_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    pickForSubagentWait(&hooks, &config, &continue_flag, &pick_flag, switch_claude, "trying again");
    hooks.continue_on_need_user = &continue_flag;
    hooks.continue_on_need_user_text = "rejected";
    var job = fixture.job();
    job.credential_source = .fx_login;

    try runFakePrompt(&gateway, &hooks, config, job);

    // The Enter resends on the turn's model: the pick was for the sign-in
    // wait that the resend's answer ended (`tests/tla/subagent/ViewWaits.tla`
    // PickForItsWaitOnly).
    try expectRequestModels(&gateway, &.{ job.model, job.model, job.model, job.model });
}

test "processQueuedPrompt waits for the user when a request is still too long after compacting" {
    const alloc = std.testing.allocator;
    const model = "provider/still-too-long";
    const overflow_body =
        \\{"error":{"code":"context_length_exceeded","message":"maximum context length exceeded"}}
    ;
    const completions = [_]FakeCompletion{
        .{ .status = .bad_request, .err_body = overflow_body },
        .{ .content = test_support.compactionNotes("Compact the prior turn once.") },
        .{ .status = .bad_request, .err_body = overflow_body },
        .{ .content = "MUST_NOT_RUN" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.available_capability_overrides = &.{.{
        .model = model,
        .capabilities = .{ .context_window = 128_000, .max_output_tokens = 16_384 },
    }};
    defer hooks.deinit();
    var fixture = PromptFixture{};
    hooks.cancel_on_need_user = &fixture.cancel_flag;
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    var job = fixture.job();
    job.model = @constCast(model);
    var prior_calls = [_]ToolCall{toolCall("prior-read", "read_file", "{\"path\":\"notes.md\"}")};
    var prior_results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("prior-read"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("notes"),
        .output_bytes = 5,
        .stored_output_bytes = 5,
    }};
    var prior_steps = [_]types.ToolExecutionStep{.{ .tool_calls = &prior_calls, .tool_results = &prior_results }};
    var history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("prior user") },
        .assistant = @constCast("prior assistant"),
        .execution = .{ .tool_steps = &prior_steps },
    } }};
    job.history = &history;

    try runFakePrompt(&gateway, &hooks, config, job);

    // fx compacts once on its own and sends no extra request before asking.
    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try std.testing.expectEqualStrings(
        "Still too long after compacting · press Esc and shorten your message",
        needUserText(&hooks).?,
    );
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
}

test "processQueuedPrompt dropping Fast retries the same exact model" {
    const alloc = std.testing.allocator;
    const final_chunks = [_][]const u8{"Recovered without Fast"};
    const completions = [_]FakeCompletion{
        .{ .finish_reason = .provider_error, .provider_failure_detail = "fast route failed" },
        .{ .finish_reason = .provider_error, .provider_failure_detail = "fast route failed" },
        .{ .finish_reason = .provider_error, .provider_failure_detail = "fast route failed" },
        .{ .chunks = &final_chunks, .content = "Recovered without Fast" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("high")};
    const capability_overrides = [_]ModelCapabilityOverride{.{
        .model = "zai/glm-5.2",
        .capabilities = model_capabilities.resolveCapabilities(
            "zai/glm-5.2",
            .{
                .reasoning_efforts = .fromSlice(&efforts),
                .supports_fast_mode = true,
            },
        ),
    }};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.capability_overrides = &capability_overrides;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 1;
    var job = fixture.job();
    job.agent_settings.fast_mode = true;
    job.agent_settings.effort = types.ReasoningEffort.literal("high");
    job.model = @constCast("zai/glm-5.2");

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 4), gateway.request_models.items.len);
    for (gateway.request_models.items) |model| {
        try std.testing.expectEqualStrings("zai/glm-5.2", model);
    }
    try expectBodyContains(&gateway, 2, "\"providerOptions\":{\"gateway\":{\"speed\":\"fast\",\"caching\":\"auto\"}}");
    try expectRootFieldAbsent(&gateway, 0, "fast");
    try expectBodyContains(&gateway, 3, "\"providerOptions\":{\"gateway\":{\"caching\":\"auto\"}}");
    try std.testing.expectEqual(@as(usize, 1), hooks.capability_queries.items.len);
    try std.testing.expectEqualStrings("zai/glm-5.2", hooks.capability_queries.items[0]);
    try std.testing.expectEqual(@as(usize, 1), countText(&hooks, "Recovered without Fast"));
    try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
    try expectAnyModuleStatus(&hooks, .retrying, "Gateway error · retrying without Fast (try 4)");
    try expectRecovered(&hooks, 4);
}

test "processQueuedPrompt keeps retrying past the old budget without invoking route recovery" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .finish_reason = .provider_error, .provider_failure_detail = "route failed" },
        .{ .finish_reason = .provider_error, .provider_failure_detail = "route failed" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    var fixture = PromptFixture{};
    // Status-class failures retry patiently forever now; cancel is the user's
    // brake. Cancel when the second attempt's retry status publishes.
    hooks.cancel_on_auto_retry_status = &fixture.cancel_flag;
    hooks.cancel_on_auto_retry_attempt = 2;
    defer hooks.deinit();
    var config = fixture.config();
    config.gateway_retry_count = 1;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
    try std.testing.expect(hooks.route_recovery_statuses.items.len >= 1);
    try expectModuleStatus(&hooks, 0, .waiting, "Gateway error · retrying in ");
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
}

test "processQueuedPrompt stops nonretryable provider outcomes without releasing tools" {
    const alloc = std.testing.allocator;
    const chunks = [_][]const u8{"accepted partial response"};
    const calls = [_]ToolCall{toolCall("rejected_call", "read_file", "{\"path\":\"a.txt\"}")};
    const completions = [_]FakeCompletion{
        .{ .chunks = &chunks, .content = "accepted partial response", .finish_reason = .provider_error, .provider_failure_cause = .non_retryable, .provider_failure_detail = "invalid_prompt: request rejected", .tool_calls = &calls },
        .{ .content = "must not be requested" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();

    try std.testing.expectError(error.ModelError, runFakePrompt(&gateway, &hooks, config, fixture.job()));
    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.route_recovery_statuses.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.system_notices.items.len);
    try std.testing.expect(std.mem.find(u8, hooks.system_notices.items[0], "invalid_prompt: request rejected") != null);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    const interrupted = hooks.history_turns.items[0].interrupted;
    try std.testing.expectEqualStrings("accepted partial response", interrupted.assistant.?);
    try std.testing.expectEqual(@as(?types.InterruptedTerminalReason, .failed), interrupted.terminal_reason);
    try std.testing.expectEqual(@as(usize, 0), interrupted.execution.tool_steps.len);
}

test "processQueuedPrompt spacer newline also ends the prose before a question" {
    const alloc = std.testing.allocator;
    const chunks = [_][]const u8{"Using tool"};
    const read_calls = [_]ToolCall{toolCall("call_read", "read_file", "{\"path\":\"a\"}")};
    const ask_calls = [_]ToolCall{toolCall("call_ask", "ask_user_question", "{\"questions\":[]}")};
    const non_ask_completions = [_]FakeCompletion{
        .{ .chunks = &chunks, .content = "Using tool", .tool_calls = &read_calls },
        .{ .content = "Final" },
    };
    const ask_completions = [_]FakeCompletion{
        .{ .chunks = &chunks, .content = "Using tool", .tool_calls = &ask_calls },
        .{ .content = "Final" },
    };

    var non_ask_gateway = FakeGateway.init(alloc, &non_ask_completions);
    defer non_ask_gateway.deinit();
    var non_ask_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer non_ask_hooks.deinit();
    var fixture = PromptFixture{};
    try runFakePrompt(&non_ask_gateway, &non_ask_hooks, fixture.config(), fixture.job());
    try std.testing.expectEqual(@as(usize, 2), countText(&non_ask_hooks, "\n"));

    var ask_gateway = FakeGateway.init(alloc, &ask_completions);
    defer ask_gateway.deinit();
    var ask_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer ask_hooks.deinit();
    var ask_fixture = PromptFixture{};
    try runFakePrompt(&ask_gateway, &ask_hooks, ask_fixture.config(), ask_fixture.job());
    try std.testing.expectEqual(@as(usize, 2), countText(&ask_hooks, "\n"));
}

test "processQueuedPrompt uses configured tool choice only for first call" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_1", "read_file", "{\"path\":\"a\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "Final" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();
    fixture.settings.first_call_tool_choice = .none;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 0, "\"toolChoice\":{\"type\":\"none\"}");
    try expectBodyContains(&gateway, 1, "\"toolChoice\":{\"type\":\"auto\"}");
}

test "processQueuedPrompt omits blank assistant messages from silent-tool continuation" {
    const alloc = std.testing.allocator;
    const call_one = [_]ToolCall{toolCall("call_1", "read_file", "{\"path\":\"a\"}")};
    const call_two = [_]ToolCall{toolCall("call_2", "read_file", "{\"path\":\"b\"}")};
    for ([_]?[]const u8{ null, "", " ", "\t\r\n" }) |blank| {
        const completions = [_]FakeCompletion{
            .{ .tool_calls = &call_one },
            .{ .tool_calls = &call_two },
            .{ .content = blank },
            .{ .content = "Summary" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};

        try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

        try std.testing.expectEqual(@as(usize, 4), gateway.request_bodies.items.len);
        try expectGatewayPromptFinalUserText(&gateway, 3, "Summarize what you just did.");
        try expectBodyNotContains(&gateway, 3, "Done.");
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, gateway.request_bodies.items[3], .{});
        defer parsed.deinit();
        var assistant_count: usize = 0;
        for (parsed.value.object.get("prompt").?.array.items) |message| {
            if (!std.mem.eql(u8, message.object.get("role").?.string, "assistant")) continue;
            assistant_count += 1;
            const content = message.object.get("content").?.array.items;
            try std.testing.expectEqual(@as(usize, 1), content.len);
            try std.testing.expectEqualStrings("tool-call", content[0].object.get("type").?.string);
        }
        try std.testing.expectEqual(@as(usize, 2), assistant_count);
        try std.testing.expectEqual(@as(usize, 2), hooks.executed_names.items.len);
        try std.testing.expectEqual(@as(usize, 1), hooks.finalization_count);
        try std.testing.expectEqualStrings("Summary", hooks.finish_assistant_text.?);
    }
}

test "processQueuedPrompt preserves provider state during silent-tool continuation" {
    const StateObserver = struct {
        const state = "[{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{\"openai\":{\"reasoningEncryptedContent\":\"opaque\"}}}]";

        fn observe(request: agent_stream_provider.ModelRequest) !void {
            const last = request.messages[request.messages.len - 1];
            if (!std.mem.eql(u8, last.content orelse "", "Summarize what you just did.")) return;
            const previous = request.messages[request.messages.len - 2];
            try std.testing.expectEqual(types.ChatRole.assistant, previous.role);
            try std.testing.expectEqualStrings(" \n", previous.content.?);
            try std.testing.expectEqualStrings(state, if (previous.provider_replay) |value| value.parts_json else "");
            try std.testing.expectEqual(@as(usize, 0), previous.tool_calls.len);
        }
    };
    const alloc = std.testing.allocator;
    const call_one = [_]ToolCall{toolCall("call_1", "read_file", "{\"path\":\"a\"}")};
    const call_two = [_]ToolCall{toolCall("call_2", "read_file", "{\"path\":\"b\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &call_one },
        .{ .tool_calls = &call_two },
        .{ .content = " \n", .provider_state_json = StateObserver.state },
        .{ .content = "Summary" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    gateway.observe_request = StateObserver.observe;
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 4), gateway.request_bodies.items.len);
    try expectGatewayPromptFinalUserText(&gateway, 3, "Summarize what you just did.");
    try expectBodyContains(&gateway, 3, "\"reasoningEncryptedContent\":\"opaque\"");
    try std.testing.expectEqualStrings("Summary", hooks.finish_assistant_text.?);
    const steps = hooks.history_turns.items[0].assistant.execution.tool_steps;
    try std.testing.expectEqual(@as(usize, 3), steps.len);
    try std.testing.expectEqualStrings(StateObserver.state, steps[2].provider_replay.?.parts_json);
}

// A model that takes no cache markers, so request bodies compare as sent.
const unmarked_model = "openai/gpt-oss-120b";
const continuation_prompt = "Summarize what you just did.";
const empty_reply_prompt = "Your last reply had no text and no tool call.";
const reasoning_only_state =
    "[{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{\"openai\":{\"reasoningEncryptedContent\":\"opaque\"}}}]";

/// What a two-turn check scripts for the first turn's tool calls: what each
/// call hands back, and the feedback the user types as each one is approved.
const TurnScript = struct {
    exec_plans: []const test_support.FakeExecPlan = &.{},
    permission_feedback: []const []const u8 = &.{},
};

fn expectNextTurnExtendsLastRequest(
    completions: []const FakeCompletion,
    last_request: usize,
    prompt: []const u8,
) !void {
    try expectNextTurnExtendsLastRequestWith(.{}, completions, last_request, prompt);
}

/// Runs a turn on `completions`, whose request number `last_request` ends it
/// and carries `prompt`. Then runs a second turn over the history the first
/// saved, and fails unless the second turn's first request opens with all of
/// that request: the provider's prompt cache still covers it.
fn expectNextTurnExtendsLastRequestWith(
    script: TurnScript,
    completions: []const FakeCompletion,
    last_request: usize,
    prompt: []const u8,
) !void {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.exec_plans = script.exec_plans;
    hooks.permission_feedback = script.permission_feedback;
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast(unmarked_model);

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(last_request + 1, gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, last_request, prompt);

    const next_completions = [_]FakeCompletion{.{ .content = "Second answer" }};
    var next_gateway = FakeGateway.init(alloc, &next_completions);
    defer next_gateway.deinit();
    var next_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer next_hooks.deinit();
    var next_fixture = PromptFixture{};
    var next_job = next_fixture.job();
    next_job.model = @constCast(unmarked_model);
    next_job.prompt = @constCast("second prompt");
    next_job.history = hooks.history_turns.items;

    try runFakePrompt(&next_gateway, &next_hooks, next_fixture.config(), next_job);

    try std.testing.expectEqual(@as(usize, 1), next_gateway.request_bodies.items.len);
    try test_support.expectPromptExtends(
        gateway.request_bodies.items[last_request],
        next_gateway.request_bodies.items[0],
    );
}

test "the next turn extends the request that carried the continuation after a blank reply" {
    const call_one = [_]ToolCall{toolCall("call_1", "read_file", "{\"path\":\"a\"}")};
    const call_two = [_]ToolCall{toolCall("call_2", "read_file", "{\"path\":\"b\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &call_one },
        .{ .tool_calls = &call_two },
        .{ .content = " \n" },
        .{ .content = "Summary" },
    };
    try expectNextTurnExtendsLastRequest(&completions, 3, continuation_prompt);
}

test "the next turn extends the request that carried the continuation after a reasoning-only reply" {
    const call_one = [_]ToolCall{toolCall("call_1", "read_file", "{\"path\":\"a\"}")};
    const call_two = [_]ToolCall{toolCall("call_2", "read_file", "{\"path\":\"b\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &call_one },
        .{ .tool_calls = &call_two },
        .{ .content = " \n", .provider_state_json = reasoning_only_state },
        .{ .content = "Summary" },
    };
    try expectNextTurnExtendsLastRequest(&completions, 3, continuation_prompt);
}

test "the next turn extends a request after the continuation, when tool calls followed it" {
    const call_one = [_]ToolCall{toolCall("call_1", "read_file", "{\"path\":\"a\"}")};
    const call_two = [_]ToolCall{toolCall("call_2", "read_file", "{\"path\":\"b\"}")};
    const call_three = [_]ToolCall{toolCall("call_3", "read_file", "{\"path\":\"c\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &call_one },
        .{ .tool_calls = &call_two },
        .{ .content = " \n" },
        .{ .tool_calls = &call_three },
        .{ .content = "Summary" },
    };
    try expectNextTurnExtendsLastRequest(&completions, 4, continuation_prompt);
}

test "the next turn extends the request that carried the assistant-prefill recovery" {
    const calls = [_]ToolCall{toolCall("call_bad_prefill", "read_file", "{\"path\":\"a\",}")};
    const prefill_rejection =
        "{\"error\":{\"message\":\"AI_APICallError: This model does not support " ++
        "assistant message prefill. The conversation must end with a user message.\"}}";
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .status = .bad_request, .err_body = prefill_rejection },
        .{ .content = "Recovered after malformed call" },
    };
    try expectNextTurnExtendsLastRequest(&completions, 2, "Continue from the preceding tool result.");
}

test "the next turn extends the request that carried the empty-reply nudge on the first request" {
    const completions = [_]FakeCompletion{
        .{ .finish_reason = .other },
        .{ .content = "Answer" },
    };
    try expectNextTurnExtendsLastRequest(&completions, 1, empty_reply_prompt);
}

test "the next turn extends the request that carried the empty-reply nudge after a tool step" {
    const call_one = [_]ToolCall{toolCall("call_1", "read_file", "{\"path\":\"a\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &call_one },
        .{ .finish_reason = .other },
        .{ .content = "Answer" },
    };
    try expectNextTurnExtendsLastRequest(&completions, 2, empty_reply_prompt);
}

test "the next turn extends the request that carried a tool's notice" {
    const calls = [_]ToolCall{toolCall("call_1", "read_file", "{\"path\":\"a\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "Done reading" },
    };
    const plans = [_]test_support.FakeExecPlan{.{ .result = .{
        .model_output = "tool output",
        .system_notice = "continue with degraded visual evidence",
    } }};
    try expectNextTurnExtendsLastRequestWith(
        .{ .exec_plans = &plans },
        &completions,
        1,
        "continue with degraded visual evidence",
    );
}

test "a tool's notice follows every result of its step, in the request and in the next turn" {
    const calls = [_]ToolCall{
        toolCall("call_1", "read_file", "{\"path\":\"a\"}"),
        toolCall("call_2", "read_file", "{\"path\":\"b\"}"),
    };
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "Done reading" },
    };
    // The first call raises the notice: it waits for the second call's result.
    const plans = [_]test_support.FakeExecPlan{
        .{ .result = .{ .model_output = "first output", .system_notice = "notice from the first call" } },
        .{ .result = .{ .model_output = "second output" } },
    };
    try expectNextTurnExtendsLastRequestWith(.{ .exec_plans = &plans }, &completions, 1, "notice from the first call");

    var gateway = FakeGateway.init(std.testing.allocator, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer hooks.deinit();
    hooks.exec_plans = &plans;
    var fixture = PromptFixture{};
    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());
    try expectBodyContainsInOrder(&gateway, 1, &.{ "first output", "second output", "notice from the first call" });
}

test "a tool's notice and permission feedback keep one order in the request and in the next turn" {
    const calls = [_]ToolCall{
        toolCall("call_1", "read_file", "{\"path\":\"a\"}"),
        toolCall("call_2", "read_file", "{\"path\":\"b\"}"),
    };
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "Done reading" },
    };
    // The notice comes from the first call and the feedback is typed for the
    // second, and the other way round.
    const notice_first = [_]test_support.FakeExecPlan{
        .{ .result = .{ .model_output = "first output", .system_notice = "notice from the first call" } },
        .{ .result = .{ .model_output = "second output" } },
    };
    try expectNextTurnExtendsLastRequestWith(
        .{ .exec_plans = &notice_first, .permission_feedback = &.{ "", "feedback for the second call" } },
        &completions,
        1,
        "notice from the first call",
    );
    const notice_second = [_]test_support.FakeExecPlan{
        .{ .result = .{ .model_output = "first output" } },
        .{ .result = .{ .model_output = "second output", .system_notice = "notice from the second call" } },
    };
    try expectNextTurnExtendsLastRequestWith(
        .{ .exec_plans = &notice_second, .permission_feedback = &.{ "feedback for the first call", "" } },
        &completions,
        1,
        "notice from the second call",
    );
}

test "a tool's notice raised on the last step the limit allows is saved with the turn" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_1", "read_file", "{\"path\":\"a\"}")};
    const completions = [_]FakeCompletion{.{ .tool_calls = &calls }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.exec_plans = &.{.{ .result = .{
        .model_output = "tool output",
        .system_notice = "notice on the last step",
    } }};
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.agent_step_limit = 1;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);

    var next_gateway = FakeGateway.init(alloc, &.{.{ .content = "Second answer" }});
    defer next_gateway.deinit();
    var next_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer next_hooks.deinit();
    var next_fixture = PromptFixture{};
    var next_job = next_fixture.job();
    next_job.prompt = @constCast("second prompt");
    next_job.history = hooks.history_turns.items;
    try runFakePrompt(&next_gateway, &next_hooks, next_fixture.config(), next_job);
    try test_support.expectPromptExtends(gateway.request_bodies.items[0], next_gateway.request_bodies.items[0]);
    try expectBodyContainsInOrder(&next_gateway, 0, &.{ "tool output", "notice on the last step", "second prompt" });
}

test "the next turn extends the request after any placement of notices and feedback in a step" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var count: usize = 1;
    while (count <= 3) : (count += 1) {
        const calls = try arena.alloc(ToolCall, count);
        for (calls, 0..) |*call, index| {
            call.* = toolCall(
                try arena.print("call_{d}", .{index}),
                "read_file",
                try arena.print("{{\"path\":\"file_{d}\"}}", .{index}),
            );
        }
        const completions = [_]FakeCompletion{
            .{ .tool_calls = calls },
            .{ .content = "Done reading" },
        };
        const masks: usize = @as(usize, 1) << @intCast(count);
        var notices: usize = 0;
        while (notices < masks) : (notices += 1) {
            var feedback: usize = 0;
            while (feedback < masks) : (feedback += 1) {
                const plans = try arena.alloc(test_support.FakeExecPlan, count);
                const typed = try arena.alloc([]const u8, count);
                var first_notice: []const u8 = "";
                for (plans, typed, 0..) |*plan, *text, index| {
                    const notice: ?[]const u8 = if (notices & (@as(usize, 1) << @intCast(index)) != 0)
                        try arena.print("notice from call {d}", .{index})
                    else
                        null;
                    if (notice != null and first_notice.len == 0) first_notice = notice.?;
                    plan.* = .{ .result = .{
                        .model_output = try arena.print("output of call {d}", .{index}),
                        .system_notice = notice,
                    } };
                    text.* = if (feedback & (@as(usize, 1) << @intCast(index)) != 0)
                        try arena.print("feedback for call {d}", .{index})
                    else
                        "";
                }
                try expectNextTurnExtendsLastRequestWith(
                    .{ .exec_plans = plans, .permission_feedback = typed },
                    &completions,
                    1,
                    first_notice,
                );
            }
        }
    }
}

test "completed assistant provider replay survives turn materialization" {
    const alloc = std.testing.allocator;
    const state = "[{\"type\":\"reasoning\",\"text\":\"Kept reasoning\"}]";
    const completions = [_]FakeCompletion{.{ .content = "Answer", .provider_state_json = state }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());
    const turn = hooks.history_turns.items[0].assistant;
    try std.testing.expectEqualStrings("Answer", turn.assistant);
    try std.testing.expectEqualStrings(state, turn.provider_replay.?.parts_json);
    var messages: std.ArrayList(types.ChatMessage) = .empty;
    defer messages.deinit(alloc);
    try session_runtime.appendHistoryChatMessages(alloc, &messages, hooks.history_turns.items);
    try std.testing.expectEqualStrings(state, messages.items[messages.items.len - 1].provider_replay.?.parts_json);
}

/// What a two-turn check scripts around the boundary under test: the runtime
/// context the first turn reads at each step, so a later step sees it change.
/// The second turn reads the last of them.
const BoundaryScript = struct {
    runtime_contexts: []const []const u8 = &.{},
};

/// Runs a turn on `completions`, whose request number `last_request` ends it
/// and carries `needle`. Then runs a second turn over the history the first
/// saved, and fails unless the second turn's first request opens with all of
/// that request, message by message: the provider's prompt cache still covers
/// it. Unlike `expectNextTurnExtendsLastRequest`, the first turn can run with
/// a runtime context that changes between its steps.
fn expectNextTurnExtendsBoundaryRequest(
    script: BoundaryScript,
    completions: []const FakeCompletion,
    last_request: usize,
    needle: []const u8,
) !void {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.runtime_context_texts = script.runtime_contexts;
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.model = @constCast(unmarked_model);

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(last_request + 1, gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, last_request, needle);

    const next_completions = [_]FakeCompletion{.{ .content = "Second answer" }};
    var next_gateway = FakeGateway.init(alloc, &next_completions);
    defer next_gateway.deinit();
    var next_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer next_hooks.deinit();
    if (script.runtime_contexts.len > 0) next_hooks.runtime_context_text = script.runtime_contexts[script.runtime_contexts.len - 1];
    var next_fixture = PromptFixture{};
    var next_job = next_fixture.job();
    next_job.model = @constCast(unmarked_model);
    next_job.prompt = @constCast("second prompt");
    next_job.history = hooks.history_turns.items;

    try runFakePrompt(&next_gateway, &next_hooks, next_fixture.config(), next_job);

    try std.testing.expectEqual(@as(usize, 1), next_gateway.request_bodies.items.len);
    try test_support.expectPromptExtends(
        gateway.request_bodies.items[last_request],
        next_gateway.request_bodies.items[0],
    );
}

const two_runtime_contexts = [_][]const u8{ "runtime context one", "runtime context two" };

test "the next turn extends the request that carried a changed runtime context after the empty-reply nudge" {
    const completions = [_]FakeCompletion{
        .{ .finish_reason = .other },
        .{ .content = "Answer" },
    };
    try expectNextTurnExtendsBoundaryRequest(.{ .runtime_contexts = &two_runtime_contexts }, &completions, 1, empty_reply_prompt);
}

test "the next turn extends the request that carried a changed runtime context after a tool step and the nudge" {
    const call_one = [_]ToolCall{toolCall("call_1", "read_file", "{\"path\":\"a\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &call_one },
        .{ .finish_reason = .other },
        .{ .content = "Answer" },
    };
    const contexts = [_][]const u8{ "runtime context one", "runtime context one", "runtime context two" };
    try expectNextTurnExtendsBoundaryRequest(.{ .runtime_contexts = &contexts }, &completions, 2, empty_reply_prompt);
}

test "the next turn extends the request that carried a changed runtime context after the continuation" {
    const call_one = [_]ToolCall{toolCall("call_1", "read_file", "{\"path\":\"a\"}")};
    const call_two = [_]ToolCall{toolCall("call_2", "read_file", "{\"path\":\"b\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &call_one },
        .{ .tool_calls = &call_two },
        .{ .content = " \n" },
        .{ .content = "Summary" },
    };
    const contexts = [_][]const u8{ "runtime context one", "runtime context one", "runtime context one", "runtime context two" };
    try expectNextTurnExtendsBoundaryRequest(.{ .runtime_contexts = &contexts }, &completions, 3, continuation_prompt);
}

test "the next turn extends the request that carried a changed runtime context after the assistant-prefill recovery" {
    const calls = [_]ToolCall{toolCall("call_bad_prefill", "read_file", "{\"path\":\"a\",}")};
    const prefill_rejection =
        "{\"error\":{\"message\":\"AI_APICallError: This model does not support " ++
        "assistant message prefill. The conversation must end with a user message.\"}}";
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .status = .bad_request, .err_body = prefill_rejection },
        .{ .content = "Recovered after malformed call" },
    };
    const contexts = [_][]const u8{ "runtime context one", "runtime context one", "runtime context two" };
    try expectNextTurnExtendsBoundaryRequest(.{ .runtime_contexts = &contexts }, &completions, 2, "Continue from the preceding tool result.");
}

test "tool presentation groups span silent steps and split on visible assistant prose" {
    const alloc = std.testing.allocator;
    const call_one = [_]ToolCall{toolCall("call_1", "read_file", "{\"path\":\"a\"}")};
    const call_two = [_]ToolCall{toolCall("call_2", "read_file", "{\"path\":\"b\"}")};
    const call_three = [_]ToolCall{toolCall("call_3", "read_file", "{\"path\":\"c\"}")};
    const visible_chunks = [_][]const u8{"Starting another batch."};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &call_one },
        .{ .tool_calls = &call_two },
        .{
            .chunks = &visible_chunks,
            .content = visible_chunks[0],
            .tool_calls = &call_three,
        },
        .{ .content = "Final" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    var groups: [3]types.ToolPresentationGroupId = undefined;
    var group_count: usize = 0;
    for (hooks.lifecycle_events.items) |event| {
        if (event != .authoritative_started) continue;
        groups[group_count] = event.authoritative_started.presentation_group_id.?;
        group_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), group_count);
    try std.testing.expectEqual(groups[0], groups[1]);
    try std.testing.expect(
        groups[0].anchor_step_id != groups[2].anchor_step_id,
    );

    var group_b_start_index: ?usize = null;
    var group_a_terminal_count: usize = 0;
    for (hooks.lifecycle_events.items, 0..) |event, index| {
        switch (event) {
            .authoritative_started => |started| {
                if (started.presentation_group_id) |group| {
                    if (std.meta.eql(group, groups[2])) {
                        group_b_start_index = index;
                        break;
                    }
                }
            },
            .terminal => |terminal| {
                if (std.mem.eql(u8, terminal.id.call_id, "call_1") or
                    std.mem.eql(u8, terminal.id.call_id, "call_2"))
                {
                    group_a_terminal_count += 1;
                }
            },
            .provisional, .progress, .command_status, .turn_finished => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 2), group_a_terminal_count);
    try std.testing.expect(group_b_start_index != null);
}

test "tool calls after a question start a new presentation group" {
    const alloc = std.testing.allocator;
    const read_first = [_]ToolCall{toolCall("call_1", "read_file", "{\"path\":\"a\"}")};
    const ask = [_]ToolCall{toolCall("call_ask", "ask_user_question", "{\"questions\":[]}")};
    const read_second = [_]ToolCall{toolCall("call_2", "read_file", "{\"path\":\"b\"}")};
    const read_third = [_]ToolCall{toolCall("call_3", "read_file", "{\"path\":\"c\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &read_first },
        .{ .tool_calls = &ask },
        .{ .tool_calls = &read_second },
        .{ .tool_calls = &read_third },
        .{ .content = "Final" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    var groups: [3]types.ToolPresentationGroupId = undefined;
    var group_count: usize = 0;
    for (hooks.lifecycle_events.items) |event| {
        if (event != .authoritative_started) continue;
        try std.testing.expect(group_count < groups.len);
        groups[group_count] = event.authoritative_started.presentation_group_id.?;
        group_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), group_count);
    try std.testing.expect(!std.meta.eql(groups[0], groups[1]));
    try std.testing.expectEqual(groups[1], groups[2]);
}

test "tool calls after a question asked through toolbox start a new presentation group" {
    const alloc = std.testing.allocator;
    const read_first = [_]ToolCall{toolCall("call_1", "read_file", "{\"path\":\"a\"}")};
    const toolbox_ask = [_]ToolCall{toolCall(
        "call_ask",
        "toolbox",
        "{\"run\":\"ask_user_question\",\"arguments\":{\"questions\":[]}}",
    )};
    const read_second = [_]ToolCall{toolCall("call_2", "read_file", "{\"path\":\"b\"}")};
    const read_third = [_]ToolCall{toolCall("call_3", "read_file", "{\"path\":\"c\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &read_first },
        .{ .tool_calls = &toolbox_ask },
        .{ .tool_calls = &read_second },
        .{ .tool_calls = &read_third },
        .{ .content = "Final" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expect(startedPresentationGroup(&hooks, "call_ask") == null);
    const first = startedPresentationGroup(&hooks, "call_1").?;
    const second = startedPresentationGroup(&hooks, "call_2").?;
    try std.testing.expect(!std.meta.eql(first, second));
    try std.testing.expectEqual(second, startedPresentationGroup(&hooks, "call_3").?);
}

test "prose before a question ends its line as it does before any other tool" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        toolCall("call_ask", "ask_user_question", "{\"questions\":[]}"),
        toolCall("call_ask", "toolbox", "{\"run\":\"ask_user_question\",\"arguments\":{\"questions\":[]}}"),
        toolCall("call_read", "read_file", "{\"path\":\"a\"}"),
    };
    var line_breaks: [calls.len]usize = @splat(0);
    for (calls, &line_breaks) |call, *count| {
        const ask = [_]ToolCall{call};
        const completions = [_]FakeCompletion{
            .{ .content = "One question first.", .tool_calls = &ask },
            .{ .content = "Final" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};

        try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

        for (hooks.texts.items) |text| {
            if (std.mem.eql(u8, text, "\n")) count.* += 1;
        }
    }
    // `fx ask` shows no question, so this break is what ends the prose there.
    try std.testing.expect(line_breaks[2] > 0);
    try std.testing.expectEqual(line_breaks[2], line_breaks[0]);
    try std.testing.expectEqual(line_breaks[2], line_breaks[1]);
}

/// The presentation group of the call `call_id` when it started.
fn startedPresentationGroup(hooks: *const FakeAgentRuntimeDeps, call_id: []const u8) ?types.ToolPresentationGroupId {
    for (hooks.lifecycle_events.items) |event| {
        if (event != .authoritative_started) continue;
        const started = event.authoritative_started;
        if (std.mem.eql(u8, started.id.call_id, call_id)) return started.presentation_group_id;
    }
    return null;
}

test "a question dropped from a length-cut reply and sent again leaves the presentation group open" {
    const alloc = std.testing.allocator;
    const read_first = [_]ToolCall{toolCall("call_1", "read_file", "{\"path\":\"a\"}")};
    const cut_ask = [_]ToolCall{toolCall("call_ask", "ask_user_question", "{\"questions\":[]}")};
    const read_second = [_]ToolCall{toolCall("call_2", "read_file", "{\"path\":\"b\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &read_first },
        .{ .tool_calls = &cut_ask, .finish_reason = .length },
        .{ .tool_calls = &read_second },
        .{ .content = "Final" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 4), gateway.request_bodies.items.len);
    for (hooks.executed_names.items) |name| {
        try std.testing.expect(!std.mem.eql(u8, name, "ask_user_question"));
    }
    try std.testing.expectEqual(
        startedPresentationGroup(&hooks, "call_1").?,
        startedPresentationGroup(&hooks, "call_2").?,
    );
}

test "a question a length-cut reply finished runs, and the calls after it start a new presentation group" {
    const alloc = std.testing.allocator;
    const read_first = [_]ToolCall{toolCall("call_1", "read_file", "{\"path\":\"a\"}")};
    const ask = [_]ToolCall{toolCall("call_ask", "ask_user_question", "{\"questions\":[]}")};
    // The question is whole, and a call after it was cut.
    const starts = ask ++ [_]ToolCall{toolCall("call_cut", "edit_file", "{}")};
    const read_second = [_]ToolCall{toolCall("call_2", "read_file", "{\"path\":\"b\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &read_first },
        .{ .tool_calls = &ask, .streamed_tool_starts = &starts, .finish_reason = .length },
        .{ .tool_calls = &read_second },
        .{ .content = "Final" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 4), gateway.request_bodies.items.len);
    var asked = false;
    for (hooks.executed_names.items) |name| {
        if (std.mem.eql(u8, name, "ask_user_question")) asked = true;
    }
    try std.testing.expect(asked);
    try std.testing.expect(!std.meta.eql(
        startedPresentationGroup(&hooks, "call_1").?,
        startedPresentationGroup(&hooks, "call_2").?,
    ));
}

test "processQueuedPrompt asks the model to act after replies cut before any text, with no silent-tool summary" {
    const alloc = std.testing.allocator;
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    const call_one = [_]ToolCall{toolCall("call_1", "read_file", "{\"path\":\"a\"}")};
    const call_two = [_]ToolCall{toolCall("call_2", "read_file", "{\"path\":\"b\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &call_one },
        .{ .tool_calls = &call_two },
        .{ .finish_reason = .length },
        .{ .finish_reason = .length },
        .{ .content = "Finished after thinking less" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    // Each empty cut reply gets a note alone, never the summary prompt after
    // silent tool steps, and the provider's default limit that ran out gives
    // way to fx's own.
    try std.testing.expectEqual(@as(usize, 5), gateway.request_bodies.items.len);
    try expectBodyNotContains(&gateway, 2, "\"maxOutputTokens\"");
    try expectBodyContains(&gateway, 3, "\"maxOutputTokens\":65536");
    try expectBodyContains(&gateway, 3, "Your last reply reached its output limit before any text or tool call, likely while thinking. Think less and take one small step now");
    try expectBodyContains(&gateway, 4, "Your last reply reached the output limit of 65536 tokens again before any text or tool call");
    for (0..5) |index| try expectBodyNotContains(&gateway, index, "Summarize what you just did.");
    try expectShownText(&hooks, "The reply reached its output limit before any text or tool call. Asking the model to take a smaller step.");
    try std.testing.expectEqual(@as(usize, 2), hooks.executed_names.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
    try std.testing.expectEqual(@as(usize, 1), hooks.finalization_count);
    try std.testing.expectEqualStrings("Finished after thinking less", hooks.finish_assistant_text.?);
    var stops: [2]diagnostics.OutputLimitStop = undefined;
    try std.testing.expectEqual(@as(usize, 2), diagnostics.snapshotOutputLimitStops(&stops));
    try std.testing.expectEqual(diagnostics.OutputLimitAction.asked_to_act, stops[0].action);
}

test "processQueuedPrompt non-ok gateway response trims and clips HTTP detail" {
    const alloc = std.testing.allocator;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(alloc);
    try body.appendSlice(alloc, " \n");
    for (0..4200) |_| try body.append(alloc, 'x');
    try body.appendSlice(alloc, "\n ");
    const completions = [_]FakeCompletion{.{ .status = .bad_request, .err_body = body.items }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(std.http.Status.bad_request, hooks.http_status.?);
    try std.testing.expectEqual(@as(usize, 4096), hooks.http_detail.?.len);
    try std.testing.expect(hooks.http_detail.?[0] == 'x');
}

test "processQueuedPrompt non-ok gateway response records schema diagnostics" {
    const alloc = std.testing.allocator;
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();

    const detail =
        \\{"error":{"message":"Invalid input: expected string, received array","param":["prompt",0,"content"]}}
    ;
    const completions = [_]FakeCompletion{.{
        .status = .bad_request,
        .err_body = detail,
        .failure_schema = "path=prompt.0.content expected=string received=array",
        .failure_request_shape = "prompt.0 role=system content=string prompt.1 role=user content=array",
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    var calls: [diagnostics.network_ring_capacity]diagnostics.NetworkCall = undefined;
    const count = diagnostics.snapshotNetworkCalls(&calls);
    try std.testing.expect(count > 0);
    const call = calls[count - 1];
    try std.testing.expectEqual(@as(u16, 400), call.status);
    try std.testing.expectEqualStrings("anthropic/claude-opus-4.6", call.model());
    try std.testing.expect(call.turn_id != 0);
    try std.testing.expect(call.step_id != 0);
    try std.testing.expectEqualStrings(
        "path=prompt.0.content expected=string received=array",
        call.gatewaySchemaDiagnostic(),
    );
    try std.testing.expect(std.mem.find(u8, call.gatewayRequestShape(), "prompt.0 role=system content=string") != null);
    try std.testing.expect(std.mem.find(u8, call.gatewayRequestShape(), "prompt.1 role=user content=array") != null);
}

test "processQueuedPrompt refreshes fx login credential before gateway request" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "Done." }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.credential_refresh_tokens = &.{"fresh-key"};
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.credential_source = .fx_login;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 1), gateway.request_api_keys.items.len);
    try std.testing.expectEqualStrings("fresh-key", gateway.request_api_keys.items[0]);
    try std.testing.expectEqual(@as(usize, 1), hooks.credential_refresh_modes.items.len);
    try std.testing.expectEqual(runtime_deps.CredentialRefreshMode.if_needed, hooks.credential_refresh_modes.items[0]);
}

test "processQueuedPrompt refreshes and retries once after fx login 401" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{
            .status = .unauthorized,
            .err_body = "{\"error\":{\"message\":\"expired\"}}",
        },
        .{ .content = "Done." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    // The store still holds the rejected token, so only a forced refresh helps.
    hooks.credential_refresh_tokens = &.{ "still-stale", "still-stale", "fresh-after-401" };
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.credential_source = .fx_login;

    const config = fixture.config();
    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_api_keys.items.len);
    try std.testing.expectEqualSlices(u8, gateway.request_bodies.items[0], gateway.request_bodies.items[1]);
    try std.testing.expectEqualStrings("still-stale", gateway.request_api_keys.items[0]);
    try std.testing.expectEqualStrings("fresh-after-401", gateway.request_api_keys.items[1]);
    try std.testing.expectEqualSlices(runtime_deps.CredentialRefreshMode, &.{ .if_needed, .reload, .force }, hooks.credential_refresh_modes.items);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt replays a fx login 401 with the token another process stored, without a forced refresh" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{
            .status = .unauthorized,
            .err_body = "{\"error\":{\"message\":\"expired\"}}",
        },
        .{ .content = "Done." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    // Another fx process refreshed the shared login after this one read it.
    hooks.credential_refresh_tokens = &.{ "read-before-401", "stored-by-other-fx", "must-not-use" };
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.credential_source = .fx_login;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_api_keys.items.len);
    try std.testing.expectEqualSlices(u8, gateway.request_bodies.items[0], gateway.request_bodies.items[1]);
    try std.testing.expectEqualStrings("read-before-401", gateway.request_api_keys.items[0]);
    try std.testing.expectEqualStrings("stored-by-other-fx", gateway.request_api_keys.items[1]);
    try std.testing.expectEqualSlices(runtime_deps.CredentialRefreshMode, &.{ .if_needed, .reload }, hooks.credential_refresh_modes.items);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "forced auth refresh reaches later permission and tool consumers in the same turn" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall(
        "call_read",
        "read_file",
        "{\"path\":\"README.md\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .status = .unauthorized, .err_body = "expired" },
        .{ .tool_calls = &calls },
        .{ .content = "Done." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.credential_refresh_tokens = &.{ "stale-loaded", "fresh-after-401" };
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.credential_source = .fx_login;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqualStrings("fresh-after-401", hooks.last_permission_credential.?);
    try std.testing.expectEqualStrings("fresh-after-401", hooks.last_execute_credential.?);
}

test "processQueuedPrompt does not retry a second fx login 401" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{
            .status = .unauthorized,
            .err_body = "{\"error\":{\"message\":\"expired\"}}",
        },
        .{
            .status = .unauthorized,
            .err_body = "{\"error\":{\"message\":\"still unauthorized\"}}",
        },
        .{ .content = "must not be requested" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.credential_refresh_tokens = &.{ "still-stale", "fresh-after-401", "must-not-use" };
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.credential_source = .fx_login;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_api_keys.items.len);
    try std.testing.expectEqualStrings("still-stale", gateway.request_api_keys.items[0]);
    try std.testing.expectEqualStrings("fresh-after-401", gateway.request_api_keys.items[1]);
    try std.testing.expectEqual(@as(usize, 2), hooks.credential_refresh_modes.items.len);
    try std.testing.expectEqual(std.http.Status.unauthorized, hooks.http_status.?);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt replays a marked 401 once without calling refresh_gateway_credential" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{
            .status = .unauthorized,
            .err_body = "{\"error\":{\"message\":\"expired\"}}",
            .renews_credential_on_replay = true,
        },
        .{ .content = "Done." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.credential_source = .configured;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try std.testing.expectEqualSlices(u8, gateway.request_bodies.items[0], gateway.request_bodies.items[1]);
    try std.testing.expectEqual(@as(usize, 0), hooks.credential_refresh_modes.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt fails on a second marked 401 without calling refresh_gateway_credential" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{
            .status = .unauthorized,
            .err_body = "{\"error\":{\"message\":\"expired\"}}",
            .renews_credential_on_replay = true,
        },
        .{
            .status = .unauthorized,
            .err_body = "{\"error\":{\"message\":\"still unauthorized\"}}",
            .renews_credential_on_replay = true,
        },
        .{ .content = "must not be requested" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.credential_source = .configured;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.credential_refresh_modes.items.len);
    try std.testing.expectEqual(std.http.Status.unauthorized, hooks.http_status.?);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}

test "Codex 401 replay keeps payload and semantic recovery unchanged for the captured account" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .unauthorized, .err_body = "expired" },
        .{
            .content = "Done.",
            .generation_id = "response-replay-success",
        },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.credential_refresh_tokens = &.{ "stale-loaded", "fresh-token" };
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.provider = .codex;
    job.credential_source = .chatgpt_subscription;
    job.account_id = @constCast("acct-a");

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try std.testing.expectEqualSlices(u8, gateway.request_bodies.items[0], gateway.request_bodies.items[1]);
    try std.testing.expectEqualStrings("stale-loaded", gateway.request_api_keys.items[0]);
    try std.testing.expectEqualStrings("fresh-token", gateway.request_api_keys.items[1]);
    try std.testing.expectEqualStrings("acct-a", hooks.last_credential_refresh_expected_account.?);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "a lost session writer stops the turn before the completion's tool calls run" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &.{toolCall("unsaved-tool", "read_file", "{\"path\":\"a.txt\"}")} },
        .{ .content = "never requested" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.session_writer_error = error.SessionWriterParked;
    var fixture = PromptFixture{};

    try std.testing.expectError(error.SessionWriterParked, runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job()));
    try std.testing.expectEqual(@as(usize, 1), hooks.session_writer_checks);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
}

test "a session writer check that fails for another reason does not stop the turn" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &.{toolCall("saved-tool", "read_file", "{\"path\":\"a.txt\"}")} },
        .{ .content = "Done." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.session_writer_error = error.AccessDenied;
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());
    try std.testing.expectEqual(@as(usize, 2), hooks.session_writer_checks);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
}

test "Codex 401 account change makes no second provider request" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .unauthorized, .err_body = "expired" },
        .{ .content = "must not be requested" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.credential_refresh_error = error.ChatGptAccountChanged;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.provider = .codex;
    job.credential_source = .chatgpt_subscription;
    job.account_id = @constCast("acct-a");

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try std.testing.expectEqualStrings("acct-a", hooks.last_credential_refresh_expected_account.?);
    try std.testing.expectEqual(std.http.Status.unauthorized, hooks.http_status.?);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt keeps the selected fx login credential when forced refresh is unavailable" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{
            .status = .unauthorized,
            .err_body = "{\"error\":{\"message\":\"expired\"}}",
        },
        .{ .content = "must not be requested" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    // The store still holds the rejected token, and the forced refresh gives nothing.
    hooks.credential_refresh_tokens = &.{ "selected-login-token", "selected-login-token" };
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.credential_source = .fx_login;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 1), gateway.request_api_keys.items.len);
    try std.testing.expectEqualStrings("selected-login-token", gateway.request_api_keys.items[0]);
    try std.testing.expectEqualSlices(runtime_deps.CredentialRefreshMode, &.{ .if_needed, .reload, .force }, hooks.credential_refresh_modes.items);
    try std.testing.expectEqual(std.http.Status.unauthorized, hooks.http_status.?);
    try std.testing.expectEqual(types.CredentialSource.fx_login, hooks.http_credential_source.?);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt reports the selected login after refresh failure without fallback" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{
            .status = .unauthorized,
            .err_body = "{\"error\":{\"message\":\"expired\"}}",
        },
        .{ .content = "must not be requested" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.credential_refresh_error = error.OAuthRequestFailed;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.credential_source = .fx_login;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 1), gateway.request_api_keys.items.len);
    try std.testing.expectEqualStrings("key", gateway.request_api_keys.items[0]);
    // A refused reload, such as for a stored sign-in of another team, is never
    // followed by a forced refresh, which would rotate that sign-in.
    try std.testing.expectEqualSlices(runtime_deps.CredentialRefreshMode, &.{ .if_needed, .reload }, hooks.credential_refresh_modes.items);
    try std.testing.expectEqual(std.http.Status.unauthorized, hooks.http_status.?);
    try std.testing.expectEqual(types.CredentialSource.fx_login, hooks.http_credential_source.?);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt does not refresh or retry non-refreshable credential sources" {
    const alloc = std.testing.allocator;
    const sources = [_]types.CredentialSource{
        .vercel_oidc_token,
        .ai_gateway_api_key,
        .stored_key,
    };

    for (sources) |source| {
        const completions = [_]FakeCompletion{.{
            .status = .unauthorized,
            .err_body = "{\"error\":{\"message\":\"invalid\"}}",
        }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.credential_refresh_tokens = &.{"must-not-use"};
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.credential_source = source;

        try runFakePrompt(&gateway, &hooks, fixture.config(), job);

        try std.testing.expectEqual(@as(usize, 1), gateway.request_api_keys.items.len);
        try std.testing.expectEqualStrings("key", gateway.request_api_keys.items[0]);
        try std.testing.expectEqual(@as(usize, 0), hooks.credential_refresh_modes.items.len);
        try std.testing.expectEqual(std.http.Status.unauthorized, hooks.http_status.?);
        try std.testing.expectEqual(source, hooks.http_credential_source.?);
        try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
    }
}

test "processQueuedPrompt runs a cut reply's complete calls and tells the model what was cut" {
    const alloc = std.testing.allocator;
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    const complete = [_]ToolCall{
        toolCall("call_read_a", "read_file", "{\"path\":\"a\"}"),
        toolCall("call_read_b", "read_file", "{\"path\":\"b\"}"),
    };
    // The AI SDK finishes a call only when its arguments are whole, so the
    // cut call is a start that no call finished.
    const starts = complete ++ [_]ToolCall{toolCall("call_cut", "edit_file", "{}")};
    const completions = [_]FakeCompletion{
        .{ .content = "Partial answer", .tool_calls = &complete, .streamed_tool_starts = &starts, .finish_reason = .length },
        .{ .content = "Finished in smaller steps" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 2), hooks.executed_names.items.len);
    try std.testing.expectEqualStrings("read_file", hooks.executed_names.items[0]);
    try std.testing.expectEqualStrings("read_file", hooks.executed_names.items[1]);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContainsInOrder(&gateway, 1, &.{
        "call_read_b",
        "fx ran its 2 complete tool calls, and the results are above. The call to edit_file after them was cut off, and fx did not run it.",
    });
    try expectBodyNotContains(&gateway, 1, "call_cut");
    // fx sent no limit, so the provider's default ran out: the rest of the
    // turn asks for fx's own.
    try expectBodyNotContains(&gateway, 0, "\"maxOutputTokens\"");
    try expectBodyContains(&gateway, 1, "\"maxOutputTokens\":65536");
    try expectShownText(&hooks, "fx ran its 2 complete tool calls and asked the model to continue in smaller steps.");
    try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
    try std.testing.expectEqualStrings("Finished in smaller steps", hooks.finish_assistant_text.?);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
    var stops: [1]diagnostics.OutputLimitStop = undefined;
    try std.testing.expectEqual(@as(usize, 1), diagnostics.snapshotOutputLimitStops(&stops));
    try std.testing.expectEqualStrings("edit_file", stops[0].cutTool().?);
    try std.testing.expectEqual(@as(u32, 2), stops[0].complete_calls);
    try std.testing.expectEqual(@as(u32, 1), stops[0].cut_calls);
}

test "processQueuedPrompt asks again in smaller steps after a reply holding only a cut-off call and never runs the call" {
    const alloc = std.testing.allocator;
    // A chat-completions reply keeps the cut call with its partial arguments.
    const calls = [_]ToolCall{toolCall("call_cut", "write_file", "{\"path\":\"a.txt\",\"content\":\"x")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls, .finish_reason = .length },
        .{ .content = "Finished after the note" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyNotContains(&gateway, 1, "call_cut");
    try expectBodyContains(&gateway, 1, "Your last reply reached its output limit before its tool call to write_file was complete, so fx did not run it.");
    try expectBodyContains(&gateway, 1, "\"maxOutputTokens\":65536");
    try std.testing.expectEqual(@as(usize, 0), hooks.permission_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
    try expectShownText(&hooks, "Asking the model to do it in smaller steps. The next requests allow 65536 output tokens.");
    try std.testing.expectEqualStrings("Finished after the note", hooks.finish_assistant_text.?);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt ends the turn on the third cut reply in a row and says so" {
    const alloc = std.testing.allocator;
    const starts = [_]ToolCall{toolCall("call_cut", "edit_file", "{}")};
    const cut: FakeCompletion = .{ .streamed_tool_starts = &starts, .finish_reason = .length };
    const completions = [_]FakeCompletion{ cut, cut, cut, .{ .content = "never sent" } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 1, "Your last reply reached its output limit before its tool call to edit_file was complete");
    try expectBodyContains(&gateway, 2, "Your last reply reached the output limit of 65536 tokens again before its tool call to edit_file was complete");
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
    try std.testing.expectEqual(types.ProviderCompletionDisposition.length_limited, hooks.finalized_disposition.?);
    try std.testing.expect(std.mem.find(u8, hooks.finish_assistant_text.?, "The reply reached the output limit of 65536 tokens 3 times in a row before its tool calls were complete, so fx did not run them.") != null);
    try std.testing.expectEqual(@as(usize, 1), hooks.finalization_count);
}

test "processQueuedPrompt starts the cut count again after a step that was not cut" {
    const alloc = std.testing.allocator;
    const starts = [_]ToolCall{toolCall("call_cut", "edit_file", "{}")};
    const read = [_]ToolCall{toolCall("call_read", "read_file", "{\"path\":\"a\"}")};
    const cut: FakeCompletion = .{ .streamed_tool_starts = &starts, .finish_reason = .length };
    const completions = [_]FakeCompletion{ cut, cut, .{ .tool_calls = &read }, cut, cut, .{ .content = "Done after four cuts" } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 6), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqualStrings("Done after four cuts", hooks.finish_assistant_text.?);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt raises an unset limit once after a cut reply and keeps bounded or listed limits" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { window: u32, limit: ?u32, first: ?[]const u8, later: []const u8 }{
        .{ .window = 1_048_576, .limit = null, .first = null, .later = "\"maxOutputTokens\":65536" },
        .{ .window = 1_048_576, .limit = 1_048_576, .first = "\"maxOutputTokens\":65536", .later = "\"maxOutputTokens\":65536" },
        .{ .window = 256_000, .limit = 32_000, .first = "\"maxOutputTokens\":32000", .later = "\"maxOutputTokens\":32000" },
    };
    for (cases) |case| {
        const available_overrides = [_]ModelCapabilityOverride{.{
            .model = "provider/model",
            .capabilities = .{ .context_window = case.window, .max_output_tokens = case.limit },
        }};
        const read = [_]ToolCall{toolCall("call_read", "read_file", "{\"path\":\"a\"}")};
        const starts = read ++ [_]ToolCall{toolCall("call_cut", "edit_file", "{}")};
        const cut: FakeCompletion = .{ .tool_calls = &read, .streamed_tool_starts = &starts, .finish_reason = .length };
        const completions = [_]FakeCompletion{ cut, cut, .{ .content = "Done" } };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.available_capability_overrides = &available_overrides;
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.model = @constCast("provider/model");

        try runFakePrompt(&gateway, &hooks, fixture.config(), job);

        try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
        if (case.first) |first| {
            try expectBodyContains(&gateway, 0, first);
        } else {
            try expectBodyNotContains(&gateway, 0, "\"maxOutputTokens\"");
        }
        try expectBodyContains(&gateway, 1, case.later);
        try expectBodyContains(&gateway, 2, case.later);
        try std.testing.expectEqual(@as(usize, 2), hooks.executed_names.items.len);
        try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
    }
}

test "processQueuedPrompt joins an answer cut at its output limit with the reply that finishes it" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .content = "Partial answer", .finish_reason = .length },
        .{ .content = " and the rest." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContainsInOrder(&gateway, 1, &.{
        "Partial answer",
        "Your last reply reached its output limit and was cut off. Its text is above. Continue exactly where it stopped, without repeating it.",
    });
    try expectShownText(&hooks, "The reply reached its output limit and was cut off. Asking the model to continue from where it stopped. The next requests allow 65536 output tokens.");
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
    try std.testing.expectEqual(@as(usize, 1), hooks.finalization_count);
    try std.testing.expectEqualStrings("Partial answer and the rest.", hooks.finish_assistant_text.?);
    // The saved turn holds the answer once: the part and fx's note leave it.
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.history_turns.items[0].assistant.execution.steering.len);
    try std.testing.expect(
        logIndex(&hooks, "event:turn_finished").? <
            logIndex(&hooks, "event:finish_prompt").?,
    );
}

test "processQueuedPrompt starts the notice for a dropped tool call on a line of its own after the reply's preamble" {
    const alloc = std.testing.allocator;
    const preamble = "I'll write numbers.txt in a single write_file call.";
    const completions = [_]FakeCompletion{
        .{
            .chunks = &.{preamble},
            .content = preamble,
            .finish_reason = .length,
            .usage = .{ .output_tokens = 32_768, .reasoning_tokens = 8_636 },
        },
        .{ .content = "Wrote it in smaller steps." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    const notice = for (hooks.texts.items, 0..) |text, index| {
        if (std.mem.find(u8, text, "before its tool call was complete. Asking the model to do it in smaller steps.") != null) break index;
    } else return error.TestExpectedShownText;
    try std.testing.expect(notice > 0);
    try std.testing.expectEqualStrings("\n", hooks.texts.items[notice - 1]);
}

test "processQueuedPrompt adds no line before the notice when the reply's text ended its line or a tool start came after it" {
    const alloc = std.testing.allocator;
    const cut_start = [_]ToolCall{toolCall("call_cut", "write_file", "{}")};
    const Case = struct { first: FakeCompletion };
    const cases = [_]Case{
        .{ .first = .{
            .chunks = &.{"Plan:\n"},
            .content = "Plan:\n",
            .finish_reason = .length,
            .usage = .{ .output_tokens = 32_768, .reasoning_tokens = 8_636 },
        } },
        .{ .first = .{
            .chunks = &.{"Writing numbers.txt now."},
            .content = "Writing numbers.txt now.",
            .streamed_tool_starts = &cut_start,
            .finish_reason = .length,
        } },
    };
    for (cases) |case| {
        const completions = [_]FakeCompletion{ case.first, .{ .content = "Wrote it in smaller steps." } };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};

        try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

        const notice = for (hooks.texts.items, 0..) |text, index| {
            if (std.mem.find(u8, text, "before its tool call was complete. Asking the model to do it in smaller steps.") != null) break index;
        } else return error.TestExpectedShownText;
        const before = try std.mem.concat(alloc, u8, hooks.texts.items[0..notice]);
        defer alloc.free(before);
        try std.testing.expect(std.mem.endsWith(u8, before, "\n"));
        try std.testing.expect(!std.mem.endsWith(u8, before, "\n\n"));
    }
}

test "processQueuedPrompt tells the host a cut reply's next answer is new, but not continued text" {
    const alloc = std.testing.allocator;
    const dropped_call: FakeCompletion = .{
        .chunks = &.{"I'll write numbers.txt in a single write_file call."},
        .content = "I'll write numbers.txt in a single write_file call.",
        .finish_reason = .length,
        .usage = .{ .output_tokens = 32_768, .reasoning_tokens = 8_636 },
    };
    const cut_text: FakeCompletion = .{
        .chunks = &.{"The first half of the answer"},
        .content = "The first half of the answer",
        .finish_reason = .length,
    };
    // A cut reply with nothing to show or run: fx asks the model to act now,
    // and the answer it was continuing stays open (`tests/tla/agent_runtime/OutputLimit.tla` PartsAfter).
    const cut_empty: FakeCompletion = .{
        .finish_reason = .length,
        .usage = .{ .output_tokens = 32_768, .reasoning_tokens = 32_768 },
    };
    const Case = struct { name: []const u8, replies: []const FakeCompletion, answer_break: bool };
    const cases = [_]Case{
        .{ .name = "dropped tool call", .answer_break = true, .replies = &.{ dropped_call, .{ .chunks = &.{"Wrote it in smaller steps."}, .content = "Wrote it in smaller steps." } } },
        .{ .name = "cut text", .answer_break = false, .replies = &.{ cut_text, .{ .chunks = &.{", and the second half."}, .content = ", and the second half." } } },
        .{ .name = "cut text, then an empty cut", .answer_break = false, .replies = &.{ cut_text, cut_empty, .{ .chunks = &.{", and the second half."}, .content = ", and the second half." } } },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        var gateway = FakeGateway.init(alloc, case.replies);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};

        try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

        try std.testing.expectEqual(case.replies.len, gateway.request_bodies.items.len);
        try std.testing.expectEqual(case.answer_break, test_support.answerBreakBetweenTexts(&hooks));
    }
}

test "processQueuedPrompt starts the notice on a line of its own after text and a cut start of a tool it does not know" {
    const alloc = std.testing.allocator;
    // A name outside the registry, as an MCP tool called by its own name: its
    // start shows no row and ends no line.
    const cut_start = [_]ToolCall{toolCall("call_cut", "echo_from_server", "{}")};
    const completions = [_]FakeCompletion{
        .{
            .chunks = &.{"Calling the echo tool now."},
            .content = "Calling the echo tool now.",
            .streamed_tool_starts = &cut_start,
            .finish_reason = .length,
        },
        .{ .content = "Echoed it." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    const notice = for (hooks.texts.items, 0..) |text, index| {
        if (std.mem.startsWith(u8, text, "The reply reached")) break index;
    } else return error.TestExpectedShownText;
    const before = try std.mem.concat(alloc, u8, hooks.texts.items[0..notice]);
    defer alloc.free(before);
    try std.testing.expect(std.mem.endsWith(u8, before, "Calling the echo tool now.\n"));
}

test "processQueuedPrompt ends the turn on the third reply in a row cut before any tool call, with every part" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .content = "Part one. ", .finish_reason = .length },
        .{ .content = "Part two. ", .finish_reason = .length },
        .{ .content = "Part three.", .finish_reason = .length },
        .{ .content = "UNEXPECTED_FOURTH_REQUEST" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try expectBodyContainsInOrder(&gateway, 2, &.{ "Part one. ", "Part two. ", "reached the output limit of 65536 tokens again and was cut off." });
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
    try std.testing.expectEqual(types.ProviderCompletionDisposition.length_limited, hooks.finalized_disposition.?);
    const text = hooks.finish_assistant_text.?;
    try std.testing.expect(std.mem.find(u8, text, "Part one. Part two. Part three.") != null);
    try std.testing.expect(std.mem.find(u8, text, "The reply reached the output limit of 65536 tokens 3 times in a row before it was complete, so fx stopped the turn.") != null);
}

test "processQueuedPrompt shows a continued answer's text once when the turn ends on cut replies with no text" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        // The part streams, as a provider's text does.
        .{ .chunks = &.{"Alpha. "}, .content = "Alpha. ", .finish_reason = .length },
        .{ .finish_reason = .length },
        .{ .finish_reason = .length },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
    // The part was shown when its reply streamed; the end of the turn shows
    // only the last reply's text, which is none.
    var shown: usize = 0;
    for (hooks.texts.items) |text| shown += std.mem.count(u8, text, "Alpha.");
    try std.testing.expectEqual(@as(usize, 1), shown);
    // The saved text holds the part once, then why the turn stopped.
    const saved = hooks.finish_assistant_text.?;
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, saved, "Alpha."));
    try std.testing.expect(std.mem.find(u8, saved, "3 times in a row before it was complete, so fx stopped the turn.") != null);
}

test "processQueuedPrompt shows a short cut part that waited for the language check before the answer goes on" {
    const alloc = std.testing.allocator;
    // Under five letters, the part is still held for the reply language
    // check when the limit cuts it.
    const completions = [_]FakeCompletion{
        .{ .chunks = &.{"Beta."}, .content = "Beta.", .finish_reason = .length },
        .{ .chunks = &.{" and more text here."}, .content = " and more text here." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var prompt = "Please write a short note about the weather today in plain English.".*;
    var job = fixture.job();
    job.prompt = &prompt;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    // The held part reaches the screen once, as the text after it does.
    var shown: usize = 0;
    for (hooks.assistant_sources.items) |text| shown += std.mem.count(u8, text, "Beta.");
    try std.testing.expectEqual(@as(usize, 1), shown);
    var rest: usize = 0;
    for (hooks.assistant_sources.items) |text| rest += std.mem.count(u8, text, "and more text here.");
    try std.testing.expectEqual(@as(usize, 1), rest);
    try std.testing.expectEqualStrings("Beta. and more text here.", hooks.finish_assistant_text.?);
}

test "processQueuedPrompt draws a cut part that waited for the language check, on its own line before the notice" {
    const alloc = std.testing.allocator;
    const cut_write = [_]ToolCall{toolCall("call_cut", "write_file", "{}")};
    const cut_unknown = [_]ToolCall{toolCall("call_cut", "echo_from_server", "{}")};
    const Case = struct { drawn: []const u8, first: FakeCompletion, conflicting_history: bool = false };
    const cases = [_]Case{
        // Under five letters, a part is still held for the reply language
        // check when the limit cuts it.
        .{ .drawn = "OK.\n", .first = .{
            .chunks = &.{"OK."},
            .content = "OK.",
            .streamed_tool_starts = &cut_write,
            .finish_reason = .length,
        } },
        .{ .drawn = "Beta.\n", .first = .{ .chunks = &.{"Beta."}, .content = "Beta.", .finish_reason = .length } },
        // After a turn in another language, the whole reply is held until it
        // completes; its last line is still open when the limit cuts it.
        .{ .drawn = "Calling the echo tool now.\n", .conflicting_history = true, .first = .{
            .chunks = &.{ "# Heading\n", "Calling the echo tool now." },
            .content = "# Heading\nCalling the echo tool now.",
            .streamed_tool_starts = &cut_unknown,
            .finish_reason = .length,
        } },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.drawn});
        const completions = [_]FakeCompletion{ case.first, .{ .content = "Done in smaller steps." } };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var prompt = "Please write a short note about the weather today in plain English.".*;
        var history = [_]HistoryTurn{.{ .assistant = .{
            .user = .{ .text = @constCast("Answer in Chinese.") },
            .assistant = @constCast("我会先检查锁文件和依赖清单。"),
        } }};
        var job = fixture.job();
        job.prompt = &prompt;
        if (case.conflicting_history) job.history = &history;

        try runFakePrompt(&gateway, &hooks, fixture.config(), job);

        const notice = for (hooks.texts.items, 0..) |text, index| {
            if (std.mem.startsWith(u8, text, "The reply reached")) break index;
        } else return error.TestExpectedShownText;
        const before = try std.mem.concat(alloc, u8, hooks.texts.items[0..notice]);
        defer alloc.free(before);
        try std.testing.expect(std.mem.endsWith(u8, before, case.drawn));
        try std.testing.expect(!std.mem.endsWith(u8, before, "\n\n"));
    }
}

test "processQueuedPrompt keeps a cut reply's text as its own reply once tools run after it" {
    const alloc = std.testing.allocator;
    const read = [_]ToolCall{toolCall("call_read", "read_file", "{\"path\":\"a\"}")};
    const completions = [_]FakeCompletion{
        .{ .content = "I will read the file first", .finish_reason = .length },
        .{ .tool_calls = &read },
        .{ .content = "Read it." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try expectBodyContainsInOrder(&gateway, 2, &.{ "I will read the file first", "Continue exactly where it stopped", "call_read" });
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqualStrings("Read it.", hooks.finish_assistant_text.?);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt trace records history shape returned tool calls and waits" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "agent-loop-trace.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "agent,gateway,history,tool,permission,interrupt");

    const prior_call = toolCall("prior_1", "write_file", "{\"path\":\"old.txt\",\"content\":\"old secret\"}");
    var history = [_]HistoryTurn{.{ .interrupted = .{
        .user = .{ .text = @constCast("create old file") },
        .assistant = @constCast("I was about to write it."),
        .tool_call = prior_call,
    } }};
    // write_file refuses a field it does not take unless it is null, and
    // debug_trace.zig's own tests cover a nested value's redaction.
    const calls = [_]ToolCall{toolCall("call_1", "write_file", "{\"path\":\"secret.txt\",\"content\":\"super secret file contents\",\"metadata\":null}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls, .finish_reason = .tool_calls },
        .{ .content = "Done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.history = history[0..];

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);
    debug_trace.shutdown();

    const trace = try readTraceFile(alloc, trace_path, 131072);
    defer alloc.free(trace);

    try std.testing.expect(std.mem.find(u8, trace, "event=projection_end") != null);
    try std.testing.expect(std.mem.find(u8, trace, "history_turn_kinds=interrupted") != null);
    try std.testing.expect(std.mem.find(u8, trace, "projected_message_roles=user,assistant,tool,user") != null);
    try std.testing.expect(std.mem.find(u8, trace, "event=before_provider_preflight") != null);
    try std.testing.expect(std.mem.find(u8, trace, "event=provider_admitted") != null);
    try std.testing.expect(std.mem.find(u8, trace, "event=returned_tool_call") != null);
    try std.testing.expect(std.mem.find(u8, trace, "call_id=call_1 tool_name=write_file") != null);
    try std.testing.expect(std.mem.find(u8, trace, "args_preview=<object_fields=3 values=[") != null);
    try std.testing.expect(std.mem.find(u8, trace, "event=before_permission_wait") != null);
    try std.testing.expect(std.mem.find(u8, trace, "event=after_permission_decision") != null);
    try std.testing.expect(std.mem.find(u8, trace, "event=before_tool_execution") != null);
    try std.testing.expect(std.mem.find(u8, trace, "event=after_tool_execution") != null);
    try std.testing.expect(std.mem.find(u8, trace, "\"path\"") == null);
    try std.testing.expect(std.mem.find(u8, trace, "\"content\"") == null);
    try std.testing.expect(std.mem.find(u8, trace, "\"metadata\"") == null);
    try std.testing.expect(std.mem.find(u8, trace, "super secret file contents") == null);
    try std.testing.expect(std.mem.find(u8, trace, "secret.txt") == null);
}

test "processQueuedPrompt assigns trace lineage to subagent runs" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "subagent-trace.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "agent");

    const completions = [_]FakeCompletion{.{ .content = "Done" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.origin = .subagent;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());
    debug_trace.shutdown();

    const trace = try readTraceFile(alloc, trace_path, 65536);
    defer alloc.free(trace);
    const prompt_start = std.mem.find(u8, trace, "event=prompt_start") orelse
        return error.TestExpectedEqual;
    const prompt_line_end = std.mem.findScalarPos(u8, trace, prompt_start, '\n') orelse
        trace.len;
    try std.testing.expect(std.mem.find(
        u8,
        trace[prompt_start..prompt_line_end],
        "subagent_id=",
    ) != null);
}

test "processQueuedPrompt trace emits one canonical result for tool execution errors" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "tool-error-trace.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "tool");

    const calls = [_]ToolCall{toolCall("call_error", "read_file", "{\"path\":\"missing.txt\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls, .finish_reason = .tool_calls },
        .{ .content = "Done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    const FailingExecution = struct {
        fn execute(_: *anyopaque, _: ToolExecutionRequest) !ToolExecutionResult {
            return error.SystemResources;
        }
    };
    var override_context: u8 = 0;
    hooks.tool_execution_override = ToolExecutionOverride{
        .context = &override_context,
        .execute_fn = FailingExecution.execute,
    };
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.permission_mode = .auto;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);
    debug_trace.shutdown();

    const trace = try readTraceFile(alloc, trace_path, 65536);
    defer alloc.free(trace);
    try std.testing.expectEqual(
        @as(usize, 1),
        countNeedle(trace, "event=after_tool_execution"),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        countNeedle(trace, "event=execution_result"),
    );
    try std.testing.expect(std.mem.find(u8, trace, "err=SystemResources") != null);
    try std.testing.expect(std.mem.find(u8, trace, "model_output_bytes=") != null);
}

test "processQueuedPrompt Esc during a reconcile wait settles carried tool starts before the turn ends" {
    const alloc = std.testing.allocator;
    const local = [_]ToolCall{toolCall("local-read", "read_file", "{}")};
    const provider = [_]ToolCall{toolCall("provider-publish", "provider_publish", "{}")};
    const completions = [_]FakeCompletion{
        .{ .streamed_tool_starts = &local, .stream_error_after_tool_starts = error.ReadFailed },
        .{ .streamed_tool_starts = &provider, .stream_error_after_tool_starts = error.ReadFailed },
        .{ .content = "must not send" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = provider_publish_registry;
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;
    // Esc while the request waits to reconcile the provider tool.
    hooks.cancel_on_auto_retry_status = config.cancel_flag;
    hooks.cancel_on_auto_retry_attempt = 2;
    try runFakePrompt(&gateway, &hooks, config, fixture.job());
    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
    // The checkpoint written before the wait planned a reconcile.
    const checkpoint = hooks.recovery_checkpoints.items[hooks.recovery_checkpoints.items.len - 1];
    try std.testing.expectEqual(types.ModelRecoveryAction.reconciling_tool, checkpoint.action);
    try std.testing.expectEqual(.uncertain, checkpoint.tool_state);
    // Saving the cancelled turn as interrupted ends its checkpoint, so no
    // separate clear ends the turn a second time.
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .interrupted);
    try std.testing.expectEqual(@as(usize, 0), hooks.recovery_checkpoint_clears);
    // Every carried start settles before the turn reports finished.
    const finished = logIndex(&hooks, "event:turn_finished").?;
    var settled: usize = 0;
    for (hooks.log.items, 0..) |entry, index| {
        if (std.mem.startsWith(u8, entry, "status:finished:")) {
            try std.testing.expect(index < finished);
            settled += 1;
        }
    }
    try std.testing.expect(settled > 0);
    for (hooks.lifecycle_events.items) |event| {
        if (event != .terminal) continue;
        if (!std.mem.eql(u8, event.terminal.id.call_id, "local-read")) continue;
        try std.testing.expectEqual(types.ToolOutcomeKind.cancelled, event.terminal.outcome.kind);
        return;
    }
    return error.TestExpectedEqual;
}

fn estimateTextTokens(text: []const u8) usize {
    var estimator = token_estimate.StreamingEstimator{};
    estimator.consume(text);
    return @intCast(estimator.estimate());
}

test "every 5xx response retries like 503" {
    const alloc = std.testing.allocator;
    for ([_]u10{ 529, 520, 524, 507 }) |code| {
        const completions = [_]FakeCompletion{
            .{ .status = @fromBackingInt(@intCast(code)), .retry_after_seconds = 0, .err_body = "{\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}" },
            .{ .content = "Recovered" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};

        try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());
        try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
        try expectRecovered(&hooks, 2);
    }
}

test "a status fx does not retry ends naming its own code" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .not_found, .err_body = "{\"error\":{\"message\":\"no such route\"}}" },
        .{ .content = "must not be requested" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());
    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqual(std.http.Status.not_found, hooks.http_status.?);
}

test "400 and 422 still end after one request" {
    const alloc = std.testing.allocator;
    for ([_]std.http.Status{ .bad_request, .unprocessable_entity }) |status| {
        const completions = [_]FakeCompletion{
            .{ .status = status, .err_body = "{\"error\":{\"message\":\"bad input\"}}" },
            .{ .content = "must not be requested" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};

        try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());
        try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
        try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
    }
}

test "processQueuedPrompt lets cancel win when cancel arrives between stream_error check and exhausted budget" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .stream_error = error.ReadFailed },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    hooks.cancel_on_settled_checkpoint = &fixture.cancel_flag;
    var config = fixture.config();
    config.recovery_retry_budget_ms = 100;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
}

test "processQueuedPrompt sets recovery_retry_budget_exhausted only when the budget ran out" {
    const alloc = std.testing.allocator;
    // Retry once (503) then fail with 400: route_recovery_statuses publishes
    // `failed`, yet recovery_retry_budget_exhausted stays false.
    {
        const completions = [_]FakeCompletion{
            .{ .status = .service_unavailable, .retry_after_seconds = 0, .err_body = "{\"error\":{\"message\":\"unavailable\"}}" },
            .{ .status = .bad_request, .err_body = "{\"error\":{\"message\":\"bad input\"}}" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var budget_exhausted = true;
        var config = fixture.config();
        config.recovery_retry_budget_ms = 300_000;
        config.recovery_retry_budget_exhausted = &budget_exhausted;

        try runFakePrompt(&gateway, &hooks, config, fixture.job());
        try std.testing.expect(!budget_exhausted);
        const last = hooks.route_recovery_statuses.items[hooks.route_recovery_statuses.items.len - 1];
        try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.failed, last.kind);
    }
    // Fail 503 with budget exhausted: recovery_retry_budget_exhausted becomes true.
    {
        const completions = [_]FakeCompletion{
            .{ .status = .service_unavailable, .retry_after_seconds = 1, .err_body = "{\"error\":{\"message\":\"unavailable\"}}" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var budget_exhausted = false;
        var config = fixture.config();
        config.recovery_retry_budget_ms = 100;
        config.recovery_retry_budget_exhausted = &budget_exhausted;

        try runFakePrompt(&gateway, &hooks, config, fixture.job());
        try std.testing.expect(budget_exhausted);
        const last = hooks.route_recovery_statuses.items[hooks.route_recovery_statuses.items.len - 1];
        try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.failed, last.kind);
    }
}

test "google_subscription 401 refreshes once with account id and replays; a second 401 is terminal" {
    const alloc = std.testing.allocator;

    // 1. First 401 refreshes once with expected_account_id and replays to completion.
    {
        const completions = [_]FakeCompletion{
            .{ .status = .unauthorized, .err_body = "{\"error\":{\"message\":\"Invalid token\"}}" },
            .{ .content = "replayed google answer" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.credential_refresh_tokens = &.{ "ya29.initial", "ya29.initial", "ya29.refreshed" };
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.provider = .google;
        job.model = @constCast("gemini-4-hydrogen");
        job.api_key = @constCast("ya29.initial");
        job.credential_source = .google_subscription;
        job.account_id = @constCast("sub-google-1");

        try runFakePrompt(&gateway, &hooks, fixture.config(), job);

        try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
        try std.testing.expectEqualStrings("ya29.initial", gateway.request_api_keys.items[0]);
        try std.testing.expectEqualStrings("ya29.refreshed", gateway.request_api_keys.items[1]);
        try std.testing.expectEqualSlices(
            runtime_deps.CredentialRefreshMode,
            &.{ .if_needed, .reload, .force },
            hooks.credential_refresh_modes.items,
        );
        try std.testing.expectEqualStrings("sub-google-1", hooks.last_credential_refresh_expected_account.?);
        try std.testing.expectEqualStrings("replayed google answer", hooks.finish_assistant_text.?);
        try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
    }

    // 2. Second 401 after replay is terminal with no second forced refresh.
    {
        const completions = [_]FakeCompletion{
            .{ .status = .unauthorized, .err_body = "{\"error\":{\"message\":\"Invalid token\"}}" },
            .{ .status = .unauthorized, .err_body = "{\"error\":{\"message\":\"Still invalid\"}}" },
            .{ .content = "MUST_NOT_RUN" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.credential_refresh_tokens = &.{ "ya29.initial", "ya29.initial", "ya29.refreshed", "ya29.must-not-use" };
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.provider = .google;
        job.model = @constCast("gemini-4-hydrogen");
        job.api_key = @constCast("ya29.initial");
        job.credential_source = .google_subscription;
        job.account_id = @constCast("sub-google-1");

        try runFakePrompt(&gateway, &hooks, fixture.config(), job);

        try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(
            runtime_deps.CredentialRefreshMode,
            hooks.credential_refresh_modes.items,
            &.{.force},
        ));
        try std.testing.expectEqual(std.http.Status.unauthorized, hooks.http_status.?);
        try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
    }

    // 3. GoogleSignInRequired during 401 refresh stops without replay and surfaces sign-in failure.
    {
        const completions = [_]FakeCompletion{
            .{ .status = .unauthorized, .err_body = "{\"error\":{\"message\":\"Invalid token\"}}" },
            .{ .content = "MUST_NOT_RUN" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.credential_refresh_error = error.GoogleSignInRequired;
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.provider = .google;
        job.model = @constCast("gemini-4-hydrogen");
        job.api_key = @constCast("ya29.initial");
        job.credential_source = .google_subscription;
        job.account_id = @constCast("sub-google-1");

        try runFakePrompt(&gateway, &hooks, fixture.config(), job);

        try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
        try std.testing.expectEqual(std.http.Status.unauthorized, hooks.http_status.?);
        try std.testing.expectEqualStrings("Sign in with Google again: run fx login google.", hooks.http_detail.?);
        try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
    }
}

test "processQueuedPrompt sends nothing when the step's credential check finds the turn's Google account signed out with none active" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .content = "MUST_NOT_RUN" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.credential_refresh_error = error.GoogleNoActiveAccount;
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.provider = .google;
    job.model = @constCast("gemini-4-hydrogen");
    job.api_key = @constCast("ya29.signed-out");
    job.credential_source = .google_subscription;
    job.account_id = @constCast("sub-google-1");

    try std.testing.expectError(error.GoogleNoActiveAccount, runFakePrompt(&gateway, &hooks, fixture.config(), job));
    try std.testing.expectEqual(@as(usize, 0), gateway.request_models.items.len);
    try std.testing.expectEqualSlices(runtime_deps.CredentialRefreshMode, &.{.if_needed}, hooks.credential_refresh_modes.items);
    try std.testing.expectEqualStrings("sub-google-1", hooks.last_credential_refresh_expected_account.?);
}

test "processQueuedPrompt clears sign_in_detail across resend retry so subsequent HTTP error keeps its detail" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .unauthorized, .err_body = "{\"error\":{\"message\":\"Invalid token\"}}" },
        .{ .status = .internal_server_error, .retry_after_seconds = 1, .err_body = "{\"error\":{\"message\":\"Backend exploded\"}}" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.credential_refresh_error = error.GoogleSignInRequired;

    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    hooks.continue_on_need_user = &continue_flag;
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    config.recovery_retry_budget_ms = 100;

    var job = fixture.job();
    job.provider = .google;
    job.model = @constCast("gemini-4-hydrogen");
    job.api_key = @constCast("ya29.initial");
    job.credential_source = .google_subscription;
    job.account_id = @constCast("sub-google-1");

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqual(std.http.Status.internal_server_error, hooks.http_status.?);
    try std.testing.expect(hooks.http_detail != null);
    try std.testing.expect(std.mem.find(u8, hooks.http_detail.?, "Backend exploded") != null);
    try std.testing.expect(std.mem.find(u8, hooks.http_detail.?, "Sign in with Google again") == null);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}
