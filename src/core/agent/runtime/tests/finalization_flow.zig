const std = @import("std");
const testing_allocator = @import("../../../shared/testing_allocator.zig");
const types = @import("../../../shared/types.zig");
const debug_trace = @import("../../../shared/debug_trace.zig");
const io_mod = @import("../../../shared/io.zig");
const tool_result_errors = @import("../../../tooling/tool_result_errors.zig");
const lifecycle_hooks = @import("../../../hooks/hooks.zig");
const session_runtime = @import("../../../session/session.zig");
const worker_runtime = @import("../../worker_runtime.zig");

const test_support = @import("support.zig");
const runtime_config = @import("../config.zig");
const runtime_finalization = @import("../finalization.zig");
const runtime_orchestrator = @import("../orchestrator.zig");
const runtime_telemetry = @import("../telemetry.zig");
const runtime_lifecycle = @import("../lifecycle.zig");
const profile_paths = @import("../../../shared/profile_paths.zig");
const runtime_user_hooks = @import("../user_hooks.zig");
const hooks_host = @import("../../../hooks_host/hooks_host.zig");
const RequestRecovery = @import("../request_recovery.zig").RequestRecovery;
const agent_frame = @import("../../../shared/agent_frame.zig");
const recovery_prompt = @import("../../../shared/recovery_prompt.zig");
const continuation = @import("../../../continuation/continuation.zig");

const ChatMessage = types.ChatMessage;
const ToolCall = types.ToolCall;
const TurnFinalizationGuard = runtime_finalization.TurnFinalizationGuard;
const PromptFinishTrace = runtime_finalization.PromptFinishTrace;
const TurnSummaryAccumulator = runtime_telemetry.TurnSummaryAccumulator;
const CommonStopState = runtime_orchestrator.CommonStopState;
const copyLatestStopPartial = runtime_orchestrator.copyLatestStopPartial;

const FakeCompletion = test_support.FakeCompletion;
const FakeGateway = test_support.FakeGateway;
const FakeAgentRuntimeDeps = test_support.FakeAgentRuntimeDeps;
const FakeExecPlan = test_support.FakeExecPlan;
const PromptFixture = test_support.PromptFixture;
const StopTestHandler = test_support.StopTestHandler;

const runFakePrompt = test_support.runFakePrompt;
const runFakePromptWithLifecycle = test_support.runFakePromptWithLifecycle;
const registerStopTestHandler = test_support.registerStopTestHandler;
const testLifecycleContext = test_support.testLifecycleContext;
const finishCommonAssistantTerminal = runtime_orchestrator.finishCommonAssistantTerminal;
const expectBodyContains = test_support.expectBodyContains;
const expectBodyContainsInOrder = test_support.expectBodyContainsInOrder;
const expectBodyNotContains = test_support.expectBodyNotContains;
const countText = test_support.countText;
const countNeedle = test_support.countNeedle;
const readTraceFile = test_support.readTraceFile;
const textContains = test_support.textContains;
const logIndex = test_support.logIndex;
const toolCall = test_support.toolCall;

const PostTurnEndFinalizationCapture = struct {
    calls: usize = 0,
    turn_ids: [8]u64 = undefined,
    scope_kinds: [8]lifecycle_hooks.ScopeKind = undefined,
    workspace_matches: [8]bool = undefined,
    outcomes: [8]types.TurnPresentationOutcome = undefined,
    dispositions: [8]?types.ProviderCompletionDisposition = undefined,
    finish_event_attempts: [8]usize = undefined,
    monitor_events_only: [8]bool = undefined,
    deps: ?*FakeAgentRuntimeDeps = null,

    fn run(raw: *anyopaque, input: lifecycle_hooks.PostTurnEndInput) lifecycle_hooks.HandlerError!void {
        const self: *PostTurnEndFinalizationCapture = @ptrCast(@alignCast(raw));
        const index = self.calls;
        self.calls += 1;
        self.turn_ids[index] = input.invocation.turn_id orelse 0;
        self.scope_kinds[index] = input.invocation.scope.kind;
        self.workspace_matches[index] = std.mem.eql(
            u8,
            input.invocation.scope.workspace_root,
            "/tmp/workspace",
        );
        self.outcomes[index] = input.outcome;
        self.dispositions[index] = input.provider_disposition;
        self.monitor_events_only[index] = input.monitor_events_only;
        self.finish_event_attempts[index] = if (self.deps) |deps|
            deps.finish_event_attempt_count
        else
            0;
    }
};

test "processQueuedPrompt preserves original final history before finish event" {
    const alloc = std.testing.allocator;
    const chunks = [_][]const u8{" **Hello** "};
    const completions = [_]FakeCompletion{.{
        .chunks = &chunks,
        .content = " **Hello** ",
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqualStrings(" **Hello** ", hooks.history_assistant_text.?);
    try std.testing.expectEqualStrings(" **Hello** ", hooks.finish_assistant_text.?);
    try std.testing.expectEqual(@as(?types.TurnPresentationOutcome, .completed), hooks.finish_terminal_outcome);
    const newline_idx = logIndex(&hooks, "text:newline").?;
    const finish_idx = logIndex(&hooks, "event:finish_prompt").?;
    try std.testing.expect(newline_idx < finish_idx);
    try expectBodyNotContains(&gateway, 0, "<turn_aborted>");
}

test "processQueuedPrompt propagates completed summary with durable history" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{
        .content = "complete",
        .usage = .{ .input_tokens = 12, .output_tokens = 34 },
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    const propagated_summary = types.historyTurnSummary(
        hooks.history_turns.items[0],
    ) orelse return error.TestExpectedTurnSummary;
    try std.testing.expectEqual(
        hooks.finish_summary.?,
        propagated_summary,
    );
}

test "processQueuedPrompt Esc after a missing finish ends the turn without synthesizing output" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .omit_finish = true }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    const config = fixture.config();
    // Esc while the request waits to retry ends the turn.
    hooks.cancel_on_auto_retry_status = config.cancel_flag;
    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    // Esc keeps the existing cancel branch: the turn is saved as interrupted.
    try std.testing.expectEqual(@as(usize, 1), hooks.finish_event_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .interrupted);
    try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
    try std.testing.expect(!textContains(&hooks, "Done."));
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
}

test "processQueuedPrompt Esc after partial text without finish proof keeps it interrupted" {
    const alloc = std.testing.allocator;
    const chunks = [_][]const u8{"Partial answer"};
    const completions = [_]FakeCompletion{.{
        .chunks = &chunks,
        .omit_finish = true,
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    const config = fixture.config();
    // Esc while the request waits to retry ends the turn.
    hooks.cancel_on_auto_retry_status = config.cancel_flag;
    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expect(textContains(&hooks, "Partial answer"));
    try std.testing.expect(!textContains(&hooks, "Done."));
    try std.testing.expectEqual(@as(usize, 1), hooks.finish_event_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .interrupted);
    try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
}

test "processQueuedPrompt Esc after tool calls without finish proof runs none of them" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_write", "write_file", "{\"path\":\"a.txt\",\"content\":\"x\"}")};
    const completions = [_]FakeCompletion{.{
        .tool_calls = &calls,
        .omit_finish = true,
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.agent_step_limit = 1;
    // Esc while the request waits to retry ends the turn.
    hooks.cancel_on_auto_retry_status = config.cancel_flag;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 0), hooks.permission_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.finish_event_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.history_turns.items[0].interrupted.execution.tool_steps.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
}

test "processQueuedPrompt preserves finish precedence over malformed argument recovery" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{.{
        .id = "call_bad",
        .name = "read_file",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
    }};
    const Expected = enum {
        interrupted,
        model_error,
        length_limited,
    };
    const Case = struct {
        finish_reason: ?types.ProviderFinishReason = null,
        omit_finish: bool = false,
        expected: Expected,
    };
    // The retryable cases wait to resend; Esc during the wait ends the turn.
    const cases = [_]Case{
        .{ .omit_finish = true, .expected = .interrupted },
        .{ .finish_reason = .provider_error, .expected = .interrupted },
        .{ .finish_reason = .stop, .expected = .model_error },
        .{ .finish_reason = .length, .expected = .length_limited },
    };

    for (cases) |case| {
        const reply: FakeCompletion = .{
            .tool_calls = &calls,
            .finish_reason = case.finish_reason,
            .omit_finish = case.omit_finish,
        };
        // A cut-off reply with nothing usable gets a note twice, and the
        // third cut reply in a row ends the turn
        // (`tests/tla/agent_runtime/OutputLimit.tla` EndsAfterThird).
        const completions = [_]FakeCompletion{ reply, reply, reply };
        const requests: usize = if (case.expected == .length_limited) 3 else 1;
        var gateway = FakeGateway.init(alloc, completions[0..requests]);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};

        const config = fixture.config();
        // Esc while the request waits to retry ends the turn.
        hooks.cancel_on_auto_retry_status = config.cancel_flag;
        switch (case.expected) {
            .interrupted => try runFakePrompt(&gateway, &hooks, config, fixture.job()),
            .model_error => try std.testing.expectError(
                error.ModelError,
                runFakePrompt(&gateway, &hooks, config, fixture.job()),
            ),
            .length_limited => try runFakePrompt(
                &gateway,
                &hooks,
                config,
                fixture.job(),
            ),
        }

        try std.testing.expectEqual(requests, gateway.request_bodies.items.len);
        try std.testing.expectEqual(@as(usize, 0), hooks.validated_names.items.len);
        try std.testing.expectEqual(@as(usize, 0), hooks.availability_checked_names.items.len);
        try std.testing.expectEqual(@as(usize, 0), hooks.permission_names.items.len);
        try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
        try std.testing.expectEqual(@as(usize, 0), hooks.rejected_names.items.len);

        if (case.expected == .length_limited) {
            try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
            try std.testing.expectEqual(
                @as(usize, 0),
                hooks.history_turns.items[0].assistant.execution.tool_steps.len,
            );
            const propagated_summary = types.historyTurnSummary(
                hooks.history_turns.items[0],
            ) orelse return error.TestExpectedTurnSummary;
            try std.testing.expectEqual(hooks.finish_summary.?, propagated_summary);
        } else if (case.expected == .interrupted) {
            try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
            try std.testing.expectEqual(@as(usize, 0), hooks.history_turns.items[0].interrupted.execution.tool_steps.len);
            try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
        } else {
            try std.testing.expectEqual(@as(usize, 0), hooks.history_turns.items.len);
        }
    }
}

test "processQueuedPrompt returns a final response after repeated tool failures" {
    const alloc = std.testing.allocator;
    const call_one = [_]ToolCall{toolCall("call_1", "read_file", "{\"path\":\"a\"}")};
    const call_two = [_]ToolCall{toolCall("call_2", "read_file", "{\"path\":\"b\"}")};
    const call_three = [_]ToolCall{toolCall("call_3", "read_file", "{\"path\":\"c\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &call_one },
        .{ .tool_calls = &call_two },
        .{ .tool_calls = &call_three },
        .{ .content = "Recovered after errors." },
    };
    const error_result = FakeExecPlan{ .result = .{ .model_output = "Tool read_file failed: bad" } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.permission_decisions = &.{ .once, .once, .once };
    hooks.exec_plans = &.{ error_result, error_result, error_result };
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expect(!textContains(&hooks, "Agent stopped: 3 consecutive steps with all-error tool calls."));
    try std.testing.expectEqualStrings("Recovered after errors.", hooks.history_assistant_text.?);
    try std.testing.expectEqual(@as(usize, 3), hooks.permission_names.items.len);
    try std.testing.expectEqual(@as(usize, 3), hooks.executed_names.items.len);
}

test "processQueuedPrompt stops repeated malformed calls before another provider request" {
    const alloc = std.testing.allocator;
    const call_one = [_]ToolCall{.{
        .id = "call_1",
        .name = "read_file",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
    }};
    const call_two = [_]ToolCall{.{
        .id = "call_2",
        .name = "read_file",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
    }};
    const call_three = [_]ToolCall{.{
        .id = "call_3",
        .name = "read_file",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
    }};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &call_one },
        .{ .tool_calls = &call_two },
        .{ .tool_calls = &call_three },
        .{ .content = "must not be requested" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.agent_step_limit = 0;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    const notice = "Repeated malformed tool arguments stopped the agent loop. The invalid calls were not executed. Continue with a follow-up prompt if needed.";
    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try std.testing.expect(textContains(&hooks, notice));
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.finalization_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.finish_event_count);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
    // fx saved this failed turn, so the host hears that it kept it
    // (`tests/tla/acp/AcpStopReasons.tla` RefusalLeavesTurnOut).
    try std.testing.expectEqual(@as(?types.ProviderCompletionDisposition, .kept_failure), hooks.finalized_disposition);
    try std.testing.expectEqualStrings(notice, hooks.history_assistant_text.?);
    try std.testing.expectEqualStrings(notice, hooks.finish_assistant_text.?);
    try std.testing.expect(
        logIndex(&hooks, "event:turn_finished").? <
            logIndex(&hooks, "event:finish_prompt").?,
    );

    const execution = hooks.history_turns.items[0].assistant.execution;
    try std.testing.expectEqual(@as(usize, 3), execution.tool_steps.len);
    for (execution.tool_steps) |step| {
        try std.testing.expectEqual(@as(usize, 1), step.tool_calls.len);
        try std.testing.expectEqualStrings("{}", step.tool_calls[0].arguments_json);
        try std.testing.expectEqual(types.ToolArgumentIntegrity.valid, step.tool_calls[0].argument_integrity);
        try std.testing.expectEqual(@as(usize, 1), step.tool_results.len);
        try std.testing.expectEqual(types.PersistedToolStatus.failure, step.tool_results[0].status);
        try std.testing.expect(tool_result_errors.isToolExecutionFailedOutput(step.tool_results[0].output));
        try std.testing.expectEqualStrings(step.tool_calls[0].id, step.tool_results[0].tool_call_id);
    }
    try std.testing.expectEqual(@as(usize, 0), hooks.permission_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
}

test "processQueuedPrompt continues with steering queued before a repeated-malformed terminal" {
    const alloc = std.testing.allocator;
    const call_one = [_]ToolCall{.{
        .id = "call_1",
        .name = "read_file",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
    }};
    const call_two = [_]ToolCall{.{
        .id = "call_2",
        .name = "read_file",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
    }};
    const call_three = [_]ToolCall{.{
        .id = "call_3",
        .name = "read_file",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
    }};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &call_one },
        .{ .tool_calls = &call_two },
        .{ .tool_calls = &call_three },
        .{ .content = "Steered recovery answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    const steering = [_][]const u8{"stop repeating the broken call"};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    // Step-top boundaries are takes 1-3; the terminal-exit boundary is take 4.
    hooks.steering_messages = &steering;
    hooks.steering_take_at = 4;
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    // The turn continued instead of ending: the fourth request carries the
    // queued steering, and the malformed-stop notice never rendered.
    try std.testing.expectEqual(@as(usize, 4), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 3, "user_steering");
    try expectBodyContains(&gateway, 3, "stop repeating the broken call");
    try std.testing.expect(!textContains(&hooks, "Repeated malformed tool arguments"));
    try std.testing.expectEqualStrings("Steered recovery answer", hooks.finish_assistant_text.?);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
    const execution = hooks.history_turns.items[0].assistant.execution;
    try std.testing.expectEqual(@as(usize, 1), execution.steering.len);
    try std.testing.expectEqualStrings("stop repeating the broken call", execution.steering[0].text);
}

test "processQueuedPrompt continues with steering queued before a length-limited tool completion" {
    const alloc = std.testing.allocator;
    const truncated_calls = [_]ToolCall{toolCall("len_call_1", "read_file", "{\"path\":\"a.txt\"}")};
    const completions = [_]FakeCompletion{
        .{ .content = "partial draft", .tool_calls = &truncated_calls, .finish_reason = .length },
        .{ .content = "Steered length recovery" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    const steering = [_][]const u8{"narrow the scope"};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    // Step-top boundary is take 1; the length-limited terminal boundary is take 2.
    hooks.steering_messages = &steering;
    hooks.steering_take_at = 2;
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContainsInOrder(&gateway, 1, &.{
        "partial draft",
        "user_steering",
        "narrow the scope",
    });
    try std.testing.expectEqualStrings("Steered length recovery", hooks.finish_assistant_text.?);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt returns a final response after a repeated tool-name cycle" {
    const alloc = std.testing.allocator;
    const c1 = [_]ToolCall{toolCall("call_1", "read_file", "{\"path\":\"a\"}")};
    const c2 = [_]ToolCall{toolCall("call_2", "edit_file", "{\"path\":\"a\",\"old_string\":\"old\",\"new_string\":\"new\"}")};
    const c3 = [_]ToolCall{toolCall("call_3", "read_file", "{\"path\":\"b\"}")};
    const c4 = [_]ToolCall{toolCall("call_4", "edit_file", "{\"path\":\"b\",\"old_string\":\"old\",\"new_string\":\"new\"}")};
    const c5 = [_]ToolCall{toolCall("call_5", "read_file", "{\"path\":\"c\"}")};
    const c6 = [_]ToolCall{toolCall("call_6", "edit_file", "{\"path\":\"c\",\"old_string\":\"old\",\"new_string\":\"new\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &c1 },
        .{ .tool_calls = &c2 },
        .{ .tool_calls = &c3 },
        .{ .tool_calls = &c4 },
        .{ .tool_calls = &c5 },
        .{ .tool_calls = &c6 },
        .{ .content = "Recovered after cycle." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.permission_decisions = &.{ .once, .once, .once, .once, .once, .once };
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expect(!textContains(&hooks, "Agent stopped: detected repeating tool call cycle."));
    try std.testing.expectEqualStrings("Recovered after cycle.", hooks.history_assistant_text.?);
    try std.testing.expectEqual(@as(usize, 6), hooks.permission_names.items.len);
}

test "processQueuedPrompt step limit pushes configured notice and finish event" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_1", "read_file", "{\"path\":\"a\"}")};
    const completions = [_]FakeCompletion{.{ .tool_calls = &calls }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.agent_step_limit = 1;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expect(textContains(&hooks, runtime_config.Config.default_step_limit_notice));
    try std.testing.expectEqualStrings(runtime_config.Config.default_step_limit_notice, hooks.history_assistant_text.?);
    try std.testing.expectEqualStrings(runtime_config.Config.default_step_limit_notice, hooks.finish_assistant_text.?);
    const propagated_summary = types.historyTurnSummary(
        hooks.history_turns.items[0],
    ) orelse return error.TestExpectedTurnSummary;
    try std.testing.expectEqual(hooks.finish_summary.?, propagated_summary);
    // A step-limit stop carries its own disposition, so a host can tell it
    // from every other failed turn (`tests/tla/acp/AcpStopReasons.tla`).
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
    try std.testing.expectEqual(@as(?types.ProviderCompletionDisposition, .step_limited), hooks.finalized_disposition);
    // An explicit disposition wins over kept_failure, and the turn is saved.
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
}

test "processQueuedPrompt step limit persists malformed argument failure execution" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{.{
        .id = "call_bad",
        .name = "read_file",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
    }};
    const completions = [_]FakeCompletion{.{ .tool_calls = &calls }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.agent_step_limit = 1;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    const execution = hooks.history_turns.items[0].assistant.execution;
    try std.testing.expectEqual(@as(usize, 1), execution.tool_steps.len);
    try std.testing.expectEqualStrings("{}", execution.tool_steps[0].tool_calls[0].arguments_json);
    try std.testing.expectEqual(types.ToolArgumentIntegrity.valid, execution.tool_steps[0].tool_calls[0].argument_integrity);
    try std.testing.expectEqual(@as(usize, 1), execution.tool_steps[0].tool_results.len);
    try std.testing.expectEqual(types.PersistedToolStatus.failure, execution.tool_steps[0].tool_results[0].status);
    try std.testing.expect(tool_result_errors.isToolExecutionFailedOutput(execution.tool_steps[0].tool_results[0].output));
    try std.testing.expectEqual(@as(usize, 0), hooks.permission_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
}

test "finalization sink failure makes guard fatal and suppresses finish payload" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "Final" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.finalization_error = error.TurnFinalizationDeliveryFailed;
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try std.testing.expectError(
        error.TurnFinalizationDeliveryFailed,
        runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job()),
    );

    try std.testing.expectEqual(@as(usize, 1), hooks.finalization_count);
    try std.testing.expectEqual(@as(usize, 0), hooks.finish_event_count);
}

test "processQueuedPrompt terminal outcomes finalize exactly once before optional finish" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        completion: FakeCompletion,
        outcome: types.TurnPresentationOutcome,
        finish_count: usize,
        propagates_error: bool = false,
    }{
        .{ .completion = .{ .content = "Final" }, .outcome = .completed, .finish_count = 1 },
        .{ .completion = .{ .cancel_before_output = true }, .outcome = .interrupted, .finish_count = 1 },
        .{ .completion = .{ .status = .bad_request, .err_body = "bad" }, .outcome = .failed, .finish_count = 0 },
        .{ .completion = .{ .stream_error = error.TestProviderFailure }, .outcome = .failed, .finish_count = 0, .propagates_error = true },
    };
    for (cases) |case| {
        const completions = [_]FakeCompletion{case.completion};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        if (case.propagates_error) {
            try std.testing.expectError(
                error.TestProviderFailure,
                runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job()),
            );
        } else {
            try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());
        }
        try std.testing.expectEqual(@as(usize, 1), hooks.finalization_count);
        try std.testing.expectEqual(case.outcome, hooks.finalized_outcome.?);
        try std.testing.expectEqual(case.finish_count, hooks.finish_event_count);
        if (case.finish_count > 0) {
            try std.testing.expect(
                logIndex(&hooks, "event:turn_finished").? <
                    logIndex(&hooks, "event:finish_prompt").?,
            );
        }
    }
}

test "a cancelled turn is reported before the commands steering detached are stopped" {
    const alloc = std.testing.allocator;
    for ([_]bool{ true, false }) |explicit_cancel| {
        const completions = [_]FakeCompletion{.{ .cancel_before_output = true }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.steering_detached_explicit_cancel = explicit_cancel;
        var fixture = PromptFixture{};
        try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

        try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
        // Asked before the report: a prompt typed once the turn is reported
        // can join its ending as steering.
        const asked = logIndex(&hooks, "hook:explicit_cancel").?;
        const reported = logIndex(&hooks, "event:turn_finished").?;
        const finished = logIndex(&hooks, "event:finish_prompt").?;
        try std.testing.expect(asked < reported);
        // A stop that waits seconds on a stubborn command never holds the
        // turn's end, and a turn steering ended stops nothing.
        if (logIndex(&hooks, "hook:stop_steering_detached")) |stopped| {
            try std.testing.expect(explicit_cancel);
            try std.testing.expect(finished < stopped);
        } else try std.testing.expect(!explicit_cancel);
    }
}

test "an Interrupt hook runs once when the user stops the turn" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var user_fixture = try UserStopFixture.init(alloc);
    defer user_fixture.deinit(alloc);
    // Each run appends a line, so the file shows how many times the hook ran.
    const marker_path = try std.Io.Dir.path.join(arena, &.{ user_fixture.workspace, "interrupt_marker.txt" });
    const hooks_json = try arena.print(
        "{{\"hooks\":{{\"Interrupt\":[{{\"hooks\":[{{\"type\":\"command\",\"command\":\"echo ran >> '{s}'\"}}]}}]}}}}",
        .{marker_path},
    );
    var runtime = try user_fixture.startRuntime(alloc, hooks_json);
    defer runtime.deinit();

    const completions = [_]FakeCompletion{.{ .cancel_before_output = true }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    // The host says the cancel came from the user, not from steering.
    deps.steering_detached_explicit_cancel = true;
    var fixture = PromptFixture{};
    var lifecycle = testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, user_fixture.workspace);
    lifecycle.user_hooks = &runtime;

    try runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), fixture.job(), lifecycle);

    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, deps.finalized_outcome.?);
    const marker = try readTraceFile(alloc, marker_path, 4096);
    defer alloc.free(marker);
    try std.testing.expectEqualStrings("ran\n", marker);
}

test "an Interrupt hook does not run for a steering interruption" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var user_fixture = try UserStopFixture.init(alloc);
    defer user_fixture.deinit(alloc);
    const marker_path = try std.Io.Dir.path.join(arena, &.{ user_fixture.workspace, "interrupt_marker.txt" });
    const hooks_json = try arena.print(
        "{{\"hooks\":{{\"Interrupt\":[{{\"hooks\":[{{\"type\":\"command\",\"command\":\"echo ran >> '{s}'\"}}]}}]}}}}",
        .{marker_path},
    );
    var runtime = try user_fixture.startRuntime(alloc, hooks_json);
    defer runtime.deinit();

    const completions = [_]FakeCompletion{.{ .cancel_before_output = true }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    // The host says steering ended the turn, so the cancel is not the user's.
    deps.steering_detached_explicit_cancel = false;
    var fixture = PromptFixture{};
    var lifecycle = testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, user_fixture.workspace);
    lifecycle.user_hooks = &runtime;

    try runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), fixture.job(), lifecycle);

    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, deps.finalized_outcome.?);
    const ran = if (readTraceFile(alloc, marker_path, 4096)) |marker| blk: {
        alloc.free(marker);
        break :blk true;
    } else |_| false;
    try std.testing.expect(!ran);
}

test "steering the pulse learns of after a call a hook stopped the turn on stays queued for the next turn" {
    const alloc = std.testing.allocator;
    var user_fixture = try UserStopFixture.init(alloc);
    defer user_fixture.deinit(alloc);
    const hooks_json = try startEventHooksJson(alloc, "PostToolUse", "printf '%s' '{\"continue\":false,\"stopReason\":\"enough\"}'");
    defer alloc.free(hooks_json);
    var runtime = try user_fixture.startRuntime(alloc, hooks_json);
    defer runtime.deinit();

    const calls = [_]ToolCall{toolCall("call_first", "terminal", "{\"action\":\"exec\",\"command\":\"first\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "UNEXPECTED_REQUEST_AFTER_HOOK_STOP" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    const plans = [_]FakeExecPlan{.{ .result = .{ .model_output = "first ran" } }};
    deps.exec_plans = &plans;
    const steering = [_][]const u8{"STEER_AT_STEP_END"};
    deps.immediate_steering_messages = &steering;
    deps.immediate_steering_cancel_flag = &fixture.cancel_flag;
    var pulse: test_support.SteerAfterExecutionsPulse = .{ .cancel_flag = &fixture.cancel_flag, .hooks = &deps, .executions = 1 };
    deps.cooperative_transport_pulse = .{ .ctx = &pulse, .run = test_support.SteerAfterExecutionsPulse.run };
    var lifecycle = testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, user_fixture.workspace);
    lifecycle.user_hooks = &runtime;

    try runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), fixture.job(), lifecycle);

    try std.testing.expect(pulse.fired);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    // The hook ends the turn, so the steering stays queued for the next
    // turn; taken here, the ending turn would drop it.
    try std.testing.expectEqual(@as(usize, 0), deps.immediate_steering_take_count);
}

test "a turn that completes never asks to stop steering-detached commands" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "Final" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.steering_detached_explicit_cancel = true;
    var fixture = PromptFixture{};
    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
    try std.testing.expect(logIndex(&hooks, "hook:explicit_cancel") == null);
    try std.testing.expect(logIndex(&hooks, "hook:stop_steering_detached") == null);
}

test "partial stream failure persists failed terminal reason" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{
        .chunks = &.{"partial response"},
        .stream_error_after_chunks = error.TestProviderFailure,
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 0;

    try std.testing.expectError(
        error.TestProviderFailure,
        runFakePrompt(&gateway, &hooks, config, fixture.job()),
    );

    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .interrupted);
    try std.testing.expectEqual(
        types.InterruptedTerminalReason.failed,
        hooks.history_turns.items[0].interrupted.terminal_reason,
    );
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}

