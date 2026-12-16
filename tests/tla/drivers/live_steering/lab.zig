//! Drives the live steering module (`src/core/live_steering/`) for the TLA+
//! driver in this folder. It reads one JSON operation per line from the file
//! named by its first argument and writes one JSON result per operation to
//! the file named by its second.
//!
//! The lab plays the host's part around the module and knows nothing about
//! the model: it keeps each input's Talker attempt, the inputs a close saved,
//! and as many numbered copies of everything it holds as the driver asks
//! for, since the state is a plain value, so the driver can step from any
//! state it reached before. Input n
//! has text 100 + n, reply 200 + n, question 300 + n, answer 400 + n, and
//! request 500 + n, as the module's fixtures do.
const std = @import("std");
const live_steering = @import("live_steering");

const turn: u64 = 1;
const route: live_steering.Id = 7;
const input_bytes: usize = 1;
const max_input_id: usize = 16;

const Op = struct {
    op: []const u8,
    input: live_steering.Id = 0,
    intent: []const u8 = "",
    slot: usize = 0,
};

const EffectOut = struct { e: []const u8, i: live_steering.Id };

const Result = struct {
    @"error": ?[]const u8 = null,
    effects: []const EffectOut = &.{},
    phases: []const []const u8 = &.{},
};

const Lab = struct {
    state: live_steering.State = .{},
    attempts: [max_input_id]?live_steering.Id = @splat(null),
    saves: [live_steering.max_effects]live_steering.Save = undefined,
    save_count: usize = 0,

    fn step(lab: *Lab, payload: live_steering.Payload, input: ?live_steering.Id) live_steering.Decision {
        const decision = lab.state.step(.{ .turn = turn, .input = input, .payload = payload });
        for (decision.effects[0..decision.effect_count]) |effect| switch (effect) {
            .consult => |consult| lab.attempts[consult.input] = consult.attempt,
            .save => |save| {
                lab.saves[lab.save_count] = save;
                lab.save_count += 1;
            },
            else => {},
        };
        return decision;
    }

    /// A new fx process restores what the close saved, one input at a time.
    fn restart(lab: *Lab, arena: std.mem.Allocator, effects: *std.ArrayList(EffectOut)) !?[]const u8 {
        const saves = lab.saves;
        const save_count = lab.save_count;
        lab.* = .{};
        for (saves[0..save_count]) |save| {
            const decision = lab.step(.{ .@"resume" = .{
                .checkpoint = 1,
                .text = save.text,
                .bytes = save.bytes,
                .stage = save.stage,
                .question = save.question,
                .answer = save.answer,
            } }, save.input);
            if (decision.@"error") |kind| return @tagName(kind);
            try appendEffects(arena, effects, decision);
        }
        return null;
    }
};

fn effectOut(effect: live_steering.Effect) EffectOut {
    return switch (effect) {
        .receipt => |input| .{ .e = "receipt", .i = input },
        .consult => |consult| .{ .e = "consult", .i = consult.input },
        .show => |show| .{ .e = "show", .i = show.input },
        .ask => |ask| .{ .e = "ask", .i = ask.input },
        .post => |post| .{ .e = "post", .i = post.input },
        .notice => |notice| .{ .e = "notice", .i = notice.input },
        .cancel_owned => .{ .e = "cancel_owned", .i = 0 },
        .save => |save| .{ .e = "save", .i = save.input },
    };
}

fn appendEffects(arena: std.mem.Allocator, effects: *std.ArrayList(EffectOut), decision: live_steering.Decision) !void {
    for (decision.effects[0..decision.effect_count]) |effect| try effects.append(arena, effectOut(effect));
}

fn phasesOf(arena: std.mem.Allocator, state: *const live_steering.State, inputs: usize) ![]const []const u8 {
    const phases = try arena.alloc([]const u8, inputs);
    for (phases, 1..) |*phase, input| {
        phase.* = "absent";
        for (state.slots) |slot| {
            if (slot.phase != .free and slot.input == input) phase.* = @tagName(slot.phase);
        }
    }
    return phases;
}

fn is(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn payloadFor(lab: *Lab, op: Op) ?live_steering.Payload {
    const input = op.input;
    if (is(op.op, "accept")) return .{ .accept = .{ .text = 100 + input, .bytes = input_bytes } };
    if (is(op.op, "admit")) return .{ .admit = .{ .route = route } };
    if (is(op.op, "refuse")) return .refuse;
    if (is(op.op, "withdraw")) return .withdraw;
    if (is(op.op, "reviewed") or is(op.op, "late_reply")) {
        const intent = std.meta.stringToEnum(live_steering.Intent, op.intent) orelse return null;
        const reply = if (intent == .clarify) 300 + input else 200 + input;
        return .{ .reviewed = .{ .attempt = lab.attempts[input] orelse return null, .intent = intent, .reply = reply, .revision = 0 } };
    }
    if (is(op.op, "failed")) return .{ .failed = .{ .attempt = lab.attempts[input] orelse return null, .reason = .timeout } };
    if (is(op.op, "post_failed")) return .{ .failed = .{ .reason = .storage } };
    if (is(op.op, "answer")) return .{ .answer = .{ .question = 300 + input, .answer = 400 + input } };
    if (is(op.op, "dismiss")) return .{ .dismiss = 300 + input };
    if (is(op.op, "taken")) return .{ .taken = .{ .request = 500 + input } };
    if (is(op.op, "confirmed")) return .{ .confirmed = .{ .request = 500 + input } };
    if (is(op.op, "cancel")) return .cancel;
    if (is(op.op, "finish")) return .finish;
    if (is(op.op, "close")) return .close;
    return null;
}

/// Events that name their input in `Event.input`; replies and answers name
/// an attempt or a question instead.
fn namesInput(op: []const u8) bool {
    return !(is(op, "answer") or is(op, "dismiss") or is(op, "cancel") or is(op, "finish") or is(op, "close"));
}

fn run(lab: *Lab, copies: []Lab, op: Op, arena: std.mem.Allocator, result: *Result) !void {
    if (is(op.op, "load")) {
        lab.* = copies[op.slot];
        return;
    }
    if (is(op.op, "save")) {
        copies[op.slot] = lab.*;
        return;
    }
    var effects: std.ArrayList(EffectOut) = .empty;
    if (is(op.op, "restart")) {
        result.@"error" = try lab.restart(arena, &effects);
        result.effects = effects.items;
        return;
    }
    const payload = payloadFor(lab, op) orelse {
        result.@"error" = "lab: unknown operation or no attempt for the input";
        return;
    };
    const decision = lab.step(payload, if (namesInput(op.op)) op.input else null);
    if (decision.@"error") |kind| result.@"error" = @tagName(kind);
    try appendEffects(arena, &effects, decision);
    result.effects = effects.items;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 5) {
        std.debug.print("usage: live_steering_lab <inputs> <copies> <ops.jsonl> <results.jsonl>\n", .{});
        std.process.exit(2);
    }
    const inputs = try std.fmt.parseInt(usize, args[1], 10);
    if (inputs >= max_input_id) return error.TooManyInputs;
    const copy_count = try std.fmt.parseInt(usize, args[2], 10);
    const ops = try std.Io.Dir.cwd().readFileAlloc(io, args[3], arena, .limited(1 << 30));
    var file = try std.Io.Dir.cwd().createFile(io, args[4], .{});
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
        var result: Result = .{};
        try run(&lab, copies, op, line_arena, &result);
        result.phases = try phasesOf(line_arena, &lab.state, inputs);
        try std.json.Stringify.value(result, .{}, out);
        try out.writeByte('\n');
    }
    try out.flush();
}
