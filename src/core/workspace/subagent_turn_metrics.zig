//! In-memory record of recent subagent turns, for `/trace`.
//!
//! Each subagent turn gets a new number (`debug_trace.nextSubagentId`), and a
//! tool call names only that number, as its trace record's `subagent_id`.
//! This ring keeps which subagent session each number ran for, with the
//! turn's model, effort, the start of its prompt, and how it ended, so the
//! report can say which subagent did what. Every agent's worker thread
//! records here, so one mutex guards the ring.

const builtin = @import("builtin");
const std = @import("std");
const build_options = @import("build_options");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const chat_totals = @import("../shared/chat_totals.zig");

/// `/trace` reports and subagent turn rings are unused in the libfx ACP kernel.
const enabled = !build_options.libfx_kernel;

pub const ring_capacity: usize = if (builtin.target.cpu.arch.isWasm()) 16 else 128;
const max_session_id_len: usize = 64;
const max_name_len: usize = 64;
pub const max_model_len: usize = 96;
const max_label_len: usize = 16;
/// Bytes kept of a turn's prompt: enough to say what the subagent was asked.
const max_prompt_len: usize = 240;

/// The outcome label of a turn that has not ended.
const running_label = "running";

pub const Turn = struct {
    subagent_id: u64 = 0,
    /// The chat at the top of the subagent's tree (`diagnostics.openChat`).
    chat: u64 = 0,
    started_at_ms: i64 = 0,
    /// Zero while the turn runs.
    ended_at_ms: i64 = 0,
    session_id_buf: [max_session_id_len]u8 = @splat(0),
    session_id_len: u8 = 0,
    name_buf: [max_name_len]u8 = @splat(0),
    name_len: u8 = 0,
    model_buf: [max_model_len]u8 = @splat(0),
    model_len: u8 = 0,
    effort_buf: [max_label_len]u8 = @splat(0),
    effort_len: u8 = 0,
    outcome_buf: [max_label_len]u8 = @splat(0),
    outcome_len: u8 = 0,
    prompt_buf: [max_prompt_len]u8 = @splat(0),
    prompt_len: u8 = 0,
    prompt_total_bytes: u32 = 0,

    /// The subagent's session ID: the name of its folder in the session store.
    pub fn sessionId(self: *const Turn) []const u8 {
        return self.session_id_buf[0..self.session_id_len];
    }

    /// The subagent's name, or empty for a one-off or unnamed subagent.
    pub fn name(self: *const Turn) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn model(self: *const Turn) []const u8 {
        return self.model_buf[0..self.model_len];
    }

    pub fn effort(self: *const Turn) []const u8 {
        return self.effort_buf[0..self.effort_len];
    }

    /// `running`, or how the turn ended, such as `completed` or `failed`.
    pub fn outcome(self: *const Turn) []const u8 {
        if (self.outcome_len == 0) return running_label;
        return self.outcome_buf[0..self.outcome_len];
    }

    /// The first bytes of the turn's prompt, without part of a secret the
    /// cut splits (`keptPrompt`). Empty when nothing before the cut was kept.
    pub fn prompt(self: *const Turn) []const u8 {
        return self.prompt_buf[0..self.prompt_len];
    }
};

pub const Start = struct {
    subagent_id: u64,
    chat: u64 = 0,
    session_id: []const u8,
    name: []const u8 = "",
    model: []const u8,
    effort: []const u8,
    prompt: []const u8,
    started_at_ms: i64,
};

var mutex: std.Io.Mutex = .init;
// All-zero, so the ring lands in .bss. Snapshots read only `stored` slots,
// and a start overwrites a whole slot.
var ring: [ring_capacity]Turn = std.mem.zeroes([ring_capacity]Turn);
var head: usize = 0;
var stored: usize = 0;
var total: u64 = 0;
const ChatTurns = struct { turns: u64 = 0 };

fn addTurn(counted: *ChatTurns, _: void) void {
    counted.turns += 1;
}
/// The turns each open chat's subagents started, so a chat's trace counts only its own.
var chat_turns: chat_totals.ChatTotals(ChatTurns) = .{};

