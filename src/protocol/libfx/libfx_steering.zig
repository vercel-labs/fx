//! When a libfx steer interrupts, waits, joins, or hands off a turn. TLA+
//! model: `tests/tla/sdk/DurableSteer.tla`.

const std = @import("std");
const debug_trace = @import("../../libfx/lib.zig").debug_trace;
const io_mod = @import("../../libfx/lib.zig").io_mod;
const runtime_profile = @import("../../libfx/lib.zig").runtime_profile;
const jsonrpc = @import("../jsonrpc.zig");
const connection = @import("connection.zig");
const text_utils = @import("../../libfx/lib.zig").text_utils;
const steering_limits = @import("../../libfx/lib.zig").steering_limits;

const Allocator = std.mem.Allocator;
const RequestId = jsonrpc.RequestId;

pub const max_message_bytes: usize = steering_limits.max_message_bytes;
pub const max_messages: usize = steering_limits.max_messages;
pub const max_queued_bytes: usize = steering_limits.max_queued_bytes;

const max_input_id_bytes: usize = 128;

pub const EnqueueError = Allocator.Error || error{
    EmptySteeringMessage,
    SteeringMessageTooLarge,
    SteeringQueueFull,
    SteeringNotActive,
};

/// A libfx input id that is malformed or already queued.
const InputError = EnqueueError || error{InvalidInputId};

const Entry = struct {
    text: []u8,
    /// The ACP `session/prompt` request that carried the text, answered when
    /// the turn that absorbed it ends. libfx steering carries no request.
    request_id: ?RequestId = null,
    /// The connection that sent the steer. A withdrawal matches it with the request id.
    from: connection.ConnectionId = connection.no_connection,
    /// Whether that connection listed `sh.fx/keepTurnOnDisconnect`, recorded as the steer arrives.
    keep_turn: bool = false,
    /// The libfx input id a journaled session records the text under.
    input_id: ?[]u8 = null,
    /// The v2 session log id recorded when an ACP steer enters the queue.
    v2_input_id: ?u64 = null,
};

/// Steering drained at one boundary, allocated in the caller's allocator.
pub const Drained = struct {
    texts: [][]u8,
    request_ids: []?RequestId,
    input_ids: []?[]u8 = &.{},
    /// The connection that sent each steer, in the same order.
    senders: []connection.ConnectionId = &.{},
    v2_input_ids: []?u64 = &.{},
};

pub const QueuedRequest = struct {
    v2_input_id: ?u64 = null,
};

/// A libfx input id: 1 to 128 letters, digits, `.`, `_`, or `-`.
pub fn validInputId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_input_id_bytes) return false;
    for (id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '_' and byte != '-') return false;
    }
    return true;
}

/// An ACP steer: its joined text and the `session/prompt` request that sent it.
pub const Steer = struct {
    text: []u8,
    request_id: RequestId,
    /// The connection that sent the steer. A withdrawal matches it with the request id.
    from: connection.ConnectionId = connection.no_connection,
    /// Whether that connection listed `sh.fx/keepTurnOnDisconnect`, recorded as the steer arrived.
    /// A turn the steer starts keeps by it, as a turn its sender's prompt starts does, even after
    /// the sender has left.
    keep_turn: bool = false,
    /// The v2 session log id that accepted the steer. It moves with the steer
    /// until a turn's save delivers it or the steer leaves without running and
    /// is withdrawn, so a crash in between never loses the steer (RULES.md R3.4).
    v2_input_id: ?u64 = null,

    pub fn deinit(self: Steer, alloc: Allocator) void {
        alloc.free(self.text);
        freeRequestId(alloc, self.request_id);
    }
};

/// An ACP request and the connection that sent it. Its answer goes to that connection.
pub const Sender = struct {
    id: RequestId,
    from: connection.ConnectionId,
    /// Set once the sender's client has been answered at its close, so the turn's end does not answer it again.
    answered: bool = false,
};

/// Frees the ids of `senders`. The caller frees the slice.
pub fn freeSenders(alloc: Allocator, senders: []const Sender) void {
    for (senders) |sender| freeRequestId(alloc, sender.id);
}

/// Marks each sender of `from` that no close has answered yet, and appends its id to `out`. The ids
/// stay owned by `senders`. The caller holds the session's `audience_mutex`, which the turn's end also
/// takes before it answers a sender. `out` gets room for every match before anything is marked, so a
/// failure marks nothing.
pub fn markAnsweredFrom(
    alloc: Allocator,
    senders: []Sender,
    from: connection.ConnectionId,
    out: *std.ArrayList(RequestId),
) Allocator.Error!void {
    var count: usize = 0;
    for (senders) |sender| {
        if (connection.sameConnection(sender.from, from) and !sender.answered) count += 1;
    }
    try out.ensureUnusedCapacity(alloc, count);
    for (senders) |*sender| {
        if (!connection.sameConnection(sender.from, from) or sender.answered) continue;
        sender.answered = true;
        out.appendAssumeCapacity(sender.id);
    }
}

pub fn freeSteers(alloc: Allocator, steers: []const Steer) void {
    for (steers) |steer| steer.deinit(alloc);
}

/// Requests to answer when a turn ends. Allocated in the caller's allocator.
pub const Finished = struct {
    /// Steering the turn delivered to the model, each with the connection that sent it.
    absorbed: []Sender,
    /// ACP steers still queued when the turn stopped taking input. They run
    /// as the next turn (src/protocol/spec/sh-fx.md, "Steers").
    untaken: []Steer,

    pub fn deinit(self: Finished, alloc: Allocator) void {
        freeSenders(alloc, self.absorbed);
        alloc.free(self.absorbed);
        freeSteers(alloc, self.untaken);
        alloc.free(self.untaken);
    }
};

/// What the model is doing in the running turn's current step, as steering
/// sees it: answering a model request that a steer can cut short, from the
/// moment fx sends it, whether or not a byte has arrived, or working on tool
/// calls, from the first streamed argument until the next step.
pub const Phase = enum { reply, tools };

