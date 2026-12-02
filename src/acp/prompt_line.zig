//! The prompts that wait for a session's running turn to end, in the order fx
//! runs them: first the steers for the next turn, which run together as one
//! turn, then the queued prompts, one turn each (src/protocol/spec/sh-fx.md,
//! "Steering and queued prompts"). The connection reader adds to the line and
//! the prompt worker takes from it, both holding `mutex`. A caller that also
//! takes a steering runtime's mutex takes this one first.
//!
//! TLA+ model: tests/tla/acp/AcpPromptDelivery.tla, whose `late` and `queue`
//! the line holds.

const std = @import("std");
const io_mod = @import("../core/shared/io.zig");
const jsonrpc = @import("../protocol/jsonrpc.zig");
const libfx_steering = @import("libfx_steering.zig");
const connection = @import("connection.zig");
const prompt_test_controls = @import("prompt_test_controls.zig");

const Allocator = std.mem.Allocator;
const RequestId = jsonrpc.RequestId;
const Steer = libfx_steering.Steer;

/// A session holds at most this many queued prompts.
pub const max_queued_prompts: usize = 64;

/// A queued prompt and the connection that sent it. A withdrawal matches the
/// connection and the request id together. Owned by the line.
pub const Queued = struct {
    msg: jsonrpc.Message,
    from: connection.ConnectionId = connection.no_connection,
    /// Whether that connection listed `sh.fx/keepTurnOnDisconnect`, recorded as the prompt
    /// arrived. The prompt's turn keeps by it, even after the sender has left.
    keep_turn: bool = false,
    /// The session log record fx wrote as the prompt arrived, which its turn's save delivers,
    /// or null when the log keeps none (no log, a journal that keeps inputs, or a failed write).
    v2_input_id: ?u64 = null,
};

/// What runs after a turn ends. Owned by the caller.
pub const Next = union(enum) {
    /// The steers for the next turn, in order, run together as one turn.
    steers: std.ArrayList(Steer),
    /// A queued prompt, as the client sent it, with the connection that sent it.
    prompt: Queued,

    pub fn deinit(self: *Next, alloc: Allocator) void {
        switch (self.*) {
            .steers => |*steers| {
                libfx_steering.freeSteers(alloc, steers.items);
                steers.deinit(alloc);
            },
            .prompt => |*queued| jsonrpc.freeMessage(alloc, &queued.msg),
        }
    }
};

/// Everything a closing session's line held, to answer with `-32800`. Owned
/// by the caller.
pub const Drained = struct {
    late: std.ArrayList(Steer) = .empty,
    queue: std.ArrayList(Queued) = .empty,

    pub fn deinit(self: *Drained, alloc: Allocator) void {
        libfx_steering.freeSteers(alloc, self.late.items);
        self.late.deinit(alloc);
        for (self.queue.items) |*queued| jsonrpc.freeMessage(alloc, &queued.msg);
        self.queue.deinit(alloc);
    }
};