fn copyInto(buf: []u8, len: *u8, value: []const u8) void {
    const kept = text_utils.utf8PrefixByBytes(value, buf.len);
    @memcpy(buf[0..kept.len], kept);
    len.* = @intCast(kept.len);
}

/// The part of `prompt` the ring keeps: its first `max_prompt_len` bytes,
/// without part of a secret the cut splits (`text_utils.secretSafePrefixLen`).
/// `/trace` masks the prompt with `text_utils.maskSecrets`, which finds a
/// key, a token, or a URL credential only whole, so one the cut shortened
/// would show unmasked.
fn keptPrompt(prompt: []const u8) []const u8 {
    return prompt[0..text_utils.secretSafePrefixLen(prompt, max_prompt_len)];
}

/// Records a subagent turn as it starts. A turn with no number is not a
/// subagent turn and is not recorded.
pub fn recordStart(start: Start) void {
    if (comptime !enabled) return;
    if (start.subagent_id == 0) return;
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    const slot = &ring[head];
    head = (head + 1) % ring_capacity;
    if (stored < ring_capacity) stored += 1;
    total += 1;
    chat_turns.add(start.chat, addTurn, {});
    slot.subagent_id = start.subagent_id;
    slot.chat = start.chat;
    slot.started_at_ms = start.started_at_ms;
    slot.ended_at_ms = 0;
    slot.outcome_len = 0;
    copyInto(&slot.session_id_buf, &slot.session_id_len, start.session_id);
    copyInto(&slot.name_buf, &slot.name_len, start.name);
    copyInto(&slot.model_buf, &slot.model_len, start.model);
    copyInto(&slot.effort_buf, &slot.effort_len, start.effort);
    copyInto(&slot.prompt_buf, &slot.prompt_len, keptPrompt(start.prompt));
    slot.prompt_total_bytes = @intCast(@min(start.prompt.len, std.math.maxInt(u32)));
}

/// Records how turn `subagent_id` ended. A turn the ring no longer holds, or
/// one that already ended, is left as it is.
pub fn recordEnd(subagent_id: u64, outcome: []const u8, ended_at_ms: i64) void {
    if (comptime !enabled) return;
    if (subagent_id == 0) return;
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    var i: usize = 0;
    while (i < stored) : (i += 1) {
        const idx = (head + ring_capacity - 1 - i) % ring_capacity;
        const slot = &ring[idx];
        if (slot.subagent_id != subagent_id) continue;
        if (slot.ended_at_ms != 0) return;
        slot.ended_at_ms = @max(ended_at_ms, 1);
        copyInto(&slot.outcome_buf, &slot.outcome_len, outcome);
        return;
    }
}

/// Copies the kept turns into `out`, oldest first.
pub fn snapshot(out: []Turn) usize {
    if (comptime !enabled) return 0;
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    const n = @min(stored, out.len);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        out[i] = ring[(head + ring_capacity - n + i) % ring_capacity];
    }
    return n;
}

/// Subagent turns started this session, kept or not.
pub fn totalTurns() u64 {
    if (comptime !enabled) return 0;
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    return total;
}

/// Starts counting the subagent turns of `chat` from zero.
pub fn openChat(chat: u64) void {
    if (comptime !enabled) return;
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    chat_turns.open(chat);
}

/// Stops counting the subagent turns of `chat`.
pub fn closeChat(chat: u64) void {
    if (comptime !enabled) return;
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    chat_turns.close(chat);
}

/// Subagent turns `chat` started since it opened, kept or not, or null when
/// it keeps no count (`chat_totals.capacity`).
pub fn chatTotalTurns(chat: u64) ?u64 {
    if (comptime !enabled) return 0;
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    const counted = chat_turns.get(chat) orelse return null;
    return counted.turns;
}

pub fn reset() void {
    if (comptime !enabled) return;
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    head = 0;
    stored = 0;
    total = 0;
    chat_turns.clear();
}

const testing = std.testing;

