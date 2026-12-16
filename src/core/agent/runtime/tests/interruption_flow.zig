const std = @import("std");
const builtin_tools = @import("../../../../builtins/tools.zig");
const model_tool_schema = @import("../../../tooling/model_tool_schema.zig");
const types = @import("../../../shared/types.zig");
const session_runtime = @import("../../../session/session.zig");
const session_child_store = @import("../../../session/session_child_store.zig");
const command_replay_store = @import("../../../session/command_replay_store.zig");
const debug_trace = @import("../../../shared/debug_trace.zig");
const io_mod = @import("../../../shared/io.zig");

const test_support = @import("support.zig");
const runtime_deps = @import("../deps.zig");
const tool_dispatch = @import("../../../tooling/tool_dispatch.zig");

const Allocator = std.mem.Allocator;
const HistoryTurn = types.HistoryTurn;
const ToolCall = types.ToolCall;

const removed_direct_question_guidance = "Treat it as interrupting any previous tool plan.";
const removed_resume_guidance = "Continue from the latest meaningful state";
const read_file_advertised_names = [_][]const u8{"read_file"};
const read_file_advertised_functions = [_]model_tool_schema.FunctionSchema{builtin_tools.read_file.model_schema};

const FakeCompletion = test_support.FakeCompletion;
const FakeGateway = test_support.FakeGateway;
const FakeAgentRuntimeDeps = test_support.FakeAgentRuntimeDeps;
const FakeExecPlan = test_support.FakeExecPlan;
const PromptFixture = test_support.PromptFixture;

const runFakePrompt = test_support.runFakePrompt;
const expectBodyContains = test_support.expectBodyContains;
const expectBodyNotContains = test_support.expectBodyNotContains;
const expectBodyContainsInOrder = test_support.expectBodyContainsInOrder;
const expectGatewayPromptFinalUserText = test_support.expectGatewayPromptFinalUserText;
const readTraceFile = test_support.readTraceFile;
const logIndex = test_support.logIndex;
const toolCall = test_support.toolCall;

const ExpectedToolTerminal = struct {
    call_id: []const u8,
    kind: types.ToolOutcomeKind,
};

fn expectToolTerminalsBeforeTurnFinished(
    hooks: *const FakeAgentRuntimeDeps,
    expected: []const ExpectedToolTerminal,
) !void {
    const turn_finished_index = logIndex(hooks, "event:turn_finished") orelse
        return error.TestMissingTurnFinalization;
    var terminal_log_count: usize = 0;
    for (hooks.log.items, 0..) |entry, entry_index| {
        if (!std.mem.startsWith(u8, entry, "status:finished:")) continue;
        terminal_log_count += 1;
        try std.testing.expect(entry_index < turn_finished_index);
    }
    try std.testing.expectEqual(expected.len, terminal_log_count);

    for (expected) |wanted| {
        var terminal_count: usize = 0;
        for (hooks.lifecycle_events.items) |event| {
            if (event != .terminal) continue;
            try std.testing.expect(!std.mem.eql(
                u8,
                event.terminal.outcome.summary,
                "Tool cancelled",
            ));
            if (!std.mem.eql(u8, event.terminal.id.call_id, wanted.call_id)) continue;
            terminal_count += 1;
            try std.testing.expectEqual(wanted.kind, event.terminal.outcome.kind);
        }
        try std.testing.expectEqual(@as(usize, 1), terminal_count);
    }
}

fn expectGatewayPromptRoleContentKinds(gateway: *const FakeGateway, index: usize) !void {
    const alloc = std.testing.allocator;
    try std.testing.expect(index < gateway.request_bodies.items.len);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, gateway.request_bodies.items[index], .{});
    defer parsed.deinit();

    const prompt = parsed.value.object.get("prompt").?.array.items;
    for (prompt) |entry| {
        try std.testing.expect(entry == .object);
        const role = entry.object.get("role") orelse return error.TestExpectedPromptRoleMissing;
        try std.testing.expect(role == .string);
        const content = entry.object.get("content") orelse return error.TestExpectedPromptMessageMissing;
        if (std.mem.eql(u8, role.string, "system")) {
            try std.testing.expect(content == .string);
        } else if (std.mem.eql(u8, role.string, "user") or
            std.mem.eql(u8, role.string, "assistant") or
            std.mem.eql(u8, role.string, "tool"))
        {
            try std.testing.expect(content == .array);
        } else {
            return error.TestUnexpectedPromptRole;
        }
    }
}

test "processQueuedPrompt sends former intent text normally with tools" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{
        "What are you doing right now?",
        "Continue from the last useful progress update.",
    };

    for (cases) |text| {
        const completions = [_]FakeCompletion{.{ .content = "Context-grounded answer" }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.runtime_context_text = "runtime context unique";
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.prompt = @constCast(text);
        var config = fixture.config();
        config.advertised_tool_names = &read_file_advertised_names;
        config.advertised_functions = &read_file_advertised_functions;

        try runFakePrompt(&gateway, &hooks, config, job);

        const body = gateway.request_bodies.items[0];
        const runtime_idx = std.mem.find(u8, body, "runtime context unique") orelse return error.TestExpectedEqual;
        const current_idx = std.mem.find(u8, body, text) orelse return error.TestExpectedEqual;
        try std.testing.expect(runtime_idx < current_idx);
        try expectGatewayPromptFinalUserText(&gateway, 0, text);
        try expectBodyContains(&gateway, 0, "\"name\":\"read_file\"");
        try expectBodyNotContains(&gateway, 0, removed_direct_question_guidance);
        try expectBodyNotContains(&gateway, 0, removed_resume_guidance);
    }
}

test "processQueuedPrompt persists no-output cancellation as interrupted once" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .cancel_before_output = true }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expect(fixture.cancel_flag.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), hooks.finish_event_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_event_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .interrupted);
    try std.testing.expect(hooks.history_turns.items[0].interrupted.assistant == null);
    try std.testing.expect(hooks.history_turns.items[0].interrupted.tool_call == null);
}

test "processQueuedPrompt persists partial-text cancellation as interrupted once" {
    const alloc = std.testing.allocator;
    const chunks = [_][]const u8{"Partial answer"};
    const completions = [_]FakeCompletion{.{ .chunks = &chunks, .cancel_after_chunks = true }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 1), hooks.finish_event_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .interrupted);
    try std.testing.expectEqualStrings("Partial answer", hooks.history_turns.items[0].interrupted.assistant.?);
    try std.testing.expect(hooks.history_turns.items[0].interrupted.tool_call == null);
}

test "automatic text steering resumes the same turn without interrupted history" {
    const alloc = std.testing.allocator;
    const chunks = [_][]const u8{"Partial answer"};
    const completions = [_]FakeCompletion{
        .{ .chunks = &chunks, .cancel_after_chunks = true },
        .{ .content = "Updated answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    const steering = [_][]const u8{ "first update", "second update" };
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    hooks.immediate_steering_messages = &steering;
    hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContainsInOrder(&gateway, 1, &.{
        "Partial answer",
        "user_steering",
        "first update",
        "user_steering",
        "second update",
    });
    try std.testing.expectEqual(@as(usize, 0), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 0), hooks.interrupted_event_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .assistant);
    try std.testing.expectEqualStrings("Updated answer", hooks.finish_assistant_text.?);
    const execution = hooks.history_turns.items[0].assistant.execution;
    try std.testing.expectEqual(@as(usize, 2), execution.steering.len);
    try std.testing.expectEqualStrings("first update", execution.steering[0].text);
    try std.testing.expectEqualStrings("second update", execution.steering[1].text);
}

test "a steer that joins before a step's first request does not spend the step" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_read", "read_file", "{\"path\":\"a\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "Answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var fixture = PromptFixture{};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.exec_plans = &.{.{ .result = .{ .model_output = "first output" } }};
    // The tool's run sets the cancel and its result stands, so the cancel is
    // seen at the top of step 2, before its request goes out.
    hooks.set_on_exec = &fixture.cancel_flag;
    const steering = [_][]const u8{"STEER_BEFORE_REQUEST"};
    hooks.immediate_steering_messages = &steering;
    hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
    var config = fixture.config();
    // Step 2 is the last step: the steer joins its request and must not spend it.
    config.agent_step_limit = 2;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContainsInOrder(&gateway, 1, &.{ "first output", "user_steering", "STEER_BEFORE_REQUEST" });
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
    try std.testing.expectEqualStrings("Answer", hooks.finish_assistant_text.?);
}

test "streamed presentation preserves raw partial through cancellation" {
    const alloc = std.testing.allocator;
    const invisible_chunks = [_][]const u8{" \t\r\n"};
    const visible_chunks = [_][]const u8{ " \t\r\n", "Visible content\n" };
    const cases = [_]struct {
        chunks: []const []const u8,
        raw_assistant: []const u8,
        rendered_text: ?[]const u8,
    }{
        .{
            .chunks = &invisible_chunks,
            .raw_assistant = " \t\r\n",
            .rendered_text = null,
        },
        .{
            .chunks = &visible_chunks,
            .raw_assistant = " \t\r\nVisible content\n",
            .rendered_text = "Visible content\n",
        },
    };

    for (cases) |case| {
        const completions = [_]FakeCompletion{.{ .chunks = case.chunks, .cancel_after_chunks = true }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};

        try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

        try std.testing.expect(fixture.cancel_flag.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 1), gateway.index);
        try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
        try std.testing.expectEqual(@as(usize, 0), hooks.permission_names.items.len);
        try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
        try std.testing.expectEqual(@as(usize, 1), hooks.finalization_count);
        try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
        try std.testing.expectEqual(@as(usize, 1), hooks.finish_event_count);
        try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
        try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_event_count);
        try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
        try std.testing.expect(hooks.history_turns.items[0] == .interrupted);
        try std.testing.expectEqualStrings(case.raw_assistant, hooks.history_turns.items[0].interrupted.assistant.?);
        try std.testing.expect(hooks.history_turns.items[0].interrupted.tool_call == null);

        if (case.rendered_text) |text| {
            try std.testing.expectEqual(@as(usize, 1), hooks.texts.items.len);
            try std.testing.expectEqualStrings(text, hooks.texts.items[0]);
        } else {
            try std.testing.expectEqual(@as(usize, 0), hooks.texts.items.len);
        }
    }
}

test "clear language mismatch is absent from cancelled history" {
    const alloc = std.testing.allocator;
    const chunks = [_][]const u8{"我会先检查锁文件和依赖清单。"};
    const completions = [_]FakeCompletion{.{
        .chunks = &chunks,
        .cancel_after_chunks = true,
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.prompt = @constCast("The lockfile is broken again.");

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .interrupted);
    try std.testing.expect(hooks.history_turns.items[0].interrupted.assistant == null);
    try std.testing.expectEqual(@as(usize, 0), hooks.assistant_sources.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.texts.items.len);
}

test "processQueuedPrompt cancellation after valid tool finish settles streamed calls" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        .{
            .id = "call_search",
            .name = "web_search",
            .arguments_json = "{\"query\":\"zig\"}",
            .provider_result = "{\"results\":[]}",
            .provenance = .provider_executed,
        },
        toolCall("call_read", "read_file", "{\"path\":\"README.md\"}"),
    };
    const completions = [_]FakeCompletion{.{
        .tool_calls = &calls,
        .streamed_tool_starts = &calls,
        .finish_reason = .tool_calls,
        .cancel_after_chunks = true,
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 0), hooks.permission_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_event_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.finish_event_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .interrupted);
    try expectToolTerminalsBeforeTurnFinished(&hooks, &.{
        .{ .call_id = "call_search", .kind = .completed },
        .{ .call_id = "call_read", .kind = .cancelled },
    });
}