pub const Line = struct {
    mutex: std.Io.Mutex = .init,
    /// Steers that arrived after the running turn stopped taking input, and
    /// those it never took. They run together as the next turn.
    late: std.ArrayList(Steer) = .empty,
    late_bytes: usize = 0,
    /// Queued prompts, in the order fx received them, each with its sender.
    queue: std.ArrayList(Queued) = .empty,
    /// A prompt worker runs and takes what the line holds when its turn
    /// ends. While false, a prompt that arrives starts a turn of its own.
    worker_running: bool = false,
    /// The session is closing: its worker starts nothing more.
    closing: bool = false,
    /// A finished turn is taken out of the slot and joined outside the lock.
    /// While this is set, a claim, a delivery and another reap wait
    /// (AcpSessionReaders `joining`).
    joining: bool = false,
    /// Wakes the waiters when a join ends and when a close begins.
    joining_done: std.Io.Condition = .init,

    pub fn lock(self: *Line) void {
        self.mutex.lockUncancelable(io_mod.getIo());
    }

    pub fn unlock(self: *Line) void {
        self.mutex.unlock(io_mod.getIo());
    }

    /// Waits while a taken turn is being joined. With `stop_when_closing`, a
    /// closing session stops waiting, so its claim refuses at once. The wait
    /// releases the lock while it sleeps. The caller holds the lock.
    pub fn waitWhileJoiningLocked(self: *Line, stop_when_closing: bool) void {
        while (self.joining and !(stop_when_closing and self.closing)) {
            prompt_test_controls.noteJoinWaiting();
            self.joining_done.waitUncancelable(io_mod.getIo(), &self.mutex);
        }
    }

    /// Waits until a turn's state changes: a join ends, a close begins, a turn ends
    /// (its worker is reapable), or a slot is given back. The wait releases the lock
    /// while it sleeps. The caller holds the lock and checks again what it waits for.
    pub fn waitForTurnChangeLocked(self: *Line) void {
        self.joining_done.waitUncancelable(io_mod.getIo(), &self.mutex);
    }

    /// Wakes the waiters after a join ends, a close begins, a turn ends, or a slot
    /// is given back. The caller holds the lock.
    pub fn wakeWaitersLocked(self: *Line) void {
        self.joining_done.broadcast(io_mod.getIo());
    }

    /// Whether nothing waits.
    pub fn emptyLocked(self: *const Line) bool {
        return self.late.items.len == 0 and self.queue.items.len == 0;
    }

    /// Adds a steer that arrived after the running turn stopped taking input, with whether its
    /// sender keeps its turns (`Steer.keep_turn`) and the session log record fx wrote for it
    /// (`v2_input_id`, null for none). The steer limits count the steers that already wait here.
    pub fn addLateLocked(
        self: *Line,
        alloc: Allocator,
        text: []const u8,
        id: RequestId,
        from: connection.ConnectionId,
        keep_turn: bool,
        v2_input_id: ?u64,
    ) (Allocator.Error || error{SteeringQueueFull})!void {
        if (self.late.items.len >= libfx_steering.max_messages or
            self.late_bytes > libfx_steering.max_queued_bytes - text.len)
        {
            return error.SteeringQueueFull;
        }
        try self.late.ensureUnusedCapacity(alloc, 1);
        const owned_text = try alloc.dupe(u8, text);
        errdefer alloc.free(owned_text);
        self.late.appendAssumeCapacity(.{ .text = owned_text, .request_id = try jsonrpc.dupeRequestId(alloc, id), .from = from, .keep_turn = keep_turn, .v2_input_id = v2_input_id });
        self.late_bytes += owned_text.len;
    }

    /// Puts the steers a turn never took ahead of the late ones, which arrived
    /// after them. On success the line owns the steers, and the caller frees
    /// only the slice that held them.
    pub fn handBackLocked(self: *Line, alloc: Allocator, untaken: []const Steer) Allocator.Error!void {
        try self.late.ensureUnusedCapacity(alloc, untaken.len);
        self.late.insertSliceAssumeCapacity(0, untaken);
        for (untaken) |steer| self.late_bytes += steer.text.len;
    }

    /// Queues a prompt, with whether its sender keeps its turns (`Queued.keep_turn`) and the
    /// session log record fx wrote for it (`v2_input_id`, null for none). On success the line
    /// owns `msg`.
    pub fn addQueuedLocked(
        self: *Line,
        alloc: Allocator,
        msg: jsonrpc.Message,
        from: connection.ConnectionId,
        keep_turn: bool,
        v2_input_id: ?u64,
    ) (Allocator.Error || error{PromptQueueFull})!void {
        if (self.queue.items.len >= max_queued_prompts) return error.PromptQueueFull;
        try self.queue.append(alloc, .{ .msg = msg, .from = from, .keep_turn = keep_turn, .v2_input_id = v2_input_id });
    }

    /// Takes what runs next: every late steer together, else the first
    /// queued prompt. Null when nothing waits.
    pub fn takeNextLocked(self: *Line) ?Next {
        if (self.late.items.len > 0) {
            const steers = self.late;
            self.late = .empty;
            self.late_bytes = 0;
            return .{ .steers = steers };
        }
        if (self.queue.items.len > 0) return .{ .prompt = self.queue.orderedRemove(0) };
        return null;
    }

    /// The session log record of the late steer or queued prompt that connection `from`
    /// sent with request `id`. Null when the line holds no such request or the log never
    /// accepted it.
    pub fn waitingInputIdLocked(self: *const Line, from: connection.ConnectionId, id: RequestId) ?u64 {
        for (self.late.items) |steer| {
            if (connection.sameConnection(steer.from, from) and jsonrpc.requestIdsEqual(steer.request_id, id)) return steer.v2_input_id;
        }
        for (self.queue.items) |queued| {
            const queued_id = queued.msg.id orelse continue;
            if (connection.sameConnection(queued.from, from) and jsonrpc.requestIdsEqual(queued_id, id)) return queued.v2_input_id;
        }
        return null;
    }

    /// Removes the late steer or queued prompt that connection `from` sent with
    /// request `id`. False when the line holds no such request from that connection.
    pub fn withdrawLocked(self: *Line, alloc: Allocator, from: connection.ConnectionId, id: RequestId) bool {
        for (self.late.items, 0..) |steer, index| {
            if (!connection.sameConnection(steer.from, from) or !jsonrpc.requestIdsEqual(steer.request_id, id)) continue;
            const removed = self.late.orderedRemove(index);
            self.late_bytes -= removed.text.len;
            removed.deinit(alloc);
            return true;
        }
        for (self.queue.items, 0..) |queued, index| {
            const queued_id = queued.msg.id orelse continue;
            if (!connection.sameConnection(queued.from, from) or !jsonrpc.requestIdsEqual(queued_id, id)) continue;
            var removed = self.queue.orderedRemove(index);
            jsonrpc.freeMessage(alloc, &removed.msg);
            return true;
        }
        return false;
    }

    /// Moves every late steer and queued prompt that connection `from` sent into a
    /// `Drained`, each in line order, for the caller to answer or drop. Nothing moves
    /// when the allocation fails, and the line keeps the other connections' input.
    pub fn takeFromLocked(self: *Line, alloc: Allocator, from: connection.ConnectionId) Allocator.Error!Drained {
        var late_count: usize = 0;
        for (self.late.items) |steer| {
            if (connection.sameConnection(steer.from, from)) late_count += 1;
        }
        var queue_count: usize = 0;
        for (self.queue.items) |queued| {
            if (connection.sameConnection(queued.from, from)) queue_count += 1;
        }
        var drained: Drained = .{};
        errdefer drained.deinit(alloc);
        try drained.late.ensureUnusedCapacity(alloc, late_count);
        try drained.queue.ensureUnusedCapacity(alloc, queue_count);
        var index: usize = 0;
        while (index < self.late.items.len) {
            if (!connection.sameConnection(self.late.items[index].from, from)) {
                index += 1;
                continue;
            }
            const removed = self.late.orderedRemove(index);
            self.late_bytes -= removed.text.len;
            drained.late.appendAssumeCapacity(removed);
        }
        index = 0;
        while (index < self.queue.items.len) {
            if (!connection.sameConnection(self.queue.items[index].from, from)) {
                index += 1;
                continue;
            }
            drained.queue.appendAssumeCapacity(self.queue.orderedRemove(index));
        }
        return drained;
    }

    /// Takes everything the line holds, for a closing session to answer.
    pub fn drainLocked(self: *Line) Drained {
        const drained: Drained = .{ .late = self.late, .queue = self.queue };
        self.late = .empty;
        self.late_bytes = 0;
        self.queue = .empty;
        return drained;
    }

    pub fn deinit(self: *Line, alloc: Allocator) void {
        var drained = self.drainLocked();
        drained.deinit(alloc);
        self.* = .{};
    }
};