/// Owns bounded steering text shared by the ACP reader and prompt worker.
///
/// For libfx it also decides when a steer interrupts the turn, as the fx
/// CLI does: a steer that arrives once fx has sent the step's model request,
/// even before its first byte, with no tool call in flight, cuts the request
/// short and the turn continues with it. A steer waits only while a tool call
/// runs or between steps (`src/protocol/spec/sh-fx.md`, "Steers").
/// The steer sets the turn's cancel flag; the cancel boundary that follows
/// takes the steering and continues. A user cancel at any point wins. The
/// mutex orders every change to that flag made here.
pub const Runtime = struct {
    mutex: std.Io.Mutex = .init,
    messages: std.ArrayList(Entry) = .empty,
    absorbed: std.ArrayList(Sender) = .empty,
    queued_bytes: usize = 0,
    accepting: bool = false,
    /// The current step and what it does; null before the first one.
    step: ?u64 = null,
    phase: Phase = .reply,
    /// Tool calls started and not ended, by call id. Owned by the
    /// allocator the runtime's callers pass.
    tool_calls: std.ArrayList([]u8) = .empty,
    /// A steer has set the cancel flag to interrupt the reply.
    interrupt_pending: bool = false,
    /// The user cancelled the turn: it takes no more steering.
    user_cancelled: bool = false,
    /// A steer that cannot join the turn, such as one with images, waits to
    /// run next: the turn ends at its next safe point.
    handoff_pending: bool = false,
    /// Host steers that no turn took and no journal holds. The next turn joins them when it opens,
    /// so they run in that turn, before anything that arrives after it opens (sh-fx.md "Steers").
    held: std.ArrayList(Entry) = .empty,

    pub fn open(self: *Runtime, alloc: Allocator) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.clearLocked(alloc, "new_turn");
        self.joinHeldLocked(alloc);
        self.accepting = true;
        self.step = null;
        self.phase = .reply;
        self.clearToolCallsLocked(alloc);
        self.interrupt_pending = false;
        self.user_cancelled = false;
        self.handoff_pending = false;
    }

    /// Records what step `step` of the running turn does. Once a step works
    /// on tool calls it stays that way, as a reply that resumes text after a
    /// tool call's arguments still ends in that call. Sets `cancel_flag` and
    /// returns true when a queued steer should now cut the reply short.
    pub fn notePhase(self: *Runtime, step: u64, phase: Phase, cancel_flag: *std.atomic.Value(bool)) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.step != step) {
            self.step = step;
            self.phase = phase;
        } else if (phase == .tools) {
            self.phase = .tools;
        }
        return self.claimInterruptLocked(cancel_flag);
    }

    /// Records tool call `call_id` starting. If it cannot be tracked, the
    /// current step counts as working on tools, so no steer cuts it short.
    pub fn noteToolStarted(self: *Runtime, alloc: Allocator, call_id: []const u8) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.tool_calls.items) |id| if (std.mem.eql(u8, id, call_id)) return;
        const owned = alloc.dupe(u8, call_id) catch return self.untrackedToolLocked();
        self.tool_calls.append(alloc, owned) catch {
            alloc.free(owned);
            return self.untrackedToolLocked();
        };
    }

    /// Records that the current step works on a tool call the model has
    /// announced, before its arguments or its run are known.
    pub fn noteToolsPhase(self: *Runtime) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.step != null) self.phase = .tools;
    }

    fn untrackedToolLocked(self: *Runtime) void {
        debug_trace.logf("acp", "libfx steering could not track a tool call; the step waits for its boundary", .{});
        self.phase = .tools;
    }

    /// Records tool call `call_id` ending. A call never started is ignored.
    pub fn noteToolEnded(self: *Runtime, alloc: Allocator, call_id: []const u8) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.tool_calls.items, 0..) |id, index| {
            if (!std.mem.eql(u8, id, call_id)) continue;
            alloc.free(self.tool_calls.swapRemove(index));
            return;
        }
    }

    fn clearToolCallsLocked(self: *Runtime, alloc: Allocator) void {
        for (self.tool_calls.items) |id| alloc.free(id);
        self.tool_calls.clearRetainingCapacity();
    }

    /// Called after a steer is queued: sets `cancel_flag` and returns true
    /// when the steer should cut the streaming reply short.
    pub fn claimInterrupt(self: *Runtime, cancel_flag: *std.atomic.Value(bool)) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.claimInterruptLocked(cancel_flag);
    }

    /// For a host that keeps the steering queue itself, as the web core's
    /// does, with `queued` steers in it: sets `cancel_flag` and returns true
    /// when they should cut the streaming reply short.
    pub fn claimHostInterrupt(self: *Runtime, queued: usize, cancel_flag: *std.atomic.Value(bool)) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.claimInterruptForLocked(queued > 0, cancel_flag);
    }

    /// A boundary of a turn whose host keeps the steering queue: until the
    /// next step streams, nothing is cut short.
    pub fn noteBoundary(self: *Runtime) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.step = null;
    }

    fn claimInterruptLocked(self: *Runtime, cancel_flag: *std.atomic.Value(bool)) bool {
        return self.claimInterruptForLocked(self.messages.items.len > 0 or self.handoff_pending, cancel_flag);
    }

    /// A steer that cannot join the turn, such as one with images, asks the
    /// turn to end at its next safe point so it can run next, as the fx CLI
    /// hands off: at once while the model streams a reply, else at the next
    /// boundary. Returns true when it interrupts the reply now. A turn that
    /// takes no more steering is ending anyway, and the request does nothing.
    pub fn requestHandoff(self: *Runtime, cancel_flag: *std.atomic.Value(bool)) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (!self.accepting or self.user_cancelled) return false;
        self.handoff_pending = true;
        return self.claimInterruptLocked(cancel_flag);
    }

    /// Whether the turn should end at this boundary for a handoff.
    pub fn handoffPending(self: *Runtime) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.handoff_pending and !self.user_cancelled;
    }

    fn claimInterruptForLocked(self: *Runtime, steering_queued: bool, cancel_flag: *std.atomic.Value(bool)) bool {
        if (!self.accepting or self.user_cancelled or self.interrupt_pending) return false;
        if (self.step == null or self.phase != .reply or self.tool_calls.items.len > 0) return false;
        if (!steering_queued) return false;
        self.interrupt_pending = true;
        cancel_flag.store(true, .seq_cst);
        return true;
    }

    /// Why steering cancelled the turn.
    pub const Interrupt = enum {
        /// A steer cut the reply short; the turn continues with it.
        steering,
        /// A handoff ends the turn.
        handoff,
    };

    /// At a cancel boundary: whether steering, not the user, cancelled the
    /// turn, and why. A steer's cancel is spent: `cancel_flag` is cleared and
    /// the turn continues with the steering. A handoff's ends the turn.
    pub fn takeInterrupt(self: *Runtime, cancel_flag: *std.atomic.Value(bool)) ?Interrupt {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (!self.interrupt_pending) return null;
        self.interrupt_pending = false;
        if (self.user_cancelled) return null;
        if (self.handoff_pending) return .handoff;
        cancel_flag.store(false, .seq_cst);
        return .steering;
    }

    /// A steer's interrupt the turn no longer needs, because a boundary
    /// placed its steer or the turn ended first, is spent: `cancel_flag` is
    /// cleared. A user cancel stays.
    pub fn releaseInterrupt(self: *Runtime, cancel_flag: *std.atomic.Value(bool)) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (!self.interrupt_pending or self.user_cancelled) return;
        self.interrupt_pending = false;
        cancel_flag.store(false, .seq_cst);
    }

    /// The user cancels the turn: it stops taking steering, a steer's
    /// interrupt is overridden, and `cancel_flag` is set. Queued steering is
    /// kept, so the turn's end can hand back the libfx inputs among it.
    pub fn cancelForUser(self: *Runtime, cancel_flag: *std.atomic.Value(bool)) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.accepting = false;
        self.user_cancelled = true;
        self.interrupt_pending = false;
        cancel_flag.store(true, .seq_cst);
    }

    /// Removes the queued libfx inputs, which the model never saw, and returns
    /// their ids in order, owned by `result_alloc`. Called as a turn ends, so
    /// a journaled session records them as withdrawn while they still belong
    /// to that turn, and its host can run them next. The turn takes no more
    /// steering from here: a later steer is refused instead of dropped.
    pub fn takeUnplacedInputs(self: *Runtime, backing: Allocator, result_alloc: Allocator) Allocator.Error![][]u8 {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.accepting = false;
        var count: usize = 0;
        for (self.messages.items) |entry| {
            if (entry.input_id != null) count += 1;
        }
        if (count == 0) return &.{};
        const ids = try result_alloc.alloc([]u8, count);
        errdefer result_alloc.free(ids);
        var copied: usize = 0;
        errdefer for (ids[0..copied]) |id| result_alloc.free(id);
        for (self.messages.items) |entry| {
            const id = entry.input_id orelse continue;
            ids[copied] = try result_alloc.dupe(u8, id);
            copied += 1;
        }
        var index: usize = 0;
        while (index < self.messages.items.len) {
            if (self.messages.items[index].input_id == null) {
                index += 1;
                continue;
            }
            const removed = self.messages.orderedRemove(index);
            self.queued_bytes -= removed.text.len;
            freeEntry(backing, removed);
        }
        return ids;
    }

    /// Keeps a libfx input that came after no turn took input, for the next turn, as a host steer no turn took
    /// is kept (`holdHostSteersLocked`). While a turn takes input, `enqueueInput` accepts it instead.
    pub fn holdLateInput(self: *Runtime, alloc: Allocator, text: []const u8, input_id: []const u8) InputError!void {
        if (!validInputId(input_id)) return error.InvalidInputId;
        if (text.len == 0) return error.EmptySteeringMessage;
        if (text.len > max_message_bytes) return error.SteeringMessageTooLarge;

        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.accepting) return error.SteeringNotActive;
        if (self.held.items.len >= max_messages) return error.SteeringQueueFull;
        for (self.held.items) |entry| {
            if (entry.input_id) |queued| if (std.mem.eql(u8, queued, input_id)) return error.InvalidInputId;
        }
        const owned = try alloc.dupe(u8, text);
        errdefer alloc.free(owned);
        const owned_id = try alloc.dupe(u8, input_id);
        errdefer alloc.free(owned_id);
        try self.held.append(alloc, .{ .text = owned, .input_id = owned_id });
    }

    pub fn enqueue(self: *Runtime, alloc: Allocator, text: []const u8) EnqueueError!void {
        return self.enqueueRequest(alloc, text, null, connection.no_connection);
    }

    /// Queues a libfx input under `input_id`, which no queued entry may share.
    pub fn enqueueInput(self: *Runtime, alloc: Allocator, text: []const u8, input_id: []const u8) InputError!void {
        if (!validInputId(input_id)) return error.InvalidInputId;
        return self.enqueueEntry(alloc, text, null, connection.no_connection, false, input_id, null);
    }

    /// Whether input `input_id` waits for a turn: queued for this one, or held for the next.
    pub fn hasInput(self: *Runtime, input_id: []const u8) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return indexOfInput(self.messages.items, input_id) != null or indexOfInput(self.held.items, input_id) != null;
    }

    /// Removes the input `input_id` that no turn took, queued or held. False when
    /// neither has it: a turn already took it for a model request, or it never arrived.
    pub fn withdraw(self: *Runtime, alloc: Allocator, input_id: []const u8) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (indexOfInput(self.messages.items, input_id)) |index| {
            const removed = self.messages.orderedRemove(index);
            self.queued_bytes -= removed.text.len;
            freeEntry(alloc, removed);
            return true;
        }
        // Held steers do not count in queued_bytes: holdHostSteersLocked took them out of it.
        if (indexOfInput(self.held.items, input_id)) |index| {
            freeEntry(alloc, self.held.orderedRemove(index));
            return true;
        }
        return false;
    }

    fn indexOfInput(entries: []const Entry, input_id: []const u8) ?usize {
        for (entries, 0..) |entry, index| {
            const id = entry.input_id orelse continue;
            if (std.mem.eql(u8, id, input_id)) return index;
        }
        return null;
    }

    /// The queued ACP steer that connection `from` sent with request `request_id`,
    /// matched as `withdrawRequest` matches it. Null when it is not queued.
    pub fn findQueuedRequest(self: *Runtime, from: connection.ConnectionId, request_id: RequestId) ?QueuedRequest {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.messages.items) |entry| {
            const id = entry.request_id orelse continue;
            if (!connection.sameConnection(entry.from, from) or !jsonrpc.requestIdsEqual(id, request_id)) continue;
            return .{ .v2_input_id = entry.v2_input_id };
        }
        return null;
    }

    pub fn validateEnqueue(self: *Runtime, text_len: usize) EnqueueError!void {
        if (text_len == 0) return error.EmptySteeringMessage;
        if (text_len > max_message_bytes) return error.SteeringMessageTooLarge;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (!self.accepting) return error.SteeringNotActive;
        if (self.messages.items.len >= max_messages or
            self.queued_bytes > max_queued_bytes - text_len)
        {
            return error.SteeringQueueFull;
        }
    }

    /// Queues text for the running turn. A supplied request ID is copied and
    /// reported by `finishTurn`, with `from`, the connection that sent it. The
    /// steer does not keep its turn (`Steer.keep_turn`).
    pub fn enqueueRequest(
        self: *Runtime,
        alloc: Allocator,
        text: []const u8,
        request_id: ?RequestId,
        from: connection.ConnectionId,
    ) EnqueueError!void {
        return self.enqueueRequestWithV2Id(alloc, text, request_id, from, false, null);
    }

    /// Queues text as `enqueueRequest` does, with whether its sender keeps its
    /// turns (`Steer.keep_turn`) and the v2 session log id the steer was accepted under.
    pub fn enqueueRequestWithV2Id(
        self: *Runtime,
        alloc: Allocator,
        text: []const u8,
        request_id: ?RequestId,
        from: connection.ConnectionId,
        keep_turn: bool,
        v2_input_id: ?u64,
    ) EnqueueError!void {
        return self.enqueueEntry(alloc, text, request_id, from, keep_turn, null, v2_input_id) catch |err| switch (err) {
            // Only an input id can be invalid, and none is given here.
            error.InvalidInputId => unreachable,
            else => |other| other,
        };
    }

    fn enqueueEntry(
        self: *Runtime,
        alloc: Allocator,
        text: []const u8,
        request_id: ?RequestId,
        from: connection.ConnectionId,
        keep_turn: bool,
        input_id: ?[]const u8,
        v2_input_id: ?u64,
    ) InputError!void {
        if (text.len == 0) return error.EmptySteeringMessage;
        if (text.len > max_message_bytes) return error.SteeringMessageTooLarge;

        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (!self.accepting) return error.SteeringNotActive;
        if (self.messages.items.len >= max_messages or
            self.queued_bytes > max_queued_bytes - text.len)
        {
            return error.SteeringQueueFull;
        }
        if (input_id) |id| {
            for (self.messages.items) |entry| {
                if (entry.input_id) |queued| if (std.mem.eql(u8, queued, id)) return error.InvalidInputId;
            }
        }
        try self.messages.ensureUnusedCapacity(alloc, 1);
        try self.absorbed.ensureTotalCapacity(alloc, self.absorbed.items.len + self.messages.items.len + 1);
        const owned = try alloc.dupe(u8, text);
        errdefer alloc.free(owned);
        const owned_input = if (input_id) |id| try alloc.dupe(u8, id) else null;
        errdefer if (owned_input) |id| alloc.free(id);
        const owned_id = if (request_id) |id| try dupeRequestId(alloc, id) else null;
        self.messages.appendAssumeCapacity(.{
            .text = owned,
            .request_id = owned_id,
            .input_id = owned_input,
            .from = from,
            .keep_turn = keep_turn,
            .v2_input_id = v2_input_id,
        });
        self.queued_bytes += owned.len;
    }

    /// Returns result-allocator-owned text and releases the queue-owned copies.
    /// After a user cancel it takes nothing: the turn is ending, and its end
    /// reports what was still queued.
    pub fn takeAll(
        self: *Runtime,
        backing: Allocator,
        result_alloc: Allocator,
        close_if_empty: bool,
    ) Allocator.Error!Drained {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.user_cancelled) return .{ .texts = &.{}, .request_ids = &.{} };
        // A boundary comes before the next step's request: until that step
        // streams, a compaction or the request itself may run, and neither is
        // a reply a steer cuts short.
        self.step = null;
        if (self.messages.items.len == 0) {
            if (close_if_empty) self.accepting = false;
            return .{ .texts = &.{}, .request_ids = &.{} };
        }

        const count = self.messages.items.len;
        const texts = try result_alloc.alloc([]u8, count);
        errdefer result_alloc.free(texts);
        const request_ids = try result_alloc.alloc(?RequestId, count);
        errdefer result_alloc.free(request_ids);
        const input_ids = try result_alloc.alloc(?[]u8, count);
        errdefer result_alloc.free(input_ids);
        const senders = try result_alloc.alloc(connection.ConnectionId, count);
        errdefer result_alloc.free(senders);
        const v2_input_ids: []?u64 = if (comptime runtime_profile.host.durable_sessions)
            try result_alloc.alloc(?u64, count)
        else
            &.{};
        errdefer if (comptime runtime_profile.host.durable_sessions) result_alloc.free(v2_input_ids);
        var copied: usize = 0;
        errdefer for (0..copied) |index| {
            result_alloc.free(texts[index]);
            if (request_ids[index]) |id| freeRequestId(result_alloc, id);
            if (input_ids[index]) |id| result_alloc.free(id);
        };
        for (self.messages.items, 0..) |entry, index| {
            texts[index] = try result_alloc.dupe(u8, entry.text);
            errdefer result_alloc.free(texts[index]);
            input_ids[index] = if (entry.input_id) |id| try result_alloc.dupe(u8, id) else null;
            errdefer if (input_ids[index]) |id| result_alloc.free(id);
            request_ids[index] = if (entry.request_id) |id| try dupeRequestId(result_alloc, id) else null;
            senders[index] = entry.from;
            if (comptime runtime_profile.host.durable_sessions) {
                v2_input_ids[index] = entry.v2_input_id;
            }
            copied += 1;
        }
        // Capacity for every queued request was reserved at enqueue.
        for (self.messages.items) |entry| {
            backing.free(entry.text);
            if (entry.input_id) |id| backing.free(id);
            if (entry.request_id) |id| self.absorbed.appendAssumeCapacity(.{ .id = id, .from = entry.from });
        }
        self.messages.clearRetainingCapacity();
        self.queued_bytes = 0;
        return .{
            .texts = texts,
            .request_ids = request_ids,
            .input_ids = input_ids,
            .senders = senders,
            .v2_input_ids = v2_input_ids,
        };
    }

    /// Stops accepting steering for the finished turn and reports the
    /// requests it absorbed and the ACP steers it never took, in order, with
    /// their text. Other queued steering is released.
    pub fn finishTurn(
        self: *Runtime,
        backing: Allocator,
        result_alloc: Allocator,
        reason: []const u8,
    ) Allocator.Error!Finished {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.accepting = false;

        var untaken_count: usize = 0;
        for (self.messages.items) |entry| {
            if (entry.request_id != null) untaken_count += 1;
        }
        const absorbed = try result_alloc.alloc(Sender, self.absorbed.items.len);
        errdefer result_alloc.free(absorbed);
        const untaken = try result_alloc.alloc(Steer, untaken_count);
        errdefer result_alloc.free(untaken);
        var copied_absorbed: usize = 0;
        errdefer freeSenders(result_alloc, absorbed[0..copied_absorbed]);
        for (self.absorbed.items, 0..) |sender, index| {
            absorbed[index] = .{ .id = try dupeRequestId(result_alloc, sender.id), .from = sender.from };
            copied_absorbed += 1;
        }
        var copied_untaken: usize = 0;
        errdefer freeSteers(result_alloc, untaken[0..copied_untaken]);
        for (self.messages.items) |entry| {
            const id = entry.request_id orelse continue;
            const text = try result_alloc.dupe(u8, entry.text);
            errdefer result_alloc.free(text);
            untaken[copied_untaken] = .{ .text = text, .request_id = try dupeRequestId(result_alloc, id), .from = entry.from, .keep_turn = entry.keep_turn, .v2_input_id = entry.v2_input_id };
            copied_untaken += 1;
        }
        // The untaken steers live on in the caller's copies, so only the
        // steering left after them is dropped.
        var index: usize = 0;
        while (index < self.messages.items.len) {
            if (self.messages.items[index].request_id == null) {
                index += 1;
                continue;
            }
            const handed_back = self.messages.orderedRemove(index);
            self.queued_bytes -= handed_back.text.len;
            freeEntry(backing, handed_back);
        }
        // Out of memory keeps the host steers queued, and clearLocked then drops and traces them.
        self.holdHostSteersLocked(backing) catch {};
        self.clearLocked(backing, reason);
        return .{ .absorbed = absorbed, .untaken = untaken };
    }

    /// Removes the queued ACP steer that connection `from` sent with request `id`.
    /// False when it is not queued from that connection: a turn took it, or it never
    /// arrived.
    pub fn withdrawRequest(self: *Runtime, alloc: Allocator, from: connection.ConnectionId, id: RequestId) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.messages.items, 0..) |entry, index| {
            const queued = entry.request_id orelse continue;
            if (!connection.sameConnection(entry.from, from) or !jsonrpc.requestIdsEqual(queued, id)) continue;
            const removed = self.messages.orderedRemove(index);
            self.queued_bytes -= removed.text.len;
            freeEntry(alloc, removed);
            return true;
        }
        return false;
    }

    /// Moves every queued ACP steer that connection `from` sent into `out`, in queue
    /// order, for the caller to answer or drop. A steer a turn took is no longer
    /// queued, so it stays with the turn. Nothing moves when `out` cannot grow.
    pub fn takeRequestsFrom(
        self: *Runtime,
        alloc: Allocator,
        from: connection.ConnectionId,
        out: *std.ArrayList(Steer),
    ) Allocator.Error!void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var count: usize = 0;
        for (self.messages.items) |entry| {
            if (entry.request_id != null and connection.sameConnection(entry.from, from)) count += 1;
        }
        try out.ensureUnusedCapacity(alloc, count);
        var index: usize = 0;
        while (index < self.messages.items.len) {
            const entry = self.messages.items[index];
            if (entry.request_id == null or !connection.sameConnection(entry.from, from)) {
                index += 1;
                continue;
            }
            const removed = self.messages.orderedRemove(index);
            self.queued_bytes -= removed.text.len;
            if (removed.input_id) |id| alloc.free(id);
            out.appendAssumeCapacity(.{
                .text = removed.text,
                .request_id = removed.request_id.?,
                .from = removed.from,
                .keep_turn = removed.keep_turn,
                .v2_input_id = removed.v2_input_id,
            });
        }
    }

    /// Moves the steers that connection `from` sent and the turn has taken into `out`, so the caller
    /// answers them now. The turn's end then finds none of them and does not answer them again.
    /// `out` gets room for every match before anything moves, so a failure takes nothing.
    pub fn takeAbsorbedFrom(
        self: *Runtime,
        alloc: Allocator,
        from: connection.ConnectionId,
        out: *std.ArrayList(Sender),
    ) Allocator.Error!void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var count: usize = 0;
        for (self.absorbed.items) |sender| {
            if (connection.sameConnection(sender.from, from)) count += 1;
        }
        try out.ensureUnusedCapacity(alloc, count);
        var index: usize = 0;
        while (index < self.absorbed.items.len) {
            if (!connection.sameConnection(self.absorbed.items[index].from, from)) {
                index += 1;
                continue;
            }
            out.appendAssumeCapacity(self.absorbed.orderedRemove(index));
        }
    }

    pub fn close(self: *Runtime, alloc: Allocator, reason: []const u8) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.accepting = false;
        self.clearLocked(alloc, reason);
        self.dropHeldLocked(alloc, reason);
    }

    pub fn clear(self: *Runtime, alloc: Allocator, reason: []const u8) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.clearLocked(alloc, reason);
    }

    fn clearLocked(self: *Runtime, alloc: Allocator, reason: []const u8) void {
        if (self.messages.items.len > 0) {
            debug_trace.logf(
                "acp",
                "dropped steering messages={d} bytes={d} reason={s}",
                .{ self.messages.items.len, self.queued_bytes, reason },
            );
        }
        for (self.messages.items) |entry| freeEntry(alloc, entry);
        self.messages.clearRetainingCapacity();
        freeSenders(alloc, self.absorbed.items);
        self.absorbed.clearRetainingCapacity();
        self.queued_bytes = 0;
    }

    /// Puts the held host steers at the front of the queue, ahead of anything the turn takes.
    /// The caller holds the mutex. If the queue cannot grow, they stay held and the trace says so.
    fn joinHeldLocked(self: *Runtime, alloc: Allocator) void {
        if (self.held.items.len == 0) return;
        self.messages.insertSlice(alloc, 0, self.held.items) catch {
            debug_trace.logf("acp", "held steering messages wait for the next turn count={d} reason=out_of_memory", .{self.held.items.len});
            return;
        };
        for (self.held.items) |entry| self.queued_bytes += entry.text.len;
        self.held.clearRetainingCapacity();
    }

    /// Moves the queued host steers, the ones no turn took, into `held`. The caller holds the
    /// mutex, and has already taken the ACP steers out of the queue.
    fn holdHostSteersLocked(self: *Runtime, alloc: Allocator) Allocator.Error!void {
        // These were sent before any late input already held, so they go first.
        try self.held.insertSlice(alloc, 0, self.messages.items);
        for (self.messages.items) |entry| self.queued_bytes -= entry.text.len;
        self.messages.clearRetainingCapacity();
    }

    fn dropHeldLocked(self: *Runtime, alloc: Allocator, reason: []const u8) void {
        if (self.held.items.len > 0) {
            debug_trace.logf("acp", "dropped held steering messages={d} reason={s}", .{ self.held.items.len, reason });
        }
        for (self.held.items) |entry| freeEntry(alloc, entry);
        self.held.clearRetainingCapacity();
    }

    pub fn deinit(self: *Runtime, alloc: Allocator) void {
        self.close(alloc, "runtime_deinit");
        self.clearToolCallsLocked(alloc);
        self.held.deinit(alloc);
        self.messages.deinit(alloc);
        self.absorbed.deinit(alloc);
        self.tool_calls.deinit(alloc);
        self.* = .{};
    }
};