test "processQueuedPrompt in-stream cancellation settles every eligible provisional start" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        toolCall("call_command", "terminal", "{}"),
        toolCall("call_read", "read_file", "{}"),
    };
    const completions = [_]FakeCompletion{.{
        .streamed_tool_starts = &calls,
        .cancel_during_tool_stream = true,
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 0), hooks.permission_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_event_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.finish_event_count);
    try expectToolTerminalsBeforeTurnFinished(&hooks, &.{
        .{ .call_id = "call_read", .kind = .cancelled },
    });
}

test "processQueuedPrompt persists completed tool names when cancelled during next gateway wait" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "completed-tools-interrupt.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "interrupt");

    const calls = [_]ToolCall{
        toolCall("call_read", "read_file", "{\"path\":\"README.md\"}"),
        toolCall("call_glob", "glob_files", "{\"pattern\":\"*\"}"),
    };
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .cancel_before_output = true },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.prompt = @constCast("use all ur tools 1 by 1 - I need u to test them");

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);
    debug_trace.shutdown();

    try std.testing.expectEqual(@as(usize, 2), hooks.executed_names.items.len);
    try std.testing.expectEqualStrings("read_file", hooks.executed_names.items[0]);
    try std.testing.expectEqualStrings("glob_files", hooks.executed_names.items[1]);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_event_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .interrupted);
    try std.testing.expect(hooks.history_turns.items[0].interrupted.tool_call == null);
    try std.testing.expectEqual(@as(usize, 2), hooks.history_turns.items[0].interrupted.completed_tool_names.len);
    try std.testing.expectEqualStrings("read_file", hooks.history_turns.items[0].interrupted.completed_tool_names[0]);
    try std.testing.expectEqualStrings("glob_files", hooks.history_turns.items[0].interrupted.completed_tool_names[1]);

    const trace = try readTraceFile(alloc, trace_path, 65536);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "active_tool=false completed_tool_count=2 completed_tool_names=read_file,glob_files") != null);

    const follow_completions = [_]FakeCompletion{.{ .content = "I ran 2 tools: read_file and glob_files." }};
    var follow_gateway = FakeGateway.init(alloc, &follow_completions);
    defer follow_gateway.deinit();
    var follow_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer follow_hooks.deinit();
    var follow_fixture = PromptFixture{};
    var follow_job = follow_fixture.job();
    follow_job.prompt = @constCast("how many did u run up until now ?");
    follow_job.history = hooks.history_turns.items;

    try runFakePrompt(&follow_gateway, &follow_hooks, follow_fixture.config(), follow_job);

    const expected_order = [_][]const u8{
        "use all ur tools 1 by 1 - I need u to test them",
        "Interrupted by user after completing 2 tool calls: read_file, glob_files.",
        "<turn_aborted>",
        "how many did u run up until now ?",
    };
    try expectBodyContainsInOrder(&follow_gateway, 0, &expected_order);
    try std.testing.expectEqual(@as(usize, 0), follow_hooks.executed_names.items.len);
}

test "a tool's notice stays in a turn cancelled while the request after it is in flight" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        toolCall("call_first", "read_file", "{\"path\":\"a\"}"),
        toolCall("call_second", "read_file", "{\"path\":\"b\"}"),
    };
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .cancel_before_output = true },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.exec_plans = &.{
        .{ .result = .{ .model_output = "first output", .system_notice = "notice from the first call" } },
        .{ .result = .{ .model_output = "second output" } },
    };
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .interrupted);
    // The cut-off request carried the notice after both results, so the saved
    // turn keeps it there.
    const follow_completions = [_]FakeCompletion{.{ .content = "Carrying on." }};
    var follow_gateway = FakeGateway.init(alloc, &follow_completions);
    defer follow_gateway.deinit();
    var follow_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer follow_hooks.deinit();
    var follow_fixture = PromptFixture{};
    var follow_job = follow_fixture.job();
    follow_job.prompt = @constCast("go on");
    follow_job.history = hooks.history_turns.items;
    try runFakePrompt(&follow_gateway, &follow_hooks, follow_fixture.config(), follow_job);
    try expectBodyContainsInOrder(&follow_gateway, 0, &.{
        "first output",
        "second output",
        "notice from the first call",
        "<turn_aborted>",
        "go on",
    });
}

test "a tool's notice raised before a later call is cancelled stays in the interrupted turn" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        toolCall("call_first", "read_file", "{\"path\":\"a\"}"),
        toolCall("call_second", "read_file", "{\"path\":\"b\"}"),
    };
    const completions = [_]FakeCompletion{.{ .tool_calls = &calls }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    hooks.exec_plans = &.{
        .{ .result = .{ .model_output = "first output", .system_notice = "notice from the first call" } },
        .{ .err = error.Cancelled },
    };
    hooks.cancel_on_execute = &fixture.cancel_flag;
    hooks.cancel_on_execute_index = 1;

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .interrupted);
    const follow_completions = [_]FakeCompletion{.{ .content = "Carrying on." }};
    var follow_gateway = FakeGateway.init(alloc, &follow_completions);
    defer follow_gateway.deinit();
    var follow_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer follow_hooks.deinit();
    var follow_fixture = PromptFixture{};
    var follow_job = follow_fixture.job();
    follow_job.prompt = @constCast("go on");
    follow_job.history = hooks.history_turns.items;
    try runFakePrompt(&follow_gateway, &follow_hooks, follow_fixture.config(), follow_job);
    try expectBodyContainsInOrder(&follow_gateway, 0, &.{
        "first output",
        "notice from the first call",
        "<turn_aborted>",
        "go on",
    });
}

test "a call that finishes as the user cancels keeps its result, and no model request follows it" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_done", "read_file", "{\"path\":\"a\"}")};
    // The second completion is the request the cancelled turn must not make.
    const completions = [_]FakeCompletion{ .{ .tool_calls = &calls }, .{ .content = "never asked for" } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    // The call returns its result, not marked cancelled, and the flag is set as it returns.
    hooks.exec_plans = &.{.{ .result = .{ .model_output = "finished result" } }};
    hooks.cancel_on_execute = &fixture.cancel_flag;

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .interrupted);
    const follow_completions = [_]FakeCompletion{.{ .content = "Carrying on." }};
    var follow_gateway = FakeGateway.init(alloc, &follow_completions);
    defer follow_gateway.deinit();
    var follow_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer follow_hooks.deinit();
    var follow_fixture = PromptFixture{};
    var follow_job = follow_fixture.job();
    follow_job.prompt = @constCast("go on");
    follow_job.history = hooks.history_turns.items;
    try runFakePrompt(&follow_gateway, &follow_hooks, follow_fixture.config(), follow_job);
    try expectBodyContainsInOrder(&follow_gateway, 0, &.{ "finished result", "<turn_aborted>", "go on" });
}

test "processQueuedPrompt projects no-output interrupted turn as closed before follow-up" {
    const alloc = std.testing.allocator;
    const interrupted_prompt = "create another file in the folder called test.md and add 200 lines in that - anything";
    var history = [_]HistoryTurn{.{ .interrupted = .{
        .user = .{ .text = @constCast(interrupted_prompt) },
    } }};
    const completions = [_]FakeCompletion{.{ .content = "The previous request was interrupted before I completed it." }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.prompt = @constCast("what happened?");
    job.history = history[0..];

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    const expected_order = [_][]const u8{
        interrupted_prompt,
        session_runtime.interrupted_before_completion_output,
        "<turn_aborted>",
        "what happened?",
    };
    try expectBodyContainsInOrder(&gateway, 0, &expected_order);
    try expectBodyNotContains(&gateway, 0, session_runtime.aborted_tool_output);
    try expectBodyNotContains(&gateway, 0, "\"toolCallId\"");
    try expectBodyNotContains(&gateway, 0, removed_direct_question_guidance);
    try expectBodyNotContains(&gateway, 0, removed_resume_guidance);

    const body = gateway.request_bodies.items[0];
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, interrupted_prompt));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, session_runtime.interrupted_before_completion_output));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, "<turn_aborted>"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, "what happened?"));
}

test "processQueuedPrompt projects partial-text interrupted turn as closed before meta follow-up" {
    const alloc = std.testing.allocator;
    const interrupted_prompt = "tell me a slow story in 1200 words, stream it gradually if possible";
    const partial_story = "Once the keeper reached the lighthouse, she lifted the lantern";
    var history = [_]HistoryTurn{.{ .interrupted = .{
        .user = .{ .text = @constCast(interrupted_prompt) },
        .assistant = @constCast(partial_story),
    } }};
    const completions = [_]FakeCompletion{.{ .content = "The previous story turn was interrupted by the user." }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.prompt = @constCast("what happened?");
    job.history = history[0..];

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    const expected_order = [_][]const u8{
        interrupted_prompt,
        partial_story,
        session_runtime.interrupted_before_completion_output,
        "<turn_aborted>",
        "what happened?",
    };
    try expectBodyContainsInOrder(&gateway, 0, &expected_order);
    try expectBodyNotContains(&gateway, 0, session_runtime.aborted_tool_output);
    try expectBodyNotContains(&gateway, 0, removed_direct_question_guidance);
    try expectBodyNotContains(&gateway, 0, removed_resume_guidance);
    try expectBodyNotContains(&gateway, 0, "gradually if possiblewhat happened?");
    try expectBodyNotContains(&gateway, 0, "lanternwhat happened?");

    const body = gateway.request_bodies.items[0];
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, interrupted_prompt));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, partial_story));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, session_runtime.interrupted_before_completion_output));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, "<turn_aborted>"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, "what happened?"));
}

test "processQueuedPrompt persists interrupted turn with aborted tool output for follow-up" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_browser", "browser_snapshot", "{}")};
    const completions = [_]FakeCompletion{.{ .tool_calls = &calls }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    hooks.exec_plans = &.{.{ .err = error.Cancelled }};
    hooks.cancel_on_execute = &fixture.cancel_flag;

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_event_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.finish_event_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .interrupted);
    try std.testing.expectEqualStrings("browser_snapshot", hooks.interrupted_tool_name.?);
    try std.testing.expectEqualStrings("browser_snapshot", hooks.history_turns.items[0].interrupted.tool_call.?.name);

    const follow_completions = [_]FakeCompletion{.{ .content = "The previous turn was interrupted." }};
    var follow_gateway = FakeGateway.init(alloc, &follow_completions);
    defer follow_gateway.deinit();
    var follow_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer follow_hooks.deinit();
    var follow_fixture = PromptFixture{};
    var follow_job = follow_fixture.job();
    follow_job.prompt = @constCast("what happened?");
    follow_job.history = hooks.history_turns.items;

    try runFakePrompt(&follow_gateway, &follow_hooks, follow_fixture.config(), follow_job);

    try expectBodyContains(&follow_gateway, 0, "<turn_aborted>");
    try expectBodyContains(&follow_gateway, 0, session_runtime.aborted_tool_output);
    try expectBodyContains(&follow_gateway, 0, "\"toolName\":\"browser_snapshot\"");
    try expectBodyContains(&follow_gateway, 0, "\"toolCallId\":\"call_browser\"");
    try expectBodyNotContains(&follow_gateway, 0, "Continue from where you left off.");
    try expectBodyNotContains(&follow_gateway, 0, removed_direct_question_guidance);
    try expectBodyNotContains(&follow_gateway, 0, removed_resume_guidance);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, follow_gateway.request_bodies.items[0], "<turn_aborted>"));
    try expectGatewayPromptRoleContentKinds(&follow_gateway, 0);
}