fn startForTest(subagent_id: u64, session_id: []const u8) Start {
    return .{
        .subagent_id = subagent_id,
        .session_id = session_id,
        .model = "openai/gpt-5",
        .effort = "high",
        .prompt = "check the card title",
        .started_at_ms = 1000 + @as(i64, @intCast(subagent_id)),
    };
}

fn snapshotForTest() ![]Turn {
    const out = try testing.allocator.alloc(Turn, ring_capacity);
    return out[0..snapshot(out)];
}

fn freeForTest(turns: []Turn) void {
    testing.allocator.free(turns.ptr[0..ring_capacity]);
}

test "a subagent turn keeps its session, model, prompt, and outcome" {
    reset();
    defer reset();

    var start = startForTest(4, "child-cards");
    start.name = "cards";
    recordStart(start);
    var turns = try snapshotForTest();
    try testing.expectEqual(@as(usize, 1), turns.len);
    try testing.expectEqualStrings("cards", turns[0].name());
    try testing.expectEqualStrings("running", turns[0].outcome());
    freeForTest(turns);

    recordEnd(4, "completed", 2000);
    // A second end for the same turn changes nothing.
    recordEnd(4, "failed", 3000);
    turns = try snapshotForTest();
    defer freeForTest(turns);
    try testing.expectEqual(@as(u64, 4), turns[0].subagent_id);
    try testing.expectEqualStrings("child-cards", turns[0].sessionId());
    try testing.expectEqualStrings("openai/gpt-5", turns[0].model());
    try testing.expectEqualStrings("high", turns[0].effort());
    try testing.expectEqualStrings("check the card title", turns[0].prompt());
    try testing.expectEqualStrings("completed", turns[0].outcome());
    try testing.expectEqual(@as(i64, 2000), turns[0].ended_at_ms);
}

test "a turn with no number, and an end with no start, record nothing" {
    reset();
    defer reset();

    recordStart(startForTest(0, "child-root"));
    recordEnd(9, "completed", 2000);
    const turns = try snapshotForTest();
    defer freeForTest(turns);
    try testing.expectEqual(@as(usize, 0), turns.len);
    try testing.expectEqual(@as(u64, 0), totalTurns());
}

test "the ring keeps the newest turns and counts every turn" {
    reset();
    defer reset();

    var id: u64 = 1;
    while (id <= ring_capacity + 1) : (id += 1) recordStart(startForTest(id, "child"));
    // The oldest turn is gone, so its end is dropped.
    recordEnd(1, "completed", 5000);
    const turns = try snapshotForTest();
    defer freeForTest(turns);
    try testing.expectEqual(ring_capacity, turns.len);
    try testing.expectEqual(@as(u64, 2), turns[0].subagent_id);
    try testing.expectEqual(@as(u64, ring_capacity + 1), turns[turns.len - 1].subagent_id);
    try testing.expectEqual(@as(u64, ring_capacity + 1), totalTurns());
    for (turns) |turn| try testing.expectEqualStrings("running", turn.outcome());
}

test "long values are cut on a UTF-8 boundary" {
    reset();
    defer reset();

    var model_name: [max_model_len + 1]u8 = undefined;
    @memset(model_name[0 .. max_model_len - 1], 'a');
    // "é" is two bytes; the cut falls between them.
    model_name[max_model_len - 1] = 0xc3;
    model_name[max_model_len] = 0xa9;
    // A prompt cut inside "é" leaves the character out.
    const prompt = text_utils.repeat("a", max_prompt_len - 3) ++ " b\xc3\xa9c";
    var start = startForTest(3, "child");
    start.model = &model_name;
    start.prompt = prompt;
    recordStart(start);
    const turns = try snapshotForTest();
    defer freeForTest(turns);
    try testing.expectEqual(@as(usize, max_model_len - 1), turns[0].model().len);
    // The `b` before `é` is a whole run: no key or token holds a byte that is
    // not ASCII.
    try testing.expectEqualStrings(prompt[0 .. max_prompt_len - 1], turns[0].prompt());
    try testing.expectEqual(@as(u32, prompt.len), turns[0].prompt_total_bytes);
    try testing.expect(std.unicode.utf8ValidateSlice(turns[0].prompt()));
}

