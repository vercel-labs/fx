//! The facts the Fast Talker reads about the running task: the latest
//! request, and the tool calls, commands, and subagents of one conversation,
//! each with the result its source last reported. A Talker request answers
//! from a copy of them, so it never reads the session's history and never
//! waits for a result.
//!
//! Each conversation owns one `Board`. Sources outside it see a fact change
//! and the host stamps the report with a number larger than any it gave
//! before, in the order the sources saw the changes. Reports may reach the
//! board in another order: a final result (`confirmed` or `failed`) is a
//! source's last word and wins over an open or unknown fact; otherwise the
//! newer stamp wins, and an older report changes nothing. Nothing but a
//! report makes a fact `confirmed`: a turn's end marks its open tool calls
//! `unknown`.
//!
//! A board holds at most `max_facts` facts and cuts every text to its cap, so
//! a report never waits for room: a full board drops its oldest fact that
//! ended, or else its oldest fact, and counts it in `omitted`. A report about
//! a fact the board no longer holds, no newer than the newest fact it
//! dropped, may be older than what it dropped, so the board leaves it out and
//! counts it too. A snapshot whose `omitted` is above zero is not the whole
//! task.
//!
//! `snapshot` returns a copy that shares nothing with the board, so a
//! Talker request keeps reading the facts it started with while the board
//! changes. Each change raises `revision`; the host reports the copy to live
//! steering (`src/core/live_steering/live_steering.zig` `observe`), which
//! refuses a revision no newer than the last.
//!
//! The board keeps what it is given. The host masks credentials before a
//! text reaches it and never reports model reasoning or the transcript
//! (`src/core/agent/runtime/task_snapshot_sources.zig`).
//!
//! `tests/tla/task_snapshot/TaskSnapshot.tla` models the board, and
//! `tests/tla/drivers/task_snapshot/driver.ts` walks this file along it.
//! This file imports only `std`, performs no I/O, reads no clock, and never
//! allocates; `scripts/check-task-snapshot-boundary.sh` enforces it.

const std = @import("std");

/// Facts one board holds at once.
pub const max_facts: usize = 24;
/// A fact's key, such as a tool call or command id. A longer key is refused
/// rather than cut, since two cut keys could name one fact.
pub const max_key_bytes: usize = 64;
/// The start of what a fact is: the command line, the tool and its
/// arguments, or the subagent's name and task.
pub const max_text_bytes: usize = 256;
/// The end of the newest output of a command, a tool, or a subagent.
pub const max_output_bytes: usize = 512;
/// The start of the latest request.
pub const max_request_bytes: usize = 1024;

pub const Kind = enum { tool, command, subagent };

/// Who a fact comes from. A request comes from the person (`user`) or from
/// the agent that started this conversation (`parent`). The conversation's
/// own tool calls and commands come from its agent (`agent`), and a
/// subagent it started reports as `child`.
pub const Source = enum { user, agent, parent, child };

/// `proposed`: the model asked for a tool call that has not started.
/// `running`: it started and has no result yet. `unknown`: it ended, or fx
/// lost track of it, with no result. `confirmed` and `failed`: its source
/// reported how it ended; a command is `confirmed` only with exit code 0.
pub const Result = enum { proposed, running, unknown, confirmed, failed };

pub const Report = struct {
    conversation: u64,
    /// The host's stamp, at least 1.
    at: u64,
    kind: Kind,
    source: Source,
    key: []const u8,
    result: Result,
    /// A command's exit code: 0 with `confirmed`, never 0 with `failed`, and
    /// none with an open or `unknown` result.
    exit_code: ?i64 = null,
    /// What the fact is. Empty keeps the text the board holds.
    text: []const u8 = "",
    /// Whether the host already left out the end of `text`.
    text_cut: bool = false,
    /// The newest output. Empty keeps the output the board holds.
    output: []const u8 = "",
    /// Whether the host already left out the start of `output`.
    output_cut: bool = false,
    /// Whether the source will print nothing more.
    output_complete: bool = false,
};

pub const Request = struct {
    conversation: u64,
    at: u64,
    source: Source,
    text: []const u8,
    /// Whether the host already left out the end of `text`.
    text_cut: bool = false,
};