test "processQueuedPrompt keeps the names a cancelled wait's row showed in interrupted history (D102)" {
    const alloc = std.testing.allocator;
    const Case = struct { call: ToolCall, target: ?[]const u8, wait: bool };
    const cases = [_]Case{
        .{ .call = toolCall("call_wait", "subagent", "{\"action\":\"wait\"}"), .target = "lander", .wait = true },
        .{ .call = toolCall("call_named", "subagent", "{\"action\":\"wait\",\"agent\":\"lander\"}"), .target = "lander, scout", .wait = true },
        .{ .call = toolCall("call_unnamed", "subagent", "{\"action\":\"wait\"}"), .target = null, .wait = true },
        // A message or a read the user cancelled is no wait.
        .{ .call = toolCall("call_message", "subagent", "{\"action\":\"message\",\"agent\":\"lander\",\"message\":\"go\"}"), .target = "lander", .wait = false },
        .{ .call = toolCall("call_read", "read_file", "{\"path\":\"notes.md\"}"), .target = null, .wait = false },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.call.id});
        const calls = [_]ToolCall{case.call};
        const completions = [_]FakeCompletion{.{ .tool_calls = &calls }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        hooks.exec_plans = &.{.{ .err = error.Cancelled }};
        hooks.cancel_on_execute = &fixture.cancel_flag;
        hooks.tool_display_target = case.target;

        try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

        try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
        const interrupted = hooks.history_turns.items[0].interrupted;
        try std.testing.expectEqualStrings(case.call.id, interrupted.tool_call.?.id);
        try std.testing.expect(interrupted.cancelled_command == null);
        if (!case.wait) {
            try std.testing.expect(interrupted.cancelled_wait == null);
            continue;
        }
        const wait = interrupted.cancelled_wait orelse return error.TestExpectedCancelledWait;
        if (case.target) |target| {
            try std.testing.expectEqualStrings(target, wait.waited_for.?);
        } else try std.testing.expect(wait.waited_for == null);
    }
}

test "processQueuedPrompt retains cancelled command replay in interrupted history" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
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
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "cancelled-command.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "interrupt");

    const artifact_path = "/tmp/session/logs/commands/fx-command-cancelled.log";
    const artifact_handle = "fx-command-cancelled.log";
    const result_output = "RESULT-ONLY-OUTPUT-SENTINEL\nTERM-TAIL-SENTINEL\n";
    const result_json =
        "{\"kind\":\"command\",\"command\":\"sleep 5\",\"cwd\":\"/tmp/RESULT-JSON-ONLY-SENTINEL\",\"exit_code\":null,\"signal\":15,\"timed_out\":false,\"duration_ms\":7,\"stdout_bytes\":49,\"stderr_bytes\":0,\"truncated\":false,\"output_file\":\"" ++ artifact_path ++ "\",\"stdout_file\":null,\"stderr_file\":null}";
    const replay_output = "CANCELLED-REPLAY-SENTINEL\n";
    const calls = [_]ToolCall{toolCall("call_cancelled_command", "terminal", "{\"action\":\"exec\",\"command\":\"sleep 5\",\"timeout_ms\":600000}")};
    const completions = [_]FakeCompletion{.{ .tool_calls = &calls }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    hooks.exec_plans = &.{.{ .result = .{
        .status = .failure,
        .cancelled = true,
        .model_output = result_output,
        .command_result_json = result_json,
    } }};
    hooks.command_replay_output = replay_output;
    hooks.command_replay_capability = &capability;
    hooks.cancel_on_execute = &fixture.cancel_flag;

    var config = fixture.config();
    config.session_child_capability = &capability;
    try runFakePrompt(&gateway, &hooks, config, fixture.job());
    debug_trace.shutdown();

    const trace = try readTraceFile(alloc, trace_path, 65_536);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "event=cancel_observed"));

    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqualStrings("terminal", hooks.executed_names.items[0]);
    try std.testing.expectEqual(@as(usize, 3), hooks.lifecycle_events.items.len);
    const terminal = hooks.lifecycle_events.items[2].terminal;
    try std.testing.expectEqual(types.ToolOutcomeKind.cancelled, terminal.outcome.kind);
    try std.testing.expectEqualStrings("Cancelled terminal", terminal.outcome.summary);
    try std.testing.expectEqualStrings(
        artifact_handle,
        terminal.command_artifact_handle orelse return error.TestExpectedArtifactHandle,
    );
    try std.testing.expect(terminal.result == null);
    try std.testing.expect(terminal.result_memory == null);
    try std.testing.expectEqual(@as(usize, 1), hooks.command_complete_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_event_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    const interrupted = hooks.history_turns.items[0].interrupted;
    const interrupted_call = interrupted.tool_call orelse return error.TestExpectedInterruptedToolCall;
    try std.testing.expectEqualStrings("call_cancelled_command", interrupted_call.id);
    try std.testing.expectEqualStrings("terminal", interrupted_call.name);
    try std.testing.expectEqual(@as(usize, 0), interrupted.completed_tool_names.len);
    try std.testing.expect(interrupted.execution.isEmpty());
    const presentation = interrupted.cancelled_command orelse
        return error.TestExpectedCancelledCommandPresentation;
    const descriptor = switch (presentation.output_replay orelse
        return error.TestExpectedReplay) {
        .available => |value| value,
        .unavailable => return error.TestExpectedReplay,
    };
    const page = try command_replay_store.readAgentPageManaged(
        alloc,
        &capability,
        descriptor.handle,
        1,
        4096,
    );
    defer alloc.free(page);
    try std.testing.expect(
        std.mem.find(u8, page, "CANCELLED-REPLAY-SENTINEL") != null,
    );
    var artifacts = try capability.iterate(alloc, .command_artifacts);
    defer artifacts.deinit();
    try std.testing.expectEqual(@as(usize, 1), artifacts.names.len);

    const complete_log = try alloc.print(
        "command_output_complete:{d}:call_cancelled_command",
        .{terminal.id.turn_id},
    );
    defer alloc.free(complete_log);
    const terminal_index = logIndex(&hooks, "status:finished:Cancelled terminal") orelse return error.TestMissingCancelledTerminal;
    const complete_index = logIndex(&hooks, complete_log) orelse return error.TestMissingCommandCompletion;
    const history_index = logIndex(&hooks, "history:interrupted") orelse return error.TestMissingInterruptedHistory;
    const finalized_index = logIndex(&hooks, "event:turn_finished") orelse return error.TestMissingTurnFinalization;
    try std.testing.expect(terminal_index < complete_index);
    try std.testing.expect(complete_index < history_index);
    try std.testing.expect(history_index < finalized_index);

    const follow_completions = [_]FakeCompletion{.{ .content = "The command was interrupted." }};
    var follow_gateway = FakeGateway.init(alloc, &follow_completions);
    defer follow_gateway.deinit();
    var follow_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer follow_hooks.deinit();
    var follow_fixture = PromptFixture{};
    var follow_job = follow_fixture.job();
    follow_job.prompt = @constCast("what happened?");
    follow_job.history = hooks.history_turns.items;

    try runFakePrompt(&follow_gateway, &follow_hooks, follow_fixture.config(), follow_job);

    try expectBodyContains(&follow_gateway, 0, "<turn_aborted>");
    try expectBodyContains(&follow_gateway, 0, session_runtime.aborted_tool_output);
    // History replays the legacy exec as the shell run it maps to.
    try expectBodyContains(&follow_gateway, 0, "\"toolName\":\"shell\"");
    try expectBodyContains(&follow_gateway, 0, "\"toolCallId\":\"call_cancelled_command\"");
    try expectBodyNotContains(&follow_gateway, 0, "RESULT-ONLY-OUTPUT-SENTINEL");
    try expectBodyNotContains(&follow_gateway, 0, "RESULT-JSON-ONLY-SENTINEL");
    try expectBodyNotContains(&follow_gateway, 0, "TERM-TAIL-SENTINEL");
    try expectBodyNotContains(&follow_gateway, 0, replay_output);
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, follow_gateway.request_bodies.items[0], descriptor.handle),
    );
    try expectBodyNotContains(&follow_gateway, 0, artifact_handle);
    try expectBodyNotContains(&follow_gateway, 0, artifact_path);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, follow_gateway.request_bodies.items[0], session_runtime.aborted_tool_output));
}

test "processQueuedPrompt does not interrupt for an unconfirmed cancellation result" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_unconfirmed", "terminal", "{\"action\":\"exec\",\"command\":\"sleep 5\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "Recovered after the failed command." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.exec_plans = &.{.{ .result = .{
        .status = .failure,
        .cancelled = true,
        .model_output = "command cancelled\n",
    } }};
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 0), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 0), hooks.interrupted_event_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.command_complete_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .assistant);
    try std.testing.expectEqual(types.ToolOutcomeKind.failed, hooks.lifecycle_events.items[2].terminal.outcome.kind);
    try expectBodyContains(&gateway, 1, "command cancelled");
}

/// Sets the turn's cancel flag when it runs after the host's first tool call
/// or its first or second permission request, as the browser terminal's pulse
/// does once it reads a cancel that came while that host wait ran, which
/// pulses nothing: input that `abort()` closed, or a Ctrl+C.
const LateCancelPulse = struct {
    cancel_flag: *std.atomic.Value(bool),
    hooks: *const FakeAgentRuntimeDeps,
    after: enum { first_execution, first_permission, second_permission },
    /// Pulses after that wait that still find no cancel, so the cancel
    /// reaches a later check.
    skip: usize = 0,
    runs: usize = 0,

    fn run(raw: *anyopaque) anyerror!void {
        const self: *LateCancelPulse = @ptrCast(@alignCast(raw));
        self.runs += 1;
        const waited = switch (self.after) {
            .first_execution => self.hooks.executed_names.items.len > 0,
            .first_permission => self.hooks.permission_names.items.len > 0,
            .second_permission => self.hooks.permission_names.items.len > 1,
        };
        if (!waited) return;
        if (self.skip > 0) {
            self.skip -= 1;
            return;
        }
        self.cancel_flag.store(true, .seq_cst);
    }
};

test "FXC-3625: a tool the host cancelled pulses first, and a cancel the pulse learns of ends the step there" {
    const alloc = std.testing.allocator;
    const cancelled_result: FakeExecPlan = .{ .result = .{
        .status = .failure,
        .cancelled = true,
        .model_output = "command cancelled\n",
    } };
    const step_calls = [_]ToolCall{
        toolCall("call_held", "terminal", "{\"action\":\"exec\",\"command\":\"hold-1\"}"),
        toolCall("call_next", "terminal", "{\"action\":\"exec\",\"command\":\"side-effect-2\"}"),
    };
    // The host ends the first call as a cancelled result or as error.Cancelled,
    // with a call after it or as the step's last call, after which no check
    // before a next call runs the pulse.
    for ([_]FakeExecPlan{ cancelled_result, .{ .err = error.Cancelled } }) |first_plan| for ([_]usize{ 2, 1 }) |call_count| {
        errdefer std.debug.print("failed case: {s} calls={d}\n", .{ @tagName(first_plan), call_count });
        const calls = step_calls[0..call_count];
        const completions = [_]FakeCompletion{
            .{ .tool_calls = calls },
            .{ .content = "UNEXPECTED_REQUEST_AFTER_CANCEL" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        const plans = [_]FakeExecPlan{ first_plan, .{ .result = .{ .model_output = "ok" } } };
        hooks.exec_plans = &plans;
        hooks.enable_recovery_checkpoint = true;
        var pulse: LateCancelPulse = .{ .cancel_flag = &fixture.cancel_flag, .hooks = &hooks, .after = .first_execution };
        hooks.cooperative_transport_pulse = .{ .ctx = &pulse, .run = LateCancelPulse.run };

        try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

        try std.testing.expect(pulse.runs >= 1);
        // The second call never starts, and no request or checkpoint follows.
        try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
        try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
        for (hooks.recovery_checkpoints.items) |checkpoint| {
            try std.testing.expectEqual(@as(usize, 0), checkpoint.execution.tool_steps.len);
        }
        try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
        const interrupted = hooks.history_turns.items[0].interrupted;
        try std.testing.expectEqual(@as(usize, 0), interrupted.completed_tool_names.len);
    };
}

test "FXC-3774: a cancel the pulse learns of after a tool that returned normally starts no next call" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        toolCall("call_first", "terminal", "{\"action\":\"exec\",\"command\":\"first\"}"),
        toolCall("call_next", "terminal", "{\"action\":\"exec\",\"command\":\"side-effect-2\"}"),
    };
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "UNEXPECTED_REQUEST_AFTER_CANCEL" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const plans = [_]FakeExecPlan{ .{ .result = .{ .model_output = "first ran" } }, .{ .result = .{ .model_output = "ok" } } };
    hooks.exec_plans = &plans;
    var pulse: LateCancelPulse = .{ .cancel_flag = &fixture.cancel_flag, .hooks = &hooks, .after = .first_execution };
    hooks.cooperative_transport_pulse = .{ .ctx = &pulse, .run = LateCancelPulse.run };

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    // The second call never starts: fx asks no permission for it, runs
    // nothing, and sends no request after the cancel.
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.permission_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
}