pub fn freeDrained(alloc: Allocator, drained: Drained) void {
    for (drained.texts) |text| alloc.free(text);
    if (drained.texts.len > 0) alloc.free(drained.texts);
    for (drained.request_ids) |maybe_id| if (maybe_id) |id| freeRequestId(alloc, id);
    if (drained.request_ids.len > 0) alloc.free(drained.request_ids);
    for (drained.input_ids) |maybe_id| if (maybe_id) |id| alloc.free(id);
    if (drained.input_ids.len > 0) alloc.free(drained.input_ids);
    if (drained.senders.len > 0) alloc.free(drained.senders);
    if (comptime runtime_profile.host.durable_sessions) {
        if (drained.v2_input_ids.len > 0) alloc.free(drained.v2_input_ids);
    }
}

fn freeEntry(alloc: Allocator, entry: Entry) void {
    alloc.free(entry.text);
    if (entry.request_id) |id| freeRequestId(alloc, id);
    if (entry.input_id) |id| alloc.free(id);
}

const dupeRequestId = jsonrpc.dupeRequestId;
const freeRequestId = jsonrpc.freeRequestId;

test "libfx steering runtime preserves order and releases drained storage" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    runtime.open(alloc);

    try runtime.enqueue(alloc, "first");
    try runtime.enqueue(alloc, "second");
    const drained = try runtime.takeAll(alloc, alloc, false);
    defer freeDrained(alloc, drained);
    try std.testing.expectEqual(@as(usize, 2), drained.texts.len);
    try std.testing.expectEqualStrings("first", drained.texts[0]);
    try std.testing.expectEqualStrings("second", drained.texts[1]);
    try std.testing.expect(drained.request_ids[0] == null);
    try std.testing.expectEqual(@as(usize, 0), runtime.messages.items.len);
    try std.testing.expectEqual(@as(usize, 0), runtime.queued_bytes);
}