// Every way a turn can end as failed or paused: a finished prompt is attached
// exactly where fx saves the turn in the history, and the host hears
// `kept_failure` for a failed turn it saved. An explicit disposition stays.
// The next request is built from the saved history, so a saved turn is a turn
// the next request holds (`tests/tla/acp/AcpStopReasons.tla`
// RefusalLeavesTurnOut, DroppedTurnRefuses).
test "a failed turn answers kept_failure exactly when fx saves it, for every ending" {
    const alloc = std.testing.allocator;
    const read_call = [_]ToolCall{toolCall("call_read", "read_file", "{\"path\":\"README.md\"}")};
    const publish_start = [_]ToolCall{toolCall("provider_publish", "provider_publish", "{}")};
    const publish_repeat = [_]ToolCall{toolCall("provider_publish_repeat", "provider_publish", "{}")};
    const cases = [_]struct {
        name: []const u8,
        completions: []const FakeCompletion,
        outcome: types.TurnPresentationOutcome = .failed,
        /// The turn is in the saved history, with a finished prompt attached.
        saved: bool,
        /// What `processQueuedPrompt` returns, when it fails.
        err: ?anyerror = null,
        /// A disposition the ending passes itself.
        explicit: ?types.ProviderCompletionDisposition = null,
        /// A Stop hook that continues once, so the first reply is a retained candidate.
        stop_hook: bool = false,
        recovery_checkpoint: bool = false,
        step_limit: ?usize = null,
        /// The provider tool does more than read, so its registry says so.
        publish_registry: bool = false,
    }{
        // The turn is left out.
        .{
            .name = "an HTTP failure with nothing to keep",
            .completions = &.{.{ .status = .bad_request, .err_body = "bad" }},
            .saved = false,
        },
        .{
            .name = "an error with nothing saved",
            .completions = &.{.{ .stream_error = error.TestProviderFailure }},
            .saved = false,
            .err = error.TestProviderFailure,
        },
        .{
            .name = "a pause for review of an uncertain tool",
            .completions = &.{
                .{ .streamed_tool_starts = &publish_start, .stream_error_after_tool_starts = error.ReadFailed },
                .{ .tool_calls = &publish_repeat, .finish_reason = .provider_error },
            },
            .outcome = .paused,
            .saved = false,
            .recovery_checkpoint = true,
            .publish_registry = true,
        },
        // The turn is saved.
        .{
            .name = "an HTTP failure after partial text",
            .completions = &.{.{ .chunks = &.{"partial"}, .status = .bad_request, .err_body = "bad" }},
            .saved = true,
        },
        .{
            .name = "an HTTP failure after a tool step",
            .completions = &.{ .{ .tool_calls = &read_call }, .{ .status = .bad_request, .err_body = "bad" } },
            .saved = true,
        },
        .{
            .name = "an HTTP failure after a Stop hook candidate",
            .completions = &.{
                .{ .chunks = &.{"candidate"}, .content = "candidate" },
                .{ .status = .bad_request, .err_body = "bad" },
            },
            .saved = true,
            .stop_hook = true,
        },
        .{
            .name = "a stream cut after partial text",
            .completions = &.{.{ .chunks = &.{"partial"}, .stream_error_after_chunks = error.TestProviderFailure }},
            .saved = true,
            .err = error.TestProviderFailure,
        },
        .{
            .name = "an error after a tool step",
            .completions = &.{ .{ .tool_calls = &read_call }, .{ .stream_error = error.TestProviderFailure } },
            .saved = true,
            .err = error.TestProviderFailure,
        },
        .{
            .name = "an error after a Stop hook candidate",
            .completions = &.{
                .{ .content = "candidate" },
                .{ .chunks = &.{"partial"}, .stream_error_after_chunks = error.TestProviderFailure },
            },
            .saved = true,
            .err = error.TestProviderFailure,
            .stop_hook = true,
        },
        // An ending that names its own disposition keeps it.
        .{
            .name = "the step limit",
            .completions = &.{.{ .tool_calls = &read_call }},
            .saved = true,
            .explicit = .step_limited,
            .step_limit = 1,
        },
    };

    for (cases) |case| {
        var gateway = FakeGateway.init(alloc, case.completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.enable_recovery_checkpoint = case.recovery_checkpoint;
        if (case.publish_registry) hooks.tool_registry = test_support.provider_publish_registry;
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var config = fixture.config();
        config.gateway_retry_count = 0;
        if (case.step_limit) |limit| config.agent_step_limit = limit;
        var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
        defer lifecycle_runtime.deinit();
        var handler = StopTestHandler{ .alloc = alloc, .action = .{ .continue_once = "verify" } };
        defer handler.deinit();
        const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

        const result = if (case.stop_hook)
            runFakePromptWithLifecycle(&gateway, &hooks, config, fixture.job(), testLifecycleContext(view, alloc, fixture.workspace_root))
        else
            runFakePrompt(&gateway, &hooks, config, fixture.job());
        if (case.err) |expected| try std.testing.expectError(expected, result) else try result;

        std.testing.expectEqual(case.outcome, hooks.finalized_outcome.?) catch |err| {
            std.debug.print("ending: {s}\n", .{case.name});
            return err;
        };
        const expected_disposition: ?types.ProviderCompletionDisposition = if (case.explicit) |explicit|
            explicit
        else if (case.outcome == .failed and case.saved)
            .kept_failure
        else
            null;
        std.testing.expectEqual(@as(usize, 1), hooks.finalization_count) catch |err| {
            std.debug.print("ending: {s}\n", .{case.name});
            return err;
        };
        // A finished prompt is attached exactly where the turn is saved.
        std.testing.expectEqual(case.saved, hooks.finish_event_count == 1) catch |err| {
            std.debug.print("ending: {s}: finish event count {d}\n", .{ case.name, hooks.finish_event_count });
            return err;
        };
        std.testing.expectEqual(case.saved, hooks.history_turns.items.len == 1) catch |err| {
            std.debug.print("ending: {s}: history turns {d}\n", .{ case.name, hooks.history_turns.items.len });
            return err;
        };
        std.testing.expectEqual(expected_disposition, hooks.finalized_disposition) catch |err| {
            std.debug.print("ending: {s}: disposition {any}\n", .{ case.name, hooks.finalized_disposition });
            return err;
        };
    }
}

test "processQueuedPrompt emits exactly one structured prompt finish per terminal outcome" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "finish-trace.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "agent");

    {
        const completions = [_]FakeCompletion{.{ .content = "Final" }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());
    }

    {
        const completions = [_]FakeCompletion{.{ .cancel_before_output = true }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());
    }

    {
        const completions = [_]FakeCompletion{.{ .status = .bad_request, .err_body = "bad" }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());
    }

    {
        const completions = [_]FakeCompletion{.{ .stream_error = error.TestProviderFailure }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        try std.testing.expectError(error.TestProviderFailure, runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job()));
    }

    debug_trace.shutdown();
    const trace = try readTraceFile(alloc, trace_path, 65536);
    defer alloc.free(trace);

    try std.testing.expectEqual(@as(usize, 4), countNeedle(trace, " event=prompt_finish "));
    try std.testing.expectEqual(@as(usize, 1), countNeedle(trace, "outcome_kind=assistant"));
    try std.testing.expectEqual(@as(usize, 1), countNeedle(trace, "outcome_kind=interrupted"));
    try std.testing.expectEqual(@as(usize, 2), countNeedle(trace, "outcome_kind=http_error"));
    try std.testing.expectEqual(@as(usize, 0), countNeedle(trace, "event=prompt_finish_duplicate"));
}

test "processQueuedPrompt step limit writes active debug trace" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "trace.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);

    const calls = [_]ToolCall{toolCall("call_1", "read_file", "{\"path\":\"a\"}")};
    const completions = [_]FakeCompletion{.{ .tool_calls = &calls }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.agent_step_limit = 1;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());
    debug_trace.shutdown();

    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 8192);
    defer alloc.free(trace);

    try std.testing.expect(std.mem.find(u8, trace, "[agent] step start step=1 limit=1") != null);
    try std.testing.expect(std.mem.find(u8, trace, "[agent] step completion step=1") != null);
    try std.testing.expect(std.mem.find(u8, trace, "[agent] step limit reached turn_id=1 step_id=1 step_index=1 step_limit=1 gateway_messages=3 completed_tool_count=1 completed_tool_names=read_file last_tool_call_name=read_file last_tool_call_id=call_1 outcome_kind=step_limit") != null);
    try std.testing.expect(std.mem.find(u8, trace, "event=step_limit_reached turn_id=1 step_id=1 step_index=1 step_limit=1 gateway_messages=3 completed_tool_count=1 completed_tool_names=read_file last_tool_call_name=read_file last_tool_call_id=call_1 outcome_kind=step_limit") != null);
    try std.testing.expect(std.mem.find(u8, trace, "{\"path\":\"a\"}") == null);
}

test "common Stop sees a cut answer joined with the reply that finished it" {
    const alloc = std.testing.allocator;
    // A reply cut at its output limit never reaches Stop: fx asks the model
    // to go on, and Stop sees the whole answer.
    var gateway = FakeGateway.init(alloc, &.{
        .{
            .content = "candidate",
            .finish_reason = .length,
        },
        .{ .content = " and the rest" },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = StopTestHandler{
        .alloc = alloc,
        .action = .allow,
    };
    defer handler.deinit();
    const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

    try runFakePromptWithLifecycle(
        &gateway,
        &deps,
        fixture.config(),
        fixture.job(),
        testLifecycleContext(view, alloc, fixture.workspace_root),
    );

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), handler.calls);
    try std.testing.expectEqualStrings("candidate and the rest", handler.seen_text.?);
    try std.testing.expectEqual(@as(usize, 2), handler.seen_step_index);
    try std.testing.expect(handler.seen_can_continue);
    try std.testing.expectEqual(
        types.ProviderCompletionDisposition.completed,
        handler.seen_disposition.?,
    );
    try std.testing.expectEqualStrings(
        "candidate and the rest",
        deps.history_turns.items[0].assistant.execution.tool_steps[0].assistant.?,
    );
    // A finished turn carries no provider disposition to finalization.
    try std.testing.expectEqual(@as(?types.ProviderCompletionDisposition, null), deps.finalized_disposition);
}

test "common Stop cancellation and failure preserve original replay" {
    const alloc = std.testing.allocator;
    var failures: usize = 0;
    for (0..6) |iteration| {
        const cancel = iteration % 2 == 0;
        const first_replay = iteration % 4 < 2;
        const partial = if (iteration < 4) "PARTIAL_963" else "";
        var gateway = FakeGateway.init(alloc, &.{
            .{ .content = "CANDIDATE_741", .provider_state_json = if (first_replay) "[{\"type\":\"reasoning\",\"text\":\"FIRST_PRIVATE_STATE\"}]" else null },
            .{ .chunks = &.{partial}, .cancel_after_chunks = cancel, .stream_error_after_chunks = if (cancel) null else error.TestProviderFailure },
        });
        defer gateway.deinit();
        var deps = FakeAgentRuntimeDeps.init(alloc);
        defer deps.deinit();
        var fixture = PromptFixture{};
        var runtime = lifecycle_hooks.Runtime.init(alloc);
        defer runtime.deinit();
        var handler = StopTestHandler{ .alloc = alloc, .action = .{ .continue_once = "verify" } };
        defer handler.deinit();
        const view = try registerStopTestHandler(&runtime, &handler);
        const config = fixture.config();
        runFakePromptWithLifecycle(&gateway, &deps, config, fixture.job(), testLifecycleContext(view, alloc, fixture.workspace_root)) catch |err| {
            if (err != error.TestProviderFailure) return err;
        };
        var candidates: usize = 0;
        var replay_count: usize = 0;
        for (deps.history_turns.items) |history| {
            const execution = switch (history) {
                .assistant => |entry| entry.execution,
                .interrupted => |entry| entry.execution,
                else => types.ExecutionMemory{},
            };
            for (execution.tool_steps) |step| if (step.provider_replay) |replay| {
                if (std.mem.find(u8, replay.parts_json, "FIRST_PRIVATE_STATE") != null) replay_count += 1;
            };
            switch (history) {
                .assistant => |entry| {
                    candidates += std.mem.count(u8, entry.assistant, "CANDIDATE_741");
                    for (entry.execution.tool_steps) |step| candidates += std.mem.count(u8, step.assistant orelse "", "CANDIDATE_741");
                },
                .interrupted => |entry| {
                    candidates += std.mem.count(u8, entry.assistant orelse "", "CANDIDATE_741");
                    for (entry.execution.tool_steps) |step| candidates += std.mem.count(u8, step.assistant orelse "", "CANDIDATE_741");
                },
                else => {},
            }
        }
        const pass = candidates == 1 and replay_count == @intFromBool(first_replay) and deps.finalized_outcome != .completed;
        if (!pass) failures += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
}

test "common Stop preserves both original replies with optional replay" {
    const alloc = std.testing.allocator;
    var successes: usize = 0;
    for (0..5) |iteration| {
        const first_replay = (iteration % 4) < 2;
        const last_replay = (iteration % 2) == 0;
        const final_text = if (iteration == 4) "CANDIDATE_741" else "FINAL_852";
        const first_state = "[{\"type\":\"reasoning\",\"text\":\"FIRST_REPLAY_PRIVATE\"}]";
        const last_state = "[{\"type\":\"reasoning\",\"text\":\"FINAL_REPLAY_PRIVATE\"}]";
        var gateway = FakeGateway.init(alloc, &.{
            .{ .chunks = &.{"CANDIDATE_741"}, .content = "CANDIDATE_741", .provider_state_json = if (first_replay) first_state else null },
            .{ .content = final_text, .provider_state_json = if (last_replay) last_state else null },
        });
        defer gateway.deinit();
        var deps = FakeAgentRuntimeDeps.init(alloc);
        defer deps.deinit();
        var fixture = PromptFixture{};
        var hooks_runtime = lifecycle_hooks.Runtime.init(alloc);
        defer hooks_runtime.deinit();
        var handler = StopTestHandler{ .alloc = alloc, .action = .{ .continue_once = "verify the answer" } };
        defer handler.deinit();
        const view = try registerStopTestHandler(&hooks_runtime, &handler);
        try runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), fixture.job(), testLifecycleContext(view, alloc, fixture.workspace_root));
        const turn = deps.history_turns.items[0].assistant;
        var pass = gateway.request_bodies.items.len == 2 and handler.calls == 1 and
            std.mem.eql(u8, turn.assistant, final_text) and
            (turn.provider_replay != null) == last_replay and
            turn.execution.tool_steps.len == 1;
        if (turn.provider_replay) |replay| pass = pass and std.mem.eql(u8, replay.parts_json, last_state);
        if (turn.execution.tool_steps.len == 1) {
            const first = turn.execution.tool_steps[0];
            pass = pass and std.mem.eql(u8, first.assistant orelse "", "CANDIDATE_741") and
                (first.provider_replay != null) == first_replay and first.tool_calls.len == 0 and first.tool_results.len == 0;
            if (first.provider_replay) |replay| pass = pass and std.mem.eql(u8, replay.parts_json, first_state);
        }
        if (pass) successes += 1;
    }
    try std.testing.expectEqual(@as(usize, 5), successes);
}

test "common Stop continues once with original history and joined presentation" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{
        .{ .chunks = &.{"candidate"}, .content = "candidate" },
        .{ .content = "final" },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = StopTestHandler{
        .alloc = alloc,
        .action = .{ .continue_once = "verify the answer" },
    };
    defer handler.deinit();
    const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

    try runFakePromptWithLifecycle(
        &gateway,
        &deps,
        fixture.config(),
        fixture.job(),
        testLifecycleContext(view, alloc, fixture.workspace_root),
    );

    try std.testing.expectEqual(@as(usize, 1), handler.calls);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 1, "candidate");
    try expectBodyContains(
        &gateway,
        1,
        "Continue the turn. fx hook context:\\nverify the answer",
    );
    try std.testing.expectEqualStrings(
        "candidate\nfinal",
        deps.finish_presentation_text.?,
    );
    const original = deps.history_turns.items[0].assistant;
    try std.testing.expectEqualStrings("final", original.assistant);
    try std.testing.expectEqual(@as(usize, 1), original.execution.tool_steps.len);
    try std.testing.expectEqualStrings("candidate", original.execution.tool_steps[0].assistant.?);

    var follow_gateway = FakeGateway.init(alloc, &.{
        .{ .content = "follow-up" },
    });
    defer follow_gateway.deinit();
    var follow_deps = FakeAgentRuntimeDeps.init(alloc);
    defer follow_deps.deinit();
    var follow_fixture = PromptFixture{};
    var follow_job = follow_fixture.job();
    follow_job.history = deps.history_turns.items;
    try runFakePrompt(
        &follow_gateway,
        &follow_deps,
        follow_fixture.config(),
        follow_job,
    );
    try expectBodyContains(&follow_gateway, 0, "candidate");
    try expectBodyContains(&follow_gateway, 0, "final");
    // The hook's message was in the last request of the turn, so the saved
    // turn keeps it where it was sent and the provider's prompt cache still
    // covers that request.
    try expectBodyContainsInOrder(&follow_gateway, 0, &.{
        "candidate",
        "Continue the turn. fx hook context:\\nverify the answer",
        "final",
    });
    try test_support.expectPromptExtends(
        gateway.request_bodies.items[1],
        follow_gateway.request_bodies.items[0],
    );
}

/// A temp profile and workspace for a user hooks runtime, set up as the user-hook tests set them up.
const UserStopFixture = struct {
    tmp: std.testing.TmpDir,
    home: []u8,
    workspace: []u8,
    env: std.process.Environ.Map,

    fn init(alloc: std.mem.Allocator) !UserStopFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
        try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
        errdefer alloc.free(home);
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        errdefer alloc.free(workspace);
        var env = std.process.Environ.Map.init(alloc);
        errdefer env.deinit();
        try env.put("PATH", "/usr/bin:/bin");
        return .{ .tmp = tmp, .home = home, .workspace = workspace, .env = env };
    }

    fn deinit(self: *UserStopFixture, alloc: std.mem.Allocator) void {
        alloc.free(self.home);
        alloc.free(self.workspace);
        self.env.deinit();
        self.tmp.cleanup();
        self.* = undefined;
    }

    /// Writes the profile's hooks file, then starts a user hooks runtime that reads it.
    fn startRuntime(self: *UserStopFixture, alloc: std.mem.Allocator, hooks_json: []const u8) !runtime_lifecycle.UserHooksRuntime {
        const file_path = try profile_paths.rootPath(alloc, self.home, &.{"hooks.json"});
        defer alloc.free(file_path);
        try io_mod.writeFileAtomic(alloc, file_path, hooks_json);
        try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), file_path, std.Io.File.Permissions.fromMode(0o600), .{});
        try self.trustHooks(alloc);
        var runtime = try runtime_lifecycle.UserHooksRuntime.init(alloc, .{
            .enabled = true,
            .home = self.home,
            .workspace_root = self.workspace,
        });
        runtime.native.base_env = &self.env;
        runtime.refresh();
        return runtime;
    }

    /// Approves the fixture's hook files, as `fx hook trust` does, so the runtime runs their hooks.
    fn trustHooks(self: *const UserStopFixture, alloc: std.mem.Allocator) !void {
        var listed = try hooks_host.folder_trust.review(alloc, .{ .home = self.home, .workspace_root = self.workspace });
        defer listed.deinit();
        _ = try hooks_host.folder_trust.apply(alloc, self.home, &listed);
    }
};

const overflow_model = "provider/context-overflow-recovery";
const overflow_capabilities = [_]test_support.ModelCapabilityOverride{.{
    .model = overflow_model,
    .capabilities = .{ .context_window = 128_000, .max_output_tokens = 16_384 },
}};
const overflow_error_body = "{\"error\":{\"message\":\"AI_APICallError: Your input exceeds the context window of this model.\"}}";
const overflow_completions = [_]FakeCompletion{
    .{ .status = .bad_request, .err_body = overflow_error_body },
    .{ .content = "Retain the completed prior turn and continue from it." },
    .{ .content = "CONTEXT_OVERFLOW_RECOVERED" },
};

/// Runs a turn with one prior tool turn whose first request overflows the context window.
/// The turn compacts once and retries, unless a PreCompact hook blocks the compaction.
fn runOverflowTurn(gateway: *FakeGateway, deps: *FakeAgentRuntimeDeps, lifecycle: runtime_lifecycle.LifecycleContext) !void {
    var fixture = PromptFixture{};
    return runOverflowTurnWith(gateway, deps, lifecycle, &fixture);
}

fn runOverflowTurnWith(gateway: *FakeGateway, deps: *FakeAgentRuntimeDeps, lifecycle: runtime_lifecycle.LifecycleContext, fixture: *PromptFixture) !void {
    deps.available_capability_overrides = &overflow_capabilities;
    var job = fixture.job();
    job.model = @constCast(overflow_model);
    var prior_calls = [_]ToolCall{toolCall("prior-read", "read_file", "{\"path\":\"notes.md\"}")};
    var prior_results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("prior-read"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("HOOK_PRIOR_TOOL_OUTPUT"),
        .output_bytes = 22,
        .stored_output_bytes = 22,
    }};
    var prior_steps = [_]types.ToolExecutionStep{.{ .tool_calls = &prior_calls, .tool_results = &prior_results }};
    var history = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("HOOK_PRIOR_USER") },
        .assistant = @constCast("HOOK_PRIOR_ASSISTANT"),
        .execution = .{ .tool_steps = &prior_steps },
    } }};
    job.history = &history;
    try runFakePromptWithLifecycle(gateway, deps, fixture.config(), job, lifecycle);
}

test "a PreCompact hook blocks an automatic compaction" {
    const alloc = std.testing.allocator;
    var user_fixture = try UserStopFixture.init(alloc);
    defer user_fixture.deinit(alloc);
    const marker = try std.Io.Dir.path.join(alloc, &.{ user_fixture.workspace, "block.txt" });
    defer alloc.free(marker);
    const command = try std.mem.concat(alloc, u8, &.{ "echo ran >> '", marker, "'; echo 'no compaction now' >&2; exit 2" });
    defer alloc.free(command);
    const hooks_json = try startEventHooksJson(alloc, "PreCompact", command);
    defer alloc.free(hooks_json);
    var runtime = try user_fixture.startRuntime(alloc, hooks_json);
    defer runtime.deinit();
    var gateway = FakeGateway.init(alloc, &overflow_completions);
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var lifecycle = testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, user_fixture.workspace);
    lifecycle.user_hooks = &runtime;
    lifecycle.scope.session_id = "session-1";

    // With the compaction blocked, the overflow stays unresolved and the turn fails before any retry.
    runOverflowTurn(&gateway, &deps, lifecycle) catch |err| try std.testing.expect(err == error.ContextCapacityExceeded);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    const written = try readHookOutput(alloc, &user_fixture, "workspace/block.txt");
    defer alloc.free(written);
    try std.testing.expectEqualStrings("ran\n", written);
    var noticed = false;
    for (deps.system_notices.items) |notice| {
        if (std.mem.find(u8, notice, "A hook blocked this compaction") != null) noticed = true;
    }
    try std.testing.expect(noticed);
    for (deps.history_turns.items) |turn| try std.testing.expect(turn != .compacted_summary);
}

/// Presses Esc once the PreCompact hook has started, as a person, or
/// steering, does while the hook runs.
const CancelWhenHookStarts = struct {
    dir: std.Io.Dir,
    started: []const u8,
    cancel: *std.atomic.Value(bool),

    fn run(self: *CancelWhenHookStarts) void {
        var waited_ms: usize = 0;
        while (waited_ms < 20_000) : (waited_ms += 5) {
            if (self.dir.access(io_mod.getIo(), self.started, .{})) |_| {
                self.cancel.store(true, .seq_cst);
                return;
            } else |_| {}
            io_mod.sleep(5 * std.time.ns_per_ms);
        }
    }
};

test "a cancel during PreCompact hooks keeps the reply text an attempt wrote before it was cut off" {
    const alloc = std.testing.allocator;
    const partial = [_][]const u8{"PARTIAL_BEFORE_HOOKS"};
    const steering = [_][]const u8{"STEER_DURING_HOOKS"};
    // The first attempt writes part of its reply and loses its connection,
    // and the resend overflows, so a compaction starts and runs its hook.
    // Steering joins in the same step, whose next pass runs the hook again,
    // compacts, and sends the steered request.
    const completions = [_]FakeCompletion{
        .{ .chunks = &partial, .stream_error_after_chunks = error.ReadFailed },
        .{ .status = .bad_request, .err_body = overflow_error_body },
        .{ .content = "Retain the completed prior turn and continue from it." },
        .{ .chunks = &.{"STEERED_DONE"}, .content = "STEERED_DONE" },
    };
    for ([_]bool{ false, true }) |steered| {
        var user_fixture = try UserStopFixture.init(alloc);
        defer user_fixture.deinit(alloc);
        // The hook waits until the cancel stops it; it runs at once if the
        // turn compacts again. Its marker's path comes from the environment,
        // so the command names no file that changes after it was trusted.
        const marker = try std.Io.Dir.path.join(alloc, &.{ user_fixture.workspace, "started" });
        defer alloc.free(marker);
        try user_fixture.env.put("HOOK_MARKER_PATH", marker);
        const hooks_json = try startEventHooksJson(alloc, "PreCompact", "[ -e \"$HOOK_MARKER_PATH\" ] && exit 0; touch \"$HOOK_MARKER_PATH\"; sleep 20");
        defer alloc.free(hooks_json);
        var runtime = try user_fixture.startRuntime(alloc, hooks_json);
        defer runtime.deinit();
        var gateway = FakeGateway.init(alloc, if (steered) &completions else completions[0..2]);
        defer gateway.deinit();
        var deps = FakeAgentRuntimeDeps.init(alloc);
        defer deps.deinit();
        var fixture = PromptFixture{};
        if (steered) {
            deps.immediate_steering_messages = &steering;
            deps.immediate_steering_cancel_flag = &fixture.cancel_flag;
        }
        var lifecycle = testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, user_fixture.workspace);
        lifecycle.user_hooks = &runtime;
        lifecycle.scope.session_id = "session-1";
        var canceller: CancelWhenHookStarts = .{ .dir = user_fixture.tmp.dir, .started = "workspace/started", .cancel = &fixture.cancel_flag };
        const thread = try std.Thread.spawn(.{}, CancelWhenHookStarts.run, .{&canceller});

        const result = runOverflowTurnWith(&gateway, &deps, lifecycle, &fixture);
        thread.join();
        try result;

        if (steered) {
            // The steering joins the turn after the cut attempt's text.
            try std.testing.expectEqual(@as(usize, 4), gateway.request_bodies.items.len);
            try expectBodyContainsInOrder(&gateway, 3, &.{ "PARTIAL_BEFORE_HOOKS", "STEER_DURING_HOOKS" });
            try test_support.expectNewlineBeforeText(&deps, "STEERED_DONE");
            try std.testing.expectEqualStrings("STEERED_DONE", deps.finish_assistant_text.?);
        } else {
            try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
            const cancelled = deps.history_turns.items[deps.history_turns.items.len - 1];
            try std.testing.expect(cancelled == .interrupted);
            try std.testing.expectEqualStrings("PARTIAL_BEFORE_HOOKS", cancelled.interrupted.assistant orelse "");
            try std.testing.expectEqual(types.CancellationOrigin.compaction, cancelled.interrupted.cancellation_origin);
        }
    }
}

test "PreCompact context reaches the summary request" {
    const alloc = std.testing.allocator;
    var user_fixture = try UserStopFixture.init(alloc);
    defer user_fixture.deinit(alloc);
    const hooks_json = try startEventHooksJson(alloc, "PreCompact", "printf '%s' 'keep the file names'");
    defer alloc.free(hooks_json);
    var runtime = try user_fixture.startRuntime(alloc, hooks_json);
    defer runtime.deinit();
    var gateway = FakeGateway.init(alloc, &overflow_completions);
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var lifecycle = testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, user_fixture.workspace);
    lifecycle.user_hooks = &runtime;
    lifecycle.scope.session_id = "session-1";

    try runOverflowTurn(&gateway, &deps, lifecycle);
    // Request 1 is the summary request; the hook's context is its instructions.
    try expectBodyContains(&gateway, 1, "Additional instructions for this summary:\\nkeep the file names");
}

