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
const debug_trace = @import("../../shared/debug_trace.zig");

const Board = task_snapshot.Board;
const Result = task_snapshot.Result;

/// Tools whose work goes on after the call returns. A shell call can return
/// while its test still runs, so the call's own success is no result: these
/// facts come from the commands and the subagents themselves.
const outliving_tools = [_][]const u8{ "shell", "monitor", "subagent", "terminal", "run_command" };

/// A masked text can be longer than its source, since a marker can replace
/// a shorter secret. A buffer holds this many times a cap, so the start of a
/// masked text keeps all that the board keeps of it, and the end of one is
/// longer than the cap, so the board cuts it at a UTF-8 boundary.
const masked_growth = 2;

/// Follows one worker's observations. Only the tool calls of the agent model
/// request in flight are proposals; a review, compaction, or title request's
/// are not.
pub const Feed = struct {
    /// Each execution numbers its model requests from 1 again
    /// (`observation.Observer`), so the feed forgets the id when its request
    /// ends and at each edge of a turn.
    agent_model: ?usize = null,

    /// A report stamped `at` for each tool call `event` starts, ends, or
    /// proposes, and the turn's end. Other events report nothing.
    pub fn observe(self: *Feed, board: *Board, at: u64, event: observation.Event) void {
        switch (event) {
            .turn_start => self.agent_model = null,
            .model_start => |start| if (start.purpose == .agent) {
                self.agent_model = start.id;
            },
            .model_end => |end| {
                if (self.agent_model != end.id) return;
                self.agent_model = null;
                const completion = end.completion orelse return;
                for (completion.tool_calls) |call| recordTool(board, at, call, .proposed, "");
            },
            .tool_start => |start| recordTool(board, at, start.call, .running, ""),
            .tool_end => |end| recordTool(board, at, end.call, toolResult(end.status), end.output orelse ""),
            .turn_end => {
                self.agent_model = null;
                _ = noted("turn_end", board.endTurn(board.view.conversation, at));
            },
            else => {},
        }
    }
};

/// Traces a report the board refused as a host's mistake, by its kind and
/// outcome only, never its text (R3.8, R4.8).
fn noted(what: []const u8, outcome: task_snapshot.Outcome) task_snapshot.Outcome {
    if (outcome == .foreign or outcome == .invalid) {
        debug_trace.logf("task_snapshot", "report refused what={s} outcome={t}", .{ what, outcome });
    }
    return outcome;
}

pub const Command = struct {
    id: []const u8,
    command: []const u8,
    state: managed_execution.SnapshotState,
    /// The newest output, or empty to keep what the board holds.
    output: []const u8 = "",
    /// Whether the start of the command's output is already gone.
    output_cut: bool = false,
};

pub fn recordCommand(board: *Board, at: u64, command: Command) task_snapshot.Outcome {
    const verdict = commandResult(command.state);
    var text_buffer: [task_snapshot.max_text_bytes * masked_growth]u8 = undefined;
    var output_buffer: [task_snapshot.max_output_bytes * masked_growth]u8 = undefined;
    const text = maskedHead(text_buffer.len, &text_buffer, command.command, task_snapshot.max_text_bytes);
    const output = maskedTail(output_buffer.len, &output_buffer, command.output, task_snapshot.max_output_bytes);
    return noted("command", board.record(.{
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
    }));
}

pub const Subagent = struct {
    child: *const child_state.Child,
    /// Its name and task.
    task: []const u8,
    /// The end of its newest report, or empty to keep what the board holds.
    report: []const u8 = "",
};

/// Each work of a subagent is a fact of its own, keyed by the work's id: a
/// persistent subagent runs many works under one name, and a work's final
/// result is its last word. A subagent with no work to report, such as one
/// that has not run yet, reports nothing and returns null.
pub fn recordSubagent(board: *Board, at: u64, subagent: Subagent) ?task_snapshot.Outcome {
    const work = workOf(subagent.child) orelse return null;
    var text_buffer: [task_snapshot.max_text_bytes * masked_growth]u8 = undefined;
    var output_buffer: [task_snapshot.max_output_bytes * masked_growth]u8 = undefined;
    const text = maskedHead(text_buffer.len, &text_buffer, subagent.task, task_snapshot.max_text_bytes);
    const report = maskedTail(output_buffer.len, &output_buffer, subagent.report, task_snapshot.max_output_bytes);
    return noted("subagent", board.record(.{
        .conversation = board.view.conversation,
        .at = at,
        .kind = .subagent,
        .source = .child,
        .key = work.id,
        .result = work.result,
        .text = text.text,
        .text_cut = text.cut,
        .output = report.text,
        .output_cut = report.cut,
        .output_complete = work.result != .running,
    }));
}