test "a prompt cut keeps no part of a secret the cut splits" {
    const filler = text_utils.repeat("word ", 46); // 230 bytes, ends in a space
    const token = "ghp_" ++ text_utils.repeat("Q7Z3", 9);
    const Case = struct { prompt: []const u8, kept: []const u8 };
    const cases = [_]Case{
        // The cut splits the token, so none of it is kept.
        .{ .prompt = filler ++ "next " ++ token ++ " done", .kept = filler ++ "next " },
        // The cut falls just before a space: the last word is whole.
        .{ .prompt = filler ++ "abcdefghij more", .kept = filler ++ "abcdefghij" },
        // The cut falls just after a space.
        .{ .prompt = filler ++ "abcdefghi more", .kept = filler ++ "abcdefghi " },
        // One word longer than the cut: nothing is kept.
        .{ .prompt = text_utils.repeat("x", max_prompt_len + 5), .kept = "" },
        // A prompt that fits is kept whole, its last word too.
        .{ .prompt = filler ++ token[0..10], .kept = filler ++ token[0..10] },
        // Text that is not ASCII is never left out: CJK with no space is
        // cut on a character boundary, here inside the 81st "中".
        .{ .prompt = "x" ++ text_utils.repeat("\u{4e2d}", 100), .kept = "x" ++ text_utils.repeat("\u{4e2d}", 79) },
        // A token right after CJK, with no space, is left out alone.
        .{ .prompt = text_utils.repeat("\u{4e2d}", 70) ++ token ++ " done", .kept = text_utils.repeat("\u{4e2d}", 70) },
        // A URL credential may hold raw UTF-8: here the cut falls after
        // "Pä123", and the whole word goes, back to its space.
        .{ .prompt = text_utils.repeat("word ", 44) ++ "https://admin:P\u{e4}12345678@example.com", .kept = text_utils.repeat("word ", 44) },
        // A URL after CJK is left out from its scheme, and the CJK stays.
        .{ .prompt = text_utils.repeat("word ", 43) ++ "\u{89c1}https://admin:P\u{e4}12345678@example.com", .kept = text_utils.repeat("word ", 43) ++ "\u{89c1}" },
    };
    for (cases) |case| try testing.expectEqualStrings(case.kept, keptPrompt(case.prompt));
}

test "a reset clears the turns" {
    reset();
    defer reset();

    recordStart(startForTest(2, "child"));
    reset();
    const turns = try snapshotForTest();
    defer freeForTest(turns);
    try testing.expectEqual(@as(usize, 0), turns.len);
    try testing.expectEqual(@as(u64, 0), totalTurns());
}

test "the ring matches a reference list on seeded random sequences" {
    reset();
    defer reset();

    const Ref = struct { id: u64, ended: bool };
    var reference: std.ArrayList(Ref) = .empty;
    defer reference.deinit(testing.allocator);
    const out = try testing.allocator.alloc(Turn, ring_capacity);
    defer testing.allocator.free(out);

    var seed: u64 = 0;
    while (seed < 64) : (seed += 1) {
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        reset();
        reference.clearRetainingCapacity();
        var next_id: u64 = 1;
        const steps = random.uintAtMost(u32, 400);
        var step: u32 = 0;
        while (step < steps) : (step += 1) {
            const roll = random.uintLessThan(u8, 100);
            if (roll == 0) {
                reset();
                reference.clearRetainingCapacity();
            } else if (roll < 60 or reference.items.len == 0) {
                recordStart(startForTest(next_id, "child"));
                try reference.append(testing.allocator, .{ .id = next_id, .ended = false });
                next_id += 1;
            } else {
                // End a random turn the reference has, kept or not.
                const pick = random.uintLessThan(usize, reference.items.len);
                const kept_from = reference.items.len - @min(reference.items.len, ring_capacity);
                recordEnd(reference.items[pick].id, "completed", 9000);
                if (pick >= kept_from) reference.items[pick].ended = true;
            }
        }
        const n = snapshot(out);
        const expected = reference.items[reference.items.len - @min(reference.items.len, ring_capacity) ..];
        try testing.expectEqual(expected.len, n);
        for (expected, out[0..n]) |want, got| {
            try testing.expectEqual(want.id, got.subagent_id);
            try testing.expectEqualStrings(if (want.ended) "completed" else "running", got.outcome());
        }
        try testing.expectEqual(@as(u64, reference.items.len), totalTurns());
    }
}