test "a PostCompact hook runs once after a compaction" {
    const alloc = std.testing.allocator;
    var user_fixture = try UserStopFixture.init(alloc);
    defer user_fixture.deinit(alloc);
    const marker = try std.Io.Dir.path.join(alloc, &.{ user_fixture.workspace, "post.txt" });
    defer alloc.free(marker);
    const command = try std.mem.concat(alloc, u8, &.{ "printf '%s\\n' \"$(cat)\" >> '", marker, "'" });
    defer alloc.free(command);
    const hooks_json = try startEventHooksJson(alloc, "PostCompact", command);
    defer alloc.free(hooks_json);
    var runtime = try user_fixture.startRuntime(alloc, hooks_json);
    defer runtime.deinit();
    var gateway = FakeGateway.init(alloc, &overflow_completions);
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var lifecycle = testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, user_fixture.workspace);
    lifecycle.user_hooks = &runtime;
    lifecycle.scope.session_id = "session-1";

    try runOverflowTurn(&gateway, &deps, lifecycle);
    // The overflow, the summary and the retry: three requests.
    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    // Fails by name when the hook left no marker: the hook file did not load, or PostCompact did not run.
    var marker_file = user_fixture.tmp.dir.openFile(io_mod.getIo(), "workspace/post.txt", .{}) catch |err| {
        std.debug.print("PostCompact left no marker ({s}): its hook did not run after the committed compaction\n", .{@errorName(err)});
        return error.PostCompactMarkerMissing;
    };
    defer marker_file.close(io_mod.getIo());
    const written = try io_mod.readFileToEnd(alloc, &marker_file, 65536);
    defer alloc.free(written);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, written, "\n"));
    try std.testing.expect(std.mem.find(u8, written, "\"trigger\":\"auto\"") != null);
}

test "a PostModelSwitch note reaches the next turn once" {
    const alloc = std.testing.allocator;
    var user_fixture = try UserStopFixture.init(alloc);
    defer user_fixture.deinit(alloc);
    const hooks_json = try startEventHooksJson(alloc, "PostModelSwitch", "printf '%s' 'the new model is faster'");
    defer alloc.free(hooks_json);
    var runtime = try user_fixture.startRuntime(alloc, hooks_json);
    defer runtime.deinit();
    var lifecycle = testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, user_fixture.workspace);
    lifecycle.user_hooks = &runtime;
    lifecycle.scope.session_id = "session-1";

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    _ = runtime_user_hooks.postModelSwitch(lifecycle, arena_state.allocator(), "provider/a", "provider/b");

    var gateway = FakeGateway.init(alloc, &.{ .{ .content = "first" }, .{ .content = "second" } });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    try runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), fixture.job(), lifecycle);
    try expectBodyContains(&gateway, 0, "the new model is faster");
    // Turn two starts from turn one's saved turn, as a resumed session does.
    var follow_job = fixture.job();
    follow_job.history = deps.history_turns.items;
    try runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), follow_job, lifecycle);
    // The note is saved with turn one as steering, so turn two's request carries it from history, once.
    // Its context is not queued again.
    try expectBodyContains(&gateway, 1, "the new model is faster");
    try std.testing.expectEqual(@as(usize, 1), countNeedle(gateway.request_bodies.items[1], "the new model is faster"));
}

/// Asks for one more turn only while the check is not already a continuation.
const stop_continue_once_script =
    \\input=$(cat)
    \\case "$input" in
    \\  *'"stop_hook_active":true'*) printf '%s' '{}' ;;
    \\  *) printf '%s' '{"decision":"block","reason":"check the tests"}' ;;
    \\esac
    \\
;

/// A Stop hook that always asks for another turn.
const stop_always_continue_file =
    \\{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"printf '%s' '{\"decision\":\"block\",\"reason\":\"again\"}'"}]}]}}
;

/// How many times `needle` appears in a saved assistant turn: its reply and the text of each tool step.
fn countInSavedAssistant(turn: types.AssistantHistoryTurn, needle: []const u8) usize {
    var total = countNeedle(turn.assistant, needle);
    for (turn.execution.tool_steps) |step| {
        if (step.assistant) |text| total += countNeedle(text, needle);
    }
    return total;
}

test "a user Stop hook makes the turn continue once" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var user_fixture = try UserStopFixture.init(alloc);
    defer user_fixture.deinit(alloc);
    const script_path = try std.Io.Dir.path.join(arena, &.{ user_fixture.workspace, "stop.sh" });
    try io_mod.writeFileAtomic(alloc, script_path, stop_continue_once_script);
    const hooks_json = try arena.print(
        "{{\"hooks\":{{\"Stop\":[{{\"hooks\":[{{\"type\":\"command\",\"command\":\"sh '{s}'\"}}]}}]}}}}",
        .{script_path},
    );
    var runtime = try user_fixture.startRuntime(alloc, hooks_json);
    defer runtime.deinit();

    var gateway = FakeGateway.init(alloc, &.{
        .{ .chunks = &.{"first reply"}, .content = "first reply" },
        .{ .chunks = &.{"second reply"}, .content = "second reply" },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    var lifecycle = testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, user_fixture.workspace);
    lifecycle.user_hooks = &runtime;

    try runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), fixture.job(), lifecycle);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 1, "check the tests");
    try std.testing.expectEqualStrings("second reply", deps.history_turns.items[0].assistant.assistant);
    // The first reply is saved once, in the turn's tool steps, not again as the final reply.
    try std.testing.expectEqual(@as(usize, 1), countInSavedAssistant(deps.history_turns.items[0].assistant, "first reply"));
    // The reply the hook asked for starts a new answer, as piped fx ask shows it.
    try std.testing.expect(test_support.answerBreakBetweenTexts(&deps));
}

test "a user Stop hook continues at most three times per turn" {
    const alloc = std.testing.allocator;
    var user_fixture = try UserStopFixture.init(alloc);
    defer user_fixture.deinit(alloc);
    var runtime = try user_fixture.startRuntime(alloc, stop_always_continue_file);
    defer runtime.deinit();

    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "reply 1" },
        .{ .content = "reply 2" },
        .{ .content = "reply 3" },
        .{ .content = "reply 4" },
        .{ .content = "reply 5" },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    var lifecycle = testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, user_fixture.workspace);
    lifecycle.user_hooks = &runtime;

    try runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), fixture.job(), lifecycle);

    // One model call for the first reply and one for each of the three continuations.
    try std.testing.expectEqual(@as(usize, 4), gateway.request_bodies.items.len);
    try std.testing.expectEqualStrings("reply 4", deps.history_turns.items[0].assistant.assistant);
}

test "a user Stop hook makes a terminal completion continue once" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var user_fixture = try UserStopFixture.init(alloc);
    defer user_fixture.deinit(alloc);
    const script_path = try std.Io.Dir.path.join(arena, &.{ user_fixture.workspace, "stop.sh" });
    try io_mod.writeFileAtomic(alloc, script_path, stop_continue_once_script);
    const hooks_json = try arena.print(
        "{{\"hooks\":{{\"Stop\":[{{\"hooks\":[{{\"type\":\"command\",\"command\":\"sh '{s}'\"}}]}}]}}}}",
        .{script_path},
    );
    var runtime = try user_fixture.startRuntime(alloc, hooks_json);
    defer runtime.deinit();

    // The first reply ran a provider tool and stops, so it is a terminal provider completion.
    const provider_calls = [_]ToolCall{.{
        .id = "call_search",
        .name = "perplexity_search",
        .arguments_json = "{}",
        .provider_result = "search result",
        .provenance = .provider_executed,
    }};
    var gateway = FakeGateway.init(alloc, &.{
        .{ .chunks = &.{"candidate"}, .content = "candidate", .tool_calls = &provider_calls, .finish_reason = .stop },
        .{ .chunks = &.{"final"}, .content = "final" },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    var lifecycle = testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, user_fixture.workspace);
    lifecycle.user_hooks = &runtime;

    try runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), fixture.job(), lifecycle);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 1, "check the tests");
    try std.testing.expectEqualStrings("final", deps.history_turns.items[0].assistant.assistant);
    // The reply the hook asked for after a reply that ran a provider tool
    // starts a new answer too.
    try std.testing.expect(test_support.answerBreakBetweenTexts(&deps));
    // The first reply is saved once, in the turn's tool steps, not again as the final reply.
    try std.testing.expectEqual(@as(usize, 1), countInSavedAssistant(deps.history_turns.items[0].assistant, "candidate"));
}

test "a UserPromptSubmit hook blocks a prompt before the model" {
    const alloc = std.testing.allocator;
    var user_fixture = try UserStopFixture.init(alloc);
    defer user_fixture.deinit(alloc);
    var runtime = try user_fixture.startRuntime(alloc,
        \\{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"printf '%s' 'no secrets' >&2; exit 2"}]}]}}
    );
    defer runtime.deinit();
    var gateway = FakeGateway.init(alloc, &.{.{ .content = "unused" }});
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    var lifecycle = testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, user_fixture.workspace);
    lifecycle.user_hooks = &runtime;

    try runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), fixture.job(), lifecycle);

    try std.testing.expectEqual(@as(usize, 0), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), deps.system_notices.items.len);
    try std.testing.expectEqualStrings("A hook blocked this prompt: no secrets", deps.system_notices.items[0]);
    try std.testing.expectEqual(@as(usize, 0), deps.history_turns.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, deps.finalized_outcome.?);
}

test "a UserPromptSubmit hook rewrites the prompt the model sees" {
    const alloc = std.testing.allocator;
    var user_fixture = try UserStopFixture.init(alloc);
    defer user_fixture.deinit(alloc);
    var runtime = try user_fixture.startRuntime(alloc,
        \\{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"UserPromptSubmit\",\"updatedPrompt\":\"say hi\"}}'"}]}]}}
    );
    defer runtime.deinit();
    var gateway = FakeGateway.init(alloc, &.{.{ .content = "answer" }});
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.prompt = @constCast("ORIGINAL_PROMPT_42");
    var lifecycle = testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, user_fixture.workspace);
    lifecycle.user_hooks = &runtime;

    try runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), job, lifecycle);

    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try std.testing.expect(std.mem.find(u8, gateway.request_bodies.items[0], "say hi") != null);
    try std.testing.expect(std.mem.find(u8, gateway.request_bodies.items[0], "ORIGINAL_PROMPT_42") == null);
}

test "a UserPromptSubmit hook adds context only to the model's message" {
    const alloc = std.testing.allocator;
    var user_fixture = try UserStopFixture.init(alloc);
    defer user_fixture.deinit(alloc);
    var runtime = try user_fixture.startRuntime(alloc,
        \\{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"printf '%s' 'use British spelling'"}]}]}}
    );
    defer runtime.deinit();
    var gateway = FakeGateway.init(alloc, &.{.{ .content = "answer" }});
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.prompt = @constCast("my prompt");
    var lifecycle = testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, user_fixture.workspace);
    lifecycle.user_hooks = &runtime;

    try runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), job, lifecycle);

    try expectBodyContains(&gateway, 0, "use British spelling");
    try expectBodyContains(&gateway, 0, "UserPromptSubmit");
    try std.testing.expectEqualStrings("my prompt", deps.history_turns.items[0].assistant.user.text);
}

test "Esc on a first request's 404 gives the prompt back when a UserPromptSubmit hook added context" {
    const alloc = std.testing.allocator;
    var user_fixture = try UserStopFixture.init(alloc);
    defer user_fixture.deinit(alloc);
    var runtime = try user_fixture.startRuntime(alloc,
        \\{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"printf '%s' 'use British spelling'"}]}]}}
    );
    defer runtime.deinit();
    var gateway = FakeGateway.init(alloc, &.{.{
        .status = .not_found,
        .err_body = "{\"error\":{\"message\":\"Model 'alpha-provider/model-alpha' not found\",\"type\":\"model_not_found\",\"code\":\"model_not_found\"}}",
    }});
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    deps.record_restored_prompt = true;
    var fixture = PromptFixture{};
    var continue_flag: std.atomic.Value(bool) = .init(false);
    var config = fixture.config();
    config.recovery_continue_flag = &continue_flag;
    deps.continue_on_need_user = config.cancel_flag;
    var job = fixture.job();
    job.model = @constCast("alpha-provider/model-alpha");
    job.prompt = @constCast("my prompt");
    var lifecycle = testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, user_fixture.workspace);
    lifecycle.user_hooks = &runtime;

    try runFakePromptWithLifecycle(&gateway, &deps, config, job, lifecycle);

    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 0, "use British spelling");
    try std.testing.expect(test_support.logIndex(&deps, "give_back_prompt:my prompt") != null);
    // The hook's context goes with the prompt: the resend runs the hook again.
    try std.testing.expectEqual(@as(usize, 0), deps.history_turns.items.len);
}

test "UserPromptSubmit does not run for a subagent turn" {
    const alloc = std.testing.allocator;
    var user_fixture = try UserStopFixture.init(alloc);
    defer user_fixture.deinit(alloc);
    var runtime = try user_fixture.startRuntime(alloc,
        \\{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"printf '%s' 'no secrets' >&2; exit 2"}]}]}}
    );
    defer runtime.deinit();
    var gateway = FakeGateway.init(alloc, &.{.{ .content = "answer" }});
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.origin = .subagent;
    var lifecycle = testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, user_fixture.workspace);
    lifecycle.user_hooks = &runtime;

    try runFakePromptWithLifecycle(&gateway, &deps, config, fixture.job(), lifecycle);

    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 0), deps.system_notices.items.len);
}

test "a UserPromptSubmit hook blocks a prompt with its reason" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var user_fixture = try UserStopFixture.init(alloc);
    defer user_fixture.deinit(alloc);
    var runtime = try user_fixture.startRuntime(alloc,
        \\{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"printf '%s' 'no secrets' >&2; exit 2"}]}]}}
    );
    defer runtime.deinit();
    var fake = FakeAgentRuntimeDeps.init(alloc);
    defer fake.deinit();
    var runtime_deps = fake.deps();
    var lifecycle = testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, user_fixture.workspace);
    lifecycle.user_hooks = &runtime;
    var hooks = runtime_user_hooks.TurnHooks.init(lifecycle, &runtime_deps, 1, null, .auto);

    const applied = hooks.userPromptSubmit(arena, "my prompt");
    try std.testing.expectEqualStrings("A hook blocked this prompt: no secrets", applied.blocked_notice.?);
    try std.testing.expect(applied.prompt == null);
    try std.testing.expect(applied.context == null);
}

test "a UserPromptSubmit hook rewrites a prompt" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var user_fixture = try UserStopFixture.init(alloc);
    defer user_fixture.deinit(alloc);
    var runtime = try user_fixture.startRuntime(alloc,
        \\{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"UserPromptSubmit\",\"updatedPrompt\":\"say hi\"}}'"}]}]}}
    );
    defer runtime.deinit();
    var fake = FakeAgentRuntimeDeps.init(alloc);
    defer fake.deinit();
    var runtime_deps = fake.deps();
    var lifecycle = testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, user_fixture.workspace);
    lifecycle.user_hooks = &runtime;
    var hooks = runtime_user_hooks.TurnHooks.init(lifecycle, &runtime_deps, 1, null, .auto);

    const applied = hooks.userPromptSubmit(arena, "my prompt");
    try std.testing.expectEqualStrings("say hi", applied.prompt.?);
    try std.testing.expect(applied.blocked_notice == null);
    try std.testing.expect(applied.context == null);
}

test "a UserPromptSubmit hook adds framed context to the prompt" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var user_fixture = try UserStopFixture.init(alloc);
    defer user_fixture.deinit(alloc);
    var runtime = try user_fixture.startRuntime(alloc,
        \\{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"printf '%s' 'use British spelling'"}]}]}}
    );
    defer runtime.deinit();
    var fake = FakeAgentRuntimeDeps.init(alloc);
    defer fake.deinit();
    var runtime_deps = fake.deps();
    var lifecycle = testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, user_fixture.workspace);
    lifecycle.user_hooks = &runtime;
    var hooks = runtime_user_hooks.TurnHooks.init(lifecycle, &runtime_deps, 1, null, .auto);

    const applied = hooks.userPromptSubmit(arena, "my prompt");
    try std.testing.expectEqualStrings(
        "<hook-context event=\"UserPromptSubmit\">\nuse British spelling\n</hook-context>",
        applied.context.?,
    );
    try std.testing.expect(applied.prompt == null);
    try std.testing.expect(applied.blocked_notice == null);
}

test "a StopFailure hook sees a failed model request" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var user_fixture = try UserStopFixture.init(alloc);
    defer user_fixture.deinit(alloc);
    // The hook appends its input, so a second run would show up as a second copy.
    const seen_path = try std.Io.Dir.path.join(arena, &.{ user_fixture.workspace, "stop_failure_input.json" });
    const hooks_json = try arena.print(
        "{{\"hooks\":{{\"StopFailure\":[{{\"hooks\":[{{\"type\":\"command\",\"command\":\"cat >> '{s}'\"}}]}}]}}}}",
        .{seen_path},
    );
    var runtime = try user_fixture.startRuntime(alloc, hooks_json);
    defer runtime.deinit();

    var gateway = FakeGateway.init(alloc, &.{.{ .status = .bad_request, .err_body = "bad" }});
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    var lifecycle = testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, user_fixture.workspace);
    lifecycle.user_hooks = &runtime;

    try runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), fixture.job(), lifecycle);

    const seen = try readTraceFile(alloc, seen_path, 65536);
    defer alloc.free(seen);
    try std.testing.expectEqual(@as(usize, 1), countNeedle(seen, "\"hook_event_name\":\"StopFailure\""));
    try std.testing.expect(std.mem.find(u8, seen, "\"status\":400") != null);
}

test "the next turn extends the request that carried a Stop hook's message" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_1", "read_file", "{\"path\":\"a\"}")};
    const provider_calls = [_]ToolCall{.{
        .id = "call_search",
        .name = "perplexity_search",
        .arguments_json = "{}",
        .provider_result = "search result",
        .provenance = .provider_executed,
    }};
    const Case = struct {
        name: []const u8,
        completions: []const test_support.FakeCompletion,
        /// The request that carries the hook's message, which ends the turn.
        last_request: usize,
    };
    const cases = [_]Case{
        .{
            .name = "after a tool step",
            .completions = &.{
                .{ .tool_calls = &calls },
                .{ .chunks = &.{"candidate"}, .content = "candidate" },
                .{ .content = "final" },
            },
            .last_request = 2,
        },
        .{
            .name = "after a reply that ran a provider tool",
            .completions = &.{
                .{ .content = "candidate", .tool_calls = &provider_calls, .finish_reason = .stop },
                .{ .content = "final" },
            },
            .last_request = 1,
        },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        var gateway = FakeGateway.init(alloc, case.completions);
        defer gateway.deinit();
        var deps = FakeAgentRuntimeDeps.init(alloc);
        defer deps.deinit();
        var fixture = PromptFixture{};
        var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
        defer lifecycle_runtime.deinit();
        var handler = StopTestHandler{
            .alloc = alloc,
            .action = .{ .continue_once = "verify the answer" },
        };
        defer handler.deinit();
        const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

        try runFakePromptWithLifecycle(
            &gateway,
            &deps,
            fixture.config(),
            fixture.job(),
            testLifecycleContext(view, alloc, fixture.workspace_root),
        );

        try std.testing.expectEqual(case.last_request + 1, gateway.request_bodies.items.len);
        try expectBodyContains(&gateway, case.last_request, "Continue the turn. fx hook context:\\nverify the answer");

        var follow_gateway = FakeGateway.init(alloc, &.{.{ .content = "follow-up" }});
        defer follow_gateway.deinit();
        var follow_deps = FakeAgentRuntimeDeps.init(alloc);
        defer follow_deps.deinit();
        var follow_fixture = PromptFixture{};
        var follow_job = follow_fixture.job();
        follow_job.history = deps.history_turns.items;
        try runFakePrompt(&follow_gateway, &follow_deps, follow_fixture.config(), follow_job);
        try test_support.expectPromptExtends(
            gateway.request_bodies.items[case.last_request],
            follow_gateway.request_bodies.items[0],
        );
    }
}

test "common Stop continuation normalizes to allow without remaining budget" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "candidate" },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.agent_step_limit = 1;
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = StopTestHandler{
        .alloc = alloc,
        .action = .{ .continue_once = "verify" },
    };
    defer handler.deinit();
    const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

    try runFakePromptWithLifecycle(
        &gateway,
        &deps,
        config,
        fixture.job(),
        testLifecycleContext(view, alloc, fixture.workspace_root),
    );

    try std.testing.expectEqual(@as(usize, 1), handler.calls);
    try std.testing.expect(!handler.seen_can_continue);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try std.testing.expectEqualStrings(
        "candidate",
        deps.history_turns.items[0].assistant.execution.tool_steps[0].assistant.?,
    );
}

test "common Stop cancellation during dispatch persists interrupted candidate" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "candidate", .provider_state_json = "[{\"type\":\"reasoning\",\"text\":\"original replay\"}]" },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = StopTestHandler{
        .alloc = alloc,
        .action = .{ .cancel_continue = "ignored" },
        .cancel_flag = &fixture.cancel_flag,
    };
    defer handler.deinit();
    const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

    try runFakePromptWithLifecycle(
        &gateway,
        &deps,
        fixture.config(),
        fixture.job(),
        testLifecycleContext(view, alloc, fixture.workspace_root),
    );

    try std.testing.expect(deps.history_turns.items[0].interrupted.execution.tool_steps[0].provider_replay != null);
    try std.testing.expectEqual(@as(usize, 1), handler.calls);
    try std.testing.expectEqual(@as(usize, 1), deps.history_turns.items.len);
    try std.testing.expect(deps.history_turns.items[0] == .interrupted);
    try std.testing.expectEqualStrings(
        "candidate",
        deps.history_turns.items[0].interrupted.execution.tool_steps[0].assistant.?,
    );
    try std.testing.expectEqual(@as(usize, 1), deps.history_turns.items[0].interrupted.execution.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 0), deps.history_turns.items[0].interrupted.execution.tool_steps[0].tool_calls.len);
    try std.testing.expectEqualStrings("", deps.history_turns.items[0].interrupted.assistant orelse "");
    try std.testing.expectEqual(
        types.TurnPresentationOutcome.interrupted,
        deps.finalized_outcome.?,
    );
}

test "steering that cancels the Stop hooks of the last allowed step's reply stays queued for the next turn" {
    const alloc = std.testing.allocator;
    // The reply ran a provider tool and stops, so the step's end delivers it.
    const provider_calls = [_]ToolCall{.{
        .id = "call_search",
        .name = "perplexity_search",
        .arguments_json = "{}",
        .provider_result = "search result",
        .provenance = .provider_executed,
    }};
    const Case = struct { name: []const u8, reply: FakeCompletion };
    const cases = [_]Case{
        .{ .name = "a reply", .reply = .{ .content = "candidate" } },
        .{ .name = "a reply after a provider tool", .reply = .{ .chunks = &.{"candidate"}, .content = "candidate", .tool_calls = &provider_calls, .finish_reason = .stop } },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        const completions = [_]FakeCompletion{ case.reply, .{ .content = "UNEXPECTED_REQUEST_AFTER_LIMIT" } };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var deps = FakeAgentRuntimeDeps.init(alloc);
        defer deps.deinit();
        var fixture = PromptFixture{};
        const steering = [_][]const u8{"STEER_DURING_STOP"};
        deps.immediate_steering_messages = &steering;
        deps.immediate_steering_cancel_flag = &fixture.cancel_flag;
        var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
        defer lifecycle_runtime.deinit();
        // Steering sets the cancel while the Stop hook runs.
        var handler = StopTestHandler{ .alloc = alloc, .action = .cancel_allow, .cancel_flag = &fixture.cancel_flag };
        defer handler.deinit();
        const view = try registerStopTestHandler(&lifecycle_runtime, &handler);
        var config = fixture.config();
        config.agent_step_limit = 1;

        try runFakePromptWithLifecycle(&gateway, &deps, config, fixture.job(), testLifecycleContext(view, alloc, fixture.workspace_root));

        try std.testing.expectEqual(@as(usize, 1), handler.calls);
        try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
        // No step is left for the steering, so it stays queued for the next
        // turn; taken here, the ending turn would drop it.
        try std.testing.expectEqual(@as(usize, 0), deps.immediate_steering_take_count);
        try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, deps.finalized_outcome.?);
    }
}

test "common Stop pre-dispatch cancellation retains candidate without calling handler" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "candidate" },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    deps.cancel_on_text = &fixture.cancel_flag;
    deps.cancel_on_text_match = "\n";
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = StopTestHandler{
        .alloc = alloc,
        .action = .allow,
    };
    defer handler.deinit();
    const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

    try runFakePromptWithLifecycle(
        &gateway,
        &deps,
        fixture.config(),
        fixture.job(),
        testLifecycleContext(view, alloc, fixture.workspace_root),
    );

    try std.testing.expectEqual(@as(usize, 0), handler.calls);
    try std.testing.expectEqual(@as(usize, 1), deps.history_turns.items.len);
    try std.testing.expectEqualStrings(
        "candidate",
        deps.history_turns.items[0].interrupted.execution.tool_steps[0].assistant.?,
    );
    try std.testing.expectEqual(
        types.TurnPresentationOutcome.interrupted,
        deps.finalized_outcome.?,
    );
}

test "common Stop later provider failure ends on Esc with candidate still visible" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{
        .{ .chunks = &.{"candidate"}, .content = "candidate" },
        .{ .finish_reason = .provider_error },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    deps.enable_recovery_checkpoint = true;
    defer deps.deinit();
    var fixture = PromptFixture{};
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = StopTestHandler{
        .alloc = alloc,
        .action = .{ .continue_once = "verify" },
    };
    defer handler.deinit();
    const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

    const config = fixture.config();
    // Esc while the request waits to retry ends the turn.
    deps.cancel_on_auto_retry_status = config.cancel_flag;
    try runFakePromptWithLifecycle(
        &gateway,
        &deps,
        config,
        fixture.job(),
        testLifecycleContext(view, alloc, fixture.workspace_root),
    );

    try std.testing.expectEqual(@as(usize, 1), handler.calls);
    try std.testing.expect(textContains(&deps, "candidate"));
    try std.testing.expectEqual(@as(usize, 1), deps.history_turns.items.len);
    try std.testing.expect(deps.history_turns.items[0] == .interrupted);
    try std.testing.expectEqual(
        types.TurnPresentationOutcome.interrupted,
        deps.finalized_outcome.?,
    );
    try std.testing.expectEqual(@as(usize, 1), deps.finish_event_count);
    // The last checkpoint written before Esc still carries the candidate.
    const checkpoint = deps.recovery_checkpoints.items[deps.recovery_checkpoints.items.len - 1];
    try std.testing.expectEqualStrings("", checkpoint.assistant_source);
    try std.testing.expectEqual(@as(usize, 1), checkpoint.execution.tool_steps.len);
    try std.testing.expectEqualStrings("candidate", checkpoint.execution.tool_steps[0].assistant.?);
}

test "common Stop later stream failure persists copied partial text" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "candidate" },
        .{
            .chunks = &.{"partial"},
            .stream_error_after_chunks = error.TestProviderFailure,
        },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = StopTestHandler{
        .alloc = alloc,
        .action = .{ .continue_once = "verify" },
    };
    defer handler.deinit();
    const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

    try std.testing.expectError(
        error.TestProviderFailure,
        runFakePromptWithLifecycle(
            &gateway,
            &deps,
            fixture.config(),
            fixture.job(),
            testLifecycleContext(view, alloc, fixture.workspace_root),
        ),
    );

    try std.testing.expectEqual(@as(usize, 1), handler.calls);
    try std.testing.expectEqualStrings(
        "candidate\npartial",
        deps.finish_presentation_text.?,
    );
    try std.testing.expectEqualStrings("partial", deps.history_turns.items[0].assistant.assistant);
    try std.testing.expectEqualStrings("candidate", deps.history_turns.items[0].assistant.execution.tool_steps[0].assistant.?);
    try std.testing.expectEqual(
        types.TurnPresentationOutcome.failed,
        deps.finalized_outcome.?,
    );
}

test "common Stop retained partial does not borrow the stream buffer" {
    const alloc = std.testing.allocator;
    var source = [_]u8{ 'p', 'a', 'r', 't', 'i', 'a', 'l' };
    var stop_state = CommonStopState{};

    try copyLatestStopPartial(alloc, &stop_state, &source);
    defer alloc.free(@constCast(stop_state.latest_partial.?));
    source[0] = 'X';

    try std.testing.expectEqualStrings("partial", stop_state.latest_partial.?);
}