pub const Outcome = enum {
    recorded,
    /// No newer than what the board holds; nothing changed.
    stale,
    /// About a fact the board dropped, and maybe older than it: left out and
    /// counted in `omitted`.
    omitted,
    /// Another conversation's; nothing changed. The host has a bug.
    foreign,
    /// Breaks the rules above, such as a confirmed command without exit
    /// code 0 or a child's tool call; nothing changed. The host has a bug.
    invalid,
};

/// Part of a text: its start or its end, cut at a UTF-8 boundary.
pub fn Excerpt(comptime cap: usize) type {
    return struct {
        const Self = @This();

        bytes: [cap]u8 = @splat(0),
        len: usize = 0,
        /// Whether the source text was longer than this part.
        cut: bool = false,

        pub fn text(self: *const Self) []const u8 {
            return self.bytes[0..self.len];
        }

        fn head(source: []const u8) Self {
            var excerpt: Self = .{ .len = headLen(source, cap), .cut = source.len > cap };
            @memcpy(excerpt.bytes[0..excerpt.len], source[0..excerpt.len]);
            return excerpt;
        }

        fn tail(source: []const u8) Self {
            const start = tailStart(source, cap);
            var excerpt: Self = .{ .len = source.len - start, .cut = start > 0 };
            @memcpy(excerpt.bytes[0..excerpt.len], source[start..]);
            return excerpt;
        }
    };
}

pub const Fact = struct {
    kind: Kind = .tool,
    source: Source = .agent,
    key: Excerpt(max_key_bytes) = .{},
    result: Result = .unknown,
    /// The stamp of the report the fact holds.
    at: u64 = 0,
    exit_code: ?i64 = null,
    text: Excerpt(max_text_bytes) = .{},
    output: Excerpt(max_output_bytes) = .{},
    output_complete: bool = false,
};

pub const Goal = struct {
    source: Source,
    at: u64,
    text: Excerpt(max_request_bytes),
};

/// What a Talker request reads. A plain value: copies share nothing.
pub const Snapshot = struct {
    conversation: u64,
    revision: u64 = 0,
    goal: ?Goal = null,
    /// In the order the board first heard of each; only `fact_count` hold one.
    facts: [max_facts]Fact = @splat(.{}),
    fact_count: usize = 0,
    /// Facts and late reports the board left out since it began.
    omitted: u64 = 0,

    pub fn listed(self: *const Snapshot) []const Fact {
        return self.facts[0..self.fact_count];
    }
};

pub const Board = struct {
    view: Snapshot,
    /// The newest stamp of a fact the board dropped.
    floor: u64 = 0,

    pub fn init(conversation: u64) Board {
        return .{ .view = .{ .conversation = conversation } };
    }

    pub fn snapshot(self: *const Board) Snapshot {
        return self.view;
    }

    /// `tests/tla/task_snapshot/TaskSnapshot.tla` Faithful, NewestWins,
    /// LeftOutCounted, Bounded, ReadNeverWaits.
    pub fn record(self: *Board, report: Report) Outcome {
        if (report.conversation != self.view.conversation) return .foreign;
        if (!reportKeepsRules(report)) return .invalid;
        const final = isFinal(report.result);
        if (self.indexOf(report.kind, report.key)) |index| {
            const held = &self.view.facts[index];
            if (isFinal(held.result)) return .stale;
            if (!final and report.at <= held.at) return .stale;
            apply(held, report);
            self.view.revision += 1;
            return .recorded;
        }
        if (!final and report.at <= self.floor) {
            self.view.omitted += 1;
            self.view.revision += 1;
            return .omitted;
        }
        if (self.view.fact_count == max_facts) self.dropOne();
        const fact = &self.view.facts[self.view.fact_count];
        fact.* = .{ .kind = report.kind, .source = report.source, .key = .head(report.key) };
        apply(fact, report);
        self.view.fact_count += 1;
        self.view.revision += 1;
        return .recorded;
    }

    /// The latest request replaces the one before it.
    pub fn request(self: *Board, latest: Request) Outcome {
        if (latest.conversation != self.view.conversation) return .foreign;
        if (latest.at == 0 or latest.text.len == 0) return .invalid;
        if (latest.source != .user and latest.source != .parent) return .invalid;
        if (self.view.goal) |goal| if (latest.at <= goal.at) return .stale;
        self.view.goal = .{ .source = latest.source, .at = latest.at, .text = .head(latest.text) };
        self.view.goal.?.text.cut = self.view.goal.?.text.cut or latest.text_cut;
        self.view.revision += 1;
        return .recorded;
    }

    /// The turn ended at stamp `at`: each tool call still open from before
    /// it ends with no result. Commands and subagents outlive a turn, so
    /// their sources report how they end
    /// (`tests/tla/task_snapshot/TaskSnapshot.tla` Faithful).
    pub fn endTurn(self: *Board, conversation: u64, at: u64) Outcome {
        if (conversation != self.view.conversation) return .foreign;
        if (at == 0) return .invalid;
        var changed = false;
        for (self.view.facts[0..self.view.fact_count]) |*fact| {
            if (fact.kind != .tool or hasEnded(fact.result)) continue;
            if (fact.at >= at) continue;
            fact.result = .unknown;
            fact.at = at;
            changed = true;
        }
        if (changed) self.view.revision += 1;
        return .recorded;
    }

    fn indexOf(self: *const Board, kind: Kind, key: []const u8) ?usize {
        for (self.view.facts[0..self.view.fact_count], 0..) |fact, index| {
            if (fact.kind == kind and std.mem.eql(u8, fact.key.text(), key)) return index;
        }
        return null;
    }

    /// Drops the oldest fact that ended, or else the oldest, and remembers
    /// its stamp so a late report cannot bring back what it replaced
    /// (`tests/tla/task_snapshot/TaskSnapshot.tla` NewestWins).
    fn dropOne(self: *Board) void {
        const facts = self.view.facts[0..self.view.fact_count];
        const victim = oldestIndex(facts, true) orelse oldestIndex(facts, false).?;
        self.floor = @max(self.floor, facts[victim].at);
        @memmove(facts[victim .. facts.len - 1], facts[victim + 1 ..]);
        facts[facts.len - 1] = .{};
        self.view.fact_count -= 1;
        self.view.omitted += 1;
    }
};