test "turns recorded from many threads stay bounded and each end lands on its start" {
    reset();
    defer reset();

    const thread_count = 16;
    const per_thread = 10_000;
    const Worker = struct {
        fn run(thread_index: u64) void {
            var seq: u64 = 0;
            while (seq < per_thread) : (seq += 1) {
                const id = thread_index * 1_000_000 + seq + 1;
                var session_buf: [16]u8 = undefined;
                const session = std.mem.print(&session_buf, "child-{d}", .{thread_index}) catch unreachable;
                recordStart(.{
                    .subagent_id = id,
                    .session_id = session,
                    .model = "openai/gpt-5",
                    .effort = "auto",
                    .prompt = "stress",
                    .started_at_ms = @intCast(id),
                });
                recordEnd(id, if (seq % 2 == 0) "completed" else "failed", @intCast(id + 1));
            }
        }
    };
    // The reader's buffer has one slot past the ring, so a ring that held
    // more than its capacity shows it.
    const Reader = struct {
        fn run(done: *std.atomic.Value(bool), errors: *std.atomic.Value(u32), out: []Turn) void {
            while (!done.load(.acquire)) {
                const n = snapshot(out);
                if (n > ring_capacity) _ = errors.fetchAdd(1, .monotonic);
                for (out[0..@min(n, ring_capacity)]) |*turn| {
                    if (!turnIsWhole(turn)) _ = errors.fetchAdd(1, .monotonic);
                }
            }
        }
    };

    const out = try testing.allocator.alloc(Turn, ring_capacity + 1);
    defer testing.allocator.free(out);
    var done = std.atomic.Value(bool).init(false);
    var errors = std.atomic.Value(u32).init(0);
    var threads: [thread_count]std.Thread = undefined;
    // Every thread joins once when this block ends, so a failing assertion
    // below cannot join one twice. The reader's defer runs after the workers'
    // because it is registered first, and it sets `done` before it joins.
    {
        const reader = try std.Thread.spawn(.{}, Reader.run, .{ &done, &errors, out });
        defer {
            done.store(true, .release);
            reader.join();
        }
        var started: usize = 0;
        defer for (threads[0..started]) |thread| thread.join();
        for (&threads, 0..) |*thread, index| {
            thread.* = try std.Thread.spawn(.{}, Worker.run, .{@as(u64, index)});
            started += 1;
        }
    }

    try testing.expectEqual(@as(u32, 0), errors.load(.monotonic));
    try testing.expectEqual(@as(u64, thread_count * per_thread), totalTurns());
    const n = snapshot(out);
    try testing.expectEqual(ring_capacity, n);
    // Every thread ends each turn right after starting it, so every kept
    // turn has ended, with its own outcome.
    for (out[0..n]) |*turn| {
        try testing.expect(turnIsWhole(turn));
        try testing.expect(turn.ended_at_ms != 0);
    }
}

/// Whether a stress turn's fields all belong to the same turn: its session
/// names its thread, and an end carries the outcome its number calls for.
fn turnIsWhole(turn: *const Turn) bool {
    const thread_index = turn.subagent_id / 1_000_000;
    var session_buf: [16]u8 = undefined;
    const session = std.mem.print(&session_buf, "child-{d}", .{thread_index}) catch return false;
    if (!std.mem.eql(u8, turn.sessionId(), session)) return false;
    if (turn.started_at_ms != @as(i64, @intCast(turn.subagent_id))) return false;
    if (turn.ended_at_ms == 0) return std.mem.eql(u8, turn.outcome(), running_label);
    const seq = turn.subagent_id % 1_000_000 - 1;
    const want: []const u8 = if (seq % 2 == 0) "completed" else "failed";
    return std.mem.eql(u8, turn.outcome(), want) and turn.ended_at_ms == turn.started_at_ms + 1;
}
