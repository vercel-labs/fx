//! Drives the task snapshot board (`src/core/task_snapshot/`) and its
//! publication through live steering (`src/core/live_steering/`) for the
//! TLA+ driver in this folder. It reads one JSON operation per line from the
//! file named by its third argument and writes one JSON result per operation
//! to the file named by its fourth.
//!
//! The lab plays the host's part for two conversations: it reports facts to
//! a board, ends a turn, copies a board and reports the copy's revision to
//! that conversation's live steering state, and keeps the copy a Talker
//! request read. It keeps as many numbered copies of everything it holds as
//! the driver asks for, since every part is a plain value, so the driver can
//! step from any state it reached before. A fact's key names its kind and
//! conversation as `TaskSnapshot.tla`'s layouts do.
const std = @import("std");
const task_snapshot = @import("task_snapshot");
const live_steering = @import("live_steering");

const conversation_count = 2;
const turn: u64 = 1;

const Op = struct {
    op: []const u8,
    c: u64 = 1,
    k: []const u8 = "",
    r: []const u8 = "",
    at: u64 = 0,
    slot: usize = 0,
    /// Whether the driver checks this step's result; the others answer
    /// with an empty result.
    check: bool = false,
};

const FactOut = struct { k: []const u8, r: []const u8, at: u64 };
const ViewOut = struct { facts: []const FactOut, omitted: u64, rev: u64 };
const BoardOut = struct { facts: []const FactOut, floor: u64, omitted: u64, rev: u64 };

const Result = struct {
    @"error": ?[]const u8 = null,
    boards: []const BoardOut = &.{},
    published: []const ViewOut = &.{},
    held: []const ViewOut = &.{},
};

const Conversation = struct {
    board: task_snapshot.Board,
    steering: live_steering.State = .{},
    published: ?task_snapshot.Snapshot = null,
    held: ?task_snapshot.Snapshot = null,
};

const Lab = struct {
    conversations: [conversation_count]Conversation = .{
        .{ .board = .init(1) },
        .{ .board = .init(2) },
    },

    fn of(lab: *Lab, conversation: u64) ?*Conversation {
        if (conversation == 0 or conversation > conversation_count) return null;
        return &lab.conversations[conversation - 1];
    }
};