test "FXC-3774: a cancel the pulse learns of after a tool's permission keeps the tool from running" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_only", "terminal", "{\"action\":\"exec\",\"command\":\"side-effect-1\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "UNEXPECTED_REQUEST_AFTER_CANCEL" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var pulse: LateCancelPulse = .{ .cancel_flag = &fixture.cancel_flag, .hooks = &hooks, .after = .first_permission };
    hooks.cooperative_transport_pulse = .{ .ctx = &pulse, .run = LateCancelPulse.run };

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 1), hooks.permission_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
}

test "FXC-3795: a permission that ends in error.Cancelled while the cancel is only in the pulse ends the turn as cancelled" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_only", "terminal", "{\"action\":\"exec\",\"command\":\"side-effect-1\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "UNEXPECTED_REQUEST_AFTER_CANCEL" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    hooks.permission_errors = &[_]?anyerror{error.Cancelled};
    var pulse: LateCancelPulse = .{ .cancel_flag = &fixture.cancel_flag, .hooks = &hooks, .after = .first_permission };
    hooks.cooperative_transport_pulse = .{ .ctx = &pulse, .run = LateCancelPulse.run };

    // No raw error.Cancelled reaches the caller.
    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 1), hooks.permission_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
}

test "FXC-3795: a cancel the pulse learns of after a permission answer keeps no grant and records no denial" {
    const alloc = std.testing.allocator;
    for ([_]types.ToolPermissionDecision{ .always, .deny }) |decision| {
        errdefer std.debug.print("failed case: {s}\n", .{@tagName(decision)});
        const calls = [_]ToolCall{toolCall("call_only", "terminal", "{\"action\":\"exec\",\"command\":\"side-effect-1\"}")};
        const completions = [_]FakeCompletion{
            .{ .tool_calls = &calls },
            .{ .content = "UNEXPECTED_REQUEST_AFTER_CANCEL" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        const decisions = [_]types.ToolPermissionDecision{decision};
        hooks.permission_decisions = &decisions;
        var pulse: LateCancelPulse = .{ .cancel_flag = &fixture.cancel_flag, .hooks = &hooks, .after = .first_permission };
        hooks.cooperative_transport_pulse = .{ .ctx = &pulse, .run = LateCancelPulse.run };

        try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

        // An "always" keeps no session grant, and a denial is neither recorded
        // nor kept as the call's result.
        try std.testing.expectEqual(@as(usize, 0), hooks.propagated_grants.items.len);
        try std.testing.expectEqual(@as(usize, 0), hooks.rejected_names.items.len);
        try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
        try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
        try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
        try std.testing.expectEqual(@as(usize, 0), hooks.history_turns.items[0].interrupted.completed_tool_names.len);
    }
}

/// A subagent's live authority that changes once, after the call's first
/// permission answer, so fx asks again for the new authority.
const AuthorityChangingOnce = struct {
    calls: usize = 0,

    fn resolve(raw: *anyopaque, _: Allocator, _: ToolCall, _: []const u8, _: []const u8, _: tool_dispatch.PermissionTargetKind) !runtime_deps.ResolvedLiveToolAuthority {
        const self: *AuthorityChangingOnce = @ptrCast(@alignCast(raw));
        self.calls += 1;
        return .{
            .authority = .{ .generation = @min(self.calls, 2), .root_id = "root", .tools = &.{"terminal"}, .integrations = &.{}, .rules = .{}, .grants = &.{}, .permission_mode = .ask },
            .decision = .ask,
        };
    }
};

test "FXC-3795: a revalidation that ends in error.Cancelled while the cancel is only in the pulse ends the turn as cancelled" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_only", "terminal", "{\"action\":\"exec\",\"command\":\"side-effect-1\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "UNEXPECTED_REQUEST_AFTER_CANCEL" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var authority: AuthorityChangingOnce = .{};
    hooks.live_tool_authority = .{ .context = &authority, .resolve_fn = AuthorityChangingOnce.resolve };
    hooks.permission_errors = &[_]?anyerror{ null, error.Cancelled };
    var pulse: LateCancelPulse = .{ .cancel_flag = &fixture.cancel_flag, .hooks = &hooks, .after = .second_permission };
    hooks.cooperative_transport_pulse = .{ .ctx = &pulse, .run = LateCancelPulse.run };

    // No raw error.Cancelled reaches the caller.
    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 2), hooks.permission_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
}

test "FXC-3795: a cancel the pulse learns of after a revalidation answer keeps no grant and records no denial" {
    const alloc = std.testing.allocator;
    for ([_]types.ToolPermissionDecision{ .always, .deny }) |decision| {
        errdefer std.debug.print("failed case: {s}\n", .{@tagName(decision)});
        const calls = [_]ToolCall{toolCall("call_only", "terminal", "{\"action\":\"exec\",\"command\":\"side-effect-1\"}")};
        const completions = [_]FakeCompletion{
            .{ .tool_calls = &calls },
            .{ .content = "UNEXPECTED_REQUEST_AFTER_CANCEL" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var authority: AuthorityChangingOnce = .{};
        hooks.live_tool_authority = .{ .context = &authority, .resolve_fn = AuthorityChangingOnce.resolve };
        const decisions = [_]types.ToolPermissionDecision{ .once, decision };
        hooks.permission_decisions = &decisions;
        var pulse: LateCancelPulse = .{ .cancel_flag = &fixture.cancel_flag, .hooks = &hooks, .after = .second_permission };
        hooks.cooperative_transport_pulse = .{ .ctx = &pulse, .run = LateCancelPulse.run };

        try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

        try std.testing.expectEqual(@as(usize, 2), hooks.permission_names.items.len);
        try std.testing.expectEqual(@as(usize, 0), hooks.propagated_grants.items.len);
        try std.testing.expectEqual(@as(usize, 0), hooks.rejected_names.items.len);
        try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
        try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
        try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
        try std.testing.expectEqual(@as(usize, 0), hooks.history_turns.items[0].interrupted.completed_tool_names.len);
    }
}

/// Two calls that run as one group, each with its own permission.
const group_calls = [_]ToolCall{
    toolCall("call_fetch_1", "web_fetch", "{\"url\":\"https://one.example\"}"),
    toolCall("call_fetch_2", "web_fetch", "{\"url\":\"https://two.example\"}"),
};

/// Runs `group_calls` in auto mode, the only mode where read-only calls
/// form a group.
fn runGroupPrompt(gateway: *FakeGateway, hooks: *FakeAgentRuntimeDeps, fixture: *PromptFixture) !void {
    var job = fixture.job();
    job.permission_mode = .auto;
    try runFakePrompt(gateway, hooks, fixture.config(), job);
}

test "FXC-4073: a group permission that ends in error.Cancelled while the cancel is only in the pulse ends the turn as cancelled" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &group_calls },
        .{ .content = "UNEXPECTED_REQUEST_AFTER_CANCEL" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    hooks.permission_errors = &[_]?anyerror{error.Cancelled};
    var pulse: LateCancelPulse = .{ .cancel_flag = &fixture.cancel_flag, .hooks = &hooks, .after = .first_permission };
    hooks.cooperative_transport_pulse = .{ .ctx = &pulse, .run = LateCancelPulse.run };

    // No raw error.Cancelled reaches the caller.
    try runGroupPrompt(&gateway, &hooks, &fixture);

    try std.testing.expectEqual(@as(usize, 1), hooks.permission_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    // The check that took the cancel ends the turn at the call it asked
    // about; an error that left the loop would end it naming no call.
    try std.testing.expectEqualStrings("web_fetch", hooks.interrupted_tool_name orelse "");
}

test "FXC-4073: a cancel the pulse learns of after a group permission answer keeps no grant, records no denial, and asks no more" {
    const alloc = std.testing.allocator;
    for ([_]types.ToolPermissionDecision{ .always, .deny }) |decision| {
        errdefer std.debug.print("failed case: {s}\n", .{@tagName(decision)});
        const completions = [_]FakeCompletion{
            .{ .tool_calls = &group_calls },
            .{ .content = "UNEXPECTED_REQUEST_AFTER_CANCEL" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        const decisions = [_]types.ToolPermissionDecision{ decision, .once };
        hooks.permission_decisions = &decisions;
        var pulse: LateCancelPulse = .{ .cancel_flag = &fixture.cancel_flag, .hooks = &hooks, .after = .first_permission };
        hooks.cooperative_transport_pulse = .{ .ctx = &pulse, .run = LateCancelPulse.run };

        try runGroupPrompt(&gateway, &hooks, &fixture);

        try std.testing.expectEqual(@as(usize, 1), hooks.permission_names.items.len);
        try std.testing.expectEqual(@as(usize, 0), hooks.propagated_grants.items.len);
        try std.testing.expectEqual(@as(usize, 0), hooks.rejected_names.items.len);
        try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
        try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
        try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    }
}

test "FXC-4073: a cancel the pulse learns of after a group's last answer starts none of its calls" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &group_calls },
        .{ .content = "UNEXPECTED_REQUEST_AFTER_CANCEL" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    // The pulse after the last answer finds no cancel; the group's check
    // before it runs is the first to find one.
    var pulse: LateCancelPulse = .{ .cancel_flag = &fixture.cancel_flag, .hooks = &hooks, .after = .second_permission, .skip = 1 };
    hooks.cooperative_transport_pulse = .{ .ctx = &pulse, .run = LateCancelPulse.run };
    var activity: StartedActivity = .{};
    hooks.tool_activity_recorder = .{ .context = &activity, .record_fn = StartedActivity.record };

    try runGroupPrompt(&gateway, &hooks, &fixture);

    try std.testing.expectEqual(@as(usize, 2), hooks.permission_names.items.len);
    // A cancel this check missed would still mark each call started for a
    // parent's activity row before the run itself read the cancel.
    try std.testing.expectEqual(@as(usize, 0), activity.started);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
}

/// Counts the calls a parent's activity row is told have started.
const StartedActivity = struct {
    started: usize = 0,

    fn record(raw: *anyopaque, _: []const u8, _: []const u8, phase: runtime_deps.ToolActivityPhase) anyerror!void {
        const self: *StartedActivity = @ptrCast(@alignCast(raw));
        if (phase == .started) self.started += 1;
    }
};

test "FXC-4073: a cancel the pulse learns of after a group ran sends no next request and settles no later call" {
    const alloc = std.testing.allocator;
    // After the group, a call with broken arguments, which the step would
    // reject on its own before its next cancel check.
    const calls = group_calls ++ [_]ToolCall{.{
        .id = "call_after_group",
        .name = "terminal",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
    }};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "UNEXPECTED_REQUEST_AFTER_CANCEL" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var pulse: LateCancelPulse = .{ .cancel_flag = &fixture.cancel_flag, .hooks = &hooks, .after = .first_execution };
    hooks.cooperative_transport_pulse = .{ .ctx = &pulse, .run = LateCancelPulse.run };

    try runGroupPrompt(&gateway, &hooks, &fixture);

    try std.testing.expectEqual(@as(usize, 2), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    // A cancel missed after the group would reject the broken call before
    // the step looks at the flag again.
    try std.testing.expectEqual(@as(usize, 0), hooks.rejected_names.items.len);
}

/// Fails every pulse once the turn is cancelled, as a host whose pulse
/// breaks after its cancel.
const FailingAfterCancelPulse = struct {
    cancel_flag: *std.atomic.Value(bool),
    after_cancel: usize = 0,

    fn run(raw: *anyopaque) anyerror!void {
        const self: *FailingAfterCancelPulse = @ptrCast(@alignCast(raw));
        if (!self.cancel_flag.load(.seq_cst)) return;
        self.after_cancel += 1;
        return error.TestPulseAfterCancel;
    }
};

test "FXC-4370: a group or a call that ends after the turn's cancel pulses no more, so a pulse error then cannot fail the turn" {
    const alloc = std.testing.allocator;
    const single = [_]ToolCall{toolCall("call_only", "terminal", "{\"action\":\"exec\",\"command\":\"side-effect-1\"}")};
    for ([_]enum { group, single }{ .group, .single }) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{@tagName(case)});
        const calls: []const ToolCall = if (case == .group) &group_calls else &single;
        const completions = [_]FakeCompletion{
            .{ .tool_calls = calls },
            .{ .content = "UNEXPECTED_REQUEST_AFTER_CANCEL" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        // The tool sets the turn's cancel while it runs, and the single
        // call then ends in error.Cancelled.
        hooks.cancel_on_execute = &fixture.cancel_flag;
        const plans = [_]FakeExecPlan{.{ .err = error.Cancelled }};
        if (case == .single) hooks.exec_plans = &plans;
        var pulse: FailingAfterCancelPulse = .{ .cancel_flag = &fixture.cancel_flag };
        hooks.cooperative_transport_pulse = .{ .ctx = &pulse, .run = FailingAfterCancelPulse.run };

        switch (case) {
            .group => try runGroupPrompt(&gateway, &hooks, &fixture),
            .single => try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job()),
        }

        try std.testing.expectEqual(@as(usize, 0), pulse.after_cancel);
        try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
        try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    }
}

test "FXC-4370: a cancel the pulse learns of after a single call checks and asks nothing for the group after it" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{.{ .id = "call_first", .name = "terminal", .arguments_json = "{\"action\":\"exec\",\"command\":\"first\"}" }} ++ group_calls;
    // The group's check before it validates each call finds the cancel, or,
    // when the pulses there still find none, its check before each
    // permission does.
    for ([_]usize{ 0, 2 }) |skip| {
        errdefer std.debug.print("failed case: skip={d}\n", .{skip});
        const completions = [_]FakeCompletion{
            .{ .tool_calls = &calls },
            .{ .content = "UNEXPECTED_REQUEST_AFTER_CANCEL" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        const plans = [_]FakeExecPlan{.{ .result = .{ .model_output = "first ran" } }};
        hooks.exec_plans = &plans;
        var pulse: LateCancelPulse = .{ .cancel_flag = &fixture.cancel_flag, .hooks = &hooks, .after = .first_execution, .skip = skip };
        hooks.cooperative_transport_pulse = .{ .ctx = &pulse, .run = LateCancelPulse.run };

        try runGroupPrompt(&gateway, &hooks, &fixture);

        // Only the first call asked and ran.
        try std.testing.expectEqual(@as(usize, 1), hooks.permission_names.items.len);
        try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
        try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
        try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
        if (skip == 0) {
            // The first check finds the cancel before it checks whether
            // either group call is available.
            for (hooks.availability_checked_names.items) |name| {
                try std.testing.expect(!std.mem.eql(u8, name, "web_fetch"));
            }
        }
    }
}

test "FXC-4467: a cancel the pulse learns of after a single call settles no blocked call after it" {
    const alloc = std.testing.allocator;
    // After the call, one with broken arguments, which the step would
    // reject on its own before its next cancel check.
    const calls = [_]ToolCall{
        toolCall("call_first", "terminal", "{\"action\":\"exec\",\"command\":\"first\"}"),
        .{ .id = "call_broken", .name = "terminal", .arguments_json = "{}", .argument_integrity = .malformed_json },
    };
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "UNEXPECTED_REQUEST_AFTER_CANCEL" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const plans = [_]FakeExecPlan{.{ .result = .{ .model_output = "first ran" } }};
    hooks.exec_plans = &plans;
    var pulse: LateCancelPulse = .{ .cancel_flag = &fixture.cancel_flag, .hooks = &hooks, .after = .first_execution };
    hooks.cooperative_transport_pulse = .{ .ctx = &pulse, .run = LateCancelPulse.run };

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    // A cancel missed after the call would reject the broken call before
    // the step looks at the flag again.
    try std.testing.expectEqual(@as(usize, 0), hooks.rejected_names.items.len);
}

/// Sets the turn's cancel flag in every pulse once the host ran `executions`
/// tool calls, as `LateCancelPulse` does after the first.
const CancelAfterExecutionsPulse = struct {
    cancel_flag: *std.atomic.Value(bool),
    hooks: *const FakeAgentRuntimeDeps,
    executions: usize,

    fn run(raw: *anyopaque) anyerror!void {
        const self: *CancelAfterExecutionsPulse = @ptrCast(@alignCast(raw));
        if (self.hooks.executed_names.items.len >= self.executions) self.cancel_flag.store(true, .seq_cst);
    }
};

test "FXC-4467: a cancel the pulse learns of after a step's last call ends the turn as cancelled, not as a repeated failure" {
    const alloc = std.testing.allocator;
    // The same shell call fails in three steps, which ends the turn as
    // failed at the third step's end.
    const failing = [_]ToolCall{toolCall("shell_failing", "shell", "{\"command\":\"false\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &failing },
        .{ .tool_calls = &failing },
        .{ .tool_calls = &failing },
        .{ .content = "UNEXPECTED_REQUEST_AFTER_CANCEL" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const failed: FakeExecPlan = .{ .result = .{ .model_output = "shell failed", .status = .failure } };
    const plans = [_]FakeExecPlan{ failed, failed, failed };
    hooks.exec_plans = &plans;
    var pulse: CancelAfterExecutionsPulse = .{ .cancel_flag = &fixture.cancel_flag, .hooks = &hooks, .executions = 3 };
    hooks.cooperative_transport_pulse = .{ .ctx = &pulse, .run = CancelAfterExecutionsPulse.run };

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 3), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
}

const SteerAfterExecutionsPulse = test_support.SteerAfterExecutionsPulse;
const step_end_steering = [_][]const u8{"STEER_AT_STEP_END"};

test "FXC-4596: steering the pulse learns of after a step's last call joins after the step's notices" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_first", "terminal", "{\"action\":\"exec\",\"command\":\"first\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "STEERED_DONE" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const plans = [_]FakeExecPlan{.{ .result = .{ .model_output = "first ran", .system_notice = "STEP_NOTICE_BEFORE_STEER" } }};
    hooks.exec_plans = &plans;
    hooks.immediate_steering_messages = &step_end_steering;
    hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
    var pulse: SteerAfterExecutionsPulse = .{ .cancel_flag = &fixture.cancel_flag, .hooks = &hooks, .executions = 1 };
    hooks.cooperative_transport_pulse = .{ .ctx = &pulse, .run = SteerAfterExecutionsPulse.run };

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    // The step's notice comes before the steering, as at the next step's start.
    try expectBodyContainsInOrder(&gateway, 1, &.{ "STEP_NOTICE_BEFORE_STEER", "STEER_AT_STEP_END" });
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "FXC-4596: steering the pulse learns of after a repeated shell failure goes on to the next step, not the failure" {
    const alloc = std.testing.allocator;
    // The same shell call fails in three steps, which ends the turn as
    // failed at the third step's end unless steering joins it there.
    const failing = [_]ToolCall{toolCall("shell_failing", "shell", "{\"command\":\"false\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &failing },
        .{ .tool_calls = &failing },
        .{ .tool_calls = &failing },
        .{ .content = "STEERED_DONE" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const failed: FakeExecPlan = .{ .result = .{ .model_output = "shell failed", .status = .failure } };
    const plans = [_]FakeExecPlan{ failed, failed, failed };
    hooks.exec_plans = &plans;
    hooks.immediate_steering_messages = &step_end_steering;
    hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
    var pulse: SteerAfterExecutionsPulse = .{ .cancel_flag = &fixture.cancel_flag, .hooks = &hooks, .executions = 3 };
    hooks.cooperative_transport_pulse = .{ .ctx = &pulse, .run = SteerAfterExecutionsPulse.run };

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 4), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 3, "STEER_AT_STEP_END");
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
    try std.testing.expectEqualStrings("STEERED_DONE", hooks.finish_assistant_text.?);
}

test "FXC-4596: steering the pulse learns of after the last allowed step's calls is not taken into the ending turn" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_first", "terminal", "{\"action\":\"exec\",\"command\":\"first\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "UNEXPECTED_REQUEST_AFTER_LIMIT" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const plans = [_]FakeExecPlan{.{ .result = .{ .model_output = "first ran" } }};
    hooks.exec_plans = &plans;
    hooks.immediate_steering_messages = &step_end_steering;
    hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
    var pulse: SteerAfterExecutionsPulse = .{ .cancel_flag = &fixture.cancel_flag, .hooks = &hooks, .executions = 1 };
    hooks.cooperative_transport_pulse = .{ .ctx = &pulse, .run = SteerAfterExecutionsPulse.run };
    var config = fixture.config();
    config.agent_step_limit = 1;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    // No step is left for the steering, so it stays queued for the next
    // turn; taken here, the ending turn would drop it.
    try std.testing.expectEqual(@as(usize, 0), hooks.immediate_steering_take_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
}

test "FXC-4596: steering the pulse learns of after a step that ran a provider tool joins after the step's reply" {
    const alloc = std.testing.allocator;
    // The reply ran a provider tool and stops, so it is a terminal provider
    // completion, which the step's end would deliver as the turn's reply.
    const provider_calls = [_]ToolCall{.{
        .id = "call_search",
        .name = "perplexity_search",
        .arguments_json = "{}",
        .provider_result = "search result",
        .provenance = .provider_executed,
    }};
    const completions = [_]FakeCompletion{
        .{ .chunks = &.{"PROVIDER_REPLY"}, .content = "PROVIDER_REPLY", .tool_calls = &provider_calls, .finish_reason = .stop },
        .{ .chunks = &.{"STEERED_DONE"}, .content = "STEERED_DONE" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    hooks.immediate_steering_messages = &step_end_steering;
    hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
    var pulse: SteerAfterLifecyclePulse = .{ .cancel_flag = &fixture.cancel_flag, .hooks = &hooks };
    hooks.cooperative_transport_pulse = .{ .ctx = &pulse, .run = SteerAfterLifecyclePulse.run };

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expect(pulse.fired);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContainsInOrder(&gateway, 1, &.{ "PROVIDER_REPLY", "STEER_AT_STEP_END" });
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
    try std.testing.expectEqualStrings("STEERED_DONE", hooks.finish_assistant_text.?);
}

test "a cancel the pulse learns of after a reply split around its search saves the text before the search once" {
    const alloc = std.testing.allocator;
    const provider_calls = [_]ToolCall{.{
        .id = "call_search",
        .name = "exa_search",
        .arguments_json = "{}",
        .provider_result = "{\"results\":[]}",
        .provenance = .provider_executed,
    }};
    // The replay puts "Checking. " before the search and "Found it." after
    // it, so the search's step keeps the first and the reply the second.
    const state = "[{\"type\":\"text\",\"offset\":0,\"length\":10},{\"type\":\"tool-call\",\"toolCallId\":\"call_search\"},{\"type\":\"text\",\"offset\":10,\"length\":9}]";
    const completions = [_]FakeCompletion{
        .{ .chunks = &.{"Checking. Found it."}, .content = "Checking. Found it.", .tool_calls = &provider_calls, .finish_reason = .stop, .provider_state_json = state },
        .{ .content = "UNEXPECTED_REQUEST_AFTER_CANCEL" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var pulse: SteerAfterLifecyclePulse = .{ .cancel_flag = &fixture.cancel_flag, .hooks = &hooks };
    hooks.cooperative_transport_pulse = .{ .ctx = &pulse, .run = SteerAfterLifecyclePulse.run };

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expect(pulse.fired);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    const turn = hooks.history_turns.items[hooks.history_turns.items.len - 1].interrupted;
    try std.testing.expectEqual(@as(usize, 1), turn.execution.tool_steps.len);
    try std.testing.expectEqualStrings("Checking. ", turn.execution.tool_steps[0].assistant.?);
    try std.testing.expectEqualStrings("Found it.", turn.assistant.?);
}

test "FXC-4690: steering the pulse learns of after a clean or file-editing step ends the shell failure streak before it" {
    const alloc = std.testing.allocator;
    const failing = [_]ToolCall{toolCall("shell_failing", "shell", "{\"command\":\"false\"}")};
    const clean = [_]ToolCall{toolCall("call_clean", "terminal", "{\"action\":\"exec\",\"command\":\"clean\"}")};
    // The step edits a file, so its own failure of the same call starts
    // the streak over.
    const editing = [_]ToolCall{
        toolCall("call_write", "write_file", "{\"path\":\"notes.md\",\"content\":\"x\"}"),
        failing[0],
    };
    const failed: FakeExecPlan = .{ .result = .{ .model_output = "shell failed", .status = .failure } };
    const ran: FakeExecPlan = .{ .result = .{ .model_output = "ran" } };
    const Case = struct { name: []const u8, third_step: []const ToolCall, plans: []const FakeExecPlan };
    const cases = [_]Case{
        .{ .name = "clean", .third_step = &clean, .plans = &.{ failed, failed, ran, failed } },
        .{ .name = "file-editing", .third_step = &editing, .plans = &.{ failed, failed, ran, failed, failed } },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        // Two steps fail the same shell call, the third ends with steering,
        // and the fourth fails it once more. Only an unbroken streak of
        // three ends the turn.
        const completions = [_]FakeCompletion{
            .{ .tool_calls = &failing },
            .{ .tool_calls = &failing },
            .{ .tool_calls = case.third_step },
            .{ .tool_calls = &failing },
            .{ .content = "RECOVERED_DONE" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        hooks.exec_plans = case.plans;
        hooks.immediate_steering_messages = &step_end_steering;
        hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
        var pulse: SteerAfterExecutionsPulse = .{ .cancel_flag = &fixture.cancel_flag, .hooks = &hooks, .executions = 2 + case.third_step.len };
        hooks.cooperative_transport_pulse = .{ .ctx = &pulse, .run = SteerAfterExecutionsPulse.run };

        try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

        try std.testing.expect(pulse.fired);
        try std.testing.expectEqual(@as(usize, 5), gateway.request_bodies.items.len);
        try expectBodyContains(&gateway, 3, "STEER_AT_STEP_END");
        try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
        try std.testing.expectEqualStrings("RECOVERED_DONE", hooks.finish_assistant_text.?);
    }
}

test "FXC-4690: steering the pulse learns of after a valid step ends the malformed arguments streak before it" {
    const alloc = std.testing.allocator;
    const broken = [_]ToolCall{.{ .id = "call_broken", .name = "web_fetch", .arguments_json = "{}", .argument_integrity = .malformed_json }};
    const clean = [_]ToolCall{toolCall("call_clean", "terminal", "{\"action\":\"exec\",\"command\":\"clean\"}")};
    // Two steps hold only broken calls, the third a valid call that ends
    // with steering, and the fourth one more broken call. Only three broken
    // steps in a row end the turn.
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &broken },
        .{ .tool_calls = &broken },
        .{ .tool_calls = &clean },
        .{ .tool_calls = &broken },
        .{ .content = "RECOVERED_DONE" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const plans = [_]FakeExecPlan{.{ .result = .{ .model_output = "ran" } }};
    hooks.exec_plans = &plans;
    hooks.immediate_steering_messages = &step_end_steering;
    hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
    var pulse: SteerAfterExecutionsPulse = .{ .cancel_flag = &fixture.cancel_flag, .hooks = &hooks, .executions = 1 };
    hooks.cooperative_transport_pulse = .{ .ctx = &pulse, .run = SteerAfterExecutionsPulse.run };

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expect(pulse.fired);
    try std.testing.expectEqual(@as(usize, 5), gateway.request_bodies.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
    try std.testing.expectEqualStrings("RECOVERED_DONE", hooks.finish_assistant_text.?);
}

const invalid_shell_output = "{\"error\":{\"code\":\"invalid_shell_request\",\"executed\":false,\"problems\":[\"missing field\"]}}";

test "FXC-4690: steering the pulse learns of after a clean step ends the shell validation streak before it" {
    const alloc = std.testing.allocator;
    const invalid = [_]ToolCall{toolCall("shell_invalid", "shell", "{\"command\":\"\"}")};
    const clean = [_]ToolCall{toolCall("call_clean", "terminal", "{\"action\":\"exec\",\"command\":\"clean\"}")};
    // A shell call fails validation, a clean step ends with steering, and
    // the same validation error comes once more. Only the same error in two
    // steps in a row ends the turn.
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &invalid },
        .{ .tool_calls = &clean },
        .{ .tool_calls = &invalid },
        .{ .content = "RECOVERED_DONE" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const plans = [_]FakeExecPlan{.{ .result = .{ .model_output = "ran" } }};
    hooks.exec_plans = &plans;
    hooks.validation_results = &.{ invalid_shell_output, null, invalid_shell_output };
    hooks.immediate_steering_messages = &step_end_steering;
    hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
    var pulse: SteerAfterExecutionsPulse = .{ .cancel_flag = &fixture.cancel_flag, .hooks = &hooks, .executions = 1 };
    hooks.cooperative_transport_pulse = .{ .ctx = &pulse, .run = SteerAfterExecutionsPulse.run };

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expect(pulse.fired);
    try std.testing.expectEqual(@as(usize, 3), hooks.validated_names.items.len);
    try std.testing.expectEqual(@as(usize, 4), gateway.request_bodies.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
    try std.testing.expectEqualStrings("RECOVERED_DONE", hooks.finish_assistant_text.?);
}

test "FXC-4690: steering that goes on past a repeated shell validation error keeps the shell failure streak of that step" {
    const alloc = std.testing.allocator;
    const failing = toolCall("shell_failing", "shell", "{\"command\":\"false\"}");
    const invalid_and_failing = [_]ToolCall{ toolCall("shell_invalid", "shell", "{\"command\":\"\"}"), failing };
    const only_failing = [_]ToolCall{failing};
    // The same validation error in two steps ends the turn at the second
    // step's end, where steering goes on instead. The shell call that fails
    // beside it fails in the third step too, which makes three steps in a
    // row, so the turn ends there.
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &invalid_and_failing },
        .{ .tool_calls = &invalid_and_failing },
        .{ .tool_calls = &only_failing },
        .{ .content = "UNEXPECTED_REQUEST_AFTER_STREAK" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const failed: FakeExecPlan = .{ .result = .{ .model_output = "shell failed", .status = .failure } };
    hooks.exec_plans = &.{ failed, failed, failed };
    hooks.validation_results = &.{ invalid_shell_output, null, invalid_shell_output };
    hooks.steering_messages = &.{"STEER_AT_VALIDATION_STOP"};
    hooks.steering_take_at = 3;

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 3), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 2, "STEER_AT_VALIDATION_STOP");
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}

fn invalidShellOutput(comptime problem: []const u8) []const u8 {
    return "{\"error\":{\"code\":\"invalid_shell_request\",\"executed\":false,\"problems\":[\"" ++ problem ++ "\"]}}";
}

test "FXC-4824: steering that goes on past a repeated shell validation error ends the streaks that step broke" {
    const alloc = std.testing.allocator;
    const e1 = invalidShellOutput("E1");
    const e2 = invalidShellOutput("E2");
    const e3 = invalidShellOutput("E3");
    const invalid_1 = toolCall("shell_invalid_1", "shell", "{\"command\":\"\"}");
    const invalid_2 = toolCall("shell_invalid_2", "shell", "{\"command\":\"\"}");
    const invalid_3 = toolCall("shell_invalid_3", "shell", "{\"command\":\"\"}");
    const first_step = [_]ToolCall{ invalid_1, invalid_2 };
    const second_step = [_]ToolCall{ invalid_1, invalid_3 };
    // The second step repeats E1, which ends the turn at its end, where
    // steering goes on instead. That step broke E2's streak and started
    // E3's, so only E3 in the third step ends the turn.
    const Case = struct { name: []const u8, third_step: ToolCall, third_output: []const u8, stops: bool };
    const cases = [_]Case{
        .{ .name = "the broken error", .third_step = invalid_2, .third_output = e2, .stops = false },
        .{ .name = "the new error", .third_step = invalid_3, .third_output = e3, .stops = true },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        const third_step = [_]ToolCall{case.third_step};
        const completions = [_]FakeCompletion{
            .{ .tool_calls = &first_step },
            .{ .tool_calls = &second_step },
            .{ .tool_calls = &third_step },
            .{ .content = "RECOVERED_DONE" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        hooks.validation_results = &.{ e1, e2, e1, e3, case.third_output };
        hooks.steering_messages = &.{"STEER_AT_VALIDATION_STOP"};
        hooks.steering_take_at = 3;

        try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

        try std.testing.expectEqual(@as(usize, 5), hooks.validated_names.items.len);
        try expectBodyContains(&gateway, 2, "STEER_AT_VALIDATION_STOP");
        if (case.stops) {
            try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
            try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
        } else {
            try std.testing.expectEqual(@as(usize, 4), gateway.request_bodies.items.len);
            try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
            try std.testing.expectEqualStrings("RECOVERED_DONE", hooks.finish_assistant_text.?);
        }
    }
}

test "FXC-4824: steering the pulse learns of after a step's last group ran joins after the group, as after a single call" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &group_calls },
        .{ .content = "STEERED_DONE" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const plans: [2]FakeExecPlan = @splat(.{ .result = .{ .model_output = "ran" } });
    hooks.exec_plans = &plans;
    hooks.immediate_steering_messages = &step_end_steering;
    hooks.immediate_steering_cancel_flag = &fixture.cancel_flag;
    var pulse: SteerAfterExecutionsPulse = .{ .cancel_flag = &fixture.cancel_flag, .hooks = &hooks, .executions = 2 };
    hooks.cooperative_transport_pulse = .{ .ctx = &pulse, .run = SteerAfterExecutionsPulse.run };

    try runGroupPrompt(&gateway, &hooks, &fixture);

    try std.testing.expect(pulse.fired);
    try std.testing.expectEqual(@as(usize, 2), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 1, "STEER_AT_STEP_END");
    try std.testing.expectEqual(@as(usize, 0), hooks.interrupted_history_count);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
    try std.testing.expectEqualStrings("STEERED_DONE", hooks.finish_assistant_text.?);
}

test "FXC-4690: a cancel in or after a parallel group ends each call after the group as cancelled" {
    const alloc = std.testing.allocator;
    const first = toolCall("call_first", "terminal", "{\"action\":\"exec\",\"command\":\"first\"}");
    const trailing = toolCall("call_trailing", "terminal", "{\"action\":\"exec\",\"command\":\"trailing\"}");
    const before_group = [_]ToolCall{ first, group_calls[0], group_calls[1], trailing };
    const group_first = [_]ToolCall{ group_calls[0], group_calls[1], trailing };
    const Case = struct { name: []const u8, calls: []const ToolCall, pulse: LateCancelPulse, executed: usize };
    // Each case finds the cancel at another of the group's checks.
    const cases = [_]Case{
        .{ .name = "before the group checks its calls", .calls = &before_group, .pulse = .{ .cancel_flag = undefined, .hooks = undefined, .after = .first_execution }, .executed = 1 },
        .{ .name = "before the group asks for a call", .calls = &before_group, .pulse = .{ .cancel_flag = undefined, .hooks = undefined, .after = .first_execution, .skip = 2 }, .executed = 1 },
        .{ .name = "after a group permission answer", .calls = &group_first, .pulse = .{ .cancel_flag = undefined, .hooks = undefined, .after = .first_permission }, .executed = 0 },
        .{ .name = "before the group runs", .calls = &group_first, .pulse = .{ .cancel_flag = undefined, .hooks = undefined, .after = .second_permission, .skip = 1 }, .executed = 0 },
        .{ .name = "after the group ran", .calls = &group_first, .pulse = .{ .cancel_flag = undefined, .hooks = undefined, .after = .first_execution }, .executed = 2 },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        const completions = [_]FakeCompletion{
            .{ .tool_calls = case.calls },
            .{ .content = "UNEXPECTED_REQUEST_AFTER_CANCEL" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        const plans: [2]FakeExecPlan = @splat(.{ .result = .{ .model_output = "ran" } });
        hooks.exec_plans = &plans;
        var pulse = case.pulse;
        pulse.cancel_flag = &fixture.cancel_flag;
        pulse.hooks = &hooks;
        hooks.cooperative_transport_pulse = .{ .ctx = &pulse, .run = LateCancelPulse.run };

        try runGroupPrompt(&gateway, &hooks, &fixture);

        try std.testing.expectEqual(case.executed, hooks.executed_names.items.len);
        try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
        try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
        // The call after the group never runs, so it ends as cancelled, as
        // every call after a single call that sees the cancel does.
        try test_support.expectSingleTerminalOutcome(hooks.lifecycle_events.items, "call_trailing", .cancelled);
    }
}

/// Sets the turn's cancel flag once, in the first pulse after the host
/// showed a tool call's end, as steering that cancels the turn does once.
const SteerAfterLifecyclePulse = struct {
    cancel_flag: *std.atomic.Value(bool),
    hooks: *const FakeAgentRuntimeDeps,
    fired: bool = false,

    fn run(raw: *anyopaque) anyerror!void {
        const self: *SteerAfterLifecyclePulse = @ptrCast(@alignCast(raw));
        if (self.fired) return;
        for (self.hooks.lifecycle_events.items) |event| {
            if (event != .terminal) continue;
            self.fired = true;
            self.cancel_flag.store(true, .seq_cst);
            return;
        }
    }
};

test "FXC-4596: a cancel the pulse learns of after a single call settles no blocked call in the group after it" {
    const alloc = std.testing.allocator;
    const first = toolCall("call_first", "terminal", "{\"action\":\"exec\",\"command\":\"first\"}");
    const broken_1: ToolCall = .{ .id = "call_broken_1", .name = "web_fetch", .arguments_json = "{}", .argument_integrity = .malformed_json };
    const broken_2: ToolCall = .{ .id = "call_broken_2", .name = "web_fetch", .arguments_json = "{}", .argument_integrity = .malformed_json };
    // The group after the call holds only broken calls, or a broken call
    // before one that would run.
    const groups = [_][3]ToolCall{
        .{ first, broken_1, broken_2 },
        .{ first, broken_1, group_calls[1] },
    };
    for (groups, 0..) |calls, case| {
        errdefer std.debug.print("failed case: {d}\n", .{case});
        const completions = [_]FakeCompletion{
            .{ .tool_calls = &calls },
            .{ .content = "UNEXPECTED_REQUEST_AFTER_CANCEL" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        const plans = [_]FakeExecPlan{.{ .result = .{ .model_output = "first ran" } }};
        hooks.exec_plans = &plans;
        var pulse: LateCancelPulse = .{ .cancel_flag = &fixture.cancel_flag, .hooks = &hooks, .after = .first_execution };
        hooks.cooperative_transport_pulse = .{ .ctx = &pulse, .run = LateCancelPulse.run };

        try runGroupPrompt(&gateway, &hooks, &fixture);

        try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
        try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
        try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
        // A cancel missed before the group would settle the broken call as
        // a failed call rather than end it as cancelled.
        try test_support.expectSingleTerminalOutcome(hooks.lifecycle_events.items, "call_broken_1", .cancelled);
        try test_support.expectSingleTerminalOutcome(hooks.lifecycle_events.items, calls[2].id, .cancelled);
    }
}

/// A subagent's live authority whose read of the tool's names ends in
/// error.Cancelled at its `cancelled_at`-th read, while the cancel itself
/// waits in the one-thread host's pulse from that read on.
const CancelledLiveAuthority = struct {
    cancel_flag: *std.atomic.Value(bool),
    cancelled_at: usize,
    reads: usize = 0,

    fn resolve(raw: *anyopaque, _: Allocator, _: ToolCall, _: []const u8, _: []const u8, _: tool_dispatch.PermissionTargetKind) anyerror!runtime_deps.ResolvedLiveToolAuthority {
        const self: *CancelledLiveAuthority = @ptrCast(@alignCast(raw));
        self.reads += 1;
        if (self.reads == self.cancelled_at) return error.Cancelled;
        return .{
            .authority = .{ .generation = 1, .root_id = "root", .tools = &.{"terminal"}, .integrations = &.{}, .rules = .{}, .grants = &.{}, .permission_mode = .ask },
            .decision = .ask,
        };
    }

    fn pulse(raw: *anyopaque) anyerror!void {
        const self: *CancelledLiveAuthority = @ptrCast(@alignCast(raw));
        if (self.reads >= self.cancelled_at) self.cancel_flag.store(true, .seq_cst);
    }
};

fn expectLiveAuthorityReadCancelled(cancelled_at: usize) !void {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_only", "terminal", "{\"action\":\"exec\",\"command\":\"side-effect-1\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "UNEXPECTED_REQUEST_AFTER_CANCEL" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var authority: CancelledLiveAuthority = .{ .cancel_flag = &fixture.cancel_flag, .cancelled_at = cancelled_at };
    hooks.live_tool_authority = .{ .context = &authority, .resolve_fn = CancelledLiveAuthority.resolve };
    hooks.cooperative_transport_pulse = .{ .ctx = &authority, .run = CancelledLiveAuthority.pulse };

    // No raw error.Cancelled reaches the caller.
    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(cancelled_at, authority.reads);
    try std.testing.expectEqual(cancelled_at - 1, hooks.permission_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    // The step itself keeps the cancelled call; a raw error.Cancelled would
    // leave that to the turn, which keeps no call.
    try std.testing.expectEqualStrings("terminal", hooks.interrupted_tool_name orelse "");
}

test "FXC-4073: a live authority read before the permission that ends in error.Cancelled while the cancel is only in the pulse ends the turn as cancelled" {
    try expectLiveAuthorityReadCancelled(1);
}

test "FXC-4073: a live authority read again after the permission that ends in error.Cancelled while the cancel is only in the pulse ends the turn as cancelled" {
    try expectLiveAuthorityReadCancelled(2);
}

/// A subagent's live authority that a cancel reaches as it reads the tool's
/// names again after the call's permission: the read ends in
/// error.Cancelled, or it gives a new generation, so the call's permission
/// is asked again before the turn sees the cancel.
const CancelOnSecondLiveRead = struct {
    cancel_flag: *std.atomic.Value(bool),
    second_read: enum { cancelled, new_generation },
    reads: usize = 0,

    fn resolve(raw: *anyopaque, _: Allocator, _: ToolCall, _: []const u8, _: []const u8, _: tool_dispatch.PermissionTargetKind) anyerror!runtime_deps.ResolvedLiveToolAuthority {
        const self: *CancelOnSecondLiveRead = @ptrCast(@alignCast(raw));
        self.reads += 1;
        if (self.reads == 2) {
            self.cancel_flag.store(true, .seq_cst);
            if (self.second_read == .cancelled) return error.Cancelled;
        }
        return .{
            .authority = .{ .generation = self.reads, .root_id = "root", .tools = &.{"terminal"}, .integrations = &.{}, .rules = .{}, .grants = &.{}, .permission_mode = .ask },
            .decision = .ask,
        };
    }
};

test "FXC-4824: a cancel as a subagent's live check reads a call's tools again ends each call after it as cancelled" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        toolCall("call_only", "terminal", "{\"action\":\"exec\",\"command\":\"side-effect-1\"}"),
        toolCall("call_trailing", "terminal", "{\"action\":\"exec\",\"command\":\"side-effect-2\"}"),
    };
    const Case = struct { second_read: @FieldType(CancelOnSecondLiveRead, "second_read"), permissions: usize };
    const cases = [_]Case{
        .{ .second_read = .cancelled, .permissions = 1 },
        .{ .second_read = .new_generation, .permissions = 2 },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{@tagName(case.second_read)});
        const completions = [_]FakeCompletion{
            .{ .tool_calls = &calls },
            .{ .content = "UNEXPECTED_REQUEST_AFTER_CANCEL" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var authority: CancelOnSecondLiveRead = .{ .cancel_flag = &fixture.cancel_flag, .second_read = case.second_read };
        hooks.live_tool_authority = .{ .context = &authority, .resolve_fn = CancelOnSecondLiveRead.resolve };

        try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

        try std.testing.expectEqual(@as(usize, 2), authority.reads);
        try std.testing.expectEqual(case.permissions, hooks.permission_names.items.len);
        try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
        try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
        try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
        try std.testing.expectEqualStrings("terminal", hooks.interrupted_tool_name orelse "");
        try test_support.expectSingleTerminalOutcome(hooks.lifecycle_events.items, "call_only", .cancelled);
        // The call after it never runs, so it ends as cancelled, as every
        // call after a call whose first check sees the cancel does.
        try test_support.expectSingleTerminalOutcome(hooks.lifecycle_events.items, "call_trailing", .cancelled);
    }
}

/// Keeps the turn phase each pulse finds: a web host's steering reads it to
/// decide whether a steer it holds cuts the step short.
const PhaseAtPulse = struct {
    hooks: *const FakeAgentRuntimeDeps,
    phases: [12]?types.TurnPhase = @splat(null),
    runs: usize = 0,

    fn run(raw: *anyopaque) anyerror!void {
        const self: *PhaseAtPulse = @ptrCast(@alignCast(raw));
        if (self.runs < self.phases.len) self.phases[self.runs] = if (self.hooks.turn_phases.items.len == 0) null else self.hooks.turn_phases.items[self.hooks.turn_phases.items.len - 1];
        self.runs += 1;
    }
};

test "FXC-3794: a step whose tool calls came whole works on tools at each pulse before its calls" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        toolCall("call_first", "terminal", "{\"action\":\"exec\",\"command\":\"first\"}"),
        toolCall("call_next", "terminal", "{\"action\":\"exec\",\"command\":\"second\"}"),
    };
    // Nothing streams the calls' arguments, which would publish the phase.
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "Both ran." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const plans = [_]FakeExecPlan{ .{ .result = .{ .model_output = "first ran" } }, .{ .result = .{ .model_output = "second ran" } } };
    hooks.exec_plans = &plans;
    var pulse: PhaseAtPulse = .{ .hooks = &hooks };
    hooks.cooperative_transport_pulse = .{ .ctx = &pulse, .run = PhaseAtPulse.run };

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    // The turn's start and each step's start pulse once, each call pulses
    // before its permission, after the answer, and again before it runs,
    // and the step pulses once more after its last call.
    try std.testing.expectEqual(@as(usize, 10), pulse.runs);
    // No phase is published before the first step's reply.
    for (pulse.phases[0..2]) |phase| try std.testing.expectEqual(@as(?types.TurnPhase, null), phase);
    // From its first call to the next step's start, the step works on tools.
    for (pulse.phases[2..10]) |phase| try std.testing.expectEqual(@as(?types.TurnPhase, .running), phase);
    try std.testing.expectEqual(@as(usize, 2), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.interrupted_history_count);
}

test "processQueuedPrompt cancellation during permission persists active tool call" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_write", "write_file", "{\"path\":\"test.md\",\"content\":\"x\"}")};
    const completions = [_]FakeCompletion{.{ .tool_calls = &calls }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.permission_decisions = &.{.deny};
    defer hooks.deinit();
    var fixture = PromptFixture{};
    hooks.cancel_on_permission = &fixture.cancel_flag;

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 1), hooks.permission_names.items.len);
    try std.testing.expectEqualStrings("write_file", hooks.permission_names.items[0]);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 3), hooks.lifecycle_events.items.len);
    try std.testing.expect(hooks.lifecycle_events.items[0] == .authoritative_started);
    try std.testing.expect(hooks.lifecycle_events.items[1] == .progress);
    try std.testing.expectEqual(
        types.ToolOutcomeKind.cancelled,
        hooks.lifecycle_events.items[2].terminal.outcome.kind,
    );
    try std.testing.expectEqualStrings(
        "Cancelled write_file",
        hooks.lifecycle_events.items[2].terminal.outcome.summary,
    );
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_event_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .interrupted);
    try std.testing.expectEqualStrings("write_file", hooks.history_turns.items[0].interrupted.tool_call.?.name);
    try std.testing.expectEqualStrings("call_write", hooks.history_turns.items[0].interrupted.tool_call.?.id);

    const follow_completions = [_]FakeCompletion{.{ .content = "The file creation was interrupted before approval." }};
    var follow_gateway = FakeGateway.init(alloc, &follow_completions);
    defer follow_gateway.deinit();
    var follow_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer follow_hooks.deinit();
    var follow_fixture = PromptFixture{};
    var follow_job = follow_fixture.job();
    follow_job.prompt = @constCast("are you stuck?");
    follow_job.history = hooks.history_turns.items;

    try runFakePrompt(&follow_gateway, &follow_hooks, follow_fixture.config(), follow_job);

    try expectBodyContains(&follow_gateway, 0, "<turn_aborted>");
    try expectBodyContains(&follow_gateway, 0, session_runtime.aborted_tool_output);
    try expectBodyContains(&follow_gateway, 0, "\"toolName\":\"write_file\"");
    try expectBodyContains(&follow_gateway, 0, "\"toolCallId\":\"call_write\"");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, follow_gateway.request_bodies.items[0], "<turn_aborted>"));
}

test "a cancel while a subagent's live check reads a tool's names ends the call as cancelled and saves the turn as interrupted" {
    // The live check reads an MCP tool's names, which a cancel can stop. The first resolve is the check before the
    // call's permission; the second is the check again after it. Either cancel ends the call unrun, saves the turn as
    // interrupted, and lets the next prompt go on.
    const Provider = struct {
        cancel_on: usize,
        cancel_flag: *std.atomic.Value(bool),
        calls: usize = 0,

        fn resolve(raw: *anyopaque, _: Allocator, _: ToolCall, _: []const u8, _: []const u8, _: tool_dispatch.PermissionTargetKind) !runtime_deps.ResolvedLiveToolAuthority {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (self.calls == self.cancel_on) {
                self.cancel_flag.store(true, .seq_cst);
                return error.Cancelled;
            }
            return .{
                .authority = .{ .generation = self.calls, .root_id = "root", .tools = &.{"write_file"}, .integrations = &.{}, .rules = .{}, .grants = &.{}, .permission_mode = .ask },
                .decision = .ask,
            };
        }
    };
    const alloc = std.testing.allocator;
    for ([_]usize{ 1, 2 }) |cancel_on| {
        const calls = [_]ToolCall{toolCall("call_write", "write_file", "{\"path\":\"test.md\",\"content\":\"x\"}")};
        const completions = [_]FakeCompletion{.{ .tool_calls = &calls }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.permission_decisions = &.{.once};
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var provider = Provider{ .cancel_on = cancel_on, .cancel_flag = &fixture.cancel_flag };
        hooks.live_tool_authority = .{ .context = &provider, .resolve_fn = Provider.resolve };

        try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

        try std.testing.expectEqual(cancel_on, provider.calls);
        try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
        try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
        try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
        try std.testing.expect(hooks.history_turns.items[0] == .interrupted);
        // The saved turn keeps the cancelled call, so the next prompt answers it.
        const saved_call = hooks.history_turns.items[0].interrupted.tool_call orelse return error.TestExpectedSavedCancelledCall;
        try std.testing.expectEqualStrings("call_write", saved_call.id);
        if (hooks.lifecycle_events.items.len > 0) {
            const last = hooks.lifecycle_events.items[hooks.lifecycle_events.items.len - 1];
            try std.testing.expect(last == .terminal);
            try std.testing.expectEqual(types.ToolOutcomeKind.cancelled, last.terminal.outcome.kind);
        }

        const follow_completions = [_]FakeCompletion{.{ .content = "The file creation was interrupted." }};
        var follow_gateway = FakeGateway.init(alloc, &follow_completions);
        defer follow_gateway.deinit();
        var follow_hooks = FakeAgentRuntimeDeps.init(alloc);
        defer follow_hooks.deinit();
        var follow_fixture = PromptFixture{};
        var follow_job = follow_fixture.job();
        follow_job.prompt = @constCast("are you stuck?");
        follow_job.history = hooks.history_turns.items;

        try runFakePrompt(&follow_gateway, &follow_hooks, follow_fixture.config(), follow_job);

        try expectBodyContains(&follow_gateway, 0, "<turn_aborted>");
        try expectBodyContains(&follow_gateway, 0, "\"toolCallId\":\"call_write\"");
    }
}

test "interrupted write follow-up defers write_file until explicit continue" {
    const alloc = std.testing.allocator;
    const write_call = toolCall("call_write", "write_file", "{\"path\":\"test.md\",\"content\":\"x\"}");
    var history = [_]HistoryTurn{.{ .interrupted = .{
        .user = .{ .text = @constCast("create test.md") },
        .tool_call = write_call,
    } }};

    const follow_completions = [_]FakeCompletion{.{ .content = "The file creation was interrupted before approval." }};
    var follow_gateway = FakeGateway.init(alloc, &follow_completions);
    defer follow_gateway.deinit();
    var follow_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer follow_hooks.deinit();
    var follow_fixture = PromptFixture{};
    var follow_job = follow_fixture.job();
    follow_job.prompt = @constCast("what happened?");
    follow_job.history = history[0..];

    try runFakePrompt(&follow_gateway, &follow_hooks, follow_fixture.config(), follow_job);

    try expectBodyContains(&follow_gateway, 0, "<turn_aborted>");
    try expectBodyContains(&follow_gateway, 0, "\"toolName\":\"write_file\"");
    try std.testing.expectEqual(@as(usize, 0), follow_hooks.executed_names.items.len);

    const continue_calls = [_]ToolCall{write_call};
    const continue_completions = [_]FakeCompletion{
        .{ .tool_calls = &continue_calls },
        .{ .content = "Created it." },
    };
    var continue_gateway = FakeGateway.init(alloc, &continue_completions);
    defer continue_gateway.deinit();
    var continue_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer continue_hooks.deinit();
    var continue_fixture = PromptFixture{};
    var continue_job = continue_fixture.job();
    continue_job.prompt = @constCast("yes continue and create it");
    continue_job.history = history[0..];

    try runFakePrompt(&continue_gateway, &continue_hooks, continue_fixture.config(), continue_job);

    try expectBodyContains(&continue_gateway, 0, "<turn_aborted>");
    try std.testing.expectEqual(@as(usize, 1), continue_hooks.executed_names.items.len);
    try std.testing.expectEqualStrings("write_file", continue_hooks.executed_names.items[0]);
}

test "processQueuedPrompt projects multiple interrupted story turns before transcript question" {
    const alloc = std.testing.allocator;
    var history = [_]HistoryTurn{
        .{ .interrupted = .{
            .user = .{ .text = @constCast("tell me a story in 200 words") },
            .assistant = @constCast("Once there was a quiet signal in the woods."),
        } },
        .{ .interrupted = .{
            .user = .{ .text = @constCast("go on") },
            .assistant = @constCast("The signal crossed the valley and found a door."),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("go on") },
            .assistant = @constCast("The door opened, and the story ended in daylight."),
        } },
    };
    const completions = [_]FakeCompletion{.{ .content = "There were two interrupted story attempts, then a completed continuation." }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.prompt = @constCast("give me transcript of this session what happened when");
    job.history = history[0..];

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    const expected_order = [_][]const u8{
        "tell me a story in 200 words",
        "Once there was a quiet signal in the woods.",
        "<turn_aborted>",
        "go on",
        "The signal crossed the valley and found a door.",
        "<turn_aborted>",
        "go on",
        "The door opened, and the story ended in daylight.",
        "give me transcript of this session what happened when",
    };
    try expectBodyContainsInOrder(&gateway, 0, &expected_order);
    try expectBodyNotContains(&gateway, 0, "storygo ongo on");
    try expectBodyNotContains(&gateway, 0, "tell me a story in 200 wordsgo on");
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, gateway.request_bodies.items[0], "<turn_aborted>"));
}

test "processQueuedPrompt trace records partial interrupted projection closures" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "partial-interrupt-trace.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "history,gateway");

    var history = [_]HistoryTurn{.{ .interrupted = .{
        .user = .{ .text = @constCast("tell me a story") },
        .assistant = @constCast("Once the story started"),
    } }};
    const completions = [_]FakeCompletion{.{ .content = "The previous story was interrupted." }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.prompt = @constCast("what happened?");
    job.history = history[0..];

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);
    debug_trace.shutdown();

    const trace = try readTraceFile(alloc, trace_path, 131072);
    defer alloc.free(trace);

    try std.testing.expect(std.mem.find(u8, trace, "event=projection_end") != null);
    try std.testing.expect(std.mem.find(u8, trace, "projected_message_roles=user,assistant,user") != null);
    try std.testing.expect(std.mem.find(u8, trace, "partial_interrupted_closures=1") != null);
}