test "libfx steering runtime bounds each message and total queue" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    runtime.open(alloc);

    try std.testing.expectError(error.EmptySteeringMessage, runtime.enqueue(alloc, ""));
    const oversized = try alloc.alloc(u8, max_message_bytes + 1);
    defer alloc.free(oversized);
    @memset(oversized, 'x');
    try std.testing.expectError(error.SteeringMessageTooLarge, runtime.enqueue(alloc, oversized));

    const message = text_utils.repeat("x", max_queued_bytes / max_messages);
    for (0..max_messages) |_| try runtime.enqueue(alloc, message);
    try std.testing.expectError(error.SteeringQueueFull, runtime.enqueue(alloc, "overflow"));
    runtime.clear(alloc, "test");
    try std.testing.expectEqual(@as(usize, 0), runtime.queued_bytes);
}

test "steering runtime reports absorbed and untaken prompt requests when a turn ends" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);

    try std.testing.expectError(error.SteeringNotActive, runtime.enqueueRequest(alloc, "early", .{ .integer = 1 }, 1));
    runtime.open(alloc);
    try runtime.enqueueRequest(alloc, "the other tab", .{ .string = "steer-1" }, 1);
    const drained = try runtime.takeAll(alloc, alloc, false);
    defer freeDrained(alloc, drained);
    try std.testing.expectEqualStrings("the other tab", drained.texts[0]);
    try std.testing.expectEqualStrings("steer-1", drained.request_ids[0].?.string);

    try runtime.enqueueRequest(alloc, "just summarize", .{ .integer = 7 }, 1);
    const finished = try runtime.finishTurn(alloc, alloc, "test");
    defer finished.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), finished.absorbed.len);
    try std.testing.expectEqualStrings("steer-1", finished.absorbed[0].id.string);
    try std.testing.expectEqual(@as(usize, 1), finished.untaken.len);
    try std.testing.expectEqual(@as(i64, 7), finished.untaken[0].request_id.integer);
    try std.testing.expectEqualStrings("just summarize", finished.untaken[0].text);
    try std.testing.expectError(error.SteeringNotActive, runtime.enqueueRequest(alloc, "late", .{ .integer = 8 }, 1));
    try std.testing.expectEqual(@as(usize, 0), runtime.messages.items.len);
    try std.testing.expectEqual(@as(usize, 0), runtime.queued_bytes);
    try std.testing.expectEqual(@as(usize, 0), runtime.absorbed.items.len);
}