/// The first fact with the smallest stamp, among those that ended when
/// `ended_only` is set.
fn oldestIndex(facts: []const Fact, ended_only: bool) ?usize {
    var oldest: ?usize = null;
    for (facts, 0..) |fact, index| {
        if (ended_only and !hasEnded(fact.result)) continue;
        if (oldest == null or fact.at < facts[oldest.?].at) oldest = index;
    }
    return oldest;
}

fn apply(fact: *Fact, report: Report) void {
    fact.result = report.result;
    fact.at = report.at;
    fact.exit_code = report.exit_code;
    if (report.text.len > 0) {
        fact.text = .head(report.text);
        fact.text.cut = fact.text.cut or report.text_cut;
    }
    if (report.output.len > 0) {
        fact.output = .tail(report.output);
        fact.output.cut = fact.output.cut or report.output_cut;
    }
    fact.output_complete = report.output_complete;
}

fn reportKeepsRules(report: Report) bool {
    if (report.at == 0) return false;
    if (report.key.len == 0 or report.key.len > max_key_bytes) return false;
    if (report.source != sourceOf(report.kind)) return false;
    if (report.result == .proposed and report.kind != .tool) return false;
    if (report.kind != .command) return report.exit_code == null;
    return switch (report.result) {
        .confirmed => report.exit_code == @as(?i64, 0),
        .failed => report.exit_code != @as(?i64, 0),
        .proposed, .running, .unknown => report.exit_code == null,
    };
}

/// Each kind of fact has one source: a subagent reports itself, and the
/// conversation's own agent makes its tool calls and commands.
fn sourceOf(kind: Kind) Source {
    return switch (kind) {
        .tool, .command => .agent,
        .subagent => .child,
    };
}

fn isFinal(result: Result) bool {
    return result == .confirmed or result == .failed;
}

fn hasEnded(result: Result) bool {
    return result == .unknown or isFinal(result);
}

/// The longest start of `text` within `cap` bytes that ends at a UTF-8
/// boundary.
fn headLen(text: []const u8, cap: usize) usize {
    if (text.len <= cap) return text.len;
    var len = cap;
    while (len > 0 and isContinuation(text[len])) len -= 1;
    return len;
}

/// Where the longest end of `text` within `cap` bytes starts at a UTF-8
/// boundary.
fn tailStart(text: []const u8, cap: usize) usize {
    if (text.len <= cap) return 0;
    var start = text.len - cap;
    while (start < text.len and isContinuation(text[start])) start += 1;
    return start;
}

fn isContinuation(byte: u8) bool {
    return byte & 0b1100_0000 == 0b1000_0000;
}

