//! Reports what fx's sources know about a task to its task snapshot board
//! (`src/core/task_snapshot/task_snapshot.zig`): the worker's tool calls from
//! its observations, the commands fx runs, the subagents, and the latest
//! request. Every text is cut where it keeps no part of a secret and masked
//! before the board keeps it, and no model reply, reasoning, or transcript
//! reaches the board. The host stamps each call and holds the board's
//! conversation; live steering's hosts will call it.

const std = @import("std");
const task_snapshot = @import("../../task_snapshot/task_snapshot.zig");
const observation = @import("observation.zig");
const managed_execution = @import("../../execution/managed_execution.zig");
const child_state = @import("../../subagent/child_state.zig");
const text_utils = @import("../../shared/text_utils.zig");
const types = @import("../../shared/types.zig");

const Board = task_snapshot.Board;
const Result = task_snapshot.Result;

/// Tools whose work goes on after the call returns. A shell call can return
/// while its test still runs, so the call's own success is no result: these
/// facts come from the commands and the subagents themselves.
const outliving_tools = [_][]const u8{ "shell", "monitor", "subagent", "terminal", "run_command" };

/// A masked text can be longer than its source, since a marker can replace
/// a shorter secret; the board cuts it to its cap.
const masked_growth = 2;

/// Follows one worker's observations. Only the tool calls of the newest
/// agent model request are proposals; a review or title request's are not.
pub const Feed = struct {
    agent_model: ?usize = null,

    /// A report stamped `at` for each tool call `event` starts, ends, or
    /// proposes, and the turn's end. Other events report nothing.
    pub fn observe(self: *Feed, board: *Board, at: u64, event: observation.Event) void {
        switch (event) {
            .model_start => |start| if (start.purpose == .agent) {
                self.agent_model = start.id;
            },
            .model_end => |end| {
                if (self.agent_model != end.id) return;
                const completion = end.completion orelse return;
                for (completion.tool_calls) |call| recordTool(board, at, call, .proposed, "");
            },
            .tool_start => |start| recordTool(board, at, start.call, .running, ""),
            .tool_end => |end| recordTool(board, at, end.call, toolResult(end.status), end.output orelse ""),
            .turn_end => _ = board.endTurn(board.view.conversation, at),
            else => {},
        }
    }
};

pub const Command = struct {
    id: []const u8,
    command: []const u8,
    state: managed_execution.SnapshotState,
    /// The newest output, or empty to keep what the board holds.
    output: []const u8 = "",
    /// Whether the start of the command's output is already gone.
    output_cut: bool = false,
};

pub fn recordCommand(board: *Board, at: u64, command: Command) void {
    const verdict = commandResult(command.state);
    var text_buffer: [task_snapshot.max_text_bytes * masked_growth]u8 = undefined;
    var output_buffer: [task_snapshot.max_output_bytes * masked_growth]u8 = undefined;
    const text = maskedHead(&text_buffer, command.command, task_snapshot.max_text_bytes);
    const output = maskedTail(&output_buffer, command.output, task_snapshot.max_output_bytes);
    _ = board.record(.{
        .conversation = board.view.conversation,
        .at = at,
        .kind = .command,
        .source = .agent,
        .key = command.id,
        .result = verdict.result,
        .exit_code = verdict.exit_code,
        .text = text.text,
        .text_cut = text.cut,
        .output = output.text,
        .output_cut = output.cut or command.output_cut,
        .output_complete = command.state != .running,
    });
}

pub const Subagent = struct {
    id: []const u8,
    /// Its name and task.
    task: []const u8,
    phase: child_state.Phase,
    last_outcome: ?child_state.Outcome,
    /// The end of its newest report, or empty to keep what the board holds.
    report: []const u8 = "",
};

/// A subagent that has not run yet reports nothing.
pub fn recordSubagent(board: *Board, at: u64, subagent: Subagent) void {
    const result = subagentResult(subagent.phase, subagent.last_outcome) orelse return;
    var text_buffer: [task_snapshot.max_text_bytes * masked_growth]u8 = undefined;
    var output_buffer: [task_snapshot.max_output_bytes * masked_growth]u8 = undefined;
    const text = maskedHead(&text_buffer, subagent.task, task_snapshot.max_text_bytes);
    const report = maskedTail(&output_buffer, subagent.report, task_snapshot.max_output_bytes);
    _ = board.record(.{
        .conversation = board.view.conversation,
        .at = at,
        .kind = .subagent,
        .source = .child,
        .key = subagent.id,
        .result = result,
        .text = text.text,
        .text_cut = text.cut,
        .output = report.text,
        .output_cut = report.cut,
        .output_complete = result != .running,
    });
}

