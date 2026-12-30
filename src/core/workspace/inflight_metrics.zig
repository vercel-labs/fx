//! The model requests and tool calls running now, for `/trace`. A call's
//! network and tool records are written only when it settles, so without
//! this table a trace taken during a held request or a long command shows no
//! call at all. Each entry names its owner, what it runs, when it started,
//! and, for a model request, when output first came and last came, and its
//! deadline. It keeps no prompt, argument, or output text.

const builtin = @import("builtin");
const std = @import("std");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const sort_utils = @import("../shared/sort_utils.zig");

/// Calls tracked at once. A call that starts while the table is full is not
/// tracked, and the trace counts it as omitted.
pub const capacity: usize = 32;
const max_name_len: usize = 64;
const max_call_id_len: usize = 128;

const Kind = enum(u8) { model_request, tool_call };

pub const Call = struct {
    kind: Kind = .model_request,
    chat: u64 = 0,
    subagent_id: u64 = 0,
    turn_id: u64 = 0,
    step_id: u64 = 0,
    try_number: u16 = 0,
    started_at_ms: i64 = 0,
    /// When the request's first output came; 0 while it waits for it.
    first_output_at_ms: i64 = 0,
    /// When the request last streamed anything; 0 while nothing came.
    last_progress_at_ms: i64 = 0,
    /// When the request gives up; 0 for one with no deadline of its own.
    deadline_at_ms: i64 = 0,
    name_buf: [max_name_len]u8 = @splat(0),
    name_len: u8 = 0,
    call_id_buf: [max_call_id_len]u8 = @splat(0),
    call_id_len: u8 = 0,

    /// The request's model, or the tool's name.
    pub fn name(self: *const Call) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    /// The provider's id of the tool call; empty for a model request.
    pub fn callId(self: *const Call) []const u8 {
        return self.call_id_buf[0..self.call_id_len];
    }
};

pub const Begin = struct {
    kind: Kind,
    chat: u64 = 0,
    subagent_id: u64 = 0,
    turn_id: u64 = 0,
    step_id: u64 = 0,
    try_number: u16 = 0,
    name: []const u8,
    call_id: []const u8 = "",
    started_at_ms: i64,
    deadline_at_ms: i64 = 0,
};

/// One tracked call. Its generation tells a slot's later call apart, so a
/// late progress or end for an ended call changes nothing.
pub const Ticket = struct { slot: u8, generation: u32 };

const Slot = struct {
    generation: u32 = 0,
    used: bool = false,
    call: Call = .{},
};

var mutex: std.Io.Mutex = .init;
var slots: [capacity]Slot = std.mem.zeroes([capacity]Slot);
var untracked: u64 = 0;

/// Starts tracking a call. Null when the table is full.
pub fn begin(input: Begin) ?Ticket {
    var call: Call = .{
        .kind = input.kind,
        .chat = input.chat,
        .subagent_id = input.subagent_id,
        .turn_id = input.turn_id,
        .step_id = input.step_id,
        .try_number = input.try_number,
        .started_at_ms = input.started_at_ms,
        .deadline_at_ms = input.deadline_at_ms,
    };
    const name_text = text_utils.utf8PrefixByBytes(input.name, max_name_len);
    @memcpy(call.name_buf[0..name_text.len], name_text);
    call.name_len = @intCast(name_text.len);
    const call_id_text = text_utils.utf8PrefixByBytes(input.call_id, max_call_id_len);
    @memcpy(call.call_id_buf[0..call_id_text.len], call_id_text);
    call.call_id_len = @intCast(call_id_text.len);

    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    for (&slots, 0..) |*slot, index| {
        if (slot.used) continue;
        slot.generation +%= 1;
        slot.used = true;
        slot.call = call;
        return .{ .slot = @intCast(index), .generation = slot.generation };
    }
    untracked +|= 1;
    return null;
}