const test_conversation: u64 = 1;

fn command(at: u64, key: []const u8, result: Result, exit_code: ?i64) Report {
    return .{
        .conversation = test_conversation,
        .at = at,
        .kind = .command,
        .source = .agent,
        .key = key,
        .result = result,
        .exit_code = exit_code,
        .text = "bun test tests/db.test.ts",
    };
}

fn tool(at: u64, key: []const u8, result: Result) Report {
    return .{ .conversation = test_conversation, .at = at, .kind = .tool, .source = .agent, .key = key, .result = result, .text = "edit_file src/db.ts" };
}

fn factOf(snapshot: *const Snapshot, key: []const u8) ?Fact {
    for (snapshot.listed()) |fact| {
        if (std.mem.eql(u8, fact.key.text(), key)) return fact;
    }
    return null;
}

fn expectResult(board: *const Board, key: []const u8, expected: ?Result) !void {
    const snapshot = board.snapshot();
    const fact = factOf(&snapshot, key);
    try std.testing.expectEqual(expected, if (fact) |found| found.result else null);
}

test "a running test stays pending through silence, output, and a turn's end, and passes only on exit code 0" {
    var board: Board = .init(test_conversation);
    try std.testing.expectEqual(Outcome.recorded, board.record(command(1, "shell-1", .running, null)));
    var output = command(2, "shell-1", .running, null);
    output.output = "3 pass\n";
    try std.testing.expectEqual(Outcome.recorded, board.record(output));
    try std.testing.expectEqual(Outcome.recorded, board.endTurn(test_conversation, 3));
    try expectResult(&board, "shell-1", .running);

    try std.testing.expectEqual(Outcome.invalid, board.record(command(4, "shell-1", .confirmed, null)));
    try std.testing.expectEqual(Outcome.invalid, board.record(command(4, "shell-1", .confirmed, 1)));
    try std.testing.expectEqual(Outcome.invalid, board.record(command(4, "shell-1", .failed, 0)));
    // Only a command that ended has an exit code.
    try std.testing.expectEqual(Outcome.invalid, board.record(command(4, "shell-1", .running, 0)));
    try std.testing.expectEqual(Outcome.invalid, board.record(command(4, "shell-1", .unknown, 1)));
    try expectResult(&board, "shell-1", .running);

    try std.testing.expectEqual(Outcome.recorded, board.record(command(4, "shell-1", .confirmed, 0)));
    try expectResult(&board, "shell-1", .confirmed);
    const snapshot = board.snapshot();
    try std.testing.expectEqualStrings("3 pass\n", factOf(&snapshot, "shell-1").?.output.text());
}

test "a turn's end marks open tool calls unknown, never confirmed, and a later result still lands" {
    var board: Board = .init(test_conversation);
    _ = board.record(tool(1, "call-1", .proposed));
    _ = board.record(tool(2, "call-2", .running));
    _ = board.record(tool(3, "call-3", .running));
    _ = board.record(tool(4, "call-3", .confirmed));
    try std.testing.expectEqual(Outcome.recorded, board.endTurn(test_conversation, 5));
    try expectResult(&board, "call-1", .unknown);
    try expectResult(&board, "call-2", .unknown);
    try expectResult(&board, "call-3", .confirmed);

    // A running report sent before the turn ended changes nothing; the
    // final result its source sent then still lands.
    try std.testing.expectEqual(Outcome.stale, board.record(tool(2, "call-2", .running)));
    try std.testing.expectEqual(Outcome.recorded, board.record(tool(2, "call-2", .failed)));
    try expectResult(&board, "call-2", .failed);
}

test "two conversations never mix" {
    var first: Board = .init(1);
    var second: Board = .init(2);
    var report = command(1, "shell-1", .running, null);
    report.conversation = 2;
    try std.testing.expectEqual(Outcome.foreign, first.record(report));
    try std.testing.expectEqual(Outcome.recorded, second.record(report));
    try std.testing.expectEqual(Outcome.foreign, first.endTurn(2, 2));
    try std.testing.expectEqual(Outcome.foreign, first.request(.{ .conversation = 2, .at = 3, .source = .user, .text = "Fix the login page" }));

    const untouched = first.snapshot();
    try std.testing.expectEqual(@as(usize, 0), untouched.fact_count);
    try std.testing.expectEqual(@as(u64, 0), untouched.revision);
    try std.testing.expectEqual(@as(?Goal, null), untouched.goal);
    try std.testing.expectEqual(@as(u64, 2), second.snapshot().conversation);
}