fn testPrompt(alloc: Allocator, id: i64) !jsonrpc.Message {
    return .{
        .method = try alloc.dupe(u8, "session/prompt"),
        .id = .{ .integer = id },
        .params_raw = try alloc.dupe(u8, "{\"sessionId\":\"s1\",\"prompt\":[]}"),
    };
}

test "the next turn runs every late steer together, then each queued prompt in order" {
    const alloc = std.testing.allocator;
    var line: Line = .{};
    defer line.deinit(alloc);

    try line.addQueuedLocked(alloc, try testPrompt(alloc, 10), 1, false, null);
    try line.addQueuedLocked(alloc, try testPrompt(alloc, 11), 1, false, null);
    try line.addLateLocked(alloc, "late one", .{ .integer = 1 }, 1, false, null);
    try line.addLateLocked(alloc, "late two", .{ .string = "s2" }, 1, false, null);

    var first = line.takeNextLocked().?;
    defer first.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), first.steers.items.len);
    try std.testing.expectEqualStrings("late one", first.steers.items[0].text);
    try std.testing.expectEqualStrings("s2", first.steers.items[1].request_id.string);
    try std.testing.expectEqual(@as(usize, 0), line.late_bytes);

    var second = line.takeNextLocked().?;
    defer second.deinit(alloc);
    try std.testing.expectEqual(@as(i64, 10), second.prompt.msg.id.?.integer);
    var third = line.takeNextLocked().?;
    defer third.deinit(alloc);
    try std.testing.expectEqual(@as(i64, 11), third.prompt.msg.id.?.integer);
    try std.testing.expect(line.takeNextLocked() == null);
    try std.testing.expect(line.emptyLocked());
}