/// Notes that a tracked request streamed something at `at_ms`; `output` says
/// it was the reply's own text, reasoning, or tool call, not keep-alive data.
pub fn progress(ticket: ?Ticket, at_ms: i64, output: bool) void {
    const held = ticket orelse return;
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    const slot = &slots[held.slot];
    if (!slot.used or slot.generation != held.generation) return;
    slot.call.last_progress_at_ms = at_ms;
    if (output and slot.call.first_output_at_ms == 0) slot.call.first_output_at_ms = at_ms;
}

/// Stops tracking a call.
pub fn end(ticket: ?Ticket) void {
    const held = ticket orelse return;
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    const slot = &slots[held.slot];
    if (slot.generation == held.generation) slot.used = false;
}

/// Copies the tracked calls into `out`, oldest first.
pub fn snapshot(out: []Call) usize {
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    var count: usize = 0;
    for (&slots) |*slot| {
        if (!slot.used or count == out.len) continue;
        out[count] = slot.call;
        count += 1;
    }
    sort_utils.sort(Call, out[0..count], {}, startedBefore);
    return count;
}

/// Calls that started while the table was full, since fx started.
pub fn untrackedCount() u64 {
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    return untracked;
}

fn startedBefore(_: void, a: Call, b: Call) bool {
    return a.started_at_ms < b.started_at_ms;
}

pub fn resetForTest() void {
    if (comptime !builtin.is_test) @compileError("resetForTest is test-only");
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    for (&slots) |*slot| slot.used = false;
    untracked = 0;
}

const testing = std.testing;

test "a call is listed from its start to its end, and a stale ticket changes nothing" {
    resetForTest();
    defer resetForTest();
    const request = begin(.{ .kind = .model_request, .chat = 4, .turn_id = 2, .step_id = 3, .try_number = 1, .name = "openai/gpt-5", .started_at_ms = 1_000, .deadline_at_ms = 61_000 });
    const tool = begin(.{ .kind = .tool_call, .chat = 4, .subagent_id = 7, .name = "shell", .call_id = "call_9", .started_at_ms = 900 });
    var calls: [capacity]Call = undefined;
    try testing.expectEqual(@as(usize, 2), snapshot(&calls));
    // Oldest first.
    try testing.expectEqualStrings("shell", calls[0].name());
    try testing.expectEqualStrings("call_9", calls[0].callId());
    try testing.expectEqual(@as(u64, 7), calls[0].subagent_id);
    try testing.expectEqual(@as(i64, 0), calls[1].first_output_at_ms);

    // Keep-alive data is progress but not output; the first output is kept.
    progress(request, 1_200, false);
    progress(request, 1_500, true);
    progress(request, 1_900, true);
    _ = snapshot(&calls);
    try testing.expectEqual(@as(i64, 1_500), calls[1].first_output_at_ms);
    try testing.expectEqual(@as(i64, 1_900), calls[1].last_progress_at_ms);
    try testing.expectEqual(@as(i64, 61_000), calls[1].deadline_at_ms);

    end(request);
    // A later call takes the slot; the ended call's ticket leaves it alone.
    const next = begin(.{ .kind = .model_request, .name = "m", .started_at_ms = 2_000 });
    progress(request, 2_500, true);
    end(request);
    try testing.expectEqual(@as(usize, 2), snapshot(&calls));
    try testing.expectEqual(@as(i64, 0), calls[1].last_progress_at_ms);
    end(next);
    end(tool);
    try testing.expectEqual(@as(usize, 0), snapshot(&calls));
}

test "a call that starts while the table is full is counted, not tracked" {
    resetForTest();
    defer resetForTest();
    var tickets: [capacity]?Ticket = undefined;
    for (&tickets, 0..) |*ticket, index| ticket.* = begin(.{ .kind = .tool_call, .name = "read_file", .started_at_ms = @intCast(index) });
    try testing.expectEqual(@as(?Ticket, null), begin(.{ .kind = .tool_call, .name = "one_more", .started_at_ms = 99 }));
    try testing.expectEqual(@as(u64, 1), untrackedCount());
    for (tickets) |ticket| end(ticket);
    try testing.expect(begin(.{ .kind = .tool_call, .name = "fits", .started_at_ms = 100 }) != null);
}