test "a libfx steer interrupts a streaming reply and the cancel boundary continues the turn" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var cancel_flag = std.atomic.Value(bool).init(false);
    runtime.open(alloc);

    // No step has started: nothing to interrupt yet.
    try runtime.enqueueInput(alloc, "use tabs", "in_1");
    try std.testing.expect(!runtime.claimInterrupt(&cancel_flag));
    // The reply starts streaming with the steer queued: it interrupts at once.
    try std.testing.expect(runtime.notePhase(1, .reply, &cancel_flag));
    try std.testing.expect(cancel_flag.load(.seq_cst));
    // One interrupt at a time.
    try runtime.enqueueInput(alloc, "be brief", "in_2");
    try std.testing.expect(!runtime.claimInterrupt(&cancel_flag));

    try std.testing.expectEqual(Runtime.Interrupt.steering, runtime.takeInterrupt(&cancel_flag).?);
    try std.testing.expect(!cancel_flag.load(.seq_cst));
    try std.testing.expectEqual(@as(?Runtime.Interrupt, null), runtime.takeInterrupt(&cancel_flag));
    const drained = try runtime.takeAll(alloc, alloc, false);
    defer freeDrained(alloc, drained);
    try std.testing.expectEqual(@as(usize, 2), drained.texts.len);
    try std.testing.expectEqualStrings("in_1", drained.input_ids[0].?);

    // Between the boundary and the next step's reply nothing is cut short;
    // that reply is.
    try runtime.enqueueInput(alloc, "also this", "in_3");
    try std.testing.expect(!runtime.claimInterrupt(&cancel_flag));
    try std.testing.expect(runtime.notePhase(2, .reply, &cancel_flag));
}