test "common Stop step limit retains candidate and current-turn execution" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        toolCall("call_read", "read_file", "{\"path\":\"README.md\"}"),
    };
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "candidate" },
        .{ .tool_calls = &calls },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.agent_step_limit = 2;
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = StopTestHandler{
        .alloc = alloc,
        .action = .{ .continue_once = "verify" },
    };
    defer handler.deinit();
    const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

    try runFakePromptWithLifecycle(
        &gateway,
        &deps,
        config,
        fixture.job(),
        testLifecycleContext(view, alloc, fixture.workspace_root),
    );

    const turn = deps.history_turns.items[0].assistant;
    try std.testing.expectEqualStrings(
        "candidate\nAgent step limit reached; continue with a follow-up prompt if needed.",
        deps.finish_presentation_text.?,
    );
    try std.testing.expectEqualStrings("Agent step limit reached; continue with a follow-up prompt if needed.", turn.assistant);
    try std.testing.expectEqual(@as(?types.ProviderCompletionDisposition, .step_limited), deps.finalized_disposition);
    try std.testing.expectEqual(@as(usize, 2), turn.execution.tool_steps.len);
    try std.testing.expectEqualStrings("candidate", turn.execution.tool_steps[0].assistant.?);
    try std.testing.expectEqualStrings(
        "read_file",
        turn.execution.tool_steps[1].tool_calls[0].name,
    );
    try std.testing.expectEqual(
        types.PersistedToolStatus.success,
        turn.execution.tool_steps[1].tool_results[0].status,
    );
}

test "common Stop length-limited tool failure retains candidate" {
    const alloc = std.testing.allocator;
    // The call is cut off mid-arguments and no step is left, so the cut
    // reply ends the turn.
    const calls = [_]ToolCall{
        toolCall("call_read", "read_file", "{\"path\":\"READ"),
    };
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "candidate" },
        .{
            .content = "partial",
            .tool_calls = &calls,
            .finish_reason = .length,
        },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = StopTestHandler{
        .alloc = alloc,
        .action = .{ .continue_once = "verify" },
    };
    defer handler.deinit();
    const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

    var config = fixture.config();
    config.agent_step_limit = 2;
    try runFakePromptWithLifecycle(
        &gateway,
        &deps,
        config,
        fixture.job(),
        testLifecycleContext(view, alloc, fixture.workspace_root),
    );

    const assistant = deps.finish_presentation_text.?;
    try std.testing.expect(std.mem.startsWith(u8, assistant, "candidate\npartial"));
    try std.testing.expect(std.mem.find(u8, assistant, "did not run them") != null);
    try std.testing.expect(std.mem.startsWith(u8, deps.history_turns.items[0].assistant.assistant, "partial\n"));
    try std.testing.expectEqualStrings("candidate", deps.history_turns.items[0].assistant.execution.tool_steps[0].assistant.?);
    try std.testing.expectEqual(
        types.TurnPresentationOutcome.failed,
        deps.finalized_outcome.?,
    );
}

test "common Stop handler errors fail open" {
    const actions = [_]StopTestHandler.Action{
        .fail,
        .cancel_error,
    };

    for (actions) |action| {
        const alloc = std.testing.allocator;
        var gateway = FakeGateway.init(alloc, &.{
            .{ .content = "candidate" },
        });
        defer gateway.deinit();
        var deps = FakeAgentRuntimeDeps.init(alloc);
        defer deps.deinit();
        var fixture = PromptFixture{};
        var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
        defer lifecycle_runtime.deinit();
        var handler = StopTestHandler{
            .alloc = alloc,
            .action = action,
        };
        defer handler.deinit();
        const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

        try runFakePromptWithLifecycle(
            &gateway,
            &deps,
            fixture.config(),
            fixture.job(),
            testLifecycleContext(view, alloc, fixture.workspace_root),
        );

        try std.testing.expectEqual(@as(usize, 1), handler.calls);
        try std.testing.expectEqualStrings(
            "candidate",
            deps.history_turns.items[0].assistant.execution.tool_steps[0].assistant.?,
        );
        try std.testing.expectEqual(
            types.TurnPresentationOutcome.completed,
            deps.finalized_outcome.?,
        );
    }
}

test "the step after a tool step starts out of the tools phase, before its compaction and its request" {
    const alloc = std.testing.allocator;
    // The turn starts the way the worker loop starts one, and the agent takes its cancel flag and events from it.
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    try worker.admitInteractivePrompt(alloc, try ownedWorkerPrompt(alloc, "user prompt"));
    const work = (try worker.tryTakeNextWork(alloc)) orelse return error.TestExpectedQueuedWork;
    defer worker_runtime.freeWorkItem(alloc, work);

    const calls = [_]ToolCall{toolCall("call_only", "terminal", "{\"action\":\"exec\",\"command\":\"only\"}")};
    const completions = [_]FakeCompletion{ .{ .tool_calls = &calls }, .{ .content = "It ran." } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.steering_worker = &worker;
    const plans = [_]FakeExecPlan{.{ .result = .{ .model_output = "only ran" } }};
    hooks.exec_plans = &plans;
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.cancel_flag = &worker.worker_cancel_requested;
    var job = fixture.job();
    job.turn_id = work.prompt.turn_id;

    try runFakePrompt(&gateway, &hooks, config, job);
    worker.finishProcessing();

    // Step 1 worked on its tool call; step 2 began once every tool of step 1 had ended, so from its start, through
    // its compaction and up to its request, a steer reads no tools to wait for.
    try std.testing.expectEqual(@as(usize, 2), hooks.admitted_by_worker);
    try std.testing.expectEqual(@as(?bool, false), hooks.tools_phase_at_admit[0]);
    try std.testing.expectEqual(@as(?bool, false), hooks.tools_phase_at_admit[1]);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expect(std.mem.findScalar(types.TurnPhase, hooks.turn_phases.items, .running) != null);
}

test "a steer typed as the step after a tool step takes its steering joins that step's request" {
    const alloc = std.testing.allocator;
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    try worker.admitInteractivePrompt(alloc, try ownedWorkerPrompt(alloc, "user prompt"));
    const work = (try worker.tryTakeNextWork(alloc)) orelse return error.TestExpectedQueuedWork;
    defer worker_runtime.freeWorkItem(alloc, work);

    const calls = [_]ToolCall{toolCall("call_only", "terminal", "{\"action\":\"exec\",\"command\":\"only\"}")};
    const completions = [_]FakeCompletion{ .{ .tool_calls = &calls }, .{ .content = "It ran, and I read the steer." } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.steering_worker = &worker;
    // The second take is the one step 2 makes as it starts.
    hooks.worker_steer = .{ .text = "STEER_AS_STEP_2_STARTS", .at = .{ .after_model_take = 2 } };
    const plans = [_]FakeExecPlan{.{ .result = .{ .model_output = "only ran" } }};
    hooks.exec_plans = &plans;
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.cancel_flag = &worker.worker_cancel_requested;
    var job = fixture.job();
    job.turn_id = work.prompt.turn_id;

    try runFakePrompt(&gateway, &hooks, config, job);
    worker.finishProcessing();

    try std.testing.expect(hooks.worker_steer.?.admitted);
    try std.testing.expect(hooks.worker_steer.?.in_tools_phase);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContainsInOrder(&gateway, 1, &.{ "only ran", "STEER_AS_STEP_2_STARTS" });
    try std.testing.expectEqual(@as(usize, 0), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expectEqual(@as(usize, 0), worker.queuedPromptCount());
}

test "a request that failed after streaming a tool call waits and resends out of the tools phase" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_lost", "terminal", "{\"action\":\"exec\",\"command\":\"lost\"}")};
    const Case = struct { name: []const u8, steer: ?[]const u8 };
    const cases = [_]Case{
        .{ .name = "no steer", .steer = null },
        .{ .name = "a steer during the wait", .steer = "STEER_DURING_RETRY_WAIT" },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        var worker = worker_runtime.WorkerRuntime{};
        defer worker.deinit(alloc);
        try worker.admitInteractivePrompt(alloc, try ownedWorkerPrompt(alloc, "user prompt"));
        const work = (try worker.tryTakeNextWork(alloc)) orelse return error.TestExpectedQueuedWork;
        defer worker_runtime.freeWorkItem(alloc, work);

        const completions = [_]FakeCompletion{
            .{ .streamed_tool_starts = &calls, .stream_error_after_tool_starts = error.ReadFailed },
            .{ .content = "Answered." },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.steering_worker = &worker;
        if (case.steer) |text| hooks.worker_steer = .{ .text = text, .at = .retry_wait };
        var fixture = PromptFixture{};
        var config = fixture.config();
        config.cancel_flag = &worker.worker_cancel_requested;
        var job = fixture.job();
        job.turn_id = work.prompt.turn_id;

        try runFakePrompt(&gateway, &hooks, config, job);
        worker.finishProcessing();

        try std.testing.expect(std.mem.findScalar(types.TurnPhase, hooks.turn_phases.items, .running) != null);
        try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
        // The resend's reply can be cut short by a steer, as any reply with no tool call.
        try std.testing.expectEqual(@as(?bool, false), hooks.tools_phase_at_admit[1]);
        if (case.steer) |text| {
            // The steer came as the request began to wait, before its wait
            // ended the tools phase, and it joined the resend.
            try std.testing.expect(hooks.worker_steer.?.admitted);
            try expectBodyContains(&gateway, 1, text);
        }
        try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
        try std.testing.expectEqual(@as(usize, 0), worker.queuedPromptCount());
    }
}

/// A prompt the worker owns, allocated the way its queue frees it.
fn ownedWorkerPrompt(alloc: std.mem.Allocator, text: []const u8) !worker_runtime.QueuedPrompt {
    return .{
        .author = .user,
        .prompt = try alloc.dupe(u8, text),
        .images = &.{},
        .model = try alloc.dupe(u8, "provider/model"),
        .api_key = try alloc.dupe(u8, "key"),
        .permission_mode = .auto,
        .history = try alloc.alloc(types.HistoryTurn, 0),
        .grants = try alloc.alloc(types.PermissionGrant, 0),
    };
}

/// A Stop hook during whose first run the user submits a steer, admitted the
/// way the terminal admits a prompt typed while a turn runs.
const SteerDuringStop = struct {
    alloc: std.mem.Allocator,
    worker: *worker_runtime.WorkerRuntime,
    calls: usize = 0,
    /// Whether the steer's admission asked the turn to stop at once.
    cut_short: bool = false,

    fn run(
        raw: *anyopaque,
        _: lifecycle_hooks.definitions.StopInput,
    ) lifecycle_hooks.HandlerError!lifecycle_hooks.definitions.StopAction {
        const self: *SteerDuringStop = @ptrCast(@alignCast(raw));
        self.calls += 1;
        if (self.calls == 1) {
            const steer = ownedWorkerPrompt(self.alloc, "also check the docs") catch return error.Failed;
            self.worker.admitInteractivePrompt(self.alloc, steer) catch {
                worker_runtime.freeQueuedPrompt(self.alloc, steer);
                return error.Failed;
            };
            self.cut_short = self.worker.isCancelRequested();
        }
        return .allow;
    }
};

test "common Stop steer submitted during the hook joins the turn for every final reply" {
    const alloc = std.testing.allocator;
    const provider_calls = [_]ToolCall{.{
        .id = "call_search",
        .name = "perplexity_search",
        .arguments_json = "{}",
        .provider_result = "search result",
        .provenance = .provider_executed,
    }};
    const Case = struct { name: []const u8, first: FakeCompletion };
    const cases = [_]Case{
        .{ .name = "plain reply", .first = .{ .content = "First answer" } },
        .{ .name = "provider tool reply", .first = .{
            .content = "First answer",
            .tool_calls = &provider_calls,
            .finish_reason = .stop,
        } },
        .{ .name = "provider tool reply with a streamed start", .first = .{
            .content = "First answer",
            .tool_calls = &provider_calls,
            .streamed_tool_starts = &provider_calls,
            .finish_reason = .stop,
        } },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        // The turn starts the way the worker loop starts one, and the agent
        // takes its steering, cancel flag, and events from that worker.
        var worker = worker_runtime.WorkerRuntime{};
        defer worker.deinit(alloc);
        try worker.admitInteractivePrompt(alloc, try ownedWorkerPrompt(alloc, "user prompt"));
        const work = (try worker.tryTakeNextWork(alloc)) orelse return error.TestExpectedQueuedWork;
        defer worker_runtime.freeWorkItem(alloc, work);

        var gateway = FakeGateway.init(alloc, &.{ case.first, .{ .content = "Updated answer" } });
        defer gateway.deinit();
        var deps = FakeAgentRuntimeDeps.init(alloc);
        defer deps.deinit();
        deps.steering_worker = &worker;
        var fixture = PromptFixture{};
        var config = fixture.config();
        config.cancel_flag = &worker.worker_cancel_requested;
        var job = fixture.job();
        job.turn_id = work.prompt.turn_id;
        var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
        defer lifecycle_runtime.deinit();
        var handler = SteerDuringStop{ .alloc = alloc, .worker = &worker };
        try lifecycle_runtime.registerStop(.{ .name = "steer-during-stop", .ctx = &handler, .run = SteerDuringStop.run });

        try runFakePromptWithLifecycle(
            &gateway,
            &deps,
            config,
            job,
            testLifecycleContext(lifecycle_runtime.freeze(), alloc, fixture.workspace_root),
        );
        worker.finishProcessing();

        // A reply that runs no tool of fx's holds no tools phase, so the steer
        // asks the turn to stop at once, also after a provider-run tool's
        // streamed start.
        try std.testing.expect(handler.cut_short);
        // The steer reaches the turn's next request, and the turn ends once,
        // with the updated reply.
        try std.testing.expectEqual(@as(usize, 2), handler.calls);
        try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
        try expectBodyContainsInOrder(&gateway, 1, &.{ "First answer", "user_steering", "also check the docs" });
        try std.testing.expectEqual(@as(usize, 0), deps.interrupted_history_count);
        try std.testing.expectEqual(@as(usize, 1), deps.history_turns.items.len);
        try std.testing.expect(deps.history_turns.items[0] == .assistant);
        try std.testing.expectEqual(@as(usize, 1), deps.history_turns.items[0].assistant.execution.steering.len);
        // Nothing is left over to run as a later turn.
        try std.testing.expectEqual(@as(usize, 0), worker.queuedPromptCount());
    }
}

const provider_search_calls = [_]ToolCall{.{
    .id = "call_search",
    .name = "perplexity_search",
    .arguments_json = "{}",
    .provider_result = "search result",
    .provenance = .provider_executed,
}};

const provider_code_calls = [_]ToolCall{.{
    .id = "call_code",
    .name = "code_execution",
    .arguments_json = "{}",
    .provider_result = "code result",
    .provenance = .provider_executed,
}};

/// The Stop hooks a turn of the tests below runs. The user's hook lets every reply end and keeps each input it
/// was given (`WorkerTurn.userStopLog`).
const StopHooks = enum {
    none,
    user,
    fx,
    fx_and_user,

    fn runsUser(self: StopHooks) bool {
        return self == .user or self == .fx_and_user;
    }

    fn runsFx(self: StopHooks) bool {
        return self == .fx or self == .fx_and_user;
    }
};

/// The file, under the fixture's tmp dir, where `StopHooks`' user hook keeps its inputs.
const user_stop_log = "workspace/stop-hooks.log";

const all_stop_hooks = std.enums.values(StopHooks);

/// A reply "First answer" whose provider ran a search, with `steer` typed right after the search started. The
/// turn ends such a reply at two places, by whether the completion lists the provider's call.
const ProviderSearchReply = enum {
    /// The completion lists the call, which the provider ran.
    listed,
    /// Only the call's streamed start came, so the completion has no tool call.
    streamed_only,

    fn completion(self: ProviderSearchReply, steer: *test_support.StreamSteer) FakeCompletion {
        return self.forCalls(&provider_search_calls, steer);
    }

    fn codeCompletion(self: ProviderSearchReply, steer: *test_support.StreamSteer) FakeCompletion {
        return self.forCalls(&provider_code_calls, steer);
    }

    fn forCalls(self: ProviderSearchReply, calls: []const ToolCall, steer: *test_support.StreamSteer) FakeCompletion {
        return .{
            .content = "First answer",
            .tool_calls = if (self == .listed) calls else &.{},
            .streamed_tool_starts = calls,
            .steer_after_tool_starts = steer,
            .finish_reason = .stop,
        };
    }
};

/// A turn started on `worker` the way the worker loop starts one, which takes its steering, cancel flag, and events
/// from that worker and runs the Stop hooks `stop_hooks` names.
const WorkerTurn = struct {
    worker: worker_runtime.WorkerRuntime = .{},
    work: worker_runtime.WorkItem = undefined,
    fixture: PromptFixture = .{},
    deps: FakeAgentRuntimeDeps,
    user_fixture: UserStopFixture,
    user_runtime: ?runtime_lifecycle.UserHooksRuntime = null,
    lifecycle_runtime: lifecycle_hooks.Runtime,
    stop_handler: StopTestHandler,
    /// The turn's step limit, as `FX_MAX_AGENT_STEPS` sets it; null keeps the fixture's.
    step_limit: ?usize = null,

    /// Sets the turn up in place, since the deps and hooks keep pointers into it.
    fn init(self: *WorkerTurn, alloc: std.mem.Allocator, stop_hooks: StopHooks) !void {
        self.* = .{
            .deps = FakeAgentRuntimeDeps.init(alloc),
            .user_fixture = undefined,
            .lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc),
            .stop_handler = .{ .alloc = alloc, .action = .allow },
        };
        errdefer self.lifecycle_runtime.deinit();
        errdefer self.deps.deinit();
        errdefer self.worker.deinit(alloc);
        self.user_fixture = try UserStopFixture.init(alloc);
        errdefer self.user_fixture.deinit(alloc);
        if (stop_hooks.runsUser()) try self.startUserStop(alloc, "cat >> stop-hooks.log");
        errdefer if (self.user_runtime) |*runtime| runtime.deinit();
        if (stop_hooks.runsFx()) _ = try registerStopTestHandler(&self.lifecycle_runtime, &self.stop_handler);
        try self.worker.admitInteractivePrompt(alloc, try ownedWorkerPrompt(alloc, "user prompt"));
        self.work = (try self.worker.tryTakeNextWork(alloc)) orelse return error.TestExpectedQueuedWork;
        self.deps.steering_worker = &self.worker;
    }

    /// Starts the user's hooks with one Stop hook that runs `command` in the workspace.
    fn startUserStop(self: *WorkerTurn, alloc: std.mem.Allocator, command: []const u8) !void {
        const hooks_json = try startEventHooksJson(alloc, "Stop", command);
        defer alloc.free(hooks_json);
        self.user_runtime = try self.user_fixture.startRuntime(alloc, hooks_json);
    }

    /// What the user's Stop hook was given, one JSON input per run, or "" when it never ran. Caller owns it.
    fn userStopLog(self: *WorkerTurn, alloc: std.mem.Allocator) ![]u8 {
        return readHookOutput(alloc, &self.user_fixture, user_stop_log) catch |err| switch (err) {
            error.FileNotFound => alloc.dupe(u8, ""),
            else => err,
        };
    }

    /// The user's Stop hook judged `reply` exactly `runs` times.
    fn expectUserStopRuns(self: *WorkerTurn, alloc: std.mem.Allocator, reply: []const u8, runs: usize) !void {
        const log = try self.userStopLog(alloc);
        defer alloc.free(log);
        const needle = try std.mem.concat(alloc, u8, &.{ "\"last_assistant_message\":\"", reply, "\"" });
        defer alloc.free(needle);
        try std.testing.expectEqual(runs, countNeedle(log, needle));
    }

    fn deinit(self: *WorkerTurn, alloc: std.mem.Allocator) void {
        worker_runtime.freeWorkItem(alloc, self.work);
        if (self.user_runtime) |*runtime| runtime.deinit();
        self.stop_handler.deinit();
        self.lifecycle_runtime.deinit();
        self.user_fixture.deinit(alloc);
        self.deps.deinit();
        self.worker.deinit(alloc);
    }

    fn run(self: *WorkerTurn, alloc: std.mem.Allocator, gateway: *FakeGateway) !void {
        var config = self.fixture.config();
        config.cancel_flag = &self.worker.worker_cancel_requested;
        if (self.step_limit) |limit| config.agent_step_limit = limit;
        var job = self.fixture.job();
        job.turn_id = self.work.prompt.turn_id;
        var lifecycle = testLifecycleContext(self.lifecycle_runtime.freeze(), alloc, self.user_fixture.workspace);
        if (self.user_runtime) |*runtime| lifecycle.user_hooks = runtime;
        try runFakePromptWithLifecycle(gateway, &self.deps, config, job, lifecycle);
        self.worker.finishProcessing();
    }

    /// The turn ended once, completed with `reply`, and left nothing to run as a later turn.
    fn expectOneCompletedTurn(self: *WorkerTurn, reply: []const u8, queued_after: usize) !void {
        try std.testing.expectEqual(@as(usize, 0), self.deps.interrupted_history_count);
        try std.testing.expectEqual(@as(usize, 1), self.deps.history_turns.items.len);
        try std.testing.expect(self.deps.history_turns.items[0] == .assistant);
        // With fx's own Stop, the saved turn keeps its last reply in its steps.
        try std.testing.expectEqual(@as(usize, 1), countInSavedAssistant(self.deps.history_turns.items[0].assistant, reply));
        try std.testing.expectEqual(types.TurnPresentationOutcome.completed, self.deps.finalized_outcome.?);
        try std.testing.expectEqual(queued_after, self.worker.queuedPromptCount());
    }
};

test "a steer typed while a reply with a read-only provider search streams cuts the stream short" {
    const alloc = std.testing.allocator;
    for (all_stop_hooks) |stop_hooks| for (std.enums.values(ProviderSearchReply)) |shape| {
        errdefer std.debug.print("stop hooks: {s}, reply: {s}\n", .{ @tagName(stop_hooks), @tagName(shape) });
        var turn: WorkerTurn = undefined;
        try turn.init(alloc, stop_hooks);
        defer turn.deinit(alloc);
        var steer = test_support.StreamSteer{ .alloc = alloc, .worker = &turn.worker, .text = "STEER_DURING_PROVIDER_SEARCH" };
        var gateway = FakeGateway.init(alloc, &.{ shape.completion(&steer), .{ .content = "Updated answer" } });
        defer gateway.deinit();

        try turn.run(alloc, &gateway);

        try std.testing.expect(steer.admitted);
        try std.testing.expect(!steer.in_tools_phase);
        try std.testing.expect(steer.cut_short);
        try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
        try expectBodyContainsInOrder(&gateway, 1, &.{ "user_steering", "STEER_DURING_PROVIDER_SEARCH" });
        if (stop_hooks.runsUser()) try turn.expectUserStopRuns(alloc, "Updated answer", 1);
        try turn.expectOneCompletedTurn("Updated answer", 0);
    };
}

test "a steer typed while a reply with provider code execution streams joins the turn, whatever Stop hooks run" {
    const alloc = std.testing.allocator;
    for (all_stop_hooks) |stop_hooks| for (std.enums.values(ProviderSearchReply)) |shape| {
        errdefer std.debug.print("stop hooks: {s}, reply: {s}\n", .{ @tagName(stop_hooks), @tagName(shape) });
        var turn: WorkerTurn = undefined;
        try turn.init(alloc, stop_hooks);
        defer turn.deinit(alloc);
        var steer = test_support.StreamSteer{ .alloc = alloc, .worker = &turn.worker, .text = "STEER_DURING_PROVIDER_CODE" };
        var gateway = FakeGateway.init(alloc, &.{ shape.codeCompletion(&steer), .{ .content = "Updated answer" } });
        defer gateway.deinit();

        try turn.run(alloc, &gateway);

        // Unrepeatable provider tool start holds the steer until the reply ends.
        try std.testing.expect(steer.admitted);
        try std.testing.expect(steer.in_tools_phase);
        try std.testing.expect(!steer.cut_short);
        try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
        try expectBodyContainsInOrder(&gateway, 1, &.{ "First answer", "user_steering", "STEER_DURING_PROVIDER_CODE" });
        // The user's Stop hook judges the reply that ends the turn.
        if (stop_hooks.runsUser()) try turn.expectUserStopRuns(alloc, "Updated answer", 1);
        try turn.expectOneCompletedTurn("Updated answer", 0);
    };
}

test "an image typed while a reply with provider code execution streams runs next, and the reply's turn completes" {
    const alloc = std.testing.allocator;
    for (all_stop_hooks) |stop_hooks| for (std.enums.values(ProviderSearchReply)) |shape| {
        errdefer std.debug.print("stop hooks: {s}, reply: {s}\n", .{ @tagName(stop_hooks), @tagName(shape) });
        var turn: WorkerTurn = undefined;
        try turn.init(alloc, stop_hooks);
        defer turn.deinit(alloc);
        var steer = test_support.StreamSteer{ .alloc = alloc, .worker = &turn.worker, .text = "look at this screenshot", .image = true };
        var gateway = FakeGateway.init(alloc, &.{shape.codeCompletion(&steer)});
        defer gateway.deinit();

        try turn.run(alloc, &gateway);

        try std.testing.expect(steer.admitted);
        try std.testing.expect(steer.in_tools_phase);
        try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
        // Every Stop hook judges the finished reply, as for any reply that ends the turn.
        if (stop_hooks.runsFx()) try std.testing.expectEqual(@as(usize, 1), turn.stop_handler.calls);
        if (stop_hooks.runsUser()) try turn.expectUserStopRuns(alloc, "First answer", 1);
        // The image waits for a turn of its own.
        try turn.expectOneCompletedTurn("First answer", 1);
    };
}

test "a prompt that waited for a reply with provider code execution on the turn's last step runs next, and the reply's turn completes" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |image| for (all_stop_hooks) |stop_hooks| for (std.enums.values(ProviderSearchReply)) |shape| {
        errdefer std.debug.print("image: {}, stop hooks: {s}, reply: {s}\n", .{ image, @tagName(stop_hooks), @tagName(shape) });
        var turn: WorkerTurn = undefined;
        try turn.init(alloc, stop_hooks);
        defer turn.deinit(alloc);
        turn.step_limit = 1;
        var steer = test_support.StreamSteer{ .alloc = alloc, .worker = &turn.worker, .text = "PROMPT_ON_THE_LAST_STEP", .image = image };
        var gateway = FakeGateway.init(alloc, &.{shape.codeCompletion(&steer)});
        defer gateway.deinit();

        try turn.run(alloc, &gateway);

        try std.testing.expect(steer.admitted);
        try std.testing.expect(steer.in_tools_phase);
        try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
        if (stop_hooks.runsFx()) try std.testing.expectEqual(@as(usize, 1), turn.stop_handler.calls);
        // No step is left to take it, so it waits for a turn of its own.
        try turn.expectOneCompletedTurn("First answer", 1);
    };
}

test "a steer typed as the user's Stop hooks start after fx's own Stop joins the turn" {
    const alloc = std.testing.allocator;
    var turn: WorkerTurn = undefined;
    try turn.init(alloc, .fx_and_user);
    defer turn.deinit(alloc);
    // The third take is the one right after fx's own Stop allowed the reply: the step's start and the reply's end
    // take steering before that Stop runs.
    turn.deps.worker_steer = .{ .text = "STEER_AS_USER_STOP_STARTS", .at = .{ .after_take = 3 } };
    var gateway = FakeGateway.init(alloc, &.{ .{ .content = "First answer" }, .{ .content = "Updated answer" } });
    defer gateway.deinit();

    try turn.run(alloc, &gateway);

    try std.testing.expect(turn.deps.worker_steer.?.admitted);
    try std.testing.expect(turn.deps.worker_steer.?.cut_short);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContainsInOrder(&gateway, 1, &.{ "First answer", "user_steering", "STEER_AS_USER_STOP_STARTS" });
    // fx's own Stop judges the updated reply too.
    try std.testing.expectEqual(@as(usize, 2), turn.stop_handler.calls);
    try turn.expectOneCompletedTurn("Updated answer", 0);
}