/// The person's request (`user`), or the parent agent's for a subagent's
/// conversation (`parent`), as the host received it.
pub fn recordRequest(board: *Board, at: u64, source: task_snapshot.Source, text: []const u8) void {
    var buffer: [task_snapshot.max_request_bytes * masked_growth]u8 = undefined;
    const masked = maskedHead(&buffer, text, task_snapshot.max_request_bytes);
    _ = board.request(.{
        .conversation = board.view.conversation,
        .at = at,
        .source = source,
        .text = masked.text,
        .text_cut = masked.cut,
    });
}

const Verdict = struct { result: Result, exit_code: ?i64 = null };

/// Only exit code 0 is a pass. A command fx stopped, lost, or saw end
/// without an exit code has no verdict.
fn commandResult(state: managed_execution.SnapshotState) Verdict {
    return switch (state) {
        .running => .{ .result = .running },
        .completed => |status| switch (status) {
            .exit_code => |code| .{ .result = if (code == 0) .confirmed else .failed, .exit_code = code },
            .signal => .{ .result = .failed },
            .finished, .indeterminate => .{ .result = .unknown },
        },
        .stopped, .lost => .{ .result = .unknown },
    };
}

fn subagentResult(phase: child_state.Phase, last_outcome: ?child_state.Outcome) ?Result {
    if (phase == .running or phase == .awaiting_approval) return .running;
    const outcome = last_outcome orelse return null;
    return switch (outcome) {
        .completed => .confirmed,
        .failed => .failed,
        .cancelled, .interrupted, .lost => .unknown,
    };
}

fn toolResult(status: []const u8) Result {
    if (std.mem.eql(u8, status, "success")) return .confirmed;
    if (std.mem.eql(u8, status, "failure")) return .failed;
    return .unknown;
}

fn outlives(tool_name: []const u8) bool {
    for (outliving_tools) |name| {
        if (std.mem.eql(u8, tool_name, name)) return true;
    }
    return false;
}

/// A call whose id is longer than the board's key cap is left out, as the
/// board refuses a key it would have to cut.
fn recordTool(board: *Board, at: u64, call: types.ToolCall, result: Result, output: []const u8) void {
    if (outlives(call.name)) return;
    var described_buffer: [task_snapshot.max_text_bytes]u8 = undefined;
    const described = describeCall(&described_buffer, call);
    var text_buffer: [task_snapshot.max_text_bytes * masked_growth]u8 = undefined;
    var output_buffer: [task_snapshot.max_output_bytes * masked_growth]u8 = undefined;
    const masked_output = maskedTail(&output_buffer, output, task_snapshot.max_output_bytes);
    _ = board.record(.{
        .conversation = board.view.conversation,
        .at = at,
        .kind = .tool,
        .source = .agent,
        .key = call.id,
        .result = result,
        .text = text_utils.maskSecretsInto(&text_buffer, described.text),
        .text_cut = described.cut,
        .output = masked_output.text,
        .output_cut = masked_output.cut,
        .output_complete = result != .proposed and result != .running,
    });
}

const Cut = struct { text: []const u8, cut: bool };

/// The tool's name and as much of its arguments as fits in `buffer`.
fn describeCall(buffer: []u8, call: types.ToolCall) Cut {
    const name = call.name[0..safeHeadLen(call.name, buffer.len)];
    @memcpy(buffer[0..name.len], name);
    if (name.len < call.name.len or name.len + 1 >= buffer.len) {
        return .{ .text = buffer[0..name.len], .cut = name.len < call.name.len or call.arguments_json.len > 0 };
    }
    buffer[name.len] = ' ';
    const room = buffer.len - name.len - 1;
    const arguments = call.arguments_json[0..safeHeadLen(call.arguments_json, room)];
    @memcpy(buffer[name.len + 1 ..][0..arguments.len], arguments);
    return .{ .text = buffer[0 .. name.len + 1 + arguments.len], .cut = arguments.len < call.arguments_json.len };
}