test "a libfx steer waits while the step works on tool calls or a tool runs" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var cancel_flag = std.atomic.Value(bool).init(false);
    runtime.open(alloc);

    try std.testing.expect(!runtime.notePhase(1, .tools, &cancel_flag));
    try runtime.enqueueInput(alloc, "use tabs", "in_1");
    try std.testing.expect(!runtime.claimInterrupt(&cancel_flag));
    // Text after a tool call's arguments in the same step is still that step.
    try std.testing.expect(!runtime.notePhase(1, .reply, &cancel_flag));
    runtime.noteToolStarted(alloc, "call-1");
    runtime.noteToolStarted(alloc, "call-1");
    // A tool still runs while the next step starts.
    try std.testing.expect(!runtime.notePhase(2, .reply, &cancel_flag));
    // An end for a call that never started changes nothing.
    runtime.noteToolEnded(alloc, "call-9");
    try std.testing.expect(!runtime.claimInterrupt(&cancel_flag));
    runtime.noteToolEnded(alloc, "call-1");
    try std.testing.expect(!cancel_flag.load(.seq_cst));
    // The boundary before the next request takes the steer; with it queued
    // instead, the next streaming reply is cut short.
    try std.testing.expect(runtime.notePhase(3, .reply, &cancel_flag));
    try std.testing.expect(cancel_flag.load(.seq_cst));
}

test "a user cancel overrides a libfx steer's interrupt and keeps queued inputs for the turn's end" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var cancel_flag = std.atomic.Value(bool).init(false);
    runtime.open(alloc);

    _ = runtime.notePhase(1, .reply, &cancel_flag);
    try runtime.enqueueInput(alloc, "use tabs", "in_1");
    try runtime.enqueue(alloc, "no id");
    try std.testing.expect(runtime.claimInterrupt(&cancel_flag));
    runtime.cancelForUser(&cancel_flag);
    try std.testing.expect(cancel_flag.load(.seq_cst));
    // The cancel boundary ends the turn, which takes nothing more.
    try std.testing.expectEqual(@as(?Runtime.Interrupt, null), runtime.takeInterrupt(&cancel_flag));
    try std.testing.expect(cancel_flag.load(.seq_cst));
    const drained = try runtime.takeAll(alloc, alloc, false);
    defer freeDrained(alloc, drained);
    try std.testing.expectEqual(@as(usize, 0), drained.texts.len);
    try std.testing.expectError(error.SteeringNotActive, runtime.enqueueInput(alloc, "late", "in_2"));

    // As the turn ends, the libfx input is handed back; the rest stays for
    // the turn's end to report.
    const unplaced = try runtime.takeUnplacedInputs(alloc, alloc);
    defer {
        for (unplaced) |id| alloc.free(id);
        alloc.free(unplaced);
    }
    try std.testing.expectEqual(@as(usize, 1), unplaced.len);
    try std.testing.expectEqualStrings("in_1", unplaced[0]);
    try std.testing.expectEqual(@as(usize, 1), runtime.messages.items.len);
    try std.testing.expectEqual(@as(usize, "no id".len), runtime.queued_bytes);
    const finished = try runtime.finishTurn(alloc, alloc, "test");
    defer finished.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), runtime.messages.items.len);

    // The next turn starts with no cancel and no interrupt.
    runtime.open(alloc);
    try std.testing.expect(!runtime.user_cancelled);
    try runtime.enqueueInput(alloc, "next", "in_3");
}

test "a libfx handoff ends a streaming reply at once and a tool step at its boundary" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var cancel_flag = std.atomic.Value(bool).init(false);
    runtime.open(alloc);

    // While the model streams a reply, a handoff cuts it short, and the cancel
    // boundary that follows ends the turn with the cancel still set.
    _ = runtime.notePhase(1, .reply, &cancel_flag);
    try std.testing.expect(runtime.requestHandoff(&cancel_flag));
    try std.testing.expect(cancel_flag.load(.seq_cst));
    try std.testing.expectEqual(Runtime.Interrupt.handoff, runtime.takeInterrupt(&cancel_flag).?);
    try std.testing.expect(cancel_flag.load(.seq_cst));

    // While the step works on a tool call, the handoff waits for the boundary.
    cancel_flag.store(false, .seq_cst);
    runtime.open(alloc);
    try std.testing.expect(!runtime.notePhase(1, .tools, &cancel_flag));
    try std.testing.expect(!runtime.requestHandoff(&cancel_flag));
    try std.testing.expect(!cancel_flag.load(.seq_cst));
    try std.testing.expect(runtime.handoffPending());

    // A cancelled turn takes no handoff.
    runtime.open(alloc);
    runtime.cancelForUser(&cancel_flag);
    try std.testing.expect(!runtime.requestHandoff(&cancel_flag));
    try std.testing.expect(!runtime.handoffPending());
}