test "a subagent's report that comes as the user's Stop hooks start after fx's own Stop joins the turn" {
    const alloc = std.testing.allocator;
    var turn: WorkerTurn = undefined;
    try turn.init(alloc, .fx_and_user);
    defer turn.deinit(alloc);
    // The third take is the one right after fx's own Stop allowed the reply: the step's start and the reply's end
    // take steering before that Stop runs.
    turn.deps.worker_steer = .{ .text = "REPORT_AS_USER_STOP_STARTS", .mail = true, .at = .{ .after_take = 3 } };
    var gateway = FakeGateway.init(alloc, &.{ .{ .content = "First answer" }, .{ .content = "Updated answer" } });
    defer gateway.deinit();

    try turn.run(alloc, &gateway);

    try std.testing.expect(turn.deps.worker_steer.?.admitted);
    // A report never stops the turn: the user's Stop hooks judge the reply, then the report joins.
    try std.testing.expect(!turn.deps.worker_steer.?.cut_short);
    try turn.expectUserStopRuns(alloc, "First answer", 1);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContainsInOrder(&gateway, 1, &.{ "First answer", "REPORT_AS_USER_STOP_STARTS" });
    try std.testing.expectEqual(@as(usize, 2), turn.stop_handler.calls);
    try turn.expectUserStopRuns(alloc, "Updated answer", 1);
    try turn.expectOneCompletedTurn("Updated answer", 0);
}

test "a user Stop hook that continues the turn after fx's own Stop leaves the turn open to steering and mail" {
    const alloc = std.testing.allocator;
    var turn: WorkerTurn = undefined;
    try turn.init(alloc, .fx);
    defer turn.deinit(alloc);
    const script_path = try std.Io.Dir.path.join(alloc, &.{ turn.user_fixture.workspace, "stop.sh" });
    defer alloc.free(script_path);
    try io_mod.writeFileAtomic(alloc, script_path, stop_continue_once_script);
    try turn.startUserStop(alloc, "sh stop.sh");
    var gateway = FakeGateway.init(alloc, &.{ .{ .content = "First answer" }, .{ .content = "Updated answer" } });
    defer gateway.deinit();

    try turn.run(alloc, &gateway);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 1, "check the tests");
    // The reply the hook asked for is sent while the turn still takes steering and mail.
    try std.testing.expectEqual(@as(?bool, false), turn.deps.steering_closed_at_admit[0]);
    try std.testing.expectEqual(@as(?bool, false), turn.deps.steering_closed_at_admit[1]);
    try turn.expectOneCompletedTurn("Updated answer", 0);
}

test "a steer that waited for a failed attempt's tool call stops a resend that does not wait before it is built" {
    const alloc = std.testing.allocator;
    const malformed_calls = [_]ToolCall{toolCall("call_malformed", "read_file", "{\"path\":\"a\"}")};
    var turn: WorkerTurn = undefined;
    try turn.init(alloc, .none);
    defer turn.deinit(alloc);
    var steer = test_support.StreamSteer{ .alloc = alloc, .worker = &turn.worker, .text = "STEER_BEFORE_THE_RESEND" };
    var gateway = FakeGateway.init(alloc, &.{
        .{
            .tool_calls = &malformed_calls,
            .streamed_tool_starts = &malformed_calls,
            .steer_after_tool_starts = &steer,
            .finish_reason = .provider_error,
            .finish_reason_raw = "MALFORMED_FUNCTION_CALL",
        },
        .{ .content = "Answered with the steer" },
    });
    defer gateway.deinit();
    // As the custom connections and direct routes build a request: the build never looks at the cancel.
    gateway.build_sees_cancel = false;

    try turn.run(alloc, &gateway);

    try std.testing.expect(steer.in_tools_phase);
    try std.testing.expect(!steer.cut_short);
    // The resend is never built without the steer (`tests/tla/compaction/CompactionCancel.tla`
    // NothingSentAfterCancel): the steer's cancel is seen at the attempt's start, and the next request carries it.
    try std.testing.expectEqual(@as(usize, 0), gateway.builds_after_cancel);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContainsInOrder(&gateway, 1, &.{ "user_steering", "STEER_BEFORE_THE_RESEND" });
    try std.testing.expectEqual(@as(usize, 0), turn.deps.executed_names.items.len);
    try turn.expectOneCompletedTurn("Answered with the steer", 0);
}

test "a request that would carry steering the exit counted as unsent never leaves, and the turn ends cancelled" {
    const alloc = std.testing.allocator;
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    try worker.admitInteractivePrompt(alloc, try ownedWorkerPrompt(alloc, "user prompt"));
    const work = (try worker.tryTakeNextWork(alloc)) orelse return error.TestExpectedQueuedWork;
    defer worker_runtime.freeWorkItem(alloc, work);
    // Typed while the turn runs; the turn takes it before its request leaves.
    try std.testing.expect(try worker.admitActiveSteering(alloc, try ownedWorkerPrompt(alloc, "typed before the exit")));

    var gateway = FakeGateway.init(alloc, &.{.{ .content = "Answer" }});
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    deps.steering_worker = &worker;
    deps.exit_closes_queue_before_admit = true;
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.cancel_flag = &worker.worker_cancel_requested;
    var job = fixture.job();
    job.turn_id = work.prompt.turn_id;
    try runFakePrompt(&gateway, &deps, config, job);
    worker.finishProcessing();

    // The turn took the steer, so the exit found it in no queue but still counted it, and no request left.
    try std.testing.expectEqual(@as(?usize, 0), deps.exit_queue_left);
    try std.testing.expectEqual(@as(usize, 1), deps.exit_count.total());
    try std.testing.expectEqual(@as(usize, 0), gateway.admitted_requests);
    try std.testing.expect(worker.worker_cancel_requested.load(.seq_cst));
    // The cancelled turn's history keeps the steer it took, so a later request in this session carries it: a
    // steer a cancel stranded goes to the model with the next turn, not twice, and the worker counts it until then.
    var kept: usize = 0;
    for (deps.history_turns.items) |turn| switch (turn) {
        .interrupted => |entry| for (entry.execution.steering) |steer| {
            if (std.mem.find(u8, steer.text, "typed before the exit") != null) kept += 1;
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 1), kept);
}

/// Starts a turn on `worker` as the worker loop does, with one steer typed while it runs, which the turn takes
/// before its request. Frees nothing: the caller owns the work item it returns.
fn startTurnWithSteer(alloc: std.mem.Allocator, worker: *worker_runtime.WorkerRuntime) !worker_runtime.WorkItem {
    try worker.admitInteractivePrompt(alloc, try ownedWorkerPrompt(alloc, "user prompt"));
    const work = (try worker.tryTakeNextWork(alloc)) orelse return error.TestExpectedQueuedWork;
    errdefer worker_runtime.freeWorkItem(alloc, work);
    try std.testing.expect(try worker.admitActiveSteering(alloc, try ownedWorkerPrompt(alloc, "typed before the exit")));
    return work;
}

test "a request cancelled after its admission and before its first byte leaves the steer it would carry counted" {
    const alloc = std.testing.allocator;
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    const work = try startTurnWithSteer(alloc, &worker);
    defer worker_runtime.freeWorkItem(alloc, work);

    // The first Ctrl+C lands while the admitted request opens its connection, so it ends before its first byte.
    var gateway = FakeGateway.init(alloc, &.{.{ .set_before_answer = &worker.worker_cancel_requested, .pre_send_error = error.Cancelled }});
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    deps.steering_worker = &worker;
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.cancel_flag = &worker.worker_cancel_requested;
    var job = fixture.job();
    job.turn_id = work.prompt.turn_id;
    try runFakePrompt(&gateway, &deps, config, job);
    worker.finishProcessing();

    try std.testing.expectEqual(@as(usize, 1), gateway.admitted_requests);
    try std.testing.expectEqual(@as(usize, 0), gateway.delivered_requests);
    // The second Ctrl+C exits: no request may have carried the steer, so the exit still counts it.
    try std.testing.expectEqual(@as(usize, 1), worker.closeQueueForExit().unrecorded);
}

test "an exit that counts the steer after the request's admission keeps the request from sending its first byte" {
    const alloc = std.testing.allocator;
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    const work = try startTurnWithSteer(alloc, &worker);
    defer worker_runtime.freeWorkItem(alloc, work);

    var gateway = FakeGateway.init(alloc, &.{.{ .content = "Answer" }});
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    deps.steering_worker = &worker;
    deps.exit_closes_queue_before_delivery = true;
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.cancel_flag = &worker.worker_cancel_requested;
    var job = fixture.job();
    job.turn_id = work.prompt.turn_id;
    try runFakePrompt(&gateway, &deps, config, job);
    worker.finishProcessing();

    // Admitted before the exit counted, but the steer it carries is counted as unsent, so it never leaves.
    try std.testing.expectEqual(@as(usize, 1), gateway.admitted_requests);
    try std.testing.expectEqual(@as(usize, 0), gateway.delivered_requests);
    try std.testing.expectEqual(@as(usize, 1), deps.exit_count.total());
    try std.testing.expect(worker.worker_cancel_requested.load(.seq_cst));
}

/// Runs one turn the way the worker loop starts it, with `deps` taking its
/// steering and the mail its hand-off posts from that worker.
fn runTurnOnWorker(alloc: std.mem.Allocator, gateway: *FakeGateway, deps: *FakeAgentRuntimeDeps) !void {
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    try worker.admitInteractivePrompt(alloc, try ownedWorkerPrompt(alloc, "user prompt"));
    const work = (try worker.tryTakeNextWork(alloc)) orelse return error.TestExpectedQueuedWork;
    defer worker_runtime.freeWorkItem(alloc, work);
    deps.steering_worker = &worker;
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.cancel_flag = &worker.worker_cancel_requested;
    var job = fixture.job();
    job.turn_id = work.prompt.turn_id;
    try runFakePrompt(gateway, deps, config, job);
    worker.finishProcessing();
}

const empty_reply_nudge_text = "Your last reply had no text and no tool call";

test "an empty reply gives way to mail that lands while it waits, so no nudge goes out" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{ .{ .finish_reason = .other }, .{ .content = "Seen" } });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    deps.handoff_wait = .{ .mail = try ownedWorkerPrompt(alloc, "CHILD_REPORT"), .answer = .joined };

    try runTurnOnWorker(alloc, &gateway, &deps);

    // One wait, no longer than a second, and the report is the second request.
    try std.testing.expectEqual(@as(usize, 1), deps.handoff_wait_calls);
    try std.testing.expectEqual(@as(i64, 1000), deps.handoff_wait_bound_ms);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContainsInOrder(&gateway, 1, &.{"CHILD_REPORT"});
    try std.testing.expect(std.mem.find(u8, gateway.request_bodies.items[1], empty_reply_nudge_text) == null);
}

test "an empty reply whose mail does not land within the bound goes on to the nudge as before" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{ .{ .finish_reason = .other }, .{ .content = "Answer" } });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    deps.handoff_wait = .{ .answer = .timed_out };

    try runTurnOnWorker(alloc, &gateway, &deps);

    try std.testing.expectEqual(@as(usize, 1), deps.handoff_wait_calls);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContainsInOrder(&gateway, 1, &.{empty_reply_nudge_text});
}

test "an empty reply with no mail in the hand-off, or no hand-off, nudges with no wait" {
    const alloc = std.testing.allocator;
    const Case = struct { name: []const u8, wait: ?FakeAgentRuntimeDeps.HandoffWait, calls: usize };
    const cases = [_]Case{
        .{ .name = "a hand-off with nothing for the agent", .wait = .{ .answer = .none }, .calls = 1 },
        .{ .name = "a host with no hand-off", .wait = null, .calls = 0 },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        var gateway = FakeGateway.init(alloc, &.{ .{ .finish_reason = .other }, .{ .content = "Answer" } });
        defer gateway.deinit();
        var deps = FakeAgentRuntimeDeps.init(alloc);
        defer deps.deinit();
        deps.handoff_wait = case.wait;

        try runTurnOnWorker(alloc, &gateway, &deps);

        try std.testing.expectEqual(case.calls, deps.handoff_wait_calls);
        try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
        try expectBodyContainsInOrder(&gateway, 1, &.{empty_reply_nudge_text});
    }
}

test "a second empty reply waits for nothing, because the nudge's check closed the turn to mail" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{ .{ .finish_reason = .other }, .{ .finish_reason = .other } });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    deps.handoff_wait = .{ .answer = .none };

    try runTurnOnWorker(alloc, &gateway, &deps);

    // Only the first empty reply asked the hand-off; the second ended the turn.
    try std.testing.expectEqual(@as(usize, 1), deps.handoff_wait_calls);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
}

test "common Stop does not run for silent-tool auto-continuation" {
    const alloc = std.testing.allocator;
    const first_calls = [_]ToolCall{
        toolCall("call_a", "read_file", "{\"path\":\"a.txt\"}"),
    };
    const second_calls = [_]ToolCall{
        toolCall("call_b", "read_file", "{\"path\":\"b.txt\"}"),
    };
    var gateway = FakeGateway.init(alloc, &.{
        .{ .tool_calls = &first_calls },
        .{ .tool_calls = &second_calls },
        .{},
        .{ .content = "summary" },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = StopTestHandler{
        .alloc = alloc,
        .action = .allow,
    };
    defer handler.deinit();
    const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

    try runFakePromptWithLifecycle(
        &gateway,
        &deps,
        fixture.config(),
        fixture.job(),
        testLifecycleContext(view, alloc, fixture.workspace_root),
    );

    try std.testing.expectEqual(@as(usize, 1), handler.calls);
    try std.testing.expectEqualStrings("summary", handler.seen_text.?);
    try std.testing.expectEqual(@as(usize, 4), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 3, "Summarize what you just did.");
}

test "common Stop HTTP failure ends on Esc with candidate still visible" {
    const alloc = std.testing.allocator;
    const chunks = [_][]const u8{"later partial"};
    var gateway = FakeGateway.init(alloc, &.{
        .{ .chunks = &.{"candidate"}, .content = "candidate" },
        .{
            .status = .bad_gateway,
            .err_body = "gateway unavailable",
            .chunks = &chunks,
        },
        .{
            .status = .bad_gateway,
            .err_body = "gateway unavailable",
        },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = StopTestHandler{
        .alloc = alloc,
        .action = .{ .continue_once = "verify" },
    };
    defer handler.deinit();
    const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

    const config = fixture.config();
    // Esc while the request waits to retry ends the turn.
    deps.cancel_on_auto_retry_status = config.cancel_flag;
    try runFakePromptWithLifecycle(
        &gateway,
        &deps,
        config,
        fixture.job(),
        testLifecycleContext(view, alloc, fixture.workspace_root),
    );

    // Esc during the HTTP wait takes the existing cancel branch, which saves
    // the turn as interrupted without flushing the failed attempt's text.
    try std.testing.expectEqual(@as(usize, 1), handler.calls);
    try std.testing.expect(textContains(&deps, "candidate"));
    try std.testing.expectEqual(@as(usize, 1), deps.history_turns.items.len);
    try std.testing.expect(deps.history_turns.items[0] == .interrupted);
    try std.testing.expectEqual(@as(?std.http.Status, null), deps.http_status);
    try std.testing.expectEqual(
        types.TurnPresentationOutcome.interrupted,
        deps.finalized_outcome.?,
    );
}

test "common Stop cancellation excludes active call and keeps typed failed peer" {
    const alloc = std.testing.allocator;
    const peer_calls = [_]ToolCall{
        toolCall("call_peer", "web_search", "{\"query\":\"current news\"}"),
    };
    const active_calls = [_]ToolCall{
        toolCall("call_active", "read_file", "{\"path\":\"README.md\"}"),
    };
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "candidate" },
        .{ .tool_calls = &peer_calls },
        .{ .tool_calls = &active_calls },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    deps.exec_plans = &.{.{ .result = .{
        .model_output = "plain peer result",
        .status = .failure,
    } }};
    deps.permission_decisions = &.{ .once, .deny };
    defer deps.deinit();
    var fixture = PromptFixture{};
    deps.cancel_on_permission = &fixture.cancel_flag;
    deps.cancel_on_permission_name = "read_file";
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = StopTestHandler{
        .alloc = alloc,
        .action = .{ .continue_once = "verify" },
    };
    defer handler.deinit();
    const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

    try runFakePromptWithLifecycle(
        &gateway,
        &deps,
        fixture.config(),
        fixture.job(),
        testLifecycleContext(view, alloc, fixture.workspace_root),
    );

    try std.testing.expectEqual(@as(usize, 1), handler.calls);
    try std.testing.expectEqual(@as(usize, 1), deps.history_turns.items.len);
    const turn = deps.history_turns.items[0].interrupted;
    try std.testing.expectEqualStrings("candidate", deps.finish_presentation_text.?);
    try std.testing.expectEqualStrings("", turn.assistant orelse "");
    try std.testing.expectEqualStrings("call_active", turn.tool_call.?.id);
    try std.testing.expectEqual(@as(usize, 2), turn.execution.tool_steps.len);
    try std.testing.expectEqualStrings("candidate", turn.execution.tool_steps[0].assistant.?);
    try std.testing.expectEqual(@as(usize, 0), turn.execution.tool_steps[0].tool_calls.len);
    try std.testing.expectEqualStrings(
        "call_peer",
        turn.execution.tool_steps[1].tool_calls[0].id,
    );
    try std.testing.expectEqual(
        types.PersistedToolStatus.failure,
        turn.execution.tool_steps[1].tool_results[0].status,
    );
    try std.testing.expectEqualStrings(
        "plain peer result",
        turn.execution.tool_steps[1].tool_results[0].output,
    );
}

test "common Stop interruption keeps only completed calls from a partially attempted step" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ result_dir, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);
    const calls = [_]ToolCall{
        toolCall("call_completed", "read_file", "{\"path\":\"README.md\"}"),
        toolCall("call_cancelled", "browser_snapshot", "{}"),
        toolCall("call_unattempted", "grep_files", "{\"pattern\":\"Hooks\"}"),
    };
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "candidate" },
        .{
            .tool_calls = &calls,
            .provider_state_json =
            \\[{"type":"reasoning","text":"PARTIAL_BATCH_REPLAY"},{"type":"tool-call","toolCallId":"call_completed"},{"type":"tool-call","toolCallId":"call_cancelled"},{"type":"tool-call","toolCallId":"call_unattempted"}]
            ,
        },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    deps.exec_plans = &.{
        .{ .result = .{ .model_output = "completed result" } },
        .{ .err = error.Cancelled },
    };
    defer deps.deinit();
    var fixture = PromptFixture{};
    deps.cancel_on_execute = &fixture.cancel_flag;
    deps.cancel_on_execute_name = "browser_snapshot";
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = StopTestHandler{
        .alloc = alloc,
        .action = .{ .continue_once = "verify" },
    };
    defer handler.deinit();
    const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

    try runFakePromptWithLifecycle(
        &gateway,
        &deps,
        config,
        fixture.job(),
        testLifecycleContext(view, alloc, fixture.workspace_root),
    );

    try std.testing.expectEqual(@as(usize, 2), deps.executed_names.items.len);
    const turn = deps.history_turns.items[0].interrupted;
    try std.testing.expectEqualStrings("call_cancelled", turn.tool_call.?.id);
    try std.testing.expectEqual(@as(usize, 2), turn.execution.tool_steps.len);
    try std.testing.expectEqualStrings("candidate", turn.execution.tool_steps[0].assistant.?);
    try std.testing.expectEqual(@as(usize, 0), turn.execution.tool_steps[0].tool_calls.len);
    try std.testing.expectEqual(@as(usize, 1), turn.execution.tool_steps[1].tool_calls.len);
    try std.testing.expectEqualStrings(
        "call_completed",
        turn.execution.tool_steps[1].tool_calls[0].id,
    );
    try std.testing.expectEqual(@as(usize, 1), turn.execution.tool_steps[1].tool_results.len);
    try std.testing.expectEqualStrings(
        "completed result",
        turn.execution.tool_steps[1].tool_results[0].output,
    );

    // The interrupted turn is saved and read back the way a resume reads it.
    const session_adapter = @import("../../../session/session_adapter.zig");
    var store = try session_adapter.Store.open(alloc, result_dir);
    defer store.deinit(alloc);
    var model = "test-model".*;
    const saved = try session_adapter.Session.create(alloc, &store, fixture.workspace_root, .ask, .{
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    });
    try saved.commitTurn(deps.history_turns.items[0], types.ConversationLanguage.default());
    const id = try alloc.dupe(u8, saved.id());
    defer alloc.free(id);
    saved.close();
    const resumed = try session_adapter.Session.resumeSession(alloc, &store, .{ .id = id }, fixture.workspace_root, .ask);
    defer resumed.close();
    var restored = try resumed.restore(alloc);
    defer restored.deinit(alloc);
    const history = restored.history;
    try std.testing.expectEqual(@as(usize, 1), history.len);
    var follow_gateway = FakeGateway.init(alloc, &.{.{ .content = "resumed" }});
    defer follow_gateway.deinit();
    var follow_deps = FakeAgentRuntimeDeps.init(alloc);
    defer follow_deps.deinit();
    var follow_fixture = PromptFixture{};
    var follow_job = follow_fixture.job();
    follow_job.history = history;
    try runFakePrompt(&follow_gateway, &follow_deps, follow_fixture.config(), follow_job);
    try expectBodyContains(&follow_gateway, 0, "completed result");
    try expectBodyContains(&follow_gateway, 0, "call_cancelled");
    try expectBodyNotContains(&follow_gateway, 0, "call_unattempted");
    try expectBodyNotContains(&follow_gateway, 0, "PARTIAL_BATCH_REPLAY");
    try std.testing.expect(history[0].interrupted.execution.tool_steps[1].provider_replay == null);
    debug_trace.shutdown();
    const trace = try readTraceFile(alloc, trace_path, 256 * 1024);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "provider replay omitted reason=interrupted_incomplete_association source_calls=3 completed_calls=1") != null);
}

test "two standalone compaction cuts retain matching request and finalization history" {
    const execution_memory = @import("../execution_memory.zig");
    const alloc = std.testing.allocator;
    const first_call = toolCall("first_tool", "read_file", "{\"path\":\"a.txt\"}");
    const last_call = toolCall("last_tool", "read_file", "{\"path\":\"b.txt\"}");
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .content = "first candidate", .standalone_response = true },
        .{ .role = .user, .content = "Continue the turn. fx hook context:\nverify" },
        .{ .role = .assistant, .tool_calls = &.{first_call} },
        .{ .role = .tool, .content = "first result", .tool_call_id = first_call.id, .tool_name = first_call.name, .tool_result_status = .success },
        .{
            .role = .assistant,
            .provider_replay = .{
                .source = .{ .provider = .gateway, .model = "anthropic/claude-opus-4.6" },
                .parts_json = "[{\"type\":\"reasoning\",\"text\":\"COMPACTED_PRIVATE_REPLAY\"}]",
            },
        },
        .{ .role = .user, .content = "Summarize what you just did." },
        .{ .role = .assistant, .tool_calls = &.{last_call} },
        .{ .role = .tool, .content = "last result", .tool_call_id = last_call.id, .tool_name = last_call.name, .tool_result_status = .success },
    };
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var offset: usize = 0;
    var boundary: execution_memory.CompactedExecutionBoundary = .{};
    const cuts = [_]struct { end: usize, steps: usize }{
        .{ .end = 4, .steps = 1 },
        .{ .end = messages.len, .steps = 2 },
    };
    for (cuts) |cut| {
        const before = try execution_memory.buildExecutionMemory(arena.allocator(), messages[offset..cut.end]);
        offset += try execution_memory.retainedMessageOffset(messages[offset..cut.end], .{ .tool_steps = cut.steps });
        boundary.tool_steps += cut.steps;
        const retained = try execution_memory.buildExecutionMemory(arena.allocator(), messages[offset..cut.end]);
        try std.testing.expectEqual(before.tool_steps.len - cut.steps, retained.tool_steps.len);
        try std.testing.expectEqual(@as(usize, 1), retained.tool_steps.len);
        try std.testing.expectEqualStrings(before.tool_steps[cut.steps].tool_calls[0].id, retained.tool_steps[0].tool_calls[0].id);
    }
    try std.testing.expectEqual(@as(usize, 5), offset);
    const builtin_gateway = @import("../../../../builtins/gateway.zig");
    const body = try builtin_gateway.buildAgentRequest(alloc, .{
        .model = "anthropic/claude-opus-4.6",
        .messages = messages[offset..],
        .tool_choice = .auto,
        .provider_options = .{},
    });
    defer alloc.free(body);
    try std.testing.expect(std.mem.find(u8, body, "last_tool") != null);
    try std.testing.expect(std.mem.find(u8, body, "first candidate") == null);
    try std.testing.expect(std.mem.find(u8, body, "first_tool") == null);
    try std.testing.expect(std.mem.find(u8, body, "COMPACTED_PRIVATE_REPLAY") == null);

    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    const runtime_deps = deps.deps();
    var finalization = TurnFinalizationGuard.init(&runtime_deps, 1, testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, "/tmp/workspace"));
    defer finalization.deinit();
    finalization.compacted_execution = boundary;
    var fixture = PromptFixture{};
    var summary = TurnSummaryAccumulator{ .turn_started_at_ms = io_mod.milliTimestamp() };
    var finish_trace = PromptFinishTrace{ .ctx = .{ .turn_id = 1 } };
    try finishCommonAssistantTerminal(&runtime_deps, &finalization, arena.allocator(), fixture.job(), &messages, &summary, .{ .history = "final answer" }, .completed, .completed, &finish_trace, "completed", null);
    const turn = deps.history_turns.items[0].assistant;
    try std.testing.expectEqualStrings("final answer", turn.assistant);
    try std.testing.expectEqual(@as(usize, 1), turn.execution.tool_steps.len);
    try std.testing.expectEqualStrings(last_call.id, turn.execution.tool_steps[0].tool_calls[0].id);
    try std.testing.expectEqualStrings("last result", turn.execution.tool_steps[0].tool_results[0].output);
    var follow_gateway = FakeGateway.init(alloc, &.{.{ .content = "follow-up" }});
    defer follow_gateway.deinit();
    var follow_deps = FakeAgentRuntimeDeps.init(alloc);
    defer follow_deps.deinit();
    var follow_job = fixture.job();
    follow_job.history = deps.history_turns.items;
    try runFakePrompt(&follow_gateway, &follow_deps, fixture.config(), follow_job);
    try expectBodyContains(&follow_gateway, 0, "last result");
    try expectBodyNotContains(&follow_gateway, 0, "first candidate");
    try expectBodyNotContains(&follow_gateway, 0, "first_tool");
    try expectBodyNotContains(&follow_gateway, 0, "COMPACTED_PRIVATE_REPLAY");
}