test "an older report never replaces a newer result, and a final result stays" {
    var board: Board = .init(test_conversation);
    _ = board.record(command(3, "shell-1", .running, null));
    try std.testing.expectEqual(Outcome.stale, board.record(command(3, "shell-1", .running, null)));
    try std.testing.expectEqual(Outcome.stale, board.record(command(2, "shell-1", .running, null)));
    try std.testing.expectEqual(Outcome.recorded, board.record(command(5, "shell-1", .failed, 1)));
    try std.testing.expectEqual(Outcome.stale, board.record(command(6, "shell-1", .running, null)));
    try std.testing.expectEqual(Outcome.stale, board.record(command(7, "shell-1", .confirmed, 0)));
    try expectResult(&board, "shell-1", .failed);

    try std.testing.expectEqual(Outcome.recorded, board.request(.{ .conversation = test_conversation, .at = 9, .source = .user, .text = "Use Postgres instead." }));
    try std.testing.expectEqual(Outcome.stale, board.request(.{ .conversation = test_conversation, .at = 8, .source = .user, .text = "Use SQLite." }));
    try std.testing.expectEqualStrings("Use Postgres instead.", board.snapshot().goal.?.text.text());
}

test "a snapshot keeps its facts while the board changes" {
    var board: Board = .init(test_conversation);
    _ = board.record(command(1, "shell-1", .running, null));
    const before = board.snapshot();
    const kept = before;
    _ = board.record(command(2, "shell-1", .confirmed, 0));
    for (0..max_facts + 2) |index| {
        var key_buffer: [16]u8 = undefined;
        const key = std.mem.print(&key_buffer, "call-{d}", .{index}) catch unreachable;
        _ = board.record(tool(3 + index, key, .running));
    }
    try std.testing.expectEqualDeep(kept, before);
    try std.testing.expectEqual(Result.running, factOf(&before, "shell-1").?.result);
    try std.testing.expect(board.snapshot().revision > before.revision);
}

test "a full board drops its oldest ended fact first, counts it, and never waits" {
    var board: Board = .init(test_conversation);
    var key_buffer: [16]u8 = undefined;
    for (0..max_facts) |index| {
        const key = std.mem.print(&key_buffer, "shell-{d}", .{index}) catch unreachable;
        try std.testing.expectEqual(Outcome.recorded, board.record(command(1 + index, key, .running, null)));
    }
    _ = board.record(command(100, "shell-5", .confirmed, 0));
    try std.testing.expectEqual(Outcome.recorded, board.record(command(101, "shell-new", .running, null)));
    try expectResult(&board, "shell-5", null);
    try expectResult(&board, "shell-0", .running);
    try std.testing.expectEqual(@as(u64, 1), board.snapshot().omitted);

    // Full of open facts, the oldest goes.
    try std.testing.expectEqual(Outcome.recorded, board.record(command(102, "shell-newer", .running, null)));
    try expectResult(&board, "shell-0", null);
    try std.testing.expectEqual(@as(u64, 2), board.snapshot().omitted);
    try std.testing.expectEqual(max_facts, board.snapshot().fact_count);

    // A late report about a dropped fact, older than the newest drop, is
    // left out and counted; its final result still lands.
    try std.testing.expectEqual(Outcome.omitted, board.record(command(50, "shell-0", .running, null)));
    try expectResult(&board, "shell-0", null);
    try std.testing.expectEqual(@as(u64, 3), board.snapshot().omitted);
    try std.testing.expectEqual(Outcome.recorded, board.record(command(51, "shell-0", .failed, 2)));
    try expectResult(&board, "shell-0", .failed);
}