test "a libfx steer's interrupt is spent once its steer is placed or its turn ends, and the turn's end refuses more" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var cancel_flag = std.atomic.Value(bool).init(false);
    runtime.open(alloc);

    // A model announcing a tool call ends what a steer may cut short.
    _ = runtime.notePhase(1, .reply, &cancel_flag);
    runtime.noteToolsPhase();
    try runtime.enqueueInput(alloc, "use tabs", "in_1");
    try std.testing.expect(!runtime.claimInterrupt(&cancel_flag));

    // An interrupt a boundary no longer needs is spent; a user cancel is not.
    try std.testing.expect(runtime.notePhase(2, .reply, &cancel_flag));
    runtime.releaseInterrupt(&cancel_flag);
    try std.testing.expect(!cancel_flag.load(.seq_cst));
    try std.testing.expectEqual(@as(?Runtime.Interrupt, null), runtime.takeInterrupt(&cancel_flag));
    runtime.cancelForUser(&cancel_flag);
    runtime.releaseInterrupt(&cancel_flag);
    try std.testing.expect(cancel_flag.load(.seq_cst));

    // After the turn's end hands back its inputs, a late steer is refused.
    runtime.open(alloc);
    try runtime.enqueueInput(alloc, "late enough", "in_2");
    const unplaced = try runtime.takeUnplacedInputs(alloc, alloc);
    defer {
        for (unplaced) |id| alloc.free(id);
        alloc.free(unplaced);
    }
    try std.testing.expectEqual(@as(usize, 1), unplaced.len);
    try std.testing.expectError(error.SteeringNotActive, runtime.enqueueInput(alloc, "too late", "in_3"));
}

test "a libfx input that comes after the turn stopped runs in the next turn" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var cancel_flag = std.atomic.Value(bool).init(false);

    try runtime.holdLateInput(alloc, "early", "in_0");
    runtime.open(alloc);
    _ = runtime.notePhase(1, .reply, &cancel_flag);
    runtime.cancelForUser(&cancel_flag);
    try std.testing.expectError(error.SteeringNotActive, runtime.enqueueInput(alloc, "late", "in_1"));
    try runtime.holdLateInput(alloc, "late", "in_1");
    try std.testing.expectError(error.InvalidInputId, runtime.holdLateInput(alloc, "again", "in_1"));

    const finished = try runtime.finishTurn(alloc, alloc, "turn_finished");
    defer finished.deinit(alloc);
    runtime.open(alloc);
    const drained = try runtime.takeAll(alloc, alloc, false);
    defer freeDrained(alloc, drained);
    try std.testing.expectEqual(@as(usize, 2), drained.texts.len);
    try std.testing.expectEqualStrings("early", drained.texts[0]);
    try std.testing.expectEqualStrings("late", drained.texts[1]);
}

test "a late libfx input held for the next turn can be withdrawn before that turn" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);

    try runtime.holdLateInput(alloc, "withdraw me", "in_5");
    try runtime.holdLateInput(alloc, "keep me", "in_6");
    // Held inputs do not count in queued_bytes until a turn joins them.
    try std.testing.expectEqual(@as(usize, 0), runtime.queued_bytes);
    try std.testing.expect(runtime.hasInput("in_5"));
    try std.testing.expect(runtime.withdraw(alloc, "in_5"));
    try std.testing.expect(!runtime.hasInput("in_5"));
    try std.testing.expect(!runtime.withdraw(alloc, "in_5"));
    try std.testing.expectEqual(@as(usize, 0), runtime.queued_bytes);

    runtime.open(alloc);
    try std.testing.expectEqual(@as(usize, "keep me".len), runtime.queued_bytes);
    const drained = try runtime.takeAll(alloc, alloc, false);
    defer freeDrained(alloc, drained);
    try std.testing.expectEqual(@as(usize, 1), drained.texts.len);
    try std.testing.expectEqualStrings("keep me", drained.texts[0]);
    try std.testing.expectEqual(@as(usize, 0), runtime.queued_bytes);
}

test "steering a web host keeps interrupts the reply under the same rule" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var cancel_flag = std.atomic.Value(bool).init(false);
    runtime.open(alloc);

    try std.testing.expect(!runtime.claimHostInterrupt(1, &cancel_flag));
    _ = runtime.notePhase(1, .reply, &cancel_flag);
    try std.testing.expect(!runtime.claimHostInterrupt(0, &cancel_flag));
    try std.testing.expect(runtime.claimHostInterrupt(1, &cancel_flag));
    try std.testing.expectEqual(Runtime.Interrupt.steering, runtime.takeInterrupt(&cancel_flag).?);
    runtime.noteBoundary();
    try std.testing.expect(!runtime.claimHostInterrupt(1, &cancel_flag));
}

test "libfx steering withdraws a queued input until the turn takes it" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    runtime.open(alloc);

    try std.testing.expectError(error.InvalidInputId, runtime.enqueueInput(alloc, "text", "bad id"));
    try runtime.enqueueInput(alloc, "use tabs", "in_1");
    try runtime.enqueueInput(alloc, "skip tests", "in_2");
    try std.testing.expectError(error.InvalidInputId, runtime.enqueueInput(alloc, "again", "in_2"));
    try runtime.enqueueInput(alloc, "be brief", "in_3");
    try std.testing.expect(runtime.withdraw(alloc, "in_2"));
    try std.testing.expect(!runtime.withdraw(alloc, "in_2"));
    try std.testing.expectEqual(@as(usize, "use tabs".len + "be brief".len), runtime.queued_bytes);

    const drained = try runtime.takeAll(alloc, alloc, false);
    defer freeDrained(alloc, drained);
    try std.testing.expectEqual(@as(usize, 2), drained.texts.len);
    try std.testing.expectEqualStrings("in_1", drained.input_ids[0].?);
    try std.testing.expectEqualStrings("be brief", drained.texts[1]);
    try std.testing.expectEqualStrings("in_3", drained.input_ids[1].?);
    // Taken for a model request: too late to withdraw.
    try std.testing.expect(!runtime.withdraw(alloc, "in_1"));
}

test "steering runtime withdraws a queued ACP steer by its request id, in order" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    runtime.open(alloc);
    try runtime.enqueueRequest(alloc, "first", .{ .integer = 1 }, 1);
    try runtime.enqueueRequest(alloc, "second", .{ .string = "s2" }, 1);
    try runtime.enqueueRequest(alloc, "third", .{ .integer = 3 }, 1);

    try std.testing.expect(runtime.withdrawRequest(alloc, 1, .{ .string = "s2" }));
    try std.testing.expect(!runtime.withdrawRequest(alloc, 1, .{ .string = "s2" }));
    try std.testing.expect(!runtime.withdrawRequest(alloc, 1, .{ .integer = 9 }));
    try std.testing.expectEqual(@as(usize, "first".len + "third".len), runtime.queued_bytes);

    const finished = try runtime.finishTurn(alloc, alloc, "test");
    defer finished.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), finished.untaken.len);
    try std.testing.expectEqualStrings("first", finished.untaken[0].text);
    try std.testing.expectEqualStrings("third", finished.untaken[1].text);
}

test "steering runtime keeps a libfx input out of the untaken ACP steers" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    runtime.open(alloc);
    try runtime.enqueueInput(alloc, "journaled", "in-1");
    try runtime.enqueueRequest(alloc, "acp steer", .{ .integer = 2 }, 1);

    const finished = try runtime.finishTurn(alloc, alloc, "test");
    defer finished.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), finished.untaken.len);
    try std.testing.expectEqualStrings("acp steer", finished.untaken[0].text);
    try std.testing.expectEqual(@as(usize, 0), runtime.messages.items.len);
}