test "a turn a compaction cut keeps its summarized step in the session log, and resume sends what fx sends live (D87)" {
    const session_adapter = @import("../../../session/session_adapter.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const folded_call = toolCall("folded_call", "read_file", "{\"path\":\"a.txt\"}");
    const kept_call = toolCall("kept_call", "read_file", "{\"path\":\"b.txt\"}");
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = &.{folded_call} },
        .{ .role = .tool, .content = "FOLDED_RESULT", .tool_call_id = folded_call.id, .tool_name = folded_call.name, .tool_result_status = .success },
        .{ .role = .assistant, .tool_calls = &.{kept_call} },
        .{ .role = .tool, .content = "KEPT_RESULT", .tool_call_id = kept_call.id, .tool_name = kept_call.name, .tool_result_status = .success },
    };
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    const runtime_deps = deps.deps();
    var finalization = TurnFinalizationGuard.init(&runtime_deps, 1, testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, "/tmp/workspace"));
    defer finalization.deinit();
    // A compaction inside the turn summarized its first step.
    finalization.compacted_execution = .{ .tool_steps = 1 };
    var fixture = PromptFixture{};
    var summary = TurnSummaryAccumulator{ .turn_started_at_ms = io_mod.milliTimestamp() };
    var finish_trace = PromptFinishTrace{ .ctx = .{ .turn_id = 1 } };
    try finishCommonAssistantTerminal(&runtime_deps, &finalization, arena.allocator(), fixture.job(), &messages, &summary, .{ .history = "final answer" }, .completed, .completed, &finish_trace, "completed", null);
    const live = deps.history_turns.items[0];
    try std.testing.expectEqual(@as(usize, 1), live.assistant.execution.tool_steps.len);

    // Saved as a host saves it: the turn is open, the compaction's line
    // names the cut, and the finished turn commits.
    var store = try session_adapter.Store.open(alloc, home);
    defer store.deinit(alloc);
    var model = "test-model".*;
    const saved = try session_adapter.Session.create(alloc, &store, fixture.workspace_root, .ask, .{
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    });
    var summary_text = "SUMMARY_OF_FIRST_STEP".*;
    try saved.beginTurn();
    try saved.commitCompaction(.{ .summary = &summary_text, .removed_turn_count = 0, .compaction_count = 1 }, true, .{ .turns = 0, .tool_steps = 1 });
    var prepared = try types.dupeHistoryTurn(alloc, live);
    defer types.freeHistoryTurn(alloc, prepared);
    try saved.prepareTurn(&prepared);
    try saved.commitTurn(prepared, types.ConversationLanguage.default());
    const id = try alloc.dupe(u8, saved.id());
    defer alloc.free(id);
    saved.close();

    const resumed = try session_adapter.Session.resumeSession(alloc, &store, .{ .id = id }, fixture.workspace_root, .ask);
    defer resumed.close();
    const ShownCalls = struct {
        ids: std.ArrayList([]u8) = .empty,

        pub fn append(self: *@This(), turn: types.HistoryTurn) !void {
            for (turn.assistant.execution.tool_steps) |step| for (step.tool_calls) |call| {
                try self.ids.append(std.testing.allocator, try std.testing.allocator.dupe(u8, call.id));
            };
        }

        fn deinit(self: *@This()) void {
            for (self.ids.items) |call_id| std.testing.allocator.free(call_id);
            self.ids.deinit(std.testing.allocator);
        }
    };
    // The transcript a resume draws, Ctrl+O's too, shows the summarized step.
    var shown: ShownCalls = .{};
    defer shown.deinit();
    try std.testing.expect(!try resumed.visitHistoryRange(alloc, null, null, &shown));
    try std.testing.expectEqual(@as(usize, 2), shown.ids.items.len);
    try std.testing.expectEqualStrings(folded_call.id, shown.ids.items[0]);
    try std.testing.expectEqualStrings(kept_call.id, shown.ids.items[1]);

    // The model gets the same next request either way: the summary, then the
    // turn from the cut, as fx's history keeps it once the host saved it.
    var restored = try resumed.restore(alloc);
    defer restored.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), restored.history.len);
    var live_history = [_]types.HistoryTurn{ restored.history[0], prepared };
    var live_gateway = FakeGateway.init(alloc, &.{.{ .content = "next" }});
    defer live_gateway.deinit();
    var live_deps = FakeAgentRuntimeDeps.init(alloc);
    defer live_deps.deinit();
    var live_job = fixture.job();
    live_job.history = &live_history;
    try runFakePrompt(&live_gateway, &live_deps, fixture.config(), live_job);
    var resumed_gateway = FakeGateway.init(alloc, &.{.{ .content = "next" }});
    defer resumed_gateway.deinit();
    var resumed_deps = FakeAgentRuntimeDeps.init(alloc);
    defer resumed_deps.deinit();
    var resumed_job = fixture.job();
    resumed_job.history = restored.history;
    try runFakePrompt(&resumed_gateway, &resumed_deps, fixture.config(), resumed_job);
    try expectBodyContains(&resumed_gateway, 0, "KEPT_RESULT");
    try expectBodyNotContains(&resumed_gateway, 0, "FOLDED_RESULT");
    try std.testing.expectEqualStrings(live_gateway.request_bodies.items[0], resumed_gateway.request_bodies.items[0]);
}

test "a cancelled or failed turn a compaction cut hands the session its whole turn (D87)" {
    const runtime_interruption = @import("../interruption.zig");
    const alloc = std.testing.allocator;
    const folded_call = toolCall("folded_call", "read_file", "{\"path\":\"a.txt\"}");
    const kept_call = toolCall("kept_call", "read_file", "{\"path\":\"b.txt\"}");
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = &.{folded_call} },
        .{ .role = .tool, .content = "FOLDED_RESULT", .tool_call_id = folded_call.id, .tool_name = folded_call.name, .tool_result_status = .success },
        .{ .role = .assistant, .tool_calls = &.{kept_call} },
        .{ .role = .tool, .content = "KEPT_RESULT", .tool_call_id = kept_call.id, .tool_name = kept_call.name, .tool_result_status = .success },
    };
    const Ending = enum { cancelled, cancelled_after_candidate, failed_partial };
    for ([_]Ending{ .cancelled, .cancelled_after_candidate, .failed_partial }) |ending| {
        var deps = FakeAgentRuntimeDeps.init(alloc);
        defer deps.deinit();
        const runtime_deps = deps.deps();
        var finalization = TurnFinalizationGuard.init(&runtime_deps, 1, testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, "/tmp/workspace"));
        defer finalization.deinit();
        finalization.compacted_execution = .{ .tool_steps = 1 };
        var fixture = PromptFixture{};
        var completed_tool_names = [_][]u8{};
        var persisted = false;
        var materializing = false;
        switch (ending) {
            .cancelled, .cancelled_after_candidate => try runtime_interruption.persistInterruptedTurnOnce(&runtime_deps, &finalization, fixture.job(), null, null, &completed_tool_names, &persisted, .{ .turn_id = 1 }, &messages, if (ending == .cancelled_after_candidate) "candidate reply" else null, &materializing),
            .failed_partial => try runtime_interruption.persistFailedPartialTurnOnce(&runtime_deps, &finalization, fixture.job(), "partial reply", &persisted, .{ .turn_id = 1 }, &messages, &materializing),
        }
        const turn = deps.history_turns.items[0].interrupted;
        try std.testing.expectEqual(@as(usize, 1), turn.execution.tool_steps.len);
        const whole = turn.saved_execution orelse return error.TestExpectedSavedExecution;
        try std.testing.expectEqual(@as(usize, 2), whole.tool_steps.len);
        try std.testing.expectEqualStrings(folded_call.id, whole.tool_steps[0].tool_calls[0].id);
        try std.testing.expectEqualStrings(kept_call.id, whole.tool_steps[1].tool_calls[0].id);
    }
}

test "common Stop parallel cancellation preserves ordinary cancelled peer as completed failure" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        toolCall("call_ordinary_cancel", "read_file", "{\"path\":\"README.md\"}"),
        toolCall("call_owner_signal", "grep_files", "{\"pattern\":\"Hooks\"}"),
        toolCall("call_completed_peer", "glob_files", "{\"pattern\":\"src/main.zig\"}"),
    };
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "candidate" },
        .{ .tool_calls = &calls },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    deps.ordinary_cancel_on_execute_name = "read_file";
    deps.cancel_on_execute = &fixture.cancel_flag;
    deps.cancel_on_execute_name = "grep_files";
    deps.cancel_on_execute_delay_ms = 50;
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = StopTestHandler{
        .alloc = alloc,
        .action = .{ .continue_once = "verify" },
    };
    defer handler.deinit();
    const view = try registerStopTestHandler(&lifecycle_runtime, &handler);
    var job = fixture.job();
    job.permission_mode = .auto;

    try runFakePromptWithLifecycle(
        &gateway,
        &deps,
        fixture.config(),
        job,
        testLifecycleContext(view, alloc, fixture.workspace_root),
    );

    try std.testing.expectEqual(@as(usize, 3), deps.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), deps.history_turns.items.len);
    const turn = deps.history_turns.items[0].interrupted;
    try std.testing.expectEqualStrings("candidate", deps.finish_presentation_text.?);
    try std.testing.expectEqualStrings("", turn.assistant orelse "");
    try std.testing.expect(turn.tool_call == null);
    try std.testing.expectEqual(@as(usize, 2), turn.execution.tool_steps.len);
    try std.testing.expectEqualStrings("candidate", turn.execution.tool_steps[0].assistant.?);
    try std.testing.expectEqual(@as(usize, 0), turn.execution.tool_steps[0].tool_calls.len);
    const step = turn.execution.tool_steps[1];
    try std.testing.expectEqual(@as(usize, 3), step.tool_calls.len);
    try std.testing.expectEqual(@as(usize, 3), step.tool_results.len);
    try std.testing.expectEqualStrings("call_ordinary_cancel", step.tool_calls[0].id);
    try std.testing.expectEqualStrings("call_owner_signal", step.tool_calls[1].id);
    try std.testing.expectEqualStrings("call_completed_peer", step.tool_calls[2].id);
    try std.testing.expectEqual(
        types.PersistedToolStatus.failure,
        step.tool_results[0].status,
    );
    try std.testing.expect(std.mem.find(
        u8,
        step.tool_results[0].output,
        "Cancelled",
    ) != null);
    try std.testing.expectEqual(
        types.PersistedToolStatus.success,
        step.tool_results[1].status,
    );
    try std.testing.expectEqual(
        types.PersistedToolStatus.success,
        step.tool_results[2].status,
    );
}

test "common Stop failure excludes a later call without a result" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        .{
            .id = "call_completed",
            .name = "perplexity_search",
            .arguments_json = "{}",
            .provider_result = "completed provider result",
            .provenance = .provider_executed,
        },
        toolCall("call_resultless", "read_file", "{\"path\":\"README.md\"}"),
    };
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "candidate" },
        .{ .tool_calls = &calls },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    deps.exec_plans = &.{.{ .result = .{ .model_output = "never persisted" } }};
    deps.fail_status_finished = true;
    defer deps.deinit();
    var fixture = PromptFixture{};
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = StopTestHandler{
        .alloc = alloc,
        .action = .{ .continue_once = "verify" },
    };
    defer handler.deinit();
    const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

    try std.testing.expectError(
        error.TestStatusPublicationFailure,
        runFakePromptWithLifecycle(
            &gateway,
            &deps,
            fixture.config(),
            fixture.job(),
            testLifecycleContext(view, alloc, fixture.workspace_root),
        ),
    );

    try std.testing.expectEqual(@as(usize, 1), deps.history_turns.items.len);
    const execution = deps.history_turns.items[0].assistant.execution;
    try std.testing.expectEqual(@as(usize, 2), execution.tool_steps.len);
    try std.testing.expectEqualStrings("candidate", execution.tool_steps[0].assistant.?);
    const step = execution.tool_steps[1];
    try std.testing.expectEqual(@as(usize, 1), step.tool_calls.len);
    try std.testing.expectEqualStrings("call_completed", step.tool_calls[0].id);
    try std.testing.expectEqual(@as(usize, 1), step.tool_results.len);

    var replay: std.ArrayList(ChatMessage) = .empty;
    defer replay.deinit(alloc);
    try session_runtime.appendHistoryChatMessages(
        alloc,
        &replay,
        deps.history_turns.items,
    );
    // The hook's message sat between the candidate and the next step in the
    // request, so the saved turn keeps it there, as fx's own message.
    try std.testing.expectEqual(@as(usize, 5), replay.items.len);
    try std.testing.expectEqualStrings("candidate", replay.items[1].content.?);
    try std.testing.expectEqualStrings("Continue the turn. fx hook context:\nverify", replay.items[2].content.?);
    try std.testing.expect(replay.items[2].recovery_prompt);
    try std.testing.expectEqual(@as(usize, 1), replay.items[3].tool_calls.len);
    try std.testing.expectEqualStrings(
        "call_completed",
        replay.items[3].tool_calls[0].id,
    );
    try std.testing.expectEqualStrings(
        "call_completed",
        replay.items[4].tool_call_id.?,
    );
}

test "common Stop history propagation failure preserves recovery checkpoint" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "candidate" },
        .{ .finish_reason = .provider_error },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    deps.history_propagation_error = error.TestHistoryPropagationFailed;
    deps.enable_recovery_checkpoint = true;
    defer deps.deinit();
    var fixture = PromptFixture{};
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = StopTestHandler{
        .alloc = alloc,
        .action = .{ .continue_once = "verify" },
    };
    defer handler.deinit();
    const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

    try std.testing.expectError(
        error.TestHistoryPropagationFailed,
        runFakePromptWithLifecycle(
            &gateway,
            &deps,
            fixture.config(),
            fixture.job(),
            testLifecycleContext(view, alloc, fixture.workspace_root),
        ),
    );

    try std.testing.expectEqual(@as(usize, 1), deps.history_propagation_count);
    try std.testing.expectEqual(@as(usize, 1), deps.finalization_count);
    try std.testing.expectEqual(@as(usize, 1), deps.finish_event_attempt_count);
    try std.testing.expectEqual(@as(usize, 1), deps.finish_event_count);
    try std.testing.expect(deps.recovery_checkpoints.items.len > 0);
}

test "common Stop finalization failure wins and is not retried" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "candidate" },
        .{ .finish_reason = .provider_error },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    deps.history_propagation_error = error.TestHistoryPropagationFailed;
    deps.finalization_error = error.TestFinalizationFailed;
    defer deps.deinit();
    var fixture = PromptFixture{};
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = StopTestHandler{
        .alloc = alloc,
        .action = .{ .continue_once = "verify" },
    };
    defer handler.deinit();
    const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

    try std.testing.expectError(
        error.TestFinalizationFailed,
        runFakePromptWithLifecycle(
            &gateway,
            &deps,
            fixture.config(),
            fixture.job(),
            testLifecycleContext(view, alloc, fixture.workspace_root),
        ),
    );

    try std.testing.expectEqual(@as(usize, 1), deps.history_propagation_count);
    try std.testing.expectEqual(@as(usize, 1), deps.finalization_count);
    try std.testing.expectEqual(@as(usize, 0), deps.finish_event_attempt_count);
}

test "common Stop finish event failure wins and is not retried" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "candidate" },
        .{ .finish_reason = .provider_error },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    deps.history_propagation_error = error.TestHistoryPropagationFailed;
    deps.finish_event_error = error.TestFinishEventFailed;
    defer deps.deinit();
    var fixture = PromptFixture{};
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = StopTestHandler{
        .alloc = alloc,
        .action = .{ .continue_once = "verify" },
    };
    defer handler.deinit();
    const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

    try std.testing.expectError(
        error.TestFinishEventFailed,
        runFakePromptWithLifecycle(
            &gateway,
            &deps,
            fixture.config(),
            fixture.job(),
            testLifecycleContext(view, alloc, fixture.workspace_root),
        ),
    );

    try std.testing.expectEqual(@as(usize, 1), deps.history_propagation_count);
    try std.testing.expectEqual(@as(usize, 1), deps.finalization_count);
    try std.testing.expectEqual(@as(usize, 1), deps.finish_event_attempt_count);
    try std.testing.expectEqual(@as(usize, 0), deps.finish_event_count);
}

test "common Stop terminal payload construction failure leaves guard open for one fallback" {
    const alloc = testing_allocator.no_resize;
    const calls = [_]ToolCall{
        toolCall("call_read", "read_file", "{\"path\":\"README.md\"}"),
    };
    const messages = [_]ChatMessage{
        .{
            .role = .assistant,
            .tool_calls = &calls,
        },
        .{
            .role = .tool,
            .content = "result",
            .tool_call_id = "call_read",
            .tool_name = "read_file",
            .tool_result_status = .success,
        },
    };
    var failing = std.testing.FailingAllocator.init(
        alloc,
        .{ .fail_index = 0 },
    );
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    const runtime_deps = deps.deps();
    var finalization = TurnFinalizationGuard.init(
        &runtime_deps,
        1,
        testLifecycleContext(
            lifecycle_hooks.RuntimeView.empty(),
            alloc,
            "/tmp/workspace",
        ),
    );
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.turn_id = 1;
    var summary = TurnSummaryAccumulator{
        .turn_started_at_ms = io_mod.milliTimestamp(),
    };
    var finish_trace = PromptFinishTrace{
        .ctx = .{ .turn_id = 1 },
    };

    try std.testing.expectError(
        error.OutOfMemory,
        finishCommonAssistantTerminal(
            &runtime_deps,
            &finalization,
            failing.allocator(),
            job,
            &messages,
            &summary,
            .{ .history = "candidate" },
            .failed,
            null,
            &finish_trace,
            "error",
            null,
        ),
    );

    try std.testing.expectEqual(TurnFinalizationGuard.State.open, finalization.state);
    try std.testing.expectEqual(@as(usize, 0), deps.history_propagation_count);
    try std.testing.expectEqual(@as(usize, 0), deps.finalization_count);

    try finalization.finish(.failed, null, null);
    try std.testing.expectEqual(TurnFinalizationGuard.State.emitted, finalization.state);
    try std.testing.expectEqual(@as(usize, 1), deps.finalization_count);
    try std.testing.expectEqual(@as(usize, 0), deps.finish_event_attempt_count);
}

test "TurnFinalizationGuard runs PostTurnEnd once for every terminal outcome and scope" {
    const alloc = std.testing.allocator;
    var hook_capture = PostTurnEndFinalizationCapture{};
    var hook_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer hook_runtime.deinit();
    try hook_runtime.registerPostTurnEnd(.{
        .name = "capture",
        .ctx = &hook_capture,
        .run = PostTurnEndFinalizationCapture.run,
    });

    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    const runtime_deps = deps.deps();
    const view = hook_runtime.freeze();
    const cases = [_]struct {
        scope_kind: lifecycle_hooks.ScopeKind,
        outcome: types.TurnPresentationOutcome,
        disposition: ?types.ProviderCompletionDisposition,
    }{
        .{ .scope_kind = .interactive, .outcome = .completed, .disposition = .completed },
        .{ .scope_kind = .ask, .outcome = .interrupted, .disposition = null },
        .{ .scope_kind = .ask, .outcome = .paused, .disposition = null },
        .{ .scope_kind = .acp, .outcome = .failed, .disposition = .length_limited },
        .{ .scope_kind = .subagent, .outcome = .completed, .disposition = null },
    };

    for (cases, 0..) |case, index| {
        const turn_id: u64 = @intCast(index + 1);
        var lifecycle = testLifecycleContext(view, alloc, "/tmp/workspace");
        lifecycle.scope.kind = case.scope_kind;
        if (case.scope_kind == .subagent) lifecycle.scope.subagent_id = 17;
        var finalization = TurnFinalizationGuard.init(
            &runtime_deps,
            turn_id,
            lifecycle,
        );
        defer finalization.deinit();
        try finalization.track_agent_terminal_lease("terminal-owned");
        try finalization.track_agent_terminal_lease("terminal-owned");
        try finalization.finish(case.outcome, case.disposition, null);
        try finalization.finish(.failed, null, null);
    }

    try std.testing.expectEqual(cases.len, deps.finalization_count);
    try std.testing.expectEqual(cases.len, deps.terminal_lease_cleanup_ids.items.len);
    try std.testing.expectEqual(cases.len, hook_capture.calls);
    for (cases, 0..) |case, index| {
        try std.testing.expectEqual(@as(u64, @intCast(index + 1)), hook_capture.turn_ids[index]);
        try std.testing.expectEqual(case.scope_kind, hook_capture.scope_kinds[index]);
        try std.testing.expect(hook_capture.workspace_matches[index]);
        try std.testing.expectEqual(case.outcome, hook_capture.outcomes[index]);
        try std.testing.expectEqual(case.disposition, hook_capture.dispositions[index]);
    }
}

test "a monitor's turn counts as one only while every message it answers is a monitor's event" {
    const alloc = std.testing.allocator;
    const monitor_event = agent_frame.monitor_header ++ "{\"agent\":\"ci\",\"source\":\"monitor\",\"message\":\"tick\"}\n";
    const subagent_report = agent_frame.message_header ++ "{\"agent\":\"worker\",\"message\":\"done\"}\n";
    const cases = [_]struct {
        steering: []const []const u8,
        author: worker_runtime.MessageAuthor,
        monitor_events_only: bool,
    }{
        .{ .steering = &.{}, .author = .user, .monitor_events_only = true },
        // The person's message joins the turn, so the turn answers the person.
        .{ .steering = &.{"what does the tick mean?"}, .author = .user, .monitor_events_only = false },
        .{ .steering = &.{monitor_event}, .author = .child, .monitor_events_only = true },
        .{ .steering = &.{subagent_report}, .author = .child, .monitor_events_only = false },
    };
    for (cases) |case| {
        var hook_capture = PostTurnEndFinalizationCapture{};
        var hook_runtime = lifecycle_hooks.Runtime.init(alloc);
        defer hook_runtime.deinit();
        try hook_runtime.registerPostTurnEnd(.{ .name = "capture", .ctx = &hook_capture, .run = PostTurnEndFinalizationCapture.run });
        const completions = [_]FakeCompletion{.{ .content = "answered" }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var deps = FakeAgentRuntimeDeps.init(alloc);
        defer deps.deinit();
        // Joins at the first step's boundary, before its request.
        deps.steering_messages = case.steering;
        deps.steering_author = case.author;
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.author = .child;
        job.prompt = @constCast(monitor_event);

        try runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), job, testLifecycleContext(hook_runtime.freeze(), alloc, "/tmp/workspace"));

        if (case.steering.len > 0) try expectBodyContains(&gateway, 0, case.steering[0][0..12]);
        try std.testing.expectEqual(@as(usize, 1), hook_capture.calls);
        try std.testing.expectEqual(case.monitor_events_only, hook_capture.monitor_events_only[0]);
    }
}

test "a resumed monitor's turn counts as one only while every message it saved is a monitor's event" {
    const alloc = std.testing.allocator;
    const monitor_event = agent_frame.monitor_header ++ "{\"agent\":\"ci\",\"source\":\"monitor\",\"message\":\"tick\"}\n";
    const subagent_report = agent_frame.message_header ++ "{\"agent\":\"worker\",\"message\":\"done\"}\n";
    const stalled_prompt = try recovery_prompt.saved(alloc, "continue the task");
    defer alloc.free(stalled_prompt);
    const cases = [_]struct {
        saved: []const []const u8,
        monitor_events_only: bool,
    }{
        .{ .saved = &.{}, .monitor_events_only = true },
        .{ .saved = &.{monitor_event}, .monitor_events_only = true },
        // fx's own steering: a boundary mark, its prompt to a stalled turn, and its resume notice.
        .{ .saved = &.{ "", stalled_prompt, continuation.resume_notice }, .monitor_events_only = true },
        // The person's message joined before the stop; the turn saved it without its envelope.
        .{ .saved = &.{ monitor_event, "what does the tick mean?" }, .monitor_events_only = false },
        .{ .saved = &.{subagent_report}, .monitor_events_only = false },
    };
    for (cases) |case| {
        var hook_capture = PostTurnEndFinalizationCapture{};
        var hook_runtime = lifecycle_hooks.Runtime.init(alloc);
        defer hook_runtime.deinit();
        try hook_runtime.registerPostTurnEnd(.{ .name = "capture", .ctx = &hook_capture, .run = PostTurnEndFinalizationCapture.run });
        const completions = [_]FakeCompletion{.{ .content = "answered" }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var deps = FakeAgentRuntimeDeps.init(alloc);
        defer deps.deinit();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.author = .child;
        job.prompt = @constCast(monitor_event);
        var steering: [3]types.PersistedSteering = undefined;
        for (case.saved, steering[0..case.saved.len]) |text, *saved| {
            saved.* = .{ .text = @constCast(text), .after_tool_step_count = 0 };
        }
        job.resumed.checkpoint = .{
            .turn_id = job.turn_id,
            .user = .{ .text = job.prompt, .author = .child },
            .assistant_source = @constCast(""),
            .execution = .{ .steering = steering[0..case.saved.len] },
            .cause = .network_interrupted,
            .action = .retrying_request,
            .authority = .{ .provider = .gateway, .model = job.model },
            .requested_fast_mode = false,
            .fast_mode = false,
            .max_provider_attempts = 3,
            .consumed_provider_attempts = 0,
        };

        try runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), job, testLifecycleContext(hook_runtime.freeze(), alloc, "/tmp/workspace"));

        for (case.saved) |text| {
            if (text.len > 0 and recovery_prompt.fromSaved(text) == null) try expectBodyContains(&gateway, 0, text[0..12]);
        }
        try std.testing.expectEqual(@as(usize, 1), hook_capture.calls);
        try std.testing.expectEqual(case.monitor_events_only, hook_capture.monitor_events_only[0]);
    }
}

test "one message from someone else keeps a monitor's turn theirs, whatever order or boundary it joins at" {
    const alloc = std.testing.allocator;
    const monitor_event = agent_frame.monitor_header ++ "{\"agent\":\"ci\",\"source\":\"monitor\",\"message\":\"tick\"}\n";
    const monitor: worker_runtime.SteeringMessage = .{ .text = @constCast(monitor_event), .author = .child };
    const person: worker_runtime.SteeringMessage = .{ .text = @constCast("what does the tick mean?"), .author = .user };
    // The person's message in a monitor's frame is still the person's.
    const spoofed: worker_runtime.SteeringMessage = .{ .text = @constCast(monitor_event), .author = .user };
    const cases = [_]struct {
        boundaries: []const []const worker_runtime.SteeringMessage,
        monitor_events_only: bool,
    }{
        .{ .boundaries = &.{ &.{ monitor, monitor }, &.{monitor} }, .monitor_events_only = true },
        .{ .boundaries = &.{&.{ person, monitor }}, .monitor_events_only = false },
        .{ .boundaries = &.{&.{ monitor, person }}, .monitor_events_only = false },
        .{ .boundaries = &.{ &.{person}, &.{monitor}, &.{ monitor, monitor } }, .monitor_events_only = false },
        .{ .boundaries = &.{ &.{monitor}, &.{spoofed}, &.{monitor} }, .monitor_events_only = false },
    };
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    const runtime_deps = deps.deps();
    var hook_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer hook_runtime.deinit();
    for (cases) |case| {
        var finalization = TurnFinalizationGuard.init(&runtime_deps, 1, testLifecycleContext(hook_runtime.freeze(), alloc, "/tmp/workspace"));
        defer finalization.deinit();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.author = .child;
        job.prompt = @constCast(monitor_event);
        finalization.noteOpeningPrompt(job);
        for (case.boundaries) |joined| finalization.noteJoined(joined);
        try std.testing.expectEqual(case.monitor_events_only, finalization.monitor_events_only);
    }
}

/// A subagent's progress message as the root agent receives it.
fn progressFrame(comptime agent: []const u8) []const u8 {
    return agent_frame.message_header ++ "{\"agent\":\"" ++ agent ++
        "\",\"child_id\":\"c1\",\"message\":\"halfway\",\"next\":\"" ++ agent_frame.progress_next ++ "\"}\n";
}