fn is(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn kindOf(key: []const u8) task_snapshot.Kind {
    if (is(key, "a") or is(key, "y")) return .tool;
    if (is(key, "s")) return .subagent;
    return .command;
}

fn ownerOf(key: []const u8) u64 {
    return if (is(key, "x") or is(key, "y")) 2 else 1;
}

fn sourceOf(kind: task_snapshot.Kind) task_snapshot.Source {
    return if (kind == .subagent) .child else .agent;
}

fn exitCodeOf(kind: task_snapshot.Kind, result: task_snapshot.Result) ?i64 {
    if (kind != .command) return null;
    return switch (result) {
        .confirmed => 0,
        .failed => 1,
        else => null,
    };
}

fn outcomeName(outcome: task_snapshot.Outcome) ?[]const u8 {
    return switch (outcome) {
        .recorded => null,
        // The model names both as a report the board did not take.
        .stale, .omitted => "stale",
        .foreign => "foreign",
        .invalid => "invalid",
    };
}

/// Board `op.c` reads a report about `op.k`, which belongs to its owner's
/// conversation: a report to another board is the host's mistake.
fn record(lab: *Lab, op: Op) ?[]const u8 {
    const target = lab.of(op.c) orelse return "lab: no such conversation";
    const result = std.meta.stringToEnum(task_snapshot.Result, op.r) orelse return "lab: no such result";
    const kind = kindOf(op.k);
    return outcomeName(target.board.record(.{
        .conversation = ownerOf(op.k),
        .at = op.at,
        .kind = kind,
        .source = sourceOf(kind),
        .key = op.k,
        .result = result,
        .exit_code = exitCodeOf(kind, result),
        .text = op.k,
    }));
}

/// Reports `copy`'s revision to live steering, and keeps the copy when live
/// steering takes it.
fn publish(target: *Conversation, copy: task_snapshot.Snapshot) ?[]const u8 {
    const decision = target.steering.step(.{ .turn = turn, .payload = .{ .observe = .{
        .snapshot = copy.revision,
        .revision = copy.revision,
    } } });
    if (decision.@"error") |kind| return @tagName(kind);
    target.published = copy;
    return null;
}

/// A Talker request reads its own copy of what live steering holds.
fn consult(target: *Conversation) ?[]const u8 {
    const published = target.published orelse {
        target.held = null;
        return null;
    };
    if (target.steering.snapshot != published.revision or target.steering.revision != published.revision) {
        return "lab: live steering holds another snapshot than the published one";
    }
    target.held = published;
    return null;
}

fn empty(conversation: u64) task_snapshot.Snapshot {
    return .{ .conversation = conversation };
}

fn run(lab: *Lab, copies: []Lab, op: Op) ?[]const u8 {
    if (is(op.op, "load")) {
        lab.* = copies[op.slot];
        return null;
    }
    if (is(op.op, "save")) {
        copies[op.slot] = lab.*;
        return null;
    }
    if (is(op.op, "record")) return record(lab, op);
    const target = lab.of(op.c) orelse return "lab: no such conversation";
    if (is(op.op, "end_turn")) return outcomeName(target.board.endTurn(op.c, op.at));
    if (is(op.op, "publish")) return publish(target, target.board.snapshot());
    if (is(op.op, "consult")) return consult(target);
    if (is(op.op, "publish_held")) return publish(target, target.held orelse empty(op.c));
    return "lab: unknown operation";
}

fn factsOut(arena: std.mem.Allocator, snapshot: *const task_snapshot.Snapshot) ![]const FactOut {
    const listed = snapshot.listed();
    const facts = try arena.alloc(FactOut, listed.len);
    for (facts, listed) |*out, fact| {
        out.* = .{ .k = try arena.dupe(u8, fact.key.text()), .r = @tagName(fact.result), .at = fact.at };
    }
    return facts;
}

fn viewOut(arena: std.mem.Allocator, snapshot: ?task_snapshot.Snapshot, conversation: u64) !ViewOut {
    const copy = snapshot orelse empty(conversation);
    return .{ .facts = try factsOut(arena, &copy), .omitted = copy.omitted, .rev = copy.revision };
}

fn describe(arena: std.mem.Allocator, lab: *const Lab, result: *Result) !void {
    const boards = try arena.alloc(BoardOut, conversation_count);
    const published = try arena.alloc(ViewOut, conversation_count);
    const held = try arena.alloc(ViewOut, conversation_count);
    for (lab.conversations, 0..) |conversation, index| {
        const view = conversation.board.snapshot();
        boards[index] = .{
            .facts = try factsOut(arena, &view),
            .floor = conversation.board.floor,
            .omitted = view.omitted,
            .rev = view.revision,
        };
        published[index] = try viewOut(arena, conversation.published, index + 1);
        held[index] = try viewOut(arena, conversation.held, index + 1);
    }
    result.boards = boards;
    result.published = published;
    result.held = held;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) {
        std.debug.print("usage: task_snapshot_lab <copies> <ops.jsonl> <results.jsonl>\n", .{});
        std.process.exit(2);
    }
    const copy_count = try std.fmt.parseInt(usize, args[1], 10);
    const ops = try std.Io.Dir.cwd().readFileAlloc(io, args[2], arena, .limited(1 << 30));
    var file = try std.Io.Dir.cwd().createFile(io, args[3], .{});
    defer file.close(io);
    var buffer: [1 << 16]u8 = undefined;
    var file_writer = file.writer(io, &buffer);
    const out = &file_writer.interface;

    const copies = try init.gpa.alloc(Lab, copy_count);
    defer init.gpa.free(copies);
    var lab: Lab = .{};
    var lines = std.mem.splitScalar(u8, ops, '\n');
    var scratch: std.heap.ArenaAllocator = .init(init.gpa);
    defer scratch.deinit();
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        _ = scratch.reset(.retain_capacity);
        const line_arena = scratch.allocator();
        const op = try std.json.parseFromSliceLeaky(Op, line_arena, line, .{ .ignore_unknown_fields = true });
        if (op.slot >= copy_count) return error.TooManyCopies;
        var result: Result = .{ .@"error" = run(&lab, copies, op) };
        if (op.check) try describe(line_arena, &lab, &result);
        try std.json.Stringify.value(result, .{}, out);
        try out.writeByte('\n');
    }
    try out.flush();
}