test "steers a turn never took go ahead of the steers that arrived after it" {
    const alloc = std.testing.allocator;
    var line: Line = .{};
    defer line.deinit(alloc);
    try line.addLateLocked(alloc, "after input closed", .{ .integer = 3 }, 1, false, null);

    const untaken = try alloc.alloc(Steer, 2);
    defer alloc.free(untaken);
    untaken[0] = .{ .text = try alloc.dupe(u8, "first"), .request_id = .{ .integer = 1 } };
    untaken[1] = .{ .text = try alloc.dupe(u8, "second"), .request_id = .{ .string = try alloc.dupe(u8, "s2") } };
    try line.handBackLocked(alloc, untaken);

    try std.testing.expectEqual(@as(usize, "first".len + "second".len + "after input closed".len), line.late_bytes);
    var next = line.takeNextLocked().?;
    defer next.deinit(alloc);
    const steers = next.steers.items;
    try std.testing.expectEqualStrings("first", steers[0].text);
    try std.testing.expectEqualStrings("second", steers[1].text);
    try std.testing.expectEqualStrings("after input closed", steers[2].text);
}

test "a full line refuses the next queued prompt and the next late steer" {
    const alloc = std.testing.allocator;
    var line: Line = .{};
    defer line.deinit(alloc);
    for (0..max_queued_prompts) |index| try line.addQueuedLocked(alloc, try testPrompt(alloc, @intCast(index)), 1, false, null);
    var overflow = try testPrompt(alloc, 99);
    defer jsonrpc.freeMessage(alloc, &overflow);
    try std.testing.expectError(error.PromptQueueFull, line.addQueuedLocked(alloc, overflow, 1, false, null));

    for (0..libfx_steering.max_messages) |index| try line.addLateLocked(alloc, "x", .{ .integer = @intCast(index) }, 1, false, null);
    try std.testing.expectError(error.SteeringQueueFull, line.addLateLocked(alloc, "x", .{ .integer = 99 }, 1, false, null));
}

test "a late steer or queued prompt is withdrawn by its request id" {
    const alloc = std.testing.allocator;
    var line: Line = .{};
    defer line.deinit(alloc);
    try line.addLateLocked(alloc, "steer", .{ .integer = 1 }, 1, false, null);
    try line.addQueuedLocked(alloc, try testPrompt(alloc, 2), 1, false, null);

    try std.testing.expect(line.withdrawLocked(alloc, 1, .{ .integer = 2 }));
    try std.testing.expect(!line.withdrawLocked(alloc, 1, .{ .integer = 2 }));
    try std.testing.expect(line.withdrawLocked(alloc, 1, .{ .integer = 1 }));
    try std.testing.expectEqual(@as(usize, 0), line.late_bytes);
    try std.testing.expect(line.emptyLocked());
}