test "progress turns keep Done. once any other input opens or joins them, in any order" {
    const alloc = std.testing.allocator;
    const Entry = FakeAgentRuntimeDeps.SteeringEntry;
    const Batch = FakeAgentRuntimeDeps.SteeringBatch;
    const progress: Entry = .{ .text = progressFrame("lander"), .author = .child };
    const again: Entry = .{ .text = progressFrame("scout"), .author = .child };
    const unmarked: Entry = .{ .text = agent_frame.message_header ++ "{\"agent\":\"lander\",\"child_id\":\"c1\",\"message\":\"halfway\"}\n", .author = .child };
    const wrong_next: Entry = .{ .text = agent_frame.message_header ++ "{\"agent\":\"lander\",\"child_id\":\"c1\",\"message\":\"halfway\",\"next\":\"stay quiet\"}\n", .author = .child };
    const spoofed: Entry = .{ .text = progressFrame("lander"), .author = .user };
    const report: Entry = .{ .text = agent_frame.report_header ++ "{\"agent\":\"scout\",\"child_id\":\"c2\",\"work_id\":\"w1\",\"outcome\":\"completed\",\"output\":\"all good\"}\n", .author = .child };
    const event: Entry = .{ .text = agent_frame.monitor_header ++ "{\"agent\":\"ci\",\"source\":\"monitor\",\"message\":\"tick\"}\n", .author = .child };
    const person: Entry = .{ .text = "are you there?", .author = .user };
    const cases = [_]struct {
        opens: Entry,
        joins: []const Batch = &.{},
        pending_child_work: bool = true,
        reply: []const u8 = "Done.",
    }{
        .{ .opens = progress, .joins = &.{.{ .take_at = 1, .messages = &.{report} }} },
        .{ .opens = progress, .joins = &.{.{ .take_at = 2, .messages = &.{report} }} },
        .{ .opens = progress, .joins = &.{.{ .take_at = 2, .messages = &.{event} }} },
        .{ .opens = progress, .joins = &.{.{ .take_at = 1, .messages = &.{ report, again } }} },
        .{ .opens = progress, .joins = &.{ .{ .take_at = 2, .messages = &.{event} }, .{ .take_at = 4, .messages = &.{again} } } },
        .{ .opens = report, .joins = &.{.{ .take_at = 1, .messages = &.{progress} }} },
        .{ .opens = person, .joins = &.{.{ .take_at = 2, .messages = &.{progress} }} },
        // Same message header without the exact `next` field keeps Done. both as opener and as join.
        .{ .opens = unmarked },
        .{ .opens = unmarked, .joins = &.{.{ .take_at = 1, .messages = &.{progress} }} },
        .{ .opens = progress, .joins = &.{.{ .take_at = 1, .messages = &.{unmarked} }} },
        .{ .opens = progress, .joins = &.{.{ .take_at = 2, .messages = &.{unmarked} }} },
        .{ .opens = wrong_next },
        .{ .opens = wrong_next, .joins = &.{.{ .take_at = 1, .messages = &.{progress} }} },
        .{ .opens = progress, .joins = &.{.{ .take_at = 1, .messages = &.{wrong_next} }} },
        // User-authored opener with the exact frame is not a child message.
        .{ .opens = spoofed },
        // No pending child work left keeps Done. even on a pure marked progress turn.
        .{ .opens = progress, .pending_child_work = false },
        // Shows the frame above ends silently alone and with more marked joins while work waits.
        .{ .opens = progress, .reply = "" },
        .{ .opens = progress, .joins = &.{ .{ .take_at = 1, .messages = &.{again} }, .{ .take_at = 2, .messages = &.{again} } }, .reply = "" },
    };
    const completions: [3]FakeCompletion = @splat(.{ .content = "", .finish_reason = .stop });
    for (cases, 0..) |case, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var deps = FakeAgentRuntimeDeps.init(alloc);
        defer deps.deinit();
        deps.steering_batches = case.joins;
        deps.pending_child_work = case.pending_child_work;
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.author = case.opens.author;
        job.prompt = @constCast(case.opens.text);
        try runFakePrompt(&gateway, &deps, fixture.config(), job);
        // Each input that joins after the first request gets one more.
        var requests: usize = 1;
        for (case.joins) |batch| requests += @intFromBool(batch.take_at > 1);
        try std.testing.expectEqual(requests, gateway.request_bodies.items.len);
        try std.testing.expectEqualStrings(case.reply, deps.finish_assistant_text.?);
        if (case.reply.len == 0) {
            try std.testing.expect(!textContains(&deps, "Done."));
            for (deps.texts.items) |chunk| {
                try std.testing.expectEqual(@as(usize, 0), std.mem.trim(u8, chunk, " \t\r\n").len);
            }
            try std.testing.expectEqual(@as(usize, 0), deps.assistant_sources.items.len);
        }
    }
}

test "progress turns keep Done. when resumed, after tools, recovery, or early text, and drop replay when quiet" {
    const alloc = std.testing.allocator;
    const progress = progressFrame("lander");
    const unmarked = agent_frame.message_header ++ "{\"agent\":\"lander\",\"child_id\":\"c1\",\"message\":\"halfway\"}\n";
    const empty_stop: FakeCompletion = .{ .content = "", .finish_reason = .stop };

    // Each of the three `resumed` fields blocks silence on a marked child turn.
    for ([_]enum { checkpoint, request, stop }{ .checkpoint, .request, .stop }) |kind| {
        var gateway = FakeGateway.init(alloc, &.{empty_stop});
        defer gateway.deinit();
        var deps = FakeAgentRuntimeDeps.init(alloc);
        defer deps.deinit();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.author = .child;
        job.prompt = @constCast(progress);
        switch (kind) {
            .checkpoint => job.resumed.checkpoint = .{
                .turn_id = job.turn_id,
                .user = .{ .text = job.prompt, .author = .child },
                .assistant_source = @constCast(""),
                .execution = .{},
                .cause = .network_interrupted,
                .action = .retrying_request,
                .authority = .{ .provider = .gateway, .model = job.model },
                .requested_fast_mode = false,
                .fast_mode = false,
                .max_provider_attempts = 3,
                .consumed_provider_attempts = 0,
            },
            .request => job.resumed.request = .{},
            .stop => job.resumed.stop = .yielded,
        }
        try runFakePrompt(&gateway, &deps, fixture.config(), job);
        try std.testing.expectEqualStrings("Done.", deps.finish_assistant_text.?);
    }

    // One tool step followed by an empty stop keeps Done.
    {
        const calls = [_]ToolCall{toolCall("call_1", "read_file", "{\"path\":\"a.txt\"}")};
        const plans = [_]FakeExecPlan{.{ .result = .{ .model_output = "ok" } }};
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, empty_stop });
        defer gateway.deinit();
        var deps = FakeAgentRuntimeDeps.init(alloc);
        defer deps.deinit();
        deps.exec_plans = &plans;
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.author = .child;
        job.prompt = @constCast(progress);
        try runFakePrompt(&gateway, &deps, fixture.config(), job);
        try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
        try std.testing.expectEqualStrings("Done.", deps.finish_assistant_text.?);
    }

    // An empty_other nudge followed by an empty stop keeps Done.
    {
        var gateway = FakeGateway.init(alloc, &.{ .{ .content = "", .finish_reason = .other }, empty_stop });
        defer gateway.deinit();
        var deps = FakeAgentRuntimeDeps.init(alloc);
        defer deps.deinit();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.author = .child;
        job.prompt = @constCast(progress);
        try runFakePrompt(&gateway, &deps, fixture.config(), job);
        try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
        try expectBodyContains(&gateway, 1, empty_reply_nudge_text);
        try std.testing.expectEqualStrings("Done.", deps.finish_assistant_text.?);
    }

    // A malformed tool call recovery followed by an empty stop keeps Done.
    {
        const bad_calls = [_]ToolCall{.{
            .id = "call_bad",
            .name = "read_file",
            .arguments_json = "{}",
            .argument_integrity = .malformed_json,
        }};
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &bad_calls }, empty_stop });
        defer gateway.deinit();
        var deps = FakeAgentRuntimeDeps.init(alloc);
        defer deps.deinit();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.author = .child;
        job.prompt = @constCast(progress);
        try runFakePrompt(&gateway, &deps, fixture.config(), job);
        try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
        try std.testing.expectEqualStrings("Done.", deps.finish_assistant_text.?);
    }

    // Early text then a marked join then an empty stop keeps Done.
    {
        const scout_join = [_]FakeAgentRuntimeDeps.SteeringBatch{.{
            .take_at = 2,
            .messages = &.{.{ .text = progressFrame("scout"), .author = .child }},
        }};
        var gateway = FakeGateway.init(alloc, &.{
            .{ .chunks = &.{"EARLY"}, .content = "EARLY", .finish_reason = .stop },
            empty_stop,
        });
        defer gateway.deinit();
        var deps = FakeAgentRuntimeDeps.init(alloc);
        defer deps.deinit();
        deps.steering_batches = &scout_join;
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.author = .child;
        job.prompt = @constCast(progress);
        try runFakePrompt(&gateway, &deps, fixture.config(), job);
        try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
        try std.testing.expectEqualStrings("Done.", deps.finish_assistant_text.?);
    }

    // Partial text cut off by a transient stream error then an empty stop keeps Done.
    {
        var gateway = FakeGateway.init(alloc, &.{
            .{ .chunks = &.{"PARTIAL"}, .stream_error_after_chunks = error.ReadFailed },
            empty_stop,
        });
        defer gateway.deinit();
        var deps = FakeAgentRuntimeDeps.init(alloc);
        defer deps.deinit();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.author = .child;
        job.prompt = @constCast(progress);
        try runFakePrompt(&gateway, &deps, fixture.config(), job);
        try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
        try std.testing.expectEqualStrings("Done.", deps.finish_assistant_text.?);
    }

    // A quiet turn drops provider_replay; an unmarked turn preserves it alongside Done.
    const replay_json = "[{\"type\":\"reasoning\",\"text\":\"PRIVATE_REPLAY\"}]";
    for ([_]struct { prompt: []const u8, quiet: bool }{
        .{ .prompt = progress, .quiet = true },
        .{ .prompt = unmarked, .quiet = false },
    }) |case| {
        var gateway = FakeGateway.init(alloc, &.{.{
            .content = "",
            .finish_reason = .stop,
            .provider_state_json = replay_json,
        }});
        defer gateway.deinit();
        var deps = FakeAgentRuntimeDeps.init(alloc);
        defer deps.deinit();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.author = .child;
        job.prompt = @constCast(case.prompt);
        try runFakePrompt(&gateway, &deps, fixture.config(), job);
        const saved = deps.history_turns.items[0].assistant;
        if (case.quiet) {
            try std.testing.expectEqualStrings("", deps.finish_assistant_text.?);
            try std.testing.expect(saved.provider_replay == null);
        } else {
            try std.testing.expectEqualStrings("Done.", deps.finish_assistant_text.?);
            try std.testing.expectEqualStrings(replay_json, saved.provider_replay.?.parts_json);
        }
    }
}

test "progress turns keep Done. when pending child work drains before stop gate closes" {
    const alloc = std.testing.allocator;
    const Probe = struct {
        fn hasPending(raw: *anyopaque) bool {
            const state: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
            const was = state.pending_child_work;
            state.pending_child_work = false;
            return was;
        }
    };
    var gateway = FakeGateway.init(alloc, &.{.{ .content = "", .finish_reason = .stop }});
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();
    hooks.workspace_root = config.workspace_root;
    var deps = hooks.deps();
    deps.agent_stream_provider = gateway.provider();
    deps.has_pending_child_work = Probe.hasPending;
    var job = fixture.job();
    job.author = .child;
    job.prompt = @constCast(progressFrame("lander"));
    var agent: @import("../agent.zig").Agent = .{};
    defer agent.deinit(alloc);
    try agent.restoreHistory(alloc, job.history);
    try runtime_orchestrator.processAgentPrompt(
        &agent,
        &deps,
        null,
        testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, config.workspace_root),
        config,
        job,
    );
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try std.testing.expectEqualStrings("Done.", hooks.finish_assistant_text.?);
    try std.testing.expect(textContains(&hooks, "Done."));
}

test "fuzz: onlyProgressMessages and isProgressMessage accept only exact marked progress turns" {
    const tail = ",\"next\":\"" ++ agent_frame.progress_next ++ "\"}\n";
    const valid_one = agent_frame.message_header ++ "{\"agent\":\"lander\",\"child_id\":\"c1\",\"message\":\"halfway\"" ++ tail;
    const valid_two = agent_frame.message_header ++ "{\"agent\":\"scout\",\"child_id\":\"c1\",\"message\":\"halfway\"" ++ tail;
    const valid_escaped_body = agent_frame.message_header ++ "{\"agent\":\"a\",\"message\":\"hi \\\\\\\"next\\\\\\\"\\nline\",\"extra\":1" ++ tail;
    const no_trailing_nl = valid_one[0 .. valid_one.len - 1];
    try std.testing.expectEqualStrings(progressFrame("lander"), valid_one);

    const Candidate = struct { text: []const u8, exact: bool };
    const candidates = [_]Candidate{
        .{ .text = valid_one, .exact = true },
        .{ .text = valid_two, .exact = true },
        .{ .text = valid_escaped_body, .exact = true },
        // Unmarked and forged `next` attempts.
        .{ .text = agent_frame.message_header ++ "{\"agent\":\"lander\",\"message\":\"halfway\"}\n", .exact = false },
        .{ .text = agent_frame.message_header ++ "{\"agent\":\"a\",\"message\":\",\\\"next\\\":\\\"" ++ agent_frame.progress_next ++ "\\\"}\"}\n", .exact = false },
        .{ .text = agent_frame.message_header ++ "{\"agent\":\"a\",\\\"next\\\":\"" ++ agent_frame.progress_next ++ "\"}\n", .exact = false },
        .{ .text = valid_one ++ "\n", .exact = false },
        .{ .text = no_trailing_nl, .exact = false },
        .{ .text = no_trailing_nl ++ " \n", .exact = false },
        .{ .text = agent_frame.message_header ++ "{\"next\":\"" ++ agent_frame.progress_next ++ "\"}\n", .exact = false },
        .{ .text = agent_frame.message_header ++ "{\"agent\":\"a\", \"next\":\"" ++ agent_frame.progress_next ++ "\"}\n", .exact = false },
        .{ .text = agent_frame.message_header ++ "{\"agent\":\"a\",\"next\":\"" ++ agent_frame.progress_next ++ "\",\"tail\":1}\n", .exact = false },
        .{ .text = agent_frame.message_header ++ "{\"agent\":\"a\",\"next\":\"" ++ agent_frame.progress_next[0 .. agent_frame.progress_next.len - 1] ++ "\"}\n", .exact = false },
        .{ .text = agent_frame.message_header ++ "{\"agent\":\"a\",\"next\":\"" ++ agent_frame.progress_next ++ " \"}\n", .exact = false },
        .{ .text = agent_frame.report_header ++ "{\"agent\":\"a\",\"next\":\"" ++ agent_frame.progress_next ++ "\"}\n", .exact = false },
        .{ .text = agent_frame.monitor_header ++ "{\"agent\":\"ci\",\"next\":\"" ++ agent_frame.progress_next ++ "\"}\n", .exact = false },
        .{ .text = agent_frame.legacy_monitor_header ++ "{\"agent\":\"ci\",\"next\":\"" ++ agent_frame.progress_next ++ "\"}\n", .exact = false },
        .{ .text = "{\"agent\":\"a\",\"next\":\"" ++ agent_frame.progress_next ++ "\"}\n", .exact = false },
        .{ .text = " " ++ valid_one, .exact = false },
        .{ .text = "hello from user", .exact = false },
        .{ .text = "", .exact = false },
    };
    for (candidates) |c| {
        try std.testing.expectEqual(c.exact, agent_frame.isProgressMessage(c.text));
    }

    var prng = std.Random.DefaultPrng.init(0x511e_7001);
    const rng = prng.random();

    var frame_buf: [agent_frame.message_header.len + 128 + tail.len + 1]u8 = undefined;
    @memcpy(frame_buf[0..agent_frame.message_header.len], agent_frame.message_header);
    for (0..256) |_| {
        const body_len = rng.uintLessThan(usize, 129);
        const tail_start = agent_frame.message_header.len + body_len;
        const frame_len = tail_start + tail.len;
        rng.bytes(frame_buf[agent_frame.message_header.len..tail_start]);
        @memcpy(frame_buf[tail_start..frame_len], tail);
        try std.testing.expect(agent_frame.isProgressMessage(frame_buf[0..frame_len]));
        switch (rng.uintLessThan(u8, 4)) {
            0 => {
                const pos = rng.uintLessThan(usize, agent_frame.message_header.len);
                const saved = frame_buf[pos];
                frame_buf[pos] ^= 1 + rng.uintLessThan(u8, 255);
                try std.testing.expect(!agent_frame.isProgressMessage(frame_buf[0..frame_len]));
                frame_buf[pos] = saved;
            },
            1 => {
                const pos = tail_start + rng.uintLessThan(usize, tail.len);
                frame_buf[pos] ^= 1 + rng.uintLessThan(u8, 255);
                try std.testing.expect(!agent_frame.isProgressMessage(frame_buf[0..frame_len]));
            },
            2 => try std.testing.expect(!agent_frame.isProgressMessage(frame_buf[0 .. frame_len - 1])),
            3 => {
                frame_buf[frame_len] = rng.int(u8);
                try std.testing.expect(!agent_frame.isProgressMessage(frame_buf[0 .. frame_len + 1]));
            },
            else => unreachable,
        }
    }

    try std.testing.expect(runtime_orchestrator.onlyProgressMessages(&.{}));

    var seen_true: usize = 0;
    var seen_false: usize = 0;
    var slice: [16]ChatMessage = undefined;
    for (0..2_500) |trial| {
        const len = rng.uintLessThan(usize, slice.len + 1);
        const force_allowed = rng.uintLessThan(u8, 4) == 0;
        var expected = true;
        for (0..len) |i| {
            var msg: ChatMessage = .{ .role = .user };
            var is_exact = false;
            if (force_allowed) {
                if (rng.boolean()) {
                    msg.role = .system;
                    msg.context_note = true;
                    msg.content = if (rng.uintLessThan(u8, 4) == 0) null else candidates[rng.uintLessThan(usize, candidates.len)].text;
                } else {
                    msg.role = .user;
                    const pick = candidates[rng.uintLessThan(usize, 3)];
                    msg.content = pick.text;
                    is_exact = pick.exact;
                }
            } else {
                const roles = [_]types.ChatRole{ .system, .user, .assistant, .tool };
                msg.role = roles[rng.uintLessThan(usize, roles.len)];
                msg.context_note = rng.boolean();
                msg.recovery_prompt = rng.boolean();
                msg.restored_steering = rng.boolean();
                if (rng.uintLessThan(u8, 8) == 0) {
                    msg.content = null;
                } else {
                    const pick = candidates[rng.uintLessThan(usize, candidates.len)];
                    msg.content = pick.text;
                    is_exact = pick.exact;
                }
            }
            slice[i] = msg;
            const elem_ok = (msg.role == .system and msg.context_note) or
                (msg.role == .user and !msg.recovery_prompt and !msg.restored_steering and msg.content != null and is_exact);
            if (!elem_ok) expected = false;
        }
        // Also ensure single-disqualifier slices are hit at random positions.
        if (force_allowed and len > 0 and (trial % 8) == 1) {
            const pos = rng.uintLessThan(usize, len);
            slice[pos] = .{ .role = .user, .content = candidates[3 + rng.uintLessThan(usize, candidates.len - 3)].text };
            expected = false;
        }
        errdefer std.debug.print("fuzz trial {d} len {d} expected {}\n", .{ trial, len, expected });
        try std.testing.expectEqual(expected, runtime_orchestrator.onlyProgressMessages(slice[0..len]));
        if (expected) seen_true += 1 else seen_false += 1;
    }
    try std.testing.expect(seen_true > 100);
    try std.testing.expect(seen_false > 100);
}

test "TurnFinalizationGuard leaves a yielded turn open and still releases its terminal leases" {
    const alloc = std.testing.allocator;
    var hook_capture = PostTurnEndFinalizationCapture{};
    var hook_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer hook_runtime.deinit();
    try hook_runtime.registerPostTurnEnd(.{
        .name = "capture",
        .ctx = &hook_capture,
        .run = PostTurnEndFinalizationCapture.run,
    });
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    const runtime_deps = deps.deps();
    var finalization = TurnFinalizationGuard.init(
        &runtime_deps,
        1,
        testLifecycleContext(hook_runtime.freeze(), alloc, "/tmp/workspace"),
    );
    defer finalization.deinit();
    try finalization.track_agent_terminal_lease("terminal-owned");

    finalization.leaveOpenForResume();
    // A finish after it, as a caller's catch might try, changes nothing.
    try finalization.finish(.failed, null, null);

    try std.testing.expectEqual(TurnFinalizationGuard.State.yielded, finalization.state);
    try std.testing.expectEqual(@as(?types.TurnPresentationOutcome, null), finalization.outcome);
    try std.testing.expectEqual(@as(usize, 1), deps.terminal_lease_cleanup_ids.items.len);
    try std.testing.expectEqualStrings("terminal-owned", deps.terminal_lease_cleanup_ids.items[0]);
    try std.testing.expectEqual(@as(usize, 0), deps.finalization_count);
    try std.testing.expectEqual(@as(usize, 0), hook_capture.calls);
}

test "TurnFinalizationGuard attempts every tracked lease without replacing accepted completion" {
    const alloc = std.testing.allocator;
    const cleanup_errors = [_]?anyerror{
        error.TestFirstCleanupFailed,
        null,
    };
    var deps = FakeAgentRuntimeDeps.init(alloc);
    deps.terminal_lease_cleanup_errors = &cleanup_errors;
    defer deps.deinit();
    const runtime_deps = deps.deps();
    var finalization = TurnFinalizationGuard.init(
        &runtime_deps,
        41,
        testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, "/tmp/workspace"),
    );
    defer finalization.deinit();

    try finalization.track_agent_terminal_lease("terminal-one");
    try finalization.track_agent_terminal_lease("terminal-two");
    finalization.remove_agent_terminal_lease("terminal-missing");
    const finished = try types.dupeFinishedPrompt(std.heap.c_allocator, .{
        .turn = .{ .assistant = .{
            .user = .{ .text = @constCast("prompt") },
            .assistant = @constCast("accepted answer"),
        } },
    });

    try finalization.finish(.completed, .completed, finished);
    try finalization.finish(.failed, null, null);
    try std.testing.expectEqual(TurnFinalizationGuard.State.emitted, finalization.state);
    try std.testing.expectEqual(@as(usize, 2), deps.terminal_lease_cleanup_ids.items.len);
    try std.testing.expectEqualStrings("terminal-one", deps.terminal_lease_cleanup_ids.items[0]);
    try std.testing.expectEqualStrings("terminal-two", deps.terminal_lease_cleanup_ids.items[1]);
    try std.testing.expectEqual(@as(usize, 1), deps.finalization_count);
    try std.testing.expectEqual(@as(usize, 1), deps.finish_event_count);
    try std.testing.expectEqual(@as(usize, 1), deps.finish_event_attempt_count);
    try std.testing.expectEqualStrings("accepted answer", deps.finish_assistant_text.?);
}

test "TurnFinalizationGuard removes explicit release without cleanup" {
    const alloc = std.testing.allocator;
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    const runtime_deps = deps.deps();
    var finalization = TurnFinalizationGuard.init(
        &runtime_deps,
        42,
        testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, "/tmp/workspace"),
    );
    defer finalization.deinit();

    try finalization.track_agent_terminal_lease("terminal-released");
    finalization.remove_agent_terminal_lease("terminal-released");
    try finalization.finish(.completed, null, null);

    try std.testing.expectEqual(@as(usize, 0), deps.terminal_lease_cleanup_ids.items.len);
    try std.testing.expectEqual(@as(usize, 1), deps.finalization_count);
}

test "TurnFinalizationGuard skips PostTurnEnd when terminal finalization fails" {
    const alloc = std.testing.allocator;
    var hook_capture = PostTurnEndFinalizationCapture{};
    var hook_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer hook_runtime.deinit();
    try hook_runtime.registerPostTurnEnd(.{
        .name = "capture",
        .ctx = &hook_capture,
        .run = PostTurnEndFinalizationCapture.run,
    });

    var deps = FakeAgentRuntimeDeps.init(alloc);
    deps.finalization_error = error.TestFinalizationFailed;
    defer deps.deinit();
    const runtime_deps = deps.deps();
    var finalization = TurnFinalizationGuard.init(
        &runtime_deps,
        7,
        testLifecycleContext(hook_runtime.freeze(), alloc, "/tmp/workspace"),
    );

    try std.testing.expectError(
        error.TestFinalizationFailed,
        finalization.finish(.failed, null, null),
    );

    try std.testing.expectEqual(TurnFinalizationGuard.State.fatal, finalization.state);
    try std.testing.expectEqual(@as(usize, 1), deps.finalization_count);
    try std.testing.expectEqual(@as(usize, 0), hook_capture.calls);
}

test "TurnFinalizationGuard runs PostTurnEnd after failed finish prompt publication" {
    const alloc = std.testing.allocator;
    var deps = FakeAgentRuntimeDeps.init(alloc);
    deps.finish_event_error = error.TestFinishEventFailed;
    defer deps.deinit();

    var hook_capture = PostTurnEndFinalizationCapture{ .deps = &deps };
    var hook_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer hook_runtime.deinit();
    try hook_runtime.registerPostTurnEnd(.{
        .name = "capture",
        .ctx = &hook_capture,
        .run = PostTurnEndFinalizationCapture.run,
    });

    const runtime_deps = deps.deps();
    var finalization = TurnFinalizationGuard.init(
        &runtime_deps,
        9,
        testLifecycleContext(hook_runtime.freeze(), alloc, "/tmp/workspace"),
    );
    const finished = try types.dupeFinishedPrompt(std.heap.c_allocator, .{
        .turn = .{ .assistant = .{
            .user = .{ .text = @constCast("prompt") },
            .assistant = @constCast("answer"),
        } },
    });

    try std.testing.expectError(
        error.TestFinishEventFailed,
        finalization.finish(.completed, .completed, finished),
    );
    try finalization.finish(.failed, null, null);

    try std.testing.expectEqual(TurnFinalizationGuard.State.emitted, finalization.state);
    try std.testing.expectEqual(@as(usize, 1), deps.finalization_count);
    try std.testing.expectEqual(@as(usize, 1), deps.finish_event_attempt_count);
    try std.testing.expectEqual(@as(usize, 1), hook_capture.calls);
    try std.testing.expectEqual(@as(usize, 1), hook_capture.finish_event_attempts[0]);
    try std.testing.expectEqual(@as(u64, 9), hook_capture.turn_ids[0]);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hook_capture.outcomes[0]);
    try std.testing.expectEqual(@as(?types.ProviderCompletionDisposition, .completed), hook_capture.dispositions[0]);
}

/// A hooks file whose one hook for `event` runs `command`.
/// The hook file that runs `command` for `event`. The command is escaped as a JSON string, so a
/// command with quotes or backslashes still makes a file the loader can read.
fn startEventHooksJson(alloc: std.mem.Allocator, event: []const u8, command: []const u8) ![]u8 {
    var escaped: std.ArrayList(u8) = .empty;
    defer escaped.deinit(alloc);
    for (command) |byte| {
        if (byte == '"' or byte == '\\') try escaped.append(alloc, '\\');
        try escaped.append(alloc, byte);
    }
    return std.mem.concat(alloc, u8, &.{ "{\"hooks\":{\"", event, "\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"", escaped.items, "\"}]}]}}" });
}

/// Reads what a test hook wrote, from under the fixture's tmp dir.
fn readHookOutput(alloc: std.mem.Allocator, fixture: *UserStopFixture, name: []const u8) ![]u8 {
    var file = try fixture.tmp.dir.openFile(io_mod.getIo(), name, .{});
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, 65536);
}

test "a SessionStart hook adds context to every request of the session" {
    const alloc = std.testing.allocator;
    var user_fixture = try UserStopFixture.init(alloc);
    defer user_fixture.deinit(alloc);
    const marker = try std.Io.Dir.path.join(alloc, &.{ user_fixture.workspace, "start.txt" });
    defer alloc.free(marker);
    const command = try std.mem.concat(alloc, u8, &.{ "echo ran >> '", marker, "'; printf '%s' 'repo uses zig'" });
    defer alloc.free(command);
    const hooks_json = try startEventHooksJson(alloc, "SessionStart", command);
    defer alloc.free(hooks_json);
    var runtime = try user_fixture.startRuntime(alloc, hooks_json);
    defer runtime.deinit();
    var gateway = FakeGateway.init(alloc, &.{ .{ .content = "first" }, .{ .content = "second" } });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    var lifecycle = testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, user_fixture.workspace);
    lifecycle.user_hooks = &runtime;
    lifecycle.scope.session_id = "session-1";

    try runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), fixture.job(), lifecycle);
    try runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), fixture.job(), lifecycle);

    try expectBodyContains(&gateway, 0, "repo uses zig");
    try expectBodyContains(&gateway, 1, "repo uses zig");
    const written = try readHookOutput(alloc, &user_fixture, "workspace/start.txt");
    defer alloc.free(written);
    try std.testing.expectEqualStrings("ran\n", written);
}