/// The length of the longest start of `text` within `cap` bytes that keeps
/// no part of a secret the cut splits. The secret rules read at most
/// `max_secret_lookback` bytes around a cut, so a huge text costs no more
/// than a short one.
fn safeHeadLen(text: []const u8, cap: usize) usize {
    const window = text[0..@min(text.len, cap + text_utils.max_secret_lookback)];
    return text_utils.secretSafePrefixLen(window, cap);
}

fn maskedHead(buffer: []u8, text: []const u8, cap: usize) Cut {
    const kept = text[0..safeHeadLen(text, cap)];
    return .{ .text = text_utils.maskSecretsInto(buffer, kept), .cut = kept.len < text.len };
}

/// The end of `text` within `cap` bytes, as `safeHeadLen` cuts a start.
fn maskedTail(buffer: []u8, text: []const u8, cap: usize) Cut {
    if (text.len <= cap) return .{ .text = text_utils.maskSecretsInto(buffer, text), .cut = false };
    const window = text[text.len -| (cap + text_utils.max_secret_lookback)..];
    var start = window.len - cap;
    while (start < window.len and window[start] & 0b1100_0000 == 0b1000_0000) start += 1;
    start = text_utils.secretSafeSuffixStart(window, start);
    return .{ .text = text_utils.maskSecretsInto(buffer, window[start..]), .cut = true };
}

const testing = std.testing;
const conversation: u64 = 1;
const secret = "sk-proj-abcdefghijklmnopqrstuvwxyz0123456789ABCD";

fn factOf(board: *const Board, kind: task_snapshot.Kind, key: []const u8) ?task_snapshot.Fact {
    const snapshot = board.snapshot();
    for (snapshot.listed()) |fact| {
        if (fact.kind == kind and std.mem.eql(u8, fact.key.text(), key)) return fact;
    }
    return null;
}

fn shellCall(id: []const u8) types.ToolCall {
    return .{ .id = id, .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"bun test tests/db.test.ts\"}" };
}

test "a shell call that returns while its test runs leaves the test pending until it exits 0" {
    var board: Board = .init(conversation);
    var feed: Feed = .{};
    feed.observe(&board, 1, .{ .tool_start = .{ .call = shellCall("call-1") } });
    recordCommand(&board, 2, .{ .id = "exec-1", .command = "bun test tests/db.test.ts", .state = .running, .output = "connecting\n" });
    feed.observe(&board, 3, .{ .tool_end = .{ .call = shellCall("call-1"), .output = "{\"state\":\"running\"}", .status = "success" } });
    feed.observe(&board, 4, .{ .turn_end = .{ .outcome = .completed } });

    try testing.expectEqual(@as(?task_snapshot.Fact, null), factOf(&board, .tool, "call-1"));
    try testing.expectEqual(Result.running, factOf(&board, .command, "exec-1").?.result);
    try testing.expect(!factOf(&board, .command, "exec-1").?.output_complete);

    recordCommand(&board, 5, .{ .id = "exec-1", .command = "bun test tests/db.test.ts", .state = .{ .completed = .{ .exit_code = 0 } }, .output = "5 pass\n" });
    const fact = factOf(&board, .command, "exec-1").?;
    try testing.expectEqual(Result.confirmed, fact.result);
    try testing.expectEqual(@as(?i64, 0), fact.exit_code);
    try testing.expectEqualStrings("5 pass\n", fact.output.text());
    try testing.expect(fact.output_complete);
}

test "only exit code 0 makes a command pass" {
    const cases = [_]struct { state: managed_execution.SnapshotState, verdict: Verdict }{
        .{ .state = .running, .verdict = .{ .result = .running } },
        .{ .state = .{ .completed = .{ .exit_code = 0 } }, .verdict = .{ .result = .confirmed, .exit_code = 0 } },
        .{ .state = .{ .completed = .{ .exit_code = 1 } }, .verdict = .{ .result = .failed, .exit_code = 1 } },
        .{ .state = .{ .completed = .{ .signal = 9 } }, .verdict = .{ .result = .failed } },
        .{ .state = .{ .completed = .finished }, .verdict = .{ .result = .unknown } },
        .{ .state = .{ .completed = .indeterminate }, .verdict = .{ .result = .unknown } },
        .{ .state = .{ .stopped = .{ .exit_code = 0 } }, .verdict = .{ .result = .unknown } },
        .{ .state = .{ .stopped = null }, .verdict = .{ .result = .unknown } },
        .{ .state = .lost, .verdict = .{ .result = .unknown } },
    };
    for (cases) |case| try testing.expectEqual(case.verdict, commandResult(case.state));
}