test "a closing session drains the whole line to answer it" {
    const alloc = std.testing.allocator;
    var line: Line = .{};
    defer line.deinit(alloc);
    try line.addLateLocked(alloc, "steer", .{ .integer = 1 }, 1, false, null);
    try line.addQueuedLocked(alloc, try testPrompt(alloc, 2), 1, false, null);

    var drained = line.drainLocked();
    defer drained.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), drained.late.items.len);
    try std.testing.expectEqual(@as(usize, 1), drained.queue.items.len);
    try std.testing.expect(line.emptyLocked());
    try std.testing.expectEqual(@as(usize, 0), line.late_bytes);
}

test "a withdrawal from one connection leaves a late steer with the same request id from another connection" {
    const alloc = std.testing.allocator;
    var line: Line = .{};
    defer line.deinit(alloc);
    try line.addLateLocked(alloc, "from a", .{ .integer = 5 }, 1, false, null);
    try line.addLateLocked(alloc, "from b", .{ .integer = 5 }, 2, false, null);

    try std.testing.expect(line.withdrawLocked(alloc, 1, .{ .integer = 5 }));
    try std.testing.expect(!line.withdrawLocked(alloc, 1, .{ .integer = 5 }));
    try std.testing.expectEqual(@as(usize, 1), line.late.items.len);
    try std.testing.expectEqualStrings("from b", line.late.items[0].text);
    try std.testing.expectEqual(@as(usize, "from b".len), line.late_bytes);

    try std.testing.expect(line.withdrawLocked(alloc, 2, .{ .integer = 5 }));
    try std.testing.expect(line.emptyLocked());
}

test "a withdrawal from one connection leaves a queued prompt with the same request id from another connection" {
    const alloc = std.testing.allocator;
    var line: Line = .{};
    defer line.deinit(alloc);
    try line.addQueuedLocked(alloc, try testPrompt(alloc, 5), 1, false, null);
    try line.addQueuedLocked(alloc, try testPrompt(alloc, 5), 2, false, null);

    try std.testing.expect(line.withdrawLocked(alloc, 1, .{ .integer = 5 }));
    try std.testing.expect(!line.withdrawLocked(alloc, 1, .{ .integer = 5 }));
    try std.testing.expectEqual(@as(usize, 1), line.queue.items.len);
    try std.testing.expectEqual(@as(connection.ConnectionId, 2), line.queue.items[0].from);

    try std.testing.expect(line.withdrawLocked(alloc, 2, .{ .integer = 5 }));
    try std.testing.expect(line.emptyLocked());
}

test "a late steer and a queued prompt keep their session log records in the line" {
    const alloc = std.testing.allocator;
    var line: Line = .{};
    defer line.deinit(alloc);
    try line.addLateLocked(alloc, "late", .{ .integer = 1 }, 1, false, 41);
    try line.addQueuedLocked(alloc, try testPrompt(alloc, 2), 1, false, 42);
    try line.addQueuedLocked(alloc, try testPrompt(alloc, 3), 2, false, null);

    try std.testing.expectEqual(@as(?u64, 41), line.waitingInputIdLocked(1, .{ .integer = 1 }));
    try std.testing.expectEqual(@as(?u64, 42), line.waitingInputIdLocked(1, .{ .integer = 2 }));
    try std.testing.expectEqual(@as(?u64, null), line.waitingInputIdLocked(2, .{ .integer = 3 }));
    try std.testing.expectEqual(@as(?u64, null), line.waitingInputIdLocked(2, .{ .integer = 2 }));

    var taken = try line.takeFromLocked(alloc, 1);
    defer taken.deinit(alloc);
    try std.testing.expectEqual(@as(?u64, 41), taken.late.items[0].v2_input_id);
    try std.testing.expectEqual(@as(?u64, 42), taken.queue.items[0].v2_input_id);

    var next = line.takeNextLocked().?;
    defer next.deinit(alloc);
    try std.testing.expectEqual(@as(?u64, null), next.prompt.v2_input_id);
}