test "start hook session_context stays unmarked and keeps two cache breakpoints" {
    const alloc = std.testing.allocator;
    const event_cases = [_]struct {
        event: []const u8,
        subagent: bool,
        context: []const u8,
        command: []const u8,
    }{
        .{
            .event = "SessionStart",
            .subagent = false,
            .context = "session hook context",
            .command = "printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"SessionStart\",\"additionalContext\":\"session hook context\"}}'",
        },
        .{
            .event = "SubagentStart",
            .subagent = true,
            .context = "subagent hook context",
            .command = "printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"SubagentStart\",\"additionalContext\":\"subagent hook context\"}}'",
        },
    };
    const provider_cases = [_]struct {
        model: []const u8,
        provider: []const u8,
        marker: []const u8,
    }{
        .{ .model = "anthropic/claude-sonnet-4.6", .provider = "anthropic", .marker = "cacheControl" },
        .{ .model = "openai/gpt-5.6-luna", .provider = "openai", .marker = "promptCacheBreakpoint" },
        .{ .model = "amazon/nova-pro", .provider = "bedrock", .marker = "cachePoint" },
    };

    for (event_cases) |event_case| {
        var user_fixture = try UserStopFixture.init(alloc);
        defer user_fixture.deinit(alloc);
        const hooks_json = try startEventHooksJson(alloc, event_case.event, event_case.command);
        defer alloc.free(hooks_json);
        var runtime = try user_fixture.startRuntime(alloc, hooks_json);
        defer runtime.deinit();

        for (provider_cases) |provider_case| {
            var gateway = FakeGateway.init(alloc, &.{.{ .content = "ok" }});
            defer gateway.deinit();
            var deps = FakeAgentRuntimeDeps.init(alloc);
            defer deps.deinit();
            deps.static_context_text = "static project context";
            var fixture = PromptFixture{};
            var config = fixture.config();
            config.provider_capabilities.gateway_prompt_caching = true;
            if (event_case.subagent) config.origin = .subagent;
            var job = fixture.job();
            job.model = @constCast(provider_case.model);
            var lifecycle = testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, user_fixture.workspace);
            lifecycle.user_hooks = &runtime;
            lifecycle.scope.session_id = event_case.event;
            if (event_case.subagent) lifecycle.scope.kind = .subagent;

            try runFakePromptWithLifecycle(&gateway, &deps, config, job, lifecycle);
            const body = gateway.request_bodies.items[0];
            var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
            defer parsed.deinit();
            const caching = parsed.value.object.get("providerOptions").?.object.get("gateway").?.object.get("caching").?.string;
            try std.testing.expectEqualStrings("auto", caching);

            var marker_count: usize = 0;
            var saw_session_context = false;
            var session_context_marked = false;
            for (parsed.value.object.get("prompt").?.array.items) |entry| {
                const entry_options = entry.object.get("providerOptions");
                if (entry_options) |opts| {
                    try std.testing.expectEqual(@as(usize, 1), opts.object.count());
                    const provider_opts = opts.object.get(provider_case.provider).?.object;
                    try std.testing.expect(provider_opts.get(provider_case.marker) != null);
                    marker_count += 1;
                }
                const content = entry.object.get("content") orelse continue;
                if (content == .string and std.mem.find(u8, content.string, event_case.context) != null) {
                    try std.testing.expectEqualStrings("system", entry.object.get("role").?.string);
                    saw_session_context = true;
                    session_context_marked = entry_options != null;
                }
            }
            try std.testing.expectEqual(@as(usize, 2), marker_count);
            try std.testing.expectEqual(
                @as(usize, 2),
                countNeedle(body, "cacheControl") + countNeedle(body, "promptCacheBreakpoint") + countNeedle(body, "cachePoint"),
            );
            try std.testing.expect(saw_session_context);
            try std.testing.expect(!session_context_marked);
        }
    }
}

test "empty session_context is skipped without adding a system message or cache breakpoint" {
    const alloc = std.testing.allocator;
    var user_fixture = try UserStopFixture.init(alloc);
    defer user_fixture.deinit(alloc);
    var runtime = try user_fixture.startRuntime(alloc, "{}");
    defer runtime.deinit();
    _ = try runtime.beginSession(.{
        .session_id = "empty-session",
        .surface = .ask,
        .cwd = user_fixture.workspace,
        .permission_mode = "ask",
        .trust_required = true,
    });
    try runtime.setSessionContext("empty-session", "");

    var gateway = FakeGateway.init(alloc, &.{.{ .content = "ok" }});
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    deps.static_context_text = "static project context";
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.provider_capabilities.gateway_prompt_caching = true;
    var lifecycle = testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, user_fixture.workspace);
    lifecycle.user_hooks = &runtime;
    lifecycle.scope.session_id = "empty-session";

    try runFakePromptWithLifecycle(&gateway, &deps, config, fixture.job(), lifecycle);
    const body = gateway.request_bodies.items[0];
    try std.testing.expectEqual(@as(usize, 2), countNeedle(body, "cacheControl"));
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    for (parsed.value.object.get("prompt").?.array.items) |entry| {
        if (!std.mem.eql(u8, entry.object.get("role").?.string, "system")) continue;
        try std.testing.expect(entry.object.get("content").?.string.len > 0);
    }
}

test "processQueuedPrompt places subagent_context unmarked before SessionStart context" {
    const alloc = std.testing.allocator;
    var user_fixture = try UserStopFixture.init(alloc);
    defer user_fixture.deinit(alloc);
    const hooks_json = try startEventHooksJson(alloc, "SessionStart", "printf '%s' 'session hook note'");
    defer alloc.free(hooks_json);
    var runtime = try user_fixture.startRuntime(alloc, hooks_json);
    defer runtime.deinit();
    var gateway = FakeGateway.init(alloc, &.{.{ .content = "ok" }});
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    deps.static_context_text = "static project context";
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.subagent_context = "<subagent_role>\nworker\n</subagent_role>";
    var job = fixture.job();
    job.model = @constCast("anthropic/claude-sonnet-4.6");
    var lifecycle = testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, user_fixture.workspace);
    lifecycle.user_hooks = &runtime;
    lifecycle.scope.session_id = "session-subagent-order";

    try runFakePromptWithLifecycle(&gateway, &deps, config, job, lifecycle);
    try expectBodyContainsInOrder(&gateway, 0, &.{
        "static project context",
        "<subagent_role>",
        "session hook note",
    });
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, gateway.request_bodies.items[0], .{});
    defer parsed.deinit();
    var saw_subagent = false;
    for (parsed.value.object.get("prompt").?.array.items) |entry| {
        if (!std.mem.eql(u8, entry.object.get("role").?.string, "system")) continue;
        if (std.mem.eql(u8, entry.object.get("content").?.string, config.subagent_context)) {
            try std.testing.expect(entry.object.get("providerOptions") == null);
            saw_subagent = true;
        }
    }
    try std.testing.expect(saw_subagent);
}

test "SessionStart reports resume for a session that has history" {
    const alloc = std.testing.allocator;
    var user_fixture = try UserStopFixture.init(alloc);
    defer user_fixture.deinit(alloc);
    const copy = try std.Io.Dir.path.join(alloc, &.{ user_fixture.workspace, "start-input.json" });
    defer alloc.free(copy);
    const command = try std.mem.concat(alloc, u8, &.{ "cat > '", copy, "'" });
    defer alloc.free(command);
    const hooks_json = try startEventHooksJson(alloc, "SessionStart", command);
    defer alloc.free(hooks_json);
    var runtime = try user_fixture.startRuntime(alloc, hooks_json);
    defer runtime.deinit();
    var gateway = FakeGateway.init(alloc, &.{ .{ .content = "first" }, .{ .content = "second" } });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    var lifecycle = testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, user_fixture.workspace);
    lifecycle.user_hooks = &runtime;

    // The first turn of session-1 saves one history turn. Session-2 then starts with that history.
    lifecycle.scope.session_id = "session-1";
    try runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), fixture.job(), lifecycle);
    try std.testing.expectEqual(@as(usize, 1), deps.history_turns.items.len);
    var history = [_]types.HistoryTurn{deps.history_turns.items[0]};
    var job = fixture.job();
    job.history = &history;
    lifecycle.scope.session_id = "session-2";
    try runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), job, lifecycle);

    const input = try readHookOutput(alloc, &user_fixture, "workspace/start-input.json");
    defer alloc.free(input);
    try std.testing.expect(std.mem.find(u8, input, "\"source\":\"resume\"") != null);
}

test "a SubagentStart hook runs for a subagent turn" {
    const alloc = std.testing.allocator;
    var user_fixture = try UserStopFixture.init(alloc);
    defer user_fixture.deinit(alloc);
    const marker = try std.Io.Dir.path.join(alloc, &.{ user_fixture.workspace, "subagent-start.txt" });
    defer alloc.free(marker);
    const command = try std.mem.concat(alloc, u8, &.{ "echo ran >> '", marker, "'" });
    defer alloc.free(command);
    const hooks_json = try startEventHooksJson(alloc, "SubagentStart", command);
    defer alloc.free(hooks_json);
    var runtime = try user_fixture.startRuntime(alloc, hooks_json);
    defer runtime.deinit();
    var gateway = FakeGateway.init(alloc, &.{.{ .content = "answer" }});
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.origin = .subagent;
    var lifecycle = testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, user_fixture.workspace);
    lifecycle.user_hooks = &runtime;
    lifecycle.scope.kind = .subagent;
    lifecycle.scope.session_id = "child-1";

    try runFakePromptWithLifecycle(&gateway, &deps, config, fixture.job(), lifecycle);

    const written = try readHookOutput(alloc, &user_fixture, "workspace/subagent-start.txt");
    defer alloc.free(written);
    try std.testing.expectEqualStrings("ran\n", written);
}

/// The hook output is exactly one line: the hook's input, then the newline its `echo` adds.
fn expectSingleLine(text: []const u8) !void {
    try std.testing.expect(text.len > 0 and text[text.len - 1] == '\n');
    try std.testing.expect(std.mem.find(u8, text[0 .. text.len - 1], "\n") == null);
}

test "model request hooks run around each model request" {
    const alloc = std.testing.allocator;
    var user_fixture = try UserStopFixture.init(alloc);
    defer user_fixture.deinit(alloc);
    const pre_path = try std.Io.Dir.path.join(alloc, &.{ user_fixture.workspace, "pre_model.txt" });
    defer alloc.free(pre_path);
    const post_path = try std.Io.Dir.path.join(alloc, &.{ user_fixture.workspace, "post_model.txt" });
    defer alloc.free(post_path);
    const pre_command = try std.mem.concat(alloc, u8, &.{ "cat >> '", pre_path, "'; echo >> '", pre_path, "'" });
    defer alloc.free(pre_command);
    const post_command = try std.mem.concat(alloc, u8, &.{ "cat >> '", post_path, "'; echo >> '", post_path, "'" });
    defer alloc.free(post_command);
    const hooks_json = try std.mem.concat(alloc, u8, &.{
        "{\"hooks\":{\"PreModelRequest\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"",
        pre_command,
        "\"}]}],\"PostModelRequest\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"",
        post_command,
        "\"}]}]}}",
    });
    defer alloc.free(hooks_json);
    var runtime = try user_fixture.startRuntime(alloc, hooks_json);
    defer runtime.deinit();
    var gateway = FakeGateway.init(alloc, &.{.{ .content = "answer" }});
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    var lifecycle = testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, user_fixture.workspace);
    lifecycle.user_hooks = &runtime;

    try runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), fixture.job(), lifecycle);

    const pre = try readHookOutput(alloc, &user_fixture, "workspace/pre_model.txt");
    defer alloc.free(pre);
    try expectSingleLine(pre);
    try std.testing.expect(std.mem.find(u8, pre, "claude-opus-4.6") != null);
    try std.testing.expect(std.mem.find(u8, pre, "\"message_count\":") != null);
    const post = try readHookOutput(alloc, &user_fixture, "workspace/post_model.txt");
    defer alloc.free(post);
    try expectSingleLine(post);
    try std.testing.expect(std.mem.find(u8, post, "\"outcome\":\"completed\"") != null);
}

test "a PostModelRequest hook sees a failed model request" {
    const alloc = std.testing.allocator;
    var user_fixture = try UserStopFixture.init(alloc);
    defer user_fixture.deinit(alloc);
    const post_path = try std.Io.Dir.path.join(alloc, &.{ user_fixture.workspace, "post_model.txt" });
    defer alloc.free(post_path);
    const post_command = try std.mem.concat(alloc, u8, &.{ "cat >> '", post_path, "'; echo >> '", post_path, "'" });
    defer alloc.free(post_command);
    const hooks_json = try startEventHooksJson(alloc, "PostModelRequest", post_command);
    defer alloc.free(hooks_json);
    var runtime = try user_fixture.startRuntime(alloc, hooks_json);
    defer runtime.deinit();
    var gateway = FakeGateway.init(alloc, &.{.{ .status = .bad_request, .err_body = "bad" }});
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    var lifecycle = testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, user_fixture.workspace);
    lifecycle.user_hooks = &runtime;

    try runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), fixture.job(), lifecycle);

    const post = try readHookOutput(alloc, &user_fixture, "workspace/post_model.txt");
    defer alloc.free(post);
    try std.testing.expect(std.mem.find(u8, post, "\"outcome\":\"") != null);
    try std.testing.expect(std.mem.find(u8, post, "\"outcome\":\"completed\"") == null);
}

/// Runs a prompt with user hooks on its own thread, so a test can look at the
/// turn while a close holds it.
const ClosingHookedPrompt = struct {
    gateway: *FakeGateway,
    deps: *FakeAgentRuntimeDeps,
    lifecycle: runtime_lifecycle.LifecycleContext,
    fixture: PromptFixture = .{},
    done: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,

    fn run(self: *ClosingHookedPrompt) void {
        var job = self.fixture.job();
        // Signs in with fx login, whose refused token a refresh replaces.
        job.credential_source = .fx_login;
        runFakePromptWithLifecycle(self.gateway, self.deps, self.fixture.config(), job, self.lifecycle) catch |err| {
            self.failure = err;
        };
        self.done.store(true, .seq_cst);
    }

    fn waitHeldOrDone(self: *ClosingHookedPrompt) void {
        while (RequestRecovery.heldTurnsForTest() == 0 and !self.done.load(.seq_cst)) {
            // A yield that fails only spins this loop once more.
            std.Thread.yield() catch {};
        }
    }
};

test "a closed window runs no PreModelRequest hook for the request a refreshed sign-in sends again" {
    defer RequestRecovery.resetClosingForTest();
    const alloc = std.testing.allocator;
    var user_fixture = try UserStopFixture.init(alloc);
    defer user_fixture.deinit(alloc);
    const pre_path = try std.Io.Dir.path.join(alloc, &.{ user_fixture.workspace, "pre_model.txt" });
    defer alloc.free(pre_path);
    const pre_command = try std.mem.concat(alloc, u8, &.{ "echo ran >> '", pre_path, "'" });
    defer alloc.free(pre_command);
    const hooks_json = try startEventHooksJson(alloc, "PreModelRequest", pre_command);
    defer alloc.free(hooks_json);
    var runtime = try user_fixture.startRuntime(alloc, hooks_json);
    defer runtime.deinit();
    const completions = [_]FakeCompletion{
        .{ .status = .unauthorized, .err_body = "{\"error\":{\"message\":\"expired\"}}" },
        .{ .content = "MUST_NOT_RUN" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    // The window closes while the first request is on the wire, before the
    // gateway refuses its login.
    test_support.CloseOnFirstRequest.requests = 0;
    gateway.observe_request = test_support.CloseOnFirstRequest.observe;
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    deps.enable_session_log = true;
    deps.enable_recovery_record = true;
    // Another fx process stored a new token, so the request is sent again
    // with it.
    deps.credential_refresh_tokens = &.{ "read-before-401", "stored-by-other-fx", "must-not-use" };
    var lifecycle = testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, user_fixture.workspace);
    lifecycle.user_hooks = &runtime;
    var prompt = ClosingHookedPrompt{ .gateway = &gateway, .deps = &deps, .lifecycle = lifecycle };
    const thread = try std.Thread.spawn(.{}, ClosingHookedPrompt.run, .{&prompt});
    prompt.waitHeldOrDone();
    const requests = gateway.request_bodies.items.len;
    const ran = try readHookOutput(alloc, &user_fixture, "workspace/pre_model.txt");
    defer alloc.free(ran);
    RequestRecovery.resetClosingForTest();
    thread.join();

    // NoStepAfterClose: the hook ran for the first request only, before the
    // close, and the second send never reached the provider.
    try std.testing.expectEqualStrings("ran\n", ran);
    try std.testing.expectEqual(@as(usize, 1), requests);
    try std.testing.expectEqual(@as(?anyerror, null), prompt.failure);
}

test "eb03: full turn carries job.input_id to UserTurn.input_id and steering boundary input_id to PersistedSteering.input_id" {
    const alloc = std.testing.allocator;
    const HookState = struct {
        next_id: u64 = 10,
        fn recordAccepted(raw: *anyopaque, _: []const u8, _: []const types.ImageAttachment) ?u64 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const id = self.next_id;
            self.next_id += 1;
            return id;
        }
        fn recordWithdrawn(_: *anyopaque, _: u64) void {}
    };

    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    var hook_state = HookState{};
    worker.accepted_input_hooks = .{
        .ctx = &hook_state,
        .record_accepted = HookState.recordAccepted,
        .record_withdrawn = HookState.recordWithdrawn,
    };

    try worker.admitInteractivePrompt(alloc, try ownedWorkerPrompt(alloc, "user prompt"));
    const work = (try worker.tryTakeNextWork(alloc)) orelse return error.TestExpectedQueuedWork;
    defer worker_runtime.freeWorkItem(alloc, work);

    var gateway = FakeGateway.init(alloc, &.{ .{ .content = "First answer" }, .{ .content = "Updated answer" } });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    deps.steering_worker = &worker;
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.cancel_flag = &worker.worker_cancel_requested;
    var job = work.prompt;
    job.grants = &.{};
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = SteerDuringStop{ .alloc = alloc, .worker = &worker };
    try lifecycle_runtime.registerStop(.{ .name = "steer-during-stop", .ctx = &handler, .run = SteerDuringStop.run });

    try runFakePromptWithLifecycle(
        &gateway,
        &deps,
        config,
        job,
        testLifecycleContext(lifecycle_runtime.freeze(), alloc, fixture.workspace_root),
    );
    worker.finishProcessing();

    try std.testing.expectEqual(@as(usize, 1), deps.history_turns.items.len);
    try std.testing.expectEqual(@as(?u64, 10), deps.history_turns.items[0].assistant.user.input_id);
    try std.testing.expectEqual(@as(usize, 1), deps.history_turns.items[0].assistant.execution.steering.len);
    try std.testing.expectEqual(@as(?u64, 11), deps.history_turns.items[0].assistant.execution.steering[0].input_id);
}

test "TurnFinalizationGuard fills kept_failure only for a failed finish with a finished prompt and no disposition" {
    const alloc = std.testing.allocator;
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    const runtime_deps = deps.deps();
    const Case = struct {
        outcome: types.TurnPresentationOutcome,
        disposition: ?types.ProviderCompletionDisposition,
        finished: bool,
        expected: ?types.ProviderCompletionDisposition,
    };
    const cases = [_]Case{
        // The rule: failed, no disposition, a finished prompt.
        .{ .outcome = .failed, .disposition = null, .finished = true, .expected = .kept_failure },
        // A turn fx did not save has no finished prompt.
        .{ .outcome = .failed, .disposition = null, .finished = false, .expected = null },
        // An explicit disposition always wins.
        .{ .outcome = .failed, .disposition = .step_limited, .finished = true, .expected = .step_limited },
        .{ .outcome = .failed, .disposition = .length_limited, .finished = true, .expected = .length_limited },
        .{ .outcome = .failed, .disposition = .length_limited, .finished = false, .expected = .length_limited },
        .{ .outcome = .failed, .disposition = .kept_failure, .finished = false, .expected = .kept_failure },
        // No other outcome is a failure.
        .{ .outcome = .completed, .disposition = null, .finished = true, .expected = null },
        .{ .outcome = .completed, .disposition = .completed, .finished = true, .expected = .completed },
        .{ .outcome = .interrupted, .disposition = null, .finished = true, .expected = null },
        .{ .outcome = .paused, .disposition = null, .finished = true, .expected = null },
        .{ .outcome = .paused, .disposition = null, .finished = false, .expected = null },
    };

    for (cases, 0..) |case, index| {
        var hook_capture = PostTurnEndFinalizationCapture{};
        var hook_runtime = lifecycle_hooks.Runtime.init(alloc);
        defer hook_runtime.deinit();
        try hook_runtime.registerPostTurnEnd(.{
            .name = "capture",
            .ctx = &hook_capture,
            .run = PostTurnEndFinalizationCapture.run,
        });
        var finalization = TurnFinalizationGuard.init(
            &runtime_deps,
            @intCast(index + 1),
            testLifecycleContext(hook_runtime.freeze(), alloc, "/tmp/workspace"),
        );
        defer finalization.deinit();
        const finished: ?types.FinishedPrompt = if (case.finished) try types.dupeFinishedPrompt(std.heap.c_allocator, .{
            .turn = .{ .assistant = .{
                .user = .{ .text = @constCast("prompt") },
                .assistant = @constCast("notice"),
            } },
        }) else null;
        try finalization.finish(case.outcome, case.disposition, finished);

        // The host hears it, and so does the PostTurnEnd hook.
        try std.testing.expectEqual(case.expected, deps.finalized_disposition);
        try std.testing.expectEqual(@as(usize, 1), hook_capture.calls);
        try std.testing.expectEqual(case.expected, hook_capture.dispositions[0]);
        try std.testing.expectEqual(case.outcome, hook_capture.outcomes[0]);
    }
}

test "child-only joined steering preserves completed replies and marks synthetic empty finishes" {
    const alloc = std.testing.allocator;
    const report = agent_frame.message_header ++ "{\"agent\":\"worker\",\"message\":\"done\"}\n";
    const SteeringBatch = FakeAgentRuntimeDeps.SteeringBatch;
    const Case = struct {
        completions: []const FakeCompletion,
        batches: []const SteeringBatch = &.{},
        expected_presentation: ?[]const u8,
        expected_assistant: []const u8,
        expected_synthetic: types.SyntheticEmpty,
    };
    const cases = [_]Case{
        // Single child-only join keeps the earlier completed reply separated by a blank line.
        .{
            .completions = &.{ .{ .content = "First answer." }, .{ .content = "Addendum." } },
            .batches = &.{.{ .take_at = 2, .messages = &.{.{ .text = report, .author = .child }} }},
            .expected_presentation = "First answer.\n\nAddendum.",
            .expected_assistant = "Addendum.",
            .expected_synthetic = .none,
        },
        // Two child-only joins preserve all three replies in order.
        .{
            .completions = &.{ .{ .content = "One." }, .{ .content = "Two." }, .{ .content = "Three." } },
            .batches = &.{
                .{ .take_at = 2, .messages = &.{.{ .text = report, .author = .child }} },
                .{ .take_at = 4, .messages = &.{.{ .text = report, .author = .child }} },
            },
            .expected_presentation = "One.\n\nTwo.\n\nThree.",
            .expected_assistant = "Three.",
            .expected_synthetic = .none,
        },
        // User steering redirects without retaining the earlier reply.
        .{
            .completions = &.{ .{ .content = "Draft." }, .{ .content = "Redirected." } },
            .batches = &.{.{ .take_at = 2, .messages = &.{.{ .text = "change course", .author = .user }} }},
            .expected_presentation = null,
            .expected_assistant = "Redirected.",
            .expected_synthetic = .none,
        },
        // Mixed child and user steering is treated as non-child so the user still redirects.
        .{
            .completions = &.{ .{ .content = "Draft." }, .{ .content = "Redirected." } },
            .batches = &.{.{ .take_at = 2, .messages = &.{
                .{ .text = report, .author = .child },
                .{ .text = "change course", .author = .user },
            } }},
            .expected_presentation = null,
            .expected_assistant = "Redirected.",
            .expected_synthetic = .none,
        },
        // Child-only join followed by an empty stop omits synthetic "Done." from presentation.
        .{
            .completions = &.{ .{ .content = "Main answer." }, .{ .content = "", .finish_reason = .stop } },
            .batches = &.{.{ .take_at = 2, .messages = &.{.{ .text = report, .author = .child }} }},
            .expected_presentation = "Main answer.",
            .expected_assistant = "Done.",
            .expected_synthetic = .history_only,
        },
        // Empty-only stop sets synthetic_empty to .all while keeping "Done." in history.
        .{
            .completions = &.{.{ .content = "", .finish_reason = .stop }},
            .expected_presentation = null,
            .expected_assistant = "Done.",
            .expected_synthetic = .all,
        },
        // A literal model-written "Done." is preserved as a real reply.
        .{
            .completions = &.{ .{ .content = "Main answer." }, .{ .content = "Done." } },
            .batches = &.{.{ .take_at = 2, .messages = &.{.{ .text = report, .author = .child }} }},
            .expected_presentation = "Main answer.\n\nDone.",
            .expected_assistant = "Done.",
            .expected_synthetic = .none,
        },
        // Segments that normalize to whitespace are not retained across joins.
        .{
            .completions = &.{ .{ .content = "` `" }, .{ .content = "", .finish_reason = .stop } },
            .batches = &.{.{ .take_at = 2, .messages = &.{.{ .text = report, .author = .child }} }},
            .expected_presentation = null,
            .expected_assistant = "Done.",
            .expected_synthetic = .all,
        },
        .{
            .completions = &.{ .{ .content = "` `" }, .{ .content = "AFTER" } },
            .batches = &.{.{ .take_at = 2, .messages = &.{.{ .text = report, .author = .child }} }},
            .expected_presentation = null,
            .expected_assistant = "AFTER",
            .expected_synthetic = .none,
        },
        .{
            .completions = &.{ .{ .content = "KEEP" }, .{ .content = "I'm fx\n` `" } },
            .batches = &.{.{ .take_at = 2, .messages = &.{.{ .text = report, .author = .child }} }},
            .expected_presentation = "KEEP",
            .expected_assistant = "I'm fx\n` `",
            .expected_synthetic = .none,
        },
    };

    for (cases) |case| {
        var gateway = FakeGateway.init(alloc, case.completions);
        defer gateway.deinit();
        var deps = FakeAgentRuntimeDeps.init(alloc);
        defer deps.deinit();
        deps.steering_batches = case.batches;
        var fixture = PromptFixture{};

        try runFakePrompt(&gateway, &deps, fixture.config(), fixture.job());

        if (case.expected_presentation) |expected| {
            try std.testing.expectEqualStrings(expected, deps.finish_presentation_text.?);
        } else {
            try std.testing.expect(deps.finish_presentation_text == null);
        }
        try std.testing.expectEqualStrings(case.expected_assistant, deps.finish_assistant_text.?);
        try std.testing.expectEqual(case.expected_synthetic, deps.finish_synthetic_empty.?);
    }

    // Stop hook `.continue_once` followed by a child-only join keeps T1\nT2\n\nT3 ordering.
    {
        var gateway = FakeGateway.init(alloc, &.{
            .{ .chunks = &.{"T1"}, .content = "T1" },
            .{ .content = "T2" },
            .{ .content = "T3" },
        });
        defer gateway.deinit();
        var deps = FakeAgentRuntimeDeps.init(alloc);
        defer deps.deinit();
        deps.steering_batches = &.{
            .{ .take_at = 4, .messages = &.{.{ .text = report, .author = .child }} },
        };
        var fixture = PromptFixture{};
        var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
        defer lifecycle_runtime.deinit();
        var handler = StopTestHandler{
            .alloc = alloc,
            .action = .{ .continue_once = "verify" },
        };
        defer handler.deinit();
        const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

        try runFakePromptWithLifecycle(
            &gateway,
            &deps,
            fixture.config(),
            fixture.job(),
            testLifecycleContext(view, alloc, fixture.workspace_root),
        );

        try std.testing.expectEqualStrings("T1\nT2\n\nT3", deps.finish_presentation_text.?);
        try std.testing.expectEqualStrings("T3", deps.finish_assistant_text.?);
        try std.testing.expectEqual(types.SyntheticEmpty.none, deps.finish_synthetic_empty.?);
    }

    // Stop hook `.allow` on an empty stop marks synthetic_empty as .all.
    {
        var gateway = FakeGateway.init(alloc, &.{
            .{ .content = "", .finish_reason = .stop },
        });
        defer gateway.deinit();
        var deps = FakeAgentRuntimeDeps.init(alloc);
        defer deps.deinit();
        var fixture = PromptFixture{};
        var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
        defer lifecycle_runtime.deinit();
        var handler = StopTestHandler{
            .alloc = alloc,
            .action = .allow,
        };
        defer handler.deinit();
        const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

        try runFakePromptWithLifecycle(
            &gateway,
            &deps,
            fixture.config(),
            fixture.job(),
            testLifecycleContext(view, alloc, fixture.workspace_root),
        );

        try std.testing.expectEqualStrings("Done.", deps.finish_presentation_text.?);
        try std.testing.expectEqualStrings("", deps.finish_assistant_text.?);
        try std.testing.expectEqual(types.SyntheticEmpty.all, deps.finish_synthetic_empty.?);
    }
}