test "a subagent reports as the child, and only its own finished outcome is a result" {
    try testing.expectEqual(@as(?Result, null), subagentResult(.idle, null));
    try testing.expectEqual(@as(?Result, .running), subagentResult(.running, null));
    try testing.expectEqual(@as(?Result, .running), subagentResult(.awaiting_approval, .completed));
    try testing.expectEqual(@as(?Result, .confirmed), subagentResult(.finished, .completed));
    try testing.expectEqual(@as(?Result, .confirmed), subagentResult(.idle, .completed));
    try testing.expectEqual(@as(?Result, .failed), subagentResult(.finished, .failed));
    for ([_]child_state.Outcome{ .cancelled, .interrupted, .lost }) |outcome| {
        try testing.expectEqual(@as(?Result, .unknown), subagentResult(.interrupted, outcome));
    }

    var board: Board = .init(conversation);
    recordSubagent(&board, 1, .{ .id = "frontend", .task = "frontend: check the login page", .phase = .idle, .last_outcome = null });
    try testing.expectEqual(@as(usize, 0), board.snapshot().fact_count);
    recordSubagent(&board, 2, .{ .id = "frontend", .task = "frontend: check the login page", .phase = .running, .last_outcome = null });
    const fact = factOf(&board, .subagent, "frontend").?;
    try testing.expectEqual(task_snapshot.Source.child, fact.source);
    try testing.expectEqual(Result.running, fact.result);
}

test "credentials never reach the board" {
    var board: Board = .init(conversation);
    var feed: Feed = .{};
    const command_line = "OPENAI_API_KEY=" ++ secret ++ " bun test";
    var long_output: [task_snapshot.max_output_bytes * 2]u8 = @splat('o');
    // A secret that the output's cut point splits.
    const secret_line = "\nexport OPENAI_API_KEY=" ++ secret ++ "\n";
    const split_at = long_output.len - task_snapshot.max_output_bytes - 20;
    @memcpy(long_output[split_at..][0..secret_line.len], secret_line);
    recordCommand(&board, 1, .{ .id = "exec-1", .command = command_line, .state = .running, .output = &long_output });
    const tool_call: types.ToolCall = .{ .id = "call-1", .name = "web_fetch", .arguments_json = "{\"url\":\"https://example.com\",\"api_key\":\"" ++ secret ++ "\"}" };
    feed.observe(&board, 2, .{ .tool_start = .{ .call = tool_call } });
    feed.observe(&board, 3, .{ .tool_end = .{ .call = tool_call, .output = "token: " ++ secret, .status = "success" } });
    recordRequest(&board, 4, .user, "Use this key: " ++ secret);
    recordSubagent(&board, 5, .{ .id = "frontend", .task = "frontend", .phase = .finished, .last_outcome = .completed, .report = "Bearer " ++ secret });

    const snapshot = board.snapshot();
    const fragment = secret[8..24];
    for (snapshot.listed()) |fact| {
        try testing.expect(std.mem.find(u8, fact.text.text(), fragment) == null);
        try testing.expect(std.mem.find(u8, fact.output.text(), fragment) == null);
    }
    try testing.expect(std.mem.find(u8, snapshot.goal.?.text.text(), fragment) == null);
    try testing.expect(std.mem.find(u8, factOf(&board, .command, "exec-1").?.text.text(), "[redacted]") != null);
    try testing.expect(factOf(&board, .command, "exec-1").?.output.cut);
    try testing.expectEqual(@as(usize, 3), snapshot.fact_count);
}