/// The person's request (`user`), or the parent agent's for a subagent's
/// conversation (`parent`), as the host received it.
pub fn recordRequest(board: *Board, at: u64, source: task_snapshot.Source, text: []const u8) task_snapshot.Outcome {
    var buffer: [task_snapshot.max_request_bytes * masked_growth]u8 = undefined;
    const masked = maskedHead(buffer.len, &buffer, text, task_snapshot.max_request_bytes);
    return noted("request", board.request(.{
        .conversation = board.view.conversation,
        .at = at,
        .source = source,
        .text = masked.text,
        .text_cut = masked.cut,
    }));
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

const Work = struct { id: []const u8, result: Result };

/// The work `child` runs, or else the last work it ran, with its result.
fn workOf(child: *const child_state.Child) ?Work {
    if (child.phase == .running or child.phase == .awaiting_approval) {
        const active = child.active orelse return null;
        return .{ .id = active.id, .result = .running };
    }
    const id = child.last_work_id orelse return null;
    const outcome = child.last_outcome orelse return null;
    return .{ .id = id, .result = switch (outcome) {
        .completed => .confirmed,
        .failed => .failed,
        .cancelled, .interrupted, .lost => .unknown,
    } };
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

/// A call whose id is longer than the board's key cap is left out and
/// traced, as the board refuses a key it would have to cut.
fn recordTool(board: *Board, at: u64, call: types.ToolCall, result: Result, output: []const u8) void {
    if (outlives(call.name)) return;
    var described_buffer: [task_snapshot.max_text_bytes]u8 = undefined;
    const described = describeCall(&described_buffer, call);
    var text_buffer: [task_snapshot.max_text_bytes * masked_growth]u8 = undefined;
    var output_buffer: [task_snapshot.max_output_bytes * masked_growth]u8 = undefined;
    const masked_output = maskedTail(output_buffer.len, &output_buffer, output, task_snapshot.max_output_bytes);
    _ = noted("tool", board.record(.{
        .conversation = board.view.conversation,
        .at = at,
        .kind = .tool,
        .source = .agent,
        .key = call.id,
        .result = result,
        .text = text_utils.maskSecretsCutShortInto(text_buffer.len, &text_buffer, described.text),
        .text_cut = described.cut,
        .output = masked_output.text,
        .output_cut = masked_output.cut,
        .output_complete = result != .proposed and result != .running,
    }));
}

const Cut = struct { text: []const u8, cut: bool };

/// The tool's name and as much of its arguments as fits in `buffer`.
fn describeCall(buffer: []u8, call: types.ToolCall) Cut {
    const name = call.name[0..safeHeadLen(call.name, buffer.len)];
    @memcpy(buffer[0..name.len], name);
    const name_cut = name.len < call.name.len;
    if (call.arguments_json.len == 0 or name_cut or name.len + 1 >= buffer.len) {
        return .{ .text = buffer[0..name.len], .cut = name_cut or call.arguments_json.len > 0 };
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

fn maskedHead(comptime len: usize, buffer: *[len]u8, text: []const u8, cap: usize) Cut {
    const kept = text[0..safeHeadLen(text, cap)];
    return .{ .text = text_utils.maskSecretsCutShortInto(len, buffer, kept), .cut = kept.len < text.len };
}

/// The end of `text` within `cap` bytes, as `safeHeadLen` cuts a start,
/// masked with the `max_secret_lookback` bytes before it read for context,
/// so a secret the rules find by words before the cut, such as `mysql`'s
/// `-p` password, stays masked. `buffer` keeps the end of a mask longer
/// than it, so the result always ends where `text` ends.
fn maskedTail(comptime len: usize, buffer: *[len]u8, text: []const u8, cap: usize) Cut {
    const window = text[text.len -| (cap + text_utils.max_secret_lookback)..];
    var start = window.len -| cap;
    while (start < window.len and window[start] & 0b1100_0000 == 0b1000_0000) start += 1;
    start = text_utils.secretSafeSuffixStart(window, start);
    // The board marks a cut of its own when the masked end is over its cap.
    return .{ .text = text_utils.maskSecretsCutShortTailInto(len, buffer, window, start), .cut = window.len - start < text.len };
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
    _ = recordCommand(&board, 2, .{ .id = "exec-1", .command = "bun test tests/db.test.ts", .state = .running, .output = "connecting\n" });
    feed.observe(&board, 3, .{ .tool_end = .{ .call = shellCall("call-1"), .output = "{\"state\":\"running\"}", .status = "success" } });
    feed.observe(&board, 4, .{ .turn_end = .{ .outcome = .completed } });

    try testing.expectEqual(@as(?task_snapshot.Fact, null), factOf(&board, .tool, "call-1"));
    try testing.expectEqual(Result.running, factOf(&board, .command, "exec-1").?.result);
    try testing.expect(!factOf(&board, .command, "exec-1").?.output_complete);

    _ = recordCommand(&board, 5, .{ .id = "exec-1", .command = "bun test tests/db.test.ts", .state = .{ .completed = .{ .exit_code = 0 } }, .output = "5 pass\n" });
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

/// A child as its registry holds it, with the work it runs and the last
/// work it ran. Only read, so its texts may be literals.
fn childWith(phase: child_state.Phase, active_id: ?[]const u8, last_work_id: ?[]const u8, last_outcome: ?child_state.Outcome) child_state.Child {
    return .{
        .id = @constCast("child-1"),
        .kind = .one_off,
        .phase = phase,
        .active = if (active_id) |id| .{ .id = @constCast(id), .message = &.{}, .created_at_ms = 1 } else null,
        .last_work_id = if (last_work_id) |id| @constCast(id) else null,
        .last_outcome = last_outcome,
    };
}

fn expectWork(expected: ?Work, child: child_state.Child) !void {
    const found = workOf(&child);
    if (expected == null or found == null) return testing.expectEqual(expected == null, found == null);
    try testing.expectEqualStrings(expected.?.id, found.?.id);
    try testing.expectEqual(expected.?.result, found.?.result);
}

test "a subagent reports as the child, and each work's own finished outcome is its result" {
    try expectWork(null, childWith(.idle, null, null, null));
    try expectWork(null, childWith(.running, null, null, null));
    try expectWork(.{ .id = "work-1", .result = .running }, childWith(.running, "work-1", null, null));
    try expectWork(.{ .id = "work-2", .result = .running }, childWith(.awaiting_approval, "work-2", "work-1", .completed));
    try expectWork(.{ .id = "work-1", .result = .confirmed }, childWith(.finished, null, "work-1", .completed));
    try expectWork(.{ .id = "work-1", .result = .confirmed }, childWith(.idle, null, "work-1", .completed));
    try expectWork(.{ .id = "work-1", .result = .failed }, childWith(.finished, null, "work-1", .failed));
    for ([_]child_state.Outcome{ .cancelled, .interrupted, .lost }) |outcome| {
        try expectWork(.{ .id = "work-1", .result = .unknown }, childWith(.interrupted, null, "work-1", outcome));
    }

    var board: Board = .init(conversation);
    const idle = childWith(.idle, null, null, null);
    try testing.expectEqual(@as(?task_snapshot.Outcome, null), recordSubagent(&board, 1, .{ .child = &idle, .task = "frontend: check the login page" }));
    try testing.expectEqual(@as(usize, 0), board.snapshot().fact_count);
    const running = childWith(.running, "work-1", null, null);
    try testing.expectEqual(@as(?task_snapshot.Outcome, .recorded), recordSubagent(&board, 2, .{ .child = &running, .task = "frontend: check the login page" }));
    const fact = factOf(&board, .subagent, "work-1").?;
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
    _ = recordCommand(&board, 1, .{ .id = "exec-1", .command = command_line, .state = .running, .output = &long_output });
    const tool_call: types.ToolCall = .{ .id = "call-1", .name = "web_fetch", .arguments_json = "{\"url\":\"https://example.com\",\"api_key\":\"" ++ secret ++ "\"}" };
    feed.observe(&board, 2, .{ .tool_start = .{ .call = tool_call } });
    feed.observe(&board, 3, .{ .tool_end = .{ .call = tool_call, .output = "token: " ++ secret, .status = "success" } });
    _ = recordRequest(&board, 4, .user, "Use this key: " ++ secret);
    const finished = childWith(.finished, null, "work-1", .completed);
    _ = recordSubagent(&board, 5, .{ .child = &finished, .task = "frontend", .report = "Bearer " ++ secret });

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

test "a key that a cut marker ends never reaches the board" {
    var board: Board = .init(conversation);
    var feed: Feed = .{};
    const cut_key = "ghp_SplitValue123456...";
    _ = recordCommand(&board, 1, .{ .id = "exec-1", .command = "gh auth login --with-token " ++ cut_key, .state = .running, .output = "token " ++ cut_key ++ " saved" });
    const tool_call: types.ToolCall = .{ .id = "call-1", .name = "web_fetch", .arguments_json = "{\"q\":\"" ++ cut_key ++ "\"}" };
    feed.observe(&board, 2, .{ .tool_end = .{ .call = tool_call, .output = "sk-proj-abc\u{2026} done", .status = "success" } });
    _ = recordRequest(&board, 3, .user, "Use this key: " ++ cut_key);
    const finished = childWith(.finished, null, "work-1", .completed);
    _ = recordSubagent(&board, 4, .{ .child = &finished, .task = "use " ++ cut_key, .report = "used " ++ cut_key });

    const snapshot = board.snapshot();
    try testing.expectEqual(@as(usize, 3), snapshot.fact_count);
    for (snapshot.listed()) |fact| {
        for ([_][]const u8{ fact.text.text(), fact.output.text() }) |text| {
            try testing.expect(std.mem.find(u8, text, "SplitValue") == null);
            try testing.expect(std.mem.find(u8, text, "sk-proj") == null);
        }
    }
    try testing.expect(std.mem.find(u8, snapshot.goal.?.text.text(), "SplitValue") == null);
    try testing.expectEqualStrings("token [redacted]... saved", factOf(&board, .command, "exec-1").?.output.text());
}

test "a key that a cut marker ends right at the output cap never reaches the board" {
    const cut_key = "ghp_SplitValue123456...";
    var output: [task_snapshot.max_output_bytes * 3]u8 = undefined;
    for (0..cut_key.len + 1) |shift| {
        var board: Board = .init(conversation);
        @memset(&output, 'o');
        var at = shift;
        while (at + cut_key.len + 1 <= output.len) : (at += cut_key.len + 1) {
            output[at] = ' ';
            @memcpy(output[at + 1 ..][0..cut_key.len], cut_key);
        }
        _ = recordCommand(&board, 1, .{ .id = "exec-1", .command = "gh auth status", .state = .running, .output = &output });
        const kept = factOf(&board, .command, "exec-1").?.output.text();
        try testing.expect(std.mem.find(u8, kept, "[redacted]...") != null);
        for (0.."SplitValue123456".len - 5) |window| {
            try testing.expect(std.mem.find(u8, kept, "SplitValue123456"[window..][0..6]) == null);
        }
    }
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

test "a review request in a later turn never proposes its tool calls, though its id matches the last turn's agent request" {
    var board: Board = .init(conversation);
    var feed: Feed = .{};
    const request: @import("../stream_provider.zig").RequestData = .{ .model = "fixture", .messages = &.{}, .tool_choice = .none, .provider_options = .{} };
    const edit: types.ToolCall = .{ .id = "call-1", .name = "edit_file", .arguments_json = "{\"path\":\"src/db.ts\"}" };
    const read: types.ToolCall = .{ .id = "review-1", .name = "read_prior_result", .arguments_json = "{}" };
    feed.observe(&board, 1, .{ .turn_start = .{ .input = "fix the db", .resumed = false } });
    feed.observe(&board, 2, .{ .model_start = .{ .id = 1, .purpose = .agent, .request = request } });
    feed.observe(&board, 3, .{ .model_end = .{ .id = 1, .completion = .{ .content = "", .tool_calls = &.{edit} } } });
    feed.observe(&board, 4, .{ .model_start = .{ .id = 2, .purpose = .permission_review, .request = request } });
    feed.observe(&board, 5, .{ .model_end = .{ .id = 2, .completion = .{ .content = "", .tool_calls = &.{read} } } });
    feed.observe(&board, 6, .{ .turn_end = .{ .outcome = .completed } });

    // Each execution numbers its model requests from 1 again.
    feed.observe(&board, 7, .{ .turn_start = .{ .input = "", .resumed = true } });
    feed.observe(&board, 8, .{ .model_start = .{ .id = 1, .purpose = .permission_review, .request = request } });
    feed.observe(&board, 9, .{ .model_end = .{ .id = 1, .completion = .{ .content = "private review", .tool_calls = &.{read} } } });
    try testing.expectEqual(@as(?task_snapshot.Fact, null), factOf(&board, .tool, "review-1"));

    feed.observe(&board, 10, .{ .model_start = .{ .id = 2, .purpose = .agent, .request = request } });
    feed.observe(&board, 11, .{ .model_end = .{ .id = 2, .completion = .{ .content = "", .tool_calls = &.{} } } });
    feed.observe(&board, 12, .{ .model_start = .{ .id = 3, .purpose = .compaction, .request = request } });
    feed.observe(&board, 13, .{ .model_end = .{ .id = 2, .completion = .{ .content = "", .tool_calls = &.{read} } } });
    try testing.expectEqual(@as(?task_snapshot.Fact, null), factOf(&board, .tool, "review-1"));

    // An agent request that never ended, then either edge of a turn.
    const edges = [_]observation.Event{
        .{ .turn_end = .{ .outcome = .cancelled } },
        .{ .turn_start = .{ .input = "", .resumed = true } },
    };
    for (edges) |edge| {
        var edge_board: Board = .init(conversation);
        var edge_feed: Feed = .{};
        edge_feed.observe(&edge_board, 1, .{ .model_start = .{ .id = 1, .purpose = .agent, .request = request } });
        edge_feed.observe(&edge_board, 2, edge);
        edge_feed.observe(&edge_board, 3, .{ .model_start = .{ .id = 1, .purpose = .permission_review, .request = request } });
        edge_feed.observe(&edge_board, 4, .{ .model_end = .{ .id = 1, .completion = .{ .content = "", .tool_calls = &.{read} } } });
        try testing.expectEqual(@as(?task_snapshot.Fact, null), factOf(&edge_board, .tool, "review-1"));
    }
}

test "a persistent subagent's second work never shows the first work's result" {
    const alloc = testing.allocator;
    var registry = try child_state.Registry.init(alloc, "parent-1");
    defer registry.deinit(alloc);
    const work_1: child_state.ActiveWork = .{ .id = @constCast("work-1"), .message = @constCast("check the login page"), .created_at_ms = 1 };
    const work_2: child_state.ActiveWork = .{ .id = @constCast("work-2"), .message = @constCast("check the signup page"), .created_at_ms = 2 };
    var board: Board = .init(conversation);

    try registry.appendPersistent(alloc, "child-1", "frontend", "", work_1);
    try testing.expectEqual(@as(?task_snapshot.Outcome, .recorded), recordSubagent(&board, 1, .{ .child = registry.findById("child-1").?, .task = "frontend: work 1" }));
    try registry.finish(alloc, "child-1", "work-1", .completed, null);
    try testing.expectEqual(@as(?task_snapshot.Outcome, .recorded), recordSubagent(&board, 2, .{ .child = registry.findById("child-1").?, .task = "frontend: work 1", .report = "work 1 ok" }));
    _ = try registry.startPersistentWork(alloc, "frontend", null, work_2);
    try testing.expectEqual(@as(?task_snapshot.Outcome, .recorded), recordSubagent(&board, 3, .{ .child = registry.findById("child-1").?, .task = "frontend: work 2" }));
    try testing.expectEqual(Result.running, factOf(&board, .subagent, "work-2").?.result);
    try registry.finish(alloc, "child-1", "work-2", .failed, null);
    try testing.expectEqual(@as(?task_snapshot.Outcome, .recorded), recordSubagent(&board, 4, .{ .child = registry.findById("child-1").?, .task = "frontend: work 2", .report = "work 2 FAILED" }));

    const first = factOf(&board, .subagent, "work-1").?;
    try testing.expectEqual(Result.confirmed, first.result);
    try testing.expectEqualStrings("work 1 ok", first.output.text());
    const second = factOf(&board, .subagent, "work-2").?;
    try testing.expectEqual(Result.failed, second.result);
    try testing.expectEqualStrings("frontend: work 2", second.text.text());
    try testing.expectEqualStrings("work 2 FAILED", second.output.text());
}

test "the board keeps the end of the masked output, though masking makes it longer and finds secrets by words before the cut" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // Each masks to more than twice its length: `token=[redacted] ` and
    // ` -p[redacted]`, which the rules find only after `mysql`.
    const cases = [_]struct { start: []const u8, unit: []const u8 }{
        .{ .start = "", .unit = "token=1 " },
        .{ .start = "mysql", .unit = " -p1" },
    };
    const end = "\nFAIL\n";
    var output: [task_snapshot.max_output_bytes * 4]u8 = undefined;
    for (cases) |case| {
        for ([_]usize{ task_snapshot.max_output_bytes, task_snapshot.max_output_bytes + 128, output.len }) |size| {
            @memcpy(output[0..case.start.len], case.start);
            var len = case.start.len;
            while (len + case.unit.len + end.len <= size) : (len += case.unit.len) @memcpy(output[len..][0..case.unit.len], case.unit);
            @memcpy(output[len..][0..end.len], end);
            len += end.len;

            var board: Board = .init(conversation);
            _ = recordCommand(&board, 1, .{ .id = "exec-1", .command = "bun test", .state = .{ .completed = .{ .exit_code = 1 } }, .output = output[0..len] });
            const kept = factOf(&board, .command, "exec-1").?.output;
            const masked = try text_utils.maskSecrets(arena.allocator(), output[0..len]);
            // The cut's start moves past the part of a word it splits.
            try testing.expect(std.mem.endsWith(u8, masked, kept.text()));
            try testing.expect(kept.text().len + case.unit.len >= task_snapshot.max_output_bytes);
            try testing.expect(std.mem.endsWith(u8, kept.text(), end));
            try testing.expect(kept.cut);
        }
    }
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

    const no_arguments: types.ToolCall = .{ .id = "call-3", .name = "list_files", .arguments_json = "" };
    const bare = describeCall(&buffer, no_arguments);
    try testing.expect(!bare.cut);
    try testing.expectEqualStrings("list_files", bare.text);
}

test "a huge or Unicode text is cut at a safe boundary, and a secret by the cut stays masked" {
    const huge = try testing.allocator.alloc(u8, 16 * 1024 * 1024);
    defer testing.allocator.free(huge);
    for (huge, 0..) |*byte, index| byte.* = if (index % 7 == 6) '\n' else 'x';
    const secret_line = "\nexport GITHUB_TOKEN=ghp_abcdefghijklmnopqrstuvwxyz0123456789\n";
    @memcpy(huge[huge.len - task_snapshot.max_output_bytes - 18 ..][0..secret_line.len], secret_line);
    var board: Board = .init(conversation);
    _ = recordCommand(&board, 1, .{ .id = "exec-1", .command = huge[0 .. 1024 * 1024], .state = .running, .output = huge });
    const fact = factOf(&board, .command, "exec-1").?;
    try testing.expect(fact.text.cut and fact.output.cut);
    try testing.expect(fact.output.text().len > 0);
    try testing.expect(std.mem.find(u8, fact.output.text(), "abcdefghijklmnop") == null);

    var unicode: [4 * 400]u8 = undefined;
    for (0..400) |index| @memcpy(unicode[index * 4 ..][0..4], "\u{1F600}");
    _ = recordCommand(&board, 2, .{ .id = "exec-2", .command = &unicode, .state = .running, .output = &unicode });
    const emoji = factOf(&board, .command, "exec-2").?;
    try testing.expect(emoji.text.cut and emoji.output.cut);
    try testing.expect(std.unicode.utf8ValidateSlice(emoji.text.text()));
    try testing.expect(std.unicode.utf8ValidateSlice(emoji.output.text()));
}

test "a source reports what the board did with each report, and a host's mistake is refused" {
    var board: Board = .init(conversation);
    const long_id: [task_snapshot.max_key_bytes + 1]u8 = @splat('e');
    try testing.expectEqual(task_snapshot.Outcome.invalid, recordCommand(&board, 1, .{ .id = &long_id, .command = "bun test", .state = .running }));
    try testing.expectEqual(task_snapshot.Outcome.recorded, recordCommand(&board, 2, .{ .id = "exec-1", .command = "bun test", .state = .running }));
    try testing.expectEqual(task_snapshot.Outcome.stale, recordCommand(&board, 2, .{ .id = "exec-1", .command = "bun test", .state = .running }));
    try testing.expectEqual(task_snapshot.Outcome.recorded, recordRequest(&board, 3, .user, "fix the db"));
    try testing.expectEqual(task_snapshot.Outcome.stale, recordRequest(&board, 3, .user, "fix the db"));
    try testing.expectEqual(task_snapshot.Outcome.invalid, recordRequest(&board, 4, .agent, "fix the db"));
    const idle = childWith(.idle, null, null, null);
    const long_work = childWith(.running, &long_id, null, null);
    try testing.expectEqual(@as(?task_snapshot.Outcome, null), recordSubagent(&board, 5, .{ .child = &idle, .task = "frontend" }));
    try testing.expectEqual(@as(?task_snapshot.Outcome, .invalid), recordSubagent(&board, 6, .{ .child = &long_work, .task = "frontend" }));
}