test "texts are cut to their caps at a UTF-8 boundary, and the cut is marked" {
    var board: Board = .init(test_conversation);
    var long_command: [max_text_bytes + 10]u8 = @splat('a');
    // A two-byte character across the cap stays whole or goes whole.
    long_command[max_text_bytes - 1] = 0xc3;
    long_command[max_text_bytes] = 0xa9;
    var long_output: [max_output_bytes * 3]u8 = @splat('o');
    @memcpy(long_output[long_output.len - 4 ..], "done");
    long_output[long_output.len - max_output_bytes - 1] = 0xc3;
    long_output[long_output.len - max_output_bytes] = 0xa9;
    var report = command(1, "shell-1", .running, null);
    report.text = &long_command;
    report.output = &long_output;
    try std.testing.expectEqual(Outcome.recorded, board.record(report));

    const snapshot = board.snapshot();
    const fact = factOf(&snapshot, "shell-1").?;
    try std.testing.expectEqual(max_text_bytes - 1, fact.text.text().len);
    try std.testing.expect(fact.text.cut);
    try std.testing.expect(std.unicode.utf8ValidateSlice(fact.text.text()));
    try std.testing.expectEqual(max_output_bytes - 1, fact.output.text().len);
    try std.testing.expect(fact.output.cut);
    try std.testing.expect(std.mem.endsWith(u8, fact.output.text(), "done"));
    try std.testing.expect(!fact.output_complete);

    var long_request: [max_request_bytes * 2]u8 = @splat('r');
    try std.testing.expectEqual(Outcome.recorded, board.request(.{ .conversation = test_conversation, .at = 2, .source = .user, .text = &long_request }));
    try std.testing.expect(board.snapshot().goal.?.text.cut);
    try std.testing.expectEqual(max_request_bytes, board.snapshot().goal.?.text.text().len);
}

test "each source keeps its own kind of fact" {
    var board: Board = .init(test_conversation);
    var child_command = command(1, "shell-1", .running, null);
    child_command.source = .child;
    try std.testing.expectEqual(Outcome.invalid, board.record(child_command));
    var user_tool = tool(1, "call-1", .running);
    user_tool.source = .user;
    try std.testing.expectEqual(Outcome.invalid, board.record(user_tool));
    const agent_subagent: Report = .{ .conversation = test_conversation, .at = 1, .kind = .subagent, .source = .agent, .key = "frontend", .result = .running };
    try std.testing.expectEqual(Outcome.invalid, board.record(agent_subagent));
    try std.testing.expectEqual(Outcome.invalid, board.request(.{ .conversation = test_conversation, .at = 1, .source = .child, .text = "done" }));
    try std.testing.expectEqual(Outcome.invalid, board.request(.{ .conversation = test_conversation, .at = 1, .source = .agent, .text = "next" }));

    var child_subagent = agent_subagent;
    child_subagent.source = .child;
    try std.testing.expectEqual(Outcome.recorded, board.record(child_subagent));
    try std.testing.expectEqual(Outcome.recorded, board.request(.{ .conversation = test_conversation, .at = 2, .source = .parent, .text = "Check the frontend" }));
    const snapshot = board.snapshot();
    try std.testing.expectEqual(Source.child, factOf(&snapshot, "frontend").?.source);
    try std.testing.expectEqual(Source.parent, snapshot.goal.?.source);
    try std.testing.expectEqual(@as(usize, 1), snapshot.fact_count);
}

test "a report that breaks the rules changes nothing" {
    var board: Board = .init(test_conversation);
    var too_long_key: [max_key_bytes + 1]u8 = @splat('k');
    try std.testing.expectEqual(Outcome.invalid, board.record(tool(1, &too_long_key, .running)));
    try std.testing.expectEqual(Outcome.invalid, board.record(tool(1, "", .running)));
    try std.testing.expectEqual(Outcome.invalid, board.record(tool(0, "call-1", .running)));
    try std.testing.expectEqual(Outcome.invalid, board.record(command(1, "shell-1", .proposed, null)));
    var tool_with_code = tool(1, "call-1", .confirmed);
    tool_with_code.exit_code = 0;
    try std.testing.expectEqual(Outcome.invalid, board.record(tool_with_code));
    try std.testing.expectEqual(Outcome.invalid, board.request(.{ .conversation = test_conversation, .at = 1, .source = .user, .text = "" }));
    try std.testing.expectEqual(Outcome.invalid, board.endTurn(test_conversation, 0));
    try std.testing.expectEqualDeep(Board.init(test_conversation), board);
}

test "the same key under two kinds is two facts" {
    var board: Board = .init(test_conversation);
    _ = board.record(command(1, "frontend", .running, null));
    const subagent: Report = .{ .conversation = test_conversation, .at = 2, .kind = .subagent, .source = .child, .key = "frontend", .result = .confirmed };
    try std.testing.expectEqual(Outcome.recorded, board.record(subagent));
    try std.testing.expectEqual(@as(usize, 2), board.snapshot().fact_count);
    try expectResult(&board, "frontend", .running);
}