test "a libfx input no turn takes runs in the next turn when no journal holds it" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    runtime.open(alloc);
    try runtime.enqueueInput(alloc, "keep this", "in_1");

    // A host steer has no request to answer, so it is not one of the ACP steers the line takes.
    const finished = try runtime.finishTurn(alloc, alloc, "test");
    defer finished.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), finished.untaken.len);
    try std.testing.expectEqual(@as(usize, 0), runtime.messages.items.len);

    runtime.open(alloc);
    const drained = try runtime.takeAll(alloc, alloc, false);
    defer freeDrained(alloc, drained);
    try std.testing.expectEqual(@as(usize, 1), drained.texts.len);
    try std.testing.expectEqualStrings("keep this", drained.texts[0]);
}

test "a held libfx input that the host withdraws before the next turn does not run in it" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    runtime.open(alloc);
    try runtime.enqueueInput(alloc, "withdraw me", "in_2");
    const finished = try runtime.finishTurn(alloc, alloc, "test");
    defer finished.deinit(alloc);

    // No turn took it, so withdraw_steer takes it back (sh-fx.md "Host steering").
    try std.testing.expect(runtime.hasInput("in_2"));
    try std.testing.expect(runtime.withdraw(alloc, "in_2"));
    try std.testing.expect(!runtime.hasInput("in_2"));
    try std.testing.expect(!runtime.withdraw(alloc, "in_2"));

    runtime.open(alloc);
    const drained = try runtime.takeAll(alloc, alloc, false);
    defer freeDrained(alloc, drained);
    try std.testing.expectEqual(@as(usize, 0), drained.texts.len);
}

test "a held libfx input leaves with the session when the session closes" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    runtime.open(alloc);
    try runtime.enqueueInput(alloc, "lost with the session", "in_9");
    const finished = try runtime.finishTurn(alloc, alloc, "test");
    defer finished.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), runtime.held.items.len);

    runtime.close(alloc, "session_release");
    try std.testing.expectEqual(@as(usize, 0), runtime.held.items.len);
}

test "a withdrawal from one connection leaves a queued steer with the same request id from another connection" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    runtime.open(alloc);
    try runtime.enqueueRequest(alloc, "from a", .{ .integer = 5 }, 1);
    try runtime.enqueueRequest(alloc, "from b", .{ .integer = 5 }, 2);

    try std.testing.expect(runtime.withdrawRequest(alloc, 1, .{ .integer = 5 }));
    try std.testing.expect(!runtime.withdrawRequest(alloc, 1, .{ .integer = 5 }));
    try std.testing.expectEqual(@as(usize, "from b".len), runtime.queued_bytes);

    const finished = try runtime.finishTurn(alloc, alloc, "test");
    defer finished.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), finished.untaken.len);
    try std.testing.expectEqualStrings("from b", finished.untaken[0].text);
    try std.testing.expectEqual(@as(connection.ConnectionId, 2), finished.untaken[0].from);
}

test "takeAbsorbedFrom moves one client's taken steers out of the turn's list, once" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    runtime.open(alloc);
    try runtime.enqueueRequest(alloc, "from one", .{ .integer = 1 }, 1);
    try runtime.enqueueRequest(alloc, "from two", .{ .integer = 2 }, 2);
    const drained = try runtime.takeAll(alloc, alloc, false);
    defer freeDrained(alloc, drained);

    var taken: std.ArrayList(Sender) = .empty;
    defer {
        freeSenders(alloc, taken.items);
        taken.deinit(alloc);
    }
    try runtime.takeAbsorbedFrom(alloc, 1, &taken);
    try std.testing.expectEqual(@as(usize, 1), taken.items.len);
    try std.testing.expectEqual(@as(i64, 1), taken.items[0].id.integer);
    try std.testing.expectEqual(@as(usize, 1), runtime.absorbed.items.len);
    try std.testing.expectEqual(@as(i64, 2), runtime.absorbed.items[0].id.integer);

    try runtime.takeAbsorbedFrom(alloc, 1, &taken);
    try std.testing.expectEqual(@as(usize, 1), taken.items.len);
}

test "markAnsweredFrom marks one client's steers that started a turn, once" {
    const alloc = std.testing.allocator;
    var senders = [_]Sender{
        .{ .id = .{ .integer = 7 }, .from = 2 },
        .{ .id = .{ .integer = 8 }, .from = 3 },
        .{ .id = .{ .integer = 9 }, .from = 2 },
    };
    var marked: std.ArrayList(RequestId) = .empty;
    defer marked.deinit(alloc);
    try markAnsweredFrom(alloc, &senders, 2, &marked);
    try std.testing.expectEqual(@as(usize, 2), marked.items.len);
    try std.testing.expectEqual(@as(i64, 7), marked.items[0].integer);
    try std.testing.expectEqual(@as(i64, 9), marked.items[1].integer);
    try std.testing.expect(senders[0].answered);
    try std.testing.expect(!senders[1].answered);
    try std.testing.expect(senders[2].answered);

    try markAnsweredFrom(alloc, &senders, 2, &marked);
    try std.testing.expectEqual(@as(usize, 2), marked.items.len);
}

test "a steer the turn never took keeps its v2 log id when the turn hands it back or a follower takes it" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    runtime.open(alloc);

    try runtime.enqueueRequestWithV2Id(alloc, "first", .{ .integer = 11 }, 1, true, 101);
    try runtime.enqueueRequestWithV2Id(alloc, "second", .{ .integer = 12 }, 2, false, 102);

    var taken: std.ArrayList(Steer) = .empty;
    defer {
        freeSteers(alloc, taken.items);
        taken.deinit(alloc);
    }
    try runtime.takeRequestsFrom(alloc, 2, &taken);
    try std.testing.expectEqual(@as(usize, 1), taken.items.len);
    try std.testing.expectEqual(@as(?u64, 102), taken.items[0].v2_input_id);
    try std.testing.expect(!taken.items[0].keep_turn);

    const finished = try runtime.finishTurn(alloc, alloc, "turn_finished");
    defer finished.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), finished.untaken.len);
    try std.testing.expectEqualStrings("first", finished.untaken[0].text);
    try std.testing.expectEqual(@as(?u64, 101), finished.untaken[0].v2_input_id);
    try std.testing.expect(finished.untaken[0].keep_turn);
}

test "eb03: steering runtime carries v2_input_id, peeks ids, and withdraws request ids" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    runtime.open(alloc);

    try runtime.enqueueRequestWithV2Id(alloc, "first", .{ .integer = 11 }, 1, false, 101);
    try runtime.enqueueRequestWithV2Id(alloc, "second", .{ .string = "req-2" }, 1, false, 102);

    try std.testing.expectEqual(@as(?u64, 101), runtime.findQueuedRequest(1, .{ .integer = 11 }).?.v2_input_id);
    try std.testing.expect(runtime.withdrawRequest(alloc, 1, .{ .integer = 11 }));
    try std.testing.expect(!runtime.withdrawRequest(alloc, 1, .{ .integer = 11 }));
    try std.testing.expect(runtime.findQueuedRequest(1, .{ .integer = 11 }) == null);

    const drained = try runtime.takeAll(alloc, alloc, false);
    defer freeDrained(alloc, drained);
    try std.testing.expectEqual(@as(usize, 1), drained.texts.len);
    try std.testing.expectEqualStrings("second", drained.texts[0]);
    try std.testing.expectEqual(@as(?u64, 102), drained.v2_input_ids[0]);
}