test "a model reply and its reasoning never reach the board; only the agent request's tool calls are proposed" {
    var board: Board = .init(conversation);
    var feed: Feed = .{};
    const request: @import("../stream_provider.zig").RequestData = .{ .model = "fixture", .messages = &.{}, .tool_choice = .none, .provider_options = .{} };
    const edit: types.ToolCall = .{ .id = "call-1", .name = "edit_file", .arguments_json = "{\"path\":\"src/db.ts\"}" };
    const read: types.ToolCall = .{ .id = "review-1", .name = "read_prior_result", .arguments_json = "{}" };
    feed.observe(&board, 1, .{ .model_start = .{ .id = 1, .purpose = .agent, .request = request } });
    feed.observe(&board, 2, .{ .model_start = .{ .id = 2, .purpose = .permission_review, .request = request } });
    feed.observe(&board, 3, .{ .model_end = .{ .id = 2, .completion = .{ .content = "private review", .tool_calls = &.{read} } } });
    try testing.expectEqual(@as(usize, 0), board.snapshot().fact_count);
    feed.observe(&board, 4, .{ .model_end = .{ .id = 1, .completion = .{ .content = "I think the SQLite path is wrong", .tool_calls = &.{ edit, shellCall("call-2") } } } });

    const snapshot = board.snapshot();
    try testing.expectEqual(@as(usize, 1), snapshot.fact_count);
    try testing.expectEqual(Result.proposed, factOf(&board, .tool, "call-1").?.result);
    try testing.expectEqualStrings("edit_file {\"path\":\"src/db.ts\"}", factOf(&board, .tool, "call-1").?.text.text());
    try testing.expectEqual(@as(?task_snapshot.Goal, null), snapshot.goal);

    feed.observe(&board, 5, .{ .tool_start = .{ .call = edit } });
    feed.observe(&board, 6, .{ .turn_end = .{ .outcome = .cancelled } });
    try testing.expectEqual(Result.unknown, factOf(&board, .tool, "call-1").?.result);
}

test "a tool call's arguments are cut to the text cap and the cut is marked" {
    var long_arguments: [task_snapshot.max_text_bytes * 2]u8 = undefined;
    for (&long_arguments, 0..) |*byte, index| byte.* = if (index % 5 == 4) ' ' else 'w';
    const call: types.ToolCall = .{ .id = "call-1", .name = "write_file", .arguments_json = &long_arguments };
    var buffer: [task_snapshot.max_text_bytes]u8 = undefined;
    const described = describeCall(&buffer, call);
    try testing.expect(described.cut);
    try testing.expect(described.text.len > task_snapshot.max_text_bytes - 8);
    try testing.expect(described.text.len <= task_snapshot.max_text_bytes);
    try testing.expect(std.mem.startsWith(u8, described.text, "write_file wwww "));

    const short: types.ToolCall = .{ .id = "call-2", .name = "read_file", .arguments_json = "{\"path\":\"src/db.ts\"}" };
    const whole = describeCall(&buffer, short);
    try testing.expect(!whole.cut);
    try testing.expectEqualStrings("read_file {\"path\":\"src/db.ts\"}", whole.text);
}

test "a huge or Unicode text is cut at a safe boundary, and a secret by the cut stays masked" {
    const huge = try testing.allocator.alloc(u8, 16 * 1024 * 1024);
    defer testing.allocator.free(huge);
    for (huge, 0..) |*byte, index| byte.* = if (index % 7 == 6) '\n' else 'x';
    const secret_line = "\nexport GITHUB_TOKEN=ghp_abcdefghijklmnopqrstuvwxyz0123456789\n";
    @memcpy(huge[huge.len - task_snapshot.max_output_bytes - 18 ..][0..secret_line.len], secret_line);
    var board: Board = .init(conversation);
    recordCommand(&board, 1, .{ .id = "exec-1", .command = huge[0 .. 1024 * 1024], .state = .running, .output = huge });
    const fact = factOf(&board, .command, "exec-1").?;
    try testing.expect(fact.text.cut and fact.output.cut);
    try testing.expect(fact.output.text().len > 0);
    try testing.expect(std.mem.find(u8, fact.output.text(), "abcdefghijklmnop") == null);

    var unicode: [4 * 400]u8 = undefined;
    for (0..400) |index| @memcpy(unicode[index * 4 ..][0..4], "\u{1F600}");
    recordCommand(&board, 2, .{ .id = "exec-2", .command = &unicode, .state = .running, .output = &unicode });
    const emoji = factOf(&board, .command, "exec-2").?;
    try testing.expect(emoji.text.cut and emoji.output.cut);
    try testing.expect(std.unicode.utf8ValidateSlice(emoji.text.text()));
    try testing.expect(std.unicode.utf8ValidateSlice(emoji.output.text()));
}
