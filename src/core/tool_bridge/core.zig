//! The `fx mcp call` bridge: how a running session takes MCP tool calls from
//! the commands its shell runs, so a large result can go to a file instead of
//! into the model's context.
//!
//! `step` is the whole decision: given the bridge's state and one event, it
//! returns the next state and the effects to run. It performs no I/O and reads
//! no clock, randomness, environment, or global. The shell around it makes the
//! tokens, owns the socket and each client's connection, asks the permission
//! check, runs the MCP call, writes the reply, and feeds each result back as an
//! event. Request arguments and results never pass through here: the shell
//! keeps them by request id, and the core decides only what happens to them.
//!
//! `tests/tla/mcp_call/spec/McpCall.tla` models `step` action for action, and
//! `abstract` maps a state onto that model's variables. The laws below are the
//! model's properties; `tests/tla/mcp_call/design/DESIGN.md` lists where each
//! one is enforced.
//!
//! Outside its tests, this file imports only `std`, so the JSON-lines harness
//! in `tests/tla/drivers/mcp_call/` can build it on its own.
const std = @import("std");

/// The request protocol this build speaks. A client from another fx build may
/// speak another one, and is refused with a reason rather than misread.
pub const protocol_version: u32 = 1;

/// The requests a state can hold at once, in any stage: one for each
/// connection the bridge serves (`bridge.zig` `max_connections`).
pub const max_entries = 64;

/// How long a request whose permission check needs a person may wait for a
/// turn of its agent, when none can answer before one: an editor that shows
/// prompts only in a prompt turn, or a subagent whose parent answers in its turn.
pub const turn_wait_ms: u32 = 120_000;

/// Calls in flight at once, unless the shell asks for fewer. Each holds its
/// result in memory until its reply is written; an allowed request past it
/// waits in the queue (`Stage.queued`).
pub const default_capacity: u8 = 16;

/// The bridge's own registration and the shell calls it serves at once. The
/// bridge refuses a shell call past it (`bridge.zig` `register`).
pub const max_owners = 1 + 256;

/// A bearer secret the shell makes for one owner: 32 random bytes.
pub const Token = [32]u8;

/// Who a request acts for: the bridge's own registration, or a command.
pub const OwnerId = enum(u32) {
    main = 0,
    _,
};

/// The agent a command acts for, as the shell numbers its agents: its
/// permission check and its turns are that agent's.
pub const AgentId = enum(u32) {
    _,
};

/// The chat a command runs in, as the shell numbers its chats: two chats in
/// one process, as in ACP, have two (`tests/tla/mcp_call/spec/McpCall.tla`
/// `Sessions`).
pub const SessionId = enum(u32) {
    _,
};

/// The bridge's own owner is in the first chat, as the model's `s1`.
pub const main_session: SessionId = @fromBackingInt(1);

/// A request's id, unique within one process. Ids are never reused, so an
/// answer that names one can never reach a later request.
pub const RequestId = enum(u64) {
    _,
};

pub const Stage = enum {
    /// The permission check is deciding.
    authorizing,
    /// The check needs a person, and none can answer until a turn of the
    /// request's agent starts. It holds no room.
    awaiting_turn,
    /// Allowed, it waits for one of `capacity` calls in flight, first in
    /// first out.
    queued,
    /// The MCP call is running.
    calling,
    /// The reply is being written.
    replying,
    /// A short answer is being written: a denial, or a refusal after a wait
    /// that ran out or an end that let the request go. It holds no result.
    answering,
    /// The client or its owner left while the check was deciding; the shell
    /// still owes its answer.
    abandoned_auth,
    /// The client or its owner left while the call ran; the shell still owes
    /// its end.
    abandoned_call,
};

/// `needs_turn`: the check needs a person, and none can answer until a turn
/// of the agent starts.
pub const Decision = enum { allow, deny, needs_turn };
pub const Delivery = enum { delivered, lost };

/// How an MCP call ended. A cancelled call ends `failed`. `busy`: the call
/// waited its full time for room on its MCP server, which already ran its
/// most calls, and never reached it, or a target was held by another call.
pub const Outcome = enum { ok, tool_error, failed, busy };

/// `busy`: the request waited its full time for room, in the queue or on its
/// server, or a target was held by another call. `ended`: its command or the
/// bridge ended while it waited for room or a turn. `no_turn`: its check needed
/// a person, and no turn of its agent came to ask one before its wait ran out.
pub const ReplyOutcome = enum { ok, tool_error, failed, denied, busy, ended, no_turn };

/// Why a request was not admitted, in the order the checks run.
pub const Refusal = enum { closed, unauthorized, unsupported_version, busy };

/// What a command may ask about its own session (`context_request`): the
/// protocol, the session and agent it acts for, or to set its status.
pub const ContextOp = enum { hello, info, status };

/// User data, or an answer about it, that the core discards.
pub const Drop = enum {
    /// An answer for a request that is gone or does not wait for it.
    stale,
    /// A call result whose client is gone.
    result_dropped,
    /// A reply the shell could not write.
    reply_lost,
};

pub const Owner = struct {
    id: OwnerId,
    token: Token,
    agent: AgentId,
    session: SessionId,
    /// Whether the owner holds a status: its latest `status` request set
    /// one. The shell keeps the text; the status goes with the owner, so a
    /// command's end, a stop, and a new process take it away
    /// (`tests/tla/mcp_call/spec/McpCall.tla` StatusBounded).
    status: bool = false,
};

pub const Entry = struct {
    id: RequestId,
    owner: OwnerId,
    stage: Stage,
};

pub const State = struct {
    open: bool = false,
    /// Calls in flight at once (`inFlight`).
    capacity: u8 = default_capacity,
    /// Requests held at once, in any stage. A request past it is refused
    /// `busy`. Fewer than `max_entries` only when the shell asks.
    entry_limit: u8 = max_entries,
    owners: [max_owners]?Owner = @splat(null),
    /// The id the next admitted request takes.
    next: u64 = 0,
    slots: [max_entries]?Entry = @splat(null),
    /// The agents with a turn running. An agent's turns outlive the bridge's
    /// runs, so only a new process clears it. A turn past its room is not
    /// recorded: its agent's requests that need a person wait for a later turn
    /// or their deadline.
    turning: [max_owners]?AgentId = @splat(null),

    /// The zero state of a process whose bridge runs `capacity` calls at once
    /// and holds `entry_limit` requests.
    pub fn init(capacity: u8, entry_limit: u8) State {
        std.debug.assert(capacity >= 1 and capacity <= entry_limit and entry_limit <= max_entries);
        return .{ .capacity = capacity, .entry_limit = entry_limit };
    }
};

pub const Event = union(enum) {
    /// The shell opened the bridge with its own token, acting for `agent`.
    started: struct { token: Token, agent: AgentId },
    /// The bridge stopped after its last command ended.
    stopped,
    /// A command started and got its own token; it acts for `agent` in the
    /// chat `session`.
    owner_added: struct { owner: OwnerId, token: Token, agent: AgentId, session: SessionId },
    /// A command ended.
    owner_removed: OwnerId,
    /// A turn of this agent started, so a person can answer its prompts.
    turn_started: AgentId,
    /// A turn of this agent ended.
    turn_ended: AgentId,
    /// A client sent one complete request line.
    request: struct { token: Token, version: u32 },
    /// A client asked about its own session.
    context_request: struct { token: Token, version: u32, op: ContextOp },
    /// The permission check answered. A withdrawn prompt answers `deny`.
    authorized: struct { id: RequestId, decision: Decision },
    call_finished: struct { id: RequestId, outcome: Outcome },
    reply_done: struct { id: RequestId, delivery: Delivery },
    /// The client's connection closed.
    client_gone: RequestId,
    /// A request waited its full time for room (the shell's deadline).
    queue_timeout: RequestId,
    /// A request waited its full time for a turn (the shell's deadline).
    turn_wait_timeout: RequestId,
};

pub const Work = struct {
    id: RequestId,
    owner: OwnerId,
};

pub const Effect = union(enum) {
    /// Answer the connection that sent this request, then close it.
    refuse: Refusal,
    /// Ask the permission check about this request's call, as its owner.
    authorize: Work,
    /// Run this request's MCP call, with its owner's access.
    call: Work,
    /// Take back this request's permission prompt.
    withdraw: RequestId,
    /// Cancel this request's running call.
    cancel: RequestId,
    /// Write this request's reply: its result for `ok` and `tool_error`.
    reply: struct { id: RequestId, outcome: ReplyOutcome },
    /// Record a drop with `debug_trace.logf`.
    log: struct { id: RequestId, drop: Drop },
    /// Answer a context request, then close its connection: the op, and the
    /// session and agent of the owner whose token it presented.
    answer: struct { op: ContextOp, owner: OwnerId, session: SessionId, agent: AgentId },
};

/// At most one effect per request the state holds, on a stop, an owner's end,
/// or a turn's start.
pub const max_effects = max_entries;

pub const Output = struct {
    buffer: [max_effects]Effect = undefined,
    len: usize = 0,

    pub fn effects(self: *const Output) []const Effect {
        return self.buffer[0..self.len];
    }

    fn push(self: *Output, effect: Effect) void {
        self.buffer[self.len] = effect;
        self.len += 1;
    }
};

pub fn step(state: *State, event: Event) Output {
    return switch (event) {
        .started => |started| onStarted(state, started.token, started.agent),
        .stopped => onStopped(state),
        .owner_added => |added| onOwnerAdded(state, added.owner, added.token, added.agent, added.session),
        .owner_removed => |owner| onOwnerRemoved(state, owner),
        .turn_started => |agent| onTurnStarted(state, agent),
        .turn_ended => |agent| onTurnEnded(state, agent),
        .request => |request| onRequest(state, request.token, request.version),
        .context_request => |request| onContextRequest(state, request.token, request.version, request.op),
        .authorized => |answer| onAuthorized(state, answer.id, answer.decision),
        .call_finished => |finished| onCallFinished(state, finished.id, finished.outcome),
        .reply_done => |done| onReplyDone(state, done.id, done.delivery),
        .client_gone => |id| onClientGone(state, id),
        .queue_timeout => |id| onQueueTimeout(state, id),
        .turn_wait_timeout => |id| onTurnWaitTimeout(state, id),
    };
}

fn logged(id: RequestId, drop: Drop) Output {
    var out: Output = .{};
    out.push(.{ .log = .{ .id = id, .drop = drop } });
    return out;
}

fn onStarted(state: *State, token: Token, agent: AgentId) Output {
    if (state.open) return .{};
    state.open = true;
    state.owners = @splat(null);
    state.owners[0] = .{ .id = .main, .token = token, .agent = agent, .session = main_session };
    return .{};
}

fn onStopped(state: *State) Output {
    if (!state.open) return .{};
    var out: Output = .{};
    state.open = false;
    state.owners = @splat(null);
    abandonWhere(state, &out, null);
    return out;
}

fn onOwnerAdded(state: *State, owner: OwnerId, token: Token, agent: AgentId, session: SessionId) Output {
    if (!state.open or ownerSlot(state, owner) != null or ownerOf(state, token) != null) return .{};
    for (&state.owners) |*slot| {
        if (slot.* == null) {
            slot.* = .{ .id = owner, .token = token, .agent = agent, .session = session };
            return .{};
        }
    }
    // The bridge refuses a shell call before the table fills. If it ever is
    // full, the owner is not added, so its requests are refused.
    return .{};
}

fn onOwnerRemoved(state: *State, owner: OwnerId) Output {
    if (owner == .main) return .{};
    const index = ownerSlot(state, owner) orelse return .{};
    var out: Output = .{};
    state.owners[index] = null;
    abandonWhere(state, &out, owner);
    return out;
}

/// A person can now answer the agent's prompts, so each of its requests that
/// waits for a turn is checked again, with the agent's rules as they are now.
fn onTurnStarted(state: *State, agent: AgentId) Output {
    var out: Output = .{};
    if (!agentTurning(state, agent)) {
        for (&state.turning) |*slot| {
            if (slot.* == null) {
                slot.* = agent;
                break;
            }
        }
    }
    for (&state.slots) |*slot| {
        const entry = &(slot.* orelse continue);
        if (entry.stage != .awaiting_turn or agentOf(state, entry.owner) != agent) continue;
        entry.stage = .authorizing;
        out.push(.{ .authorize = .{ .id = entry.id, .owner = entry.owner } });
    }
    return out;
}

fn onTurnEnded(state: *State, agent: AgentId) Output {
    for (&state.turning) |*slot| {
        if (slot.*) |turning| if (turning == agent) {
            slot.* = null;
        };
    }
    return .{};
}

fn agentTurning(state: *const State, agent: AgentId) bool {
    for (state.turning) |slot| {
        if (slot) |turning| if (turning == agent) return true;
    }
    return false;
}

/// The agent `owner` acts for, or null once it is gone.
fn agentOf(state: *const State, owner: OwnerId) ?AgentId {
    const index = ownerSlot(state, owner) orelse return null;
    return state.owners[index].?.agent;
}

/// Whether a request that started waiting for a turn `waited_ms` ago has
/// waited its full `limit_ms`.
pub fn turnWaitOver(waited_ms: i64, limit_ms: u32) bool {
    return waited_ms >= @as(i64, limit_ms);
}

/// The checks a context request takes, in order: a request's checks but the
/// last, since a context request takes no entry, so a full table never
/// refuses it (`tests/tla/mcp_call/spec/McpCall.tla` ContextRefusal).
fn contextRefusal(state: *const State, owner: ?OwnerId, version: u32) ?Refusal {
    if (!state.open) return .closed;
    if (owner == null) return .unauthorized;
    if (version != protocol_version) return .unsupported_version;
    return null;
}

/// The first check a request fails, if any: a context request's checks, then
/// load.
fn refusal(state: *const State, owner: ?OwnerId, version: u32) ?Refusal {
    if (contextRefusal(state, owner, version)) |reason| return reason;
    if (entryCount(state) >= state.entry_limit) return .busy;
    return null;
}

fn onRequest(state: *State, token: Token, version: u32) Output {
    const owner = ownerOf(state, token);
    var out: Output = .{};
    if (refusal(state, owner, version)) |reason| {
        out.push(.{ .refuse = reason });
        return out;
    }
    const id: RequestId = @fromBackingInt(state.next);
    state.next += 1;
    state.slots[freeSlot(state)] = .{ .id = id, .owner = owner.?, .stage = .authorizing };
    out.push(.{ .authorize = .{ .id = id, .owner = owner.? } });
    return out;
}

/// A command asks about its own session. It is checked as a request is, but
/// it takes no entry and no id, so it is never busy, never waits, and starts
/// no check and no call (`tests/tla/mcp_call/spec/McpCall.tla`
/// ContextNeverWaits, ContextNeverActs). It is answered at once with the
/// session and agent of the token's owner (ContextNamesOwnSession), and
/// `status` sets that owner's one status (StatusOnlyFromStatus). A refused one
/// changes nothing (RefusedContextChangesNothing).
fn onContextRequest(state: *State, token: Token, version: u32, op: ContextOp) Output {
    const asker = ownerOf(state, token);
    var out: Output = .{};
    if (contextRefusal(state, asker, version)) |reason| {
        out.push(.{ .refuse = reason });
        return out;
    }
    const holder = &state.owners[ownerSlot(state, asker.?).?].?;
    if (op == .status) holder.status = true;
    out.push(.{ .answer = .{ .op = op, .owner = holder.id, .session = holder.session, .agent = holder.agent } });
    return out;
}

/// An allowed request joins the queue, and runs at once only when it is
/// first and a call fits. A check that needs a person waits for a turn of its
/// agent; when one already runs, it started after this check began, so the
/// check runs again at once (`tests/tla/mcp_call/spec/McpCall.tla` NoLostTurn).
fn onAuthorized(state: *State, id: RequestId, decision: Decision) Output {
    const index = slotOf(state, id) orelse return logged(id, .stale);
    var out: Output = .{};
    const entry = &state.slots[index].?;
    switch (entry.stage) {
        .authorizing => switch (decision) {
            .allow => {
                entry.stage = .queued;
                promote(state, &out);
            },
            .deny => {
                entry.stage = .answering;
                out.push(.{ .reply = .{ .id = id, .outcome = .denied } });
            },
            .needs_turn => {
                const agent = agentOf(state, entry.owner);
                if (agent != null and agentTurning(state, agent.?)) {
                    out.push(.{ .authorize = .{ .id = id, .owner = entry.owner } });
                } else {
                    entry.stage = .awaiting_turn;
                }
            },
        },
        .abandoned_auth => state.slots[index] = null,
        .awaiting_turn, .queued, .calling, .replying, .answering, .abandoned_call => return logged(id, .stale),
    }
    return out;
}

fn onCallFinished(state: *State, id: RequestId, outcome: Outcome) Output {
    const index = slotOf(state, id) orelse return logged(id, .stale);
    var out: Output = .{};
    switch (state.slots[index].?.stage) {
        .calling => {
            const reply: ReplyOutcome = switch (outcome) {
                .ok => .ok,
                .tool_error => .tool_error,
                .failed => .failed,
                .busy => .busy,
            };
            state.slots[index].?.stage = .replying;
            out.push(.{ .reply = .{ .id = id, .outcome = reply } });
        },
        .abandoned_call => {
            state.slots[index] = null;
            if (outcome == .ok or outcome == .tool_error) out.push(.{ .log = .{ .id = id, .drop = .result_dropped } });
            promote(state, &out);
        },
        .authorizing, .awaiting_turn, .queued, .replying, .answering, .abandoned_auth => return logged(id, .stale),
    }
    return out;
}

fn onReplyDone(state: *State, id: RequestId, delivery: Delivery) Output {
    const index = slotOf(state, id) orelse return logged(id, .stale);
    switch (state.slots[index].?.stage) {
        .replying, .answering => {},
        else => return logged(id, .stale),
    }
    var out: Output = .{};
    state.slots[index] = null;
    if (delivery == .lost) out.push(.{ .log = .{ .id = id, .drop = .reply_lost } });
    promote(state, &out);
    return out;
}

/// A request that waits for room or for a turn ran nothing, so it just leaves.
fn onClientGone(state: *State, id: RequestId) Output {
    const index = slotOf(state, id) orelse return .{};
    var out: Output = .{};
    switch (state.slots[index].?.stage) {
        .queued, .awaiting_turn => state.slots[index] = null,
        else => letGo(state, &out, index),
    }
    return out;
}

fn onQueueTimeout(state: *State, id: RequestId) Output {
    const index = slotOf(state, id) orelse return logged(id, .stale);
    if (state.slots[index].?.stage != .queued) return logged(id, .stale);
    var out: Output = .{};
    state.slots[index].?.stage = .answering;
    out.push(.{ .reply = .{ .id = id, .outcome = .busy } });
    return out;
}

fn onTurnWaitTimeout(state: *State, id: RequestId) Output {
    const index = slotOf(state, id) orelse return logged(id, .stale);
    if (state.slots[index].?.stage != .awaiting_turn) return logged(id, .stale);
    var out: Output = .{};
    state.slots[index].?.stage = .answering;
    out.push(.{ .reply = .{ .id = id, .outcome = .no_turn } });
    return out;
}

/// Starts the queued requests that fit, lowest id first, so no request is
/// passed and no room idles while one waits (`tests/tla/mcp_call/spec/McpCall.tla`
/// FifoPromotion, WorkConserving).
fn promote(state: *State, out: *Output) void {
    while (inFlight(state) < state.capacity) {
        const index = firstQueued(state) orelse return;
        const entry = &state.slots[index].?;
        entry.stage = .calling;
        out.push(.{ .call = .{ .id = entry.id, .owner = entry.owner } });
    }
}

/// Calls whose results may be in memory: running, replying, or let go but
/// still running.
fn inFlight(state: *const State) usize {
    var count: usize = 0;
    for (&state.slots) |*slot| {
        const entry = slot.* orelse continue;
        switch (entry.stage) {
            .calling, .replying, .abandoned_call => count += 1,
            else => {},
        }
    }
    return count;
}

fn firstQueued(state: *const State) ?usize {
    var first: ?usize = null;
    for (&state.slots, 0..) |*slot, index| {
        const entry = slot.* orelse continue;
        if (entry.stage != .queued) continue;
        if (first) |current| if (@backingInt(state.slots[current].?.id) < @backingInt(entry.id)) continue;
        first = index;
    }
    return first;
}

/// Lets go of the work in flight of `owner`'s requests, or of every request.
fn abandonWhere(state: *State, out: *Output, owner: ?OwnerId) void {
    for (&state.slots, 0..) |*slot, index| {
        const entry = slot.* orelse continue;
        if (owner) |only| if (entry.owner != only) continue;
        letGo(state, out, index);
    }
}

/// A waiting prompt is withdrawn and a running call cancelled. The request
/// keeps its entry until the shell reports that its work ended. A request
/// that waits for room or a turn ran nothing, and its client hears that it ended.
fn letGo(state: *State, out: *Output, index: usize) void {
    const entry = &state.slots[index].?;
    switch (entry.stage) {
        .authorizing => {
            entry.stage = .abandoned_auth;
            out.push(.{ .withdraw = entry.id });
        },
        .calling => {
            entry.stage = .abandoned_call;
            out.push(.{ .cancel = entry.id });
        },
        .queued, .awaiting_turn => {
            entry.stage = .answering;
            out.push(.{ .reply = .{ .id = entry.id, .outcome = .ended } });
        },
        .replying, .answering, .abandoned_auth, .abandoned_call => {},
    }
}

/// The owner whose token this is. Every registered token is compared in
/// constant time, so the time taken says nothing about which one matched.
pub fn ownerOf(state: *const State, token: Token) ?OwnerId {
    var found: ?OwnerId = null;
    for (&state.owners) |*slot| {
        const owner = slot.* orelse continue;
        if (std.crypto.timing_safe.eql(Token, owner.token, token)) found = owner.id;
    }
    return found;
}

fn ownerSlot(state: *const State, owner: OwnerId) ?usize {
    for (&state.owners, 0..) |*slot, index| {
        if (slot.*) |registered| if (registered.id == owner) return index;
    }
    return null;
}

fn slotOf(state: *const State, id: RequestId) ?usize {
    for (&state.slots, 0..) |*slot, index| {
        if (slot.*) |entry| if (entry.id == id) return index;
    }
    return null;
}

/// Request `id`'s stage, or null once the state no longer holds it.
pub fn stageOf(state: *const State, id: RequestId) ?Stage {
    const index = slotOf(state, id) orelse return null;
    return state.slots[index].?.stage;
}

fn entryCount(state: *const State) usize {
    var count: usize = 0;
    for (&state.slots) |*slot| {
        if (slot.* != null) count += 1;
    }
    return count;
}

/// A free slot; the caller has checked `entryCount(state) < state.entry_limit`.
fn freeSlot(state: *const State) usize {
    for (&state.slots, 0..) |*slot, index| {
        if (slot.* == null) return index;
    }
    unreachable;
}

/// The state as the model's variables: `open`, `next`, the registrations by
/// owner, the agents with a turn running, and the entries by id.
pub const Abstract = struct {
    open: bool,
    next: u64,
    owners_buffer: [max_owners]Owner = undefined,
    owners_len: usize = 0,
    turning_buffer: [max_owners]AgentId = undefined,
    turning_len: usize = 0,
    entries_buffer: [max_entries]Entry = undefined,
    entries_len: usize = 0,

    pub fn owners(self: *const Abstract) []const Owner {
        return self.owners_buffer[0..self.owners_len];
    }

    pub fn turning(self: *const Abstract) []const AgentId {
        return self.turning_buffer[0..self.turning_len];
    }

    pub fn entries(self: *const Abstract) []const Entry {
        return self.entries_buffer[0..self.entries_len];
    }
};

pub fn abstract(state: *const State) Abstract {
    var result: Abstract = .{ .open = state.open, .next = state.next };
    for (state.owners) |slot| {
        const owner = slot orelse continue;
        result.owners_buffer[result.owners_len] = owner;
        result.owners_len += 1;
    }
    for (state.turning) |slot| {
        const agent = slot orelse continue;
        result.turning_buffer[result.turning_len] = agent;
        result.turning_len += 1;
    }
    for (state.slots) |slot| {
        const entry = slot orelse continue;
        result.entries_buffer[result.entries_len] = entry;
        result.entries_len += 1;
    }
    std.mem.sort(Owner, result.owners_buffer[0..result.owners_len], {}, ownerBefore);
    std.mem.sort(AgentId, result.turning_buffer[0..result.turning_len], {}, agentBefore);
    std.mem.sort(Entry, result.entries_buffer[0..result.entries_len], {}, entryBefore);
    return result;
}

fn ownerBefore(_: void, a: Owner, b: Owner) bool {
    return @backingInt(a.id) < @backingInt(b.id);
}

fn agentBefore(_: void, a: AgentId, b: AgentId) bool {
    return @backingInt(a) < @backingInt(b);
}

fn entryBefore(_: void, a: Entry, b: Entry) bool {
    return @backingInt(a.id) < @backingInt(b.id);
}

// Tests. The model checks every law over its whole state space, and the
// drivers check this code against it; these pin the laws a reader looks for
// here first, and run seeded random sequences under the same bounds.

const testing = std.testing;
const main_token: Token = @splat(0x11);
const child_token: Token = @splat(0x22);
const forged_token: Token = @splat(0xff);
const child: OwnerId = @fromBackingInt(1);
const main_agent: AgentId = @fromBackingInt(1);
const child_agent: AgentId = @fromBackingInt(2);
const child_session: SessionId = @fromBackingInt(2);

fn rid(n: u64) RequestId {
    return @fromBackingInt(n);
}

fn run(state: State, events: []const Event) State {
    var current = state;
    for (events) |event| _ = step(&current, event);
    return current;
}

const TestStep = struct {
    state: State,
    out: Output,
};

fn stepCopy(state: State, event: Event) TestStep {
    var next = state;
    const out = step(&next, event);
    return .{ .state = next, .out = out };
}

fn single(out: Output) Effect {
    std.debug.assert(out.len == 1);
    return out.buffer[0];
}

test "a request is admitted only with a token in force and the supported version" {
    const closed = State.init(2, 2);
    try testing.expectEqual(Effect{ .refuse = .closed }, single(stepCopy(closed, .{ .request = .{ .token = main_token, .version = 1 } }).out));

    const open = run(closed, &.{.{ .started = .{ .token = main_token, .agent = main_agent } }});
    try testing.expectEqual(Effect{ .refuse = .unauthorized }, single(stepCopy(open, .{ .request = .{ .token = forged_token, .version = 1 } }).out));
    // The version is checked only once the token is: a client without one
    // learns nothing about this build.
    try testing.expectEqual(Effect{ .refuse = .unauthorized }, single(stepCopy(open, .{ .request = .{ .token = forged_token, .version = 2 } }).out));
    try testing.expectEqual(Effect{ .refuse = .unsupported_version }, single(stepCopy(open, .{ .request = .{ .token = main_token, .version = 2 } }).out));

    const admitted = stepCopy(open, .{ .request = .{ .token = main_token, .version = 1 } });
    try testing.expectEqual(Effect{ .authorize = .{ .id = rid(0), .owner = .main } }, single(admitted.out));
    try testing.expectEqual(@as(u64, 1), admitted.state.next);

    // A new session's token replaces the old one.
    const restarted = run(admitted.state, &.{ .stopped, .{ .started = .{ .token = child_token, .agent = main_agent } } });
    try testing.expectEqual(Effect{ .refuse = .unauthorized }, single(stepCopy(restarted, .{ .request = .{ .token = main_token, .version = 1 } }).out));
}

test "a full owner table leaves a new owner out, and its requests are refused" {
    var state = run(State.init(2, 2), &.{.{ .started = .{ .token = main_token, .agent = main_agent } }});
    var n: u32 = 1;
    while (n < max_owners) : (n += 1) {
        var token: Token = @splat(0);
        std.mem.writeInt(u32, token[0..4], n, .little);
        token[31] = 0xee;
        _ = step(&state, .{ .owner_added = .{ .owner = @fromBackingInt(n), .token = token, .agent = child_agent, .session = child_session } });
    }
    const late_token: Token = @splat(0xab);
    const full = stepCopy(state, .{ .owner_added = .{ .owner = @fromBackingInt(max_owners), .token = late_token, .agent = child_agent, .session = child_session } });
    try testing.expectEqual(@as(usize, 0), full.out.effects().len);
    try testing.expectEqualDeep(state, full.state);
    try testing.expectEqual(Effect{ .refuse = .unauthorized }, single(stepCopy(full.state, .{ .request = .{ .token = late_token, .version = 1 } }).out));
}

test "a call starts only after the permission check allows it, once per request" {
    const waiting = run(State.init(2, 2), &.{ .{ .started = .{ .token = main_token, .agent = main_agent } }, .{ .request = .{ .token = main_token, .version = 1 } } });
    const allowed = stepCopy(waiting, .{ .authorized = .{ .id = rid(0), .decision = .allow } });
    try testing.expectEqual(Effect{ .call = .{ .id = rid(0), .owner = .main } }, single(allowed.out));
    // A second answer is stale: it is logged and starts nothing.
    const again = stepCopy(allowed.state, .{ .authorized = .{ .id = rid(0), .decision = .allow } });
    try testing.expectEqual(Effect{ .log = .{ .id = rid(0), .drop = .stale } }, single(again.out));
    try testing.expectEqualDeep(allowed.state, again.state);

    const denied = stepCopy(waiting, .{ .authorized = .{ .id = rid(0), .decision = .deny } });
    try testing.expectEqual(Effect{ .reply = .{ .id = rid(0), .outcome = .denied } }, single(denied.out));
}

test "a command's requests act for it, and its end lets them go" {
    const two = run(State.init(2, 2), &.{
        .{ .started = .{ .token = main_token, .agent = main_agent } },
        .{ .owner_added = .{ .owner = child, .token = child_token, .agent = child_agent, .session = child_session } },
        .{ .request = .{ .token = child_token, .version = 1 } },
        .{ .request = .{ .token = child_token, .version = 1 } },
    });
    const calling = stepCopy(two, .{ .authorized = .{ .id = rid(0), .decision = .allow } });
    try testing.expectEqual(Effect{ .call = .{ .id = rid(0), .owner = child } }, single(calling.out));
    const ended = stepCopy(calling.state, .{ .owner_removed = child });
    try testing.expectEqual(@as(usize, 2), ended.out.len);
    try testing.expectEqual(Effect{ .cancel = rid(0) }, ended.out.buffer[0]);
    try testing.expectEqual(Effect{ .withdraw = rid(1) }, ended.out.buffer[1]);
    try testing.expectEqual(Effect{ .refuse = .unauthorized }, single(stepCopy(ended.state, .{ .request = .{ .token = child_token, .version = 1 } }).out));
}

test "stopping lets work go, but each request keeps its slot until its work ends" {
    const busy = run(State.init(2, 2), &.{
        .{ .started = .{ .token = main_token, .agent = main_agent } },
        .{ .request = .{ .token = main_token, .version = 1 } },
        .{ .request = .{ .token = main_token, .version = 1 } },
        .{ .authorized = .{ .id = rid(0), .decision = .allow } },
    });
    try testing.expectEqual(Effect{ .refuse = .busy }, single(stepCopy(busy, .{ .request = .{ .token = main_token, .version = 1 } }).out));
    const stopped = stepCopy(busy, .stopped);
    try testing.expectEqual(@as(usize, 2), stopped.out.len);
    // A new session starts while the old calls drain: they still hold slots.
    const reopened = run(stopped.state, &.{.{ .started = .{ .token = child_token, .agent = main_agent } }});
    try testing.expectEqual(Effect{ .refuse = .busy }, single(stepCopy(reopened, .{ .request = .{ .token = child_token, .version = 1 } }).out));
    // A late allow for the withdrawn prompt frees its slot and starts nothing.
    const freed = stepCopy(reopened, .{ .authorized = .{ .id = rid(1), .decision = .allow } });
    try testing.expectEqual(@as(usize, 0), freed.out.len);
    try testing.expectEqual(Effect{ .authorize = .{ .id = rid(2), .owner = .main } }, single(stepCopy(freed.state, .{ .request = .{ .token = child_token, .version = 1 } }).out));
}

test "a result whose client is gone is dropped and logged, and so is a reply that was lost" {
    const calling = run(State.init(2, 2), &.{
        .{ .started = .{ .token = main_token, .agent = main_agent } },
        .{ .request = .{ .token = main_token, .version = 1 } },
        .{ .authorized = .{ .id = rid(0), .decision = .allow } },
    });
    const gone = stepCopy(calling, .{ .client_gone = rid(0) });
    try testing.expectEqual(Effect{ .cancel = rid(0) }, single(gone.out));
    try testing.expectEqual(Effect{ .log = .{ .id = rid(0), .drop = .result_dropped } }, single(stepCopy(gone.state, .{ .call_finished = .{ .id = rid(0), .outcome = .ok } }).out));
    try testing.expectEqual(@as(usize, 0), stepCopy(gone.state, .{ .call_finished = .{ .id = rid(0), .outcome = .failed } }).out.len);

    const replying = stepCopy(calling, .{ .call_finished = .{ .id = rid(0), .outcome = .tool_error } });
    try testing.expectEqual(Effect{ .reply = .{ .id = rid(0), .outcome = .tool_error } }, single(replying.out));
    try testing.expectEqual(Effect{ .log = .{ .id = rid(0), .drop = .reply_lost } }, single(stepCopy(replying.state, .{ .reply_done = .{ .id = rid(0), .delivery = .lost } }).out));
}

test "abstract lists registrations by owner and entries by id" {
    const state = run(State.init(3, 3), &.{
        .{ .started = .{ .token = main_token, .agent = main_agent } },
        .{ .request = .{ .token = main_token, .version = 1 } },
        .{ .request = .{ .token = main_token, .version = 1 } },
        .{ .authorized = .{ .id = rid(0), .decision = .deny } },
        .{ .reply_done = .{ .id = rid(0), .delivery = .delivered } },
        .{ .request = .{ .token = main_token, .version = 1 } },
    });
    // Request 2 took the slot request 0 freed, ahead of request 1's.
    try testing.expectEqual(rid(2), state.slots[0].?.id);
    const view = abstract(&state);
    try testing.expectEqual(@as(usize, 2), view.entries().len);
    try testing.expectEqual(rid(1), view.entries()[0].id);
    try testing.expectEqual(rid(2), view.entries()[1].id);
    try testing.expectEqual(@as(usize, 1), view.owners().len);
}

/// Seeded random events over a small id range, with the answers the model's
/// environment can give: late, duplicated, and for requests never admitted.
fn randomEvent(random: std.Random) Event {
    const pick = random.uintLessThan(u8, 14);
    const any_id = rid(random.uintLessThan(u64, 6));
    const tokens = [_]Token{ main_token, child_token, forged_token };
    const agent = if (random.boolean()) main_agent else child_agent;
    return switch (pick) {
        0 => .{ .started = .{ .token = tokens[random.uintLessThan(usize, 2)], .agent = main_agent } },
        1 => if (random.boolean()) .stopped else .{ .owner_removed = child },
        2 => .{ .owner_added = .{ .owner = child, .token = tokens[random.uintLessThan(usize, 2)], .agent = child_agent, .session = child_session } },
        3, 4 => .{ .request = .{ .token = tokens[random.uintLessThan(usize, 3)], .version = if (random.uintLessThan(u8, 5) == 0) 2 else 1 } },
        5 => .{ .authorized = .{ .id = any_id, .decision = random.enumValue(Decision) } },
        6 => .{ .call_finished = .{ .id = any_id, .outcome = random.enumValue(Outcome) } },
        7 => .{ .reply_done = .{ .id = any_id, .delivery = if (random.boolean()) .delivered else .lost } },
        8 => .{ .turn_started = agent },
        9 => .{ .turn_ended = agent },
        10 => .{ .queue_timeout = any_id },
        11 => .{ .turn_wait_timeout = any_id },
        12 => .{ .context_request = .{ .token = tokens[random.uintLessThan(usize, 3)], .version = if (random.uintLessThan(u8, 5) == 0) 2 else 1, .op = random.enumValue(ContextOp) } },
        else => .{ .client_gone = any_id },
    };
}

test "seeded random event sequences keep the bounds, the queue's order, one call per request, and no lost turn" {
    var prng = std.Random.DefaultPrng.init(20261029);
    const random = prng.random();
    for (0..400) |_| {
        var state = State.init(2, 4);
        var called: [64]bool = @splat(false);
        for (0..80) |_| {
            const before = state;
            const event = randomEvent(random);
            const out = step(&state, event);
            // A context request takes no entry and no id, and starts nothing.
            if (event == .context_request) {
                try testing.expectEqual(before.next, state.next);
                try testing.expectEqualDeep(before.slots, state.slots);
                try testing.expectEqual(@as(usize, 1), out.len);
            }
            try testing.expect(entryCount(&state) <= state.entry_limit);
            try testing.expect(inFlight(&state) <= state.capacity);
            try testing.expect(out.len <= state.entry_limit);
            if (firstQueued(&state) != null) try testing.expectEqual(@as(usize, state.capacity), inFlight(&state));
            for (out.effects()) |effect| switch (effect) {
                .call => |work| {
                    const was = before.slots[slotOf(&before, work.id).?].?.stage;
                    switch (was) {
                        .queued => {},
                        .authorizing => try testing.expect(event == .authorized and event.authorized.decision == .allow and event.authorized.id == work.id),
                        else => return error.TestUnexpectedResult,
                    }
                    // No queued request with a lower id is passed.
                    if (firstQueued(&state)) |index| try testing.expect(@backingInt(state.slots[index].?.id) > @backingInt(work.id));
                    const n: usize = @intCast(@backingInt(work.id));
                    try testing.expect(!called[n]);
                    called[n] = true;
                },
                // An admission takes the next id; a check that runs again names a
                // request the state holds, which now waits for it.
                .authorize => |work| if (event == .request)
                    try testing.expectEqual(before.next, @backingInt(work.id))
                else
                    try testing.expectEqual(Stage.authorizing, stageOf(&state, work.id).?),
                else => {},
            };
            for (state.slots) |slot| {
                const entry = slot orelse continue;
                try testing.expect(@backingInt(entry.id) < state.next);
                switch (entry.stage) {
                    .authorizing, .calling, .queued => try testing.expect(ownerSlot(&state, entry.owner) != null),
                    .awaiting_turn => try testing.expect(!agentTurning(&state, agentOf(&state, entry.owner).?)),
                    else => {},
                }
            }
        }
    }
}

test "an allowed request past the calls in flight waits its turn, first in first out, and runs when one ends" {
    const three = run(State.init(1, 4), &.{
        .{ .started = .{ .token = main_token, .agent = main_agent } },
        .{ .request = .{ .token = main_token, .version = 1 } },
        .{ .request = .{ .token = main_token, .version = 1 } },
        .{ .request = .{ .token = main_token, .version = 1 } },
        .{ .authorized = .{ .id = rid(0), .decision = .allow } },
    });
    // The later allows queue, and nothing is refused.
    try testing.expectEqual(@as(usize, 0), stepCopy(three, .{ .authorized = .{ .id = rid(2), .decision = .allow } }).out.len);
    const queued = run(three, &.{ .{ .authorized = .{ .id = rid(2), .decision = .allow } }, .{ .authorized = .{ .id = rid(1), .decision = .allow } } });
    try testing.expectEqual(Stage.queued, queued.slots[slotOf(&queued, rid(1)).?].?.stage);
    try testing.expectEqual(Stage.queued, queued.slots[slotOf(&queued, rid(2)).?].?.stage);
    // A reply that holds a result keeps its room until it is written; then
    // the lowest id runs, though it was allowed last.
    const replying = stepCopy(queued, .{ .call_finished = .{ .id = rid(0), .outcome = .ok } });
    try testing.expectEqual(Effect{ .reply = .{ .id = rid(0), .outcome = .ok } }, single(replying.out));
    const next = stepCopy(replying.state, .{ .reply_done = .{ .id = rid(0), .delivery = .delivered } });
    try testing.expectEqual(Effect{ .call = .{ .id = rid(1), .owner = .main } }, single(next.out));
    try testing.expectEqual(Stage.queued, next.state.slots[slotOf(&next.state, rid(2)).?].?.stage);
}

test "a prompt and a short answer hold no room, so requests waiting for their checks never make a call wait" {
    const prompts = run(State.init(1, 4), &.{
        .{ .started = .{ .token = main_token, .agent = main_agent } },
        .{ .request = .{ .token = main_token, .version = 1 } },
        .{ .request = .{ .token = main_token, .version = 1 } },
        .{ .request = .{ .token = main_token, .version = 1 } },
        .{ .authorized = .{ .id = rid(0), .decision = .deny } },
    });
    // A denial being written and a prompt still deciding take no room.
    try testing.expectEqual(Effect{ .call = .{ .id = rid(2), .owner = .main } }, single(stepCopy(prompts, .{ .authorized = .{ .id = rid(2), .decision = .allow } }).out));
    // Only the entry limit refuses a request.
    const full = run(prompts, &.{.{ .request = .{ .token = main_token, .version = 1 } }});
    try testing.expectEqual(Effect{ .refuse = .busy }, single(stepCopy(full, .{ .request = .{ .token = main_token, .version = 1 } }).out));
}

test "a request that waits for room runs nothing when its client leaves, its wait runs out, or its command ends" {
    const waiting = run(State.init(1, 4), &.{
        .{ .started = .{ .token = main_token, .agent = main_agent } },
        .{ .owner_added = .{ .owner = child, .token = child_token, .agent = child_agent, .session = child_session } },
        .{ .request = .{ .token = main_token, .version = 1 } },
        .{ .request = .{ .token = child_token, .version = 1 } },
        .{ .authorized = .{ .id = rid(0), .decision = .allow } },
        .{ .authorized = .{ .id = rid(1), .decision = .allow } },
    });
    try testing.expectEqual(Stage.queued, waiting.slots[slotOf(&waiting, rid(1)).?].?.stage);
    const gone = stepCopy(waiting, .{ .client_gone = rid(1) });
    try testing.expectEqual(@as(usize, 0), gone.out.len);
    try testing.expectEqual(@as(?usize, null), slotOf(&gone.state, rid(1)));

    const timed_out = stepCopy(waiting, .{ .queue_timeout = rid(1) });
    try testing.expectEqual(Effect{ .reply = .{ .id = rid(1), .outcome = .busy } }, single(timed_out.out));
    // Its answer holds no room, and a late deadline is stale.
    try testing.expectEqual(Effect{ .log = .{ .id = rid(1), .drop = .stale } }, single(stepCopy(timed_out.state, .{ .queue_timeout = rid(1) }).out));
    try testing.expectEqual(Effect{ .log = .{ .id = rid(0), .drop = .stale } }, single(stepCopy(waiting, .{ .queue_timeout = rid(0) }).out));

    const ended = stepCopy(waiting, .{ .owner_removed = child });
    try testing.expectEqual(Effect{ .reply = .{ .id = rid(1), .outcome = .ended } }, single(ended.out));
    try testing.expectEqual(Stage.answering, ended.state.slots[slotOf(&ended.state, rid(1)).?].?.stage);
}

test "a call that found no room on its server replies busy, ran nothing, and frees its room" {
    const two = run(State.init(1, 4), &.{
        .{ .started = .{ .token = main_token, .agent = main_agent } },
        .{ .request = .{ .token = main_token, .version = 1 } },
        .{ .request = .{ .token = main_token, .version = 1 } },
        .{ .authorized = .{ .id = rid(0), .decision = .allow } },
        .{ .authorized = .{ .id = rid(1), .decision = .allow } },
    });
    const busy = stepCopy(two, .{ .call_finished = .{ .id = rid(0), .outcome = .busy } });
    try testing.expectEqual(Effect{ .reply = .{ .id = rid(0), .outcome = .busy } }, single(busy.out));
    try testing.expectEqual(Effect{ .call = .{ .id = rid(1), .owner = .main } }, single(stepCopy(busy.state, .{ .reply_done = .{ .id = rid(0), .delivery = .delivered } }).out));
    // Let go first, it had no result to drop, so nothing is logged.
    const left = run(two, &.{.{ .client_gone = rid(0) }});
    try testing.expectEqual(Effect{ .call = .{ .id = rid(1), .owner = .main } }, single(stepCopy(left, .{ .call_finished = .{ .id = rid(0), .outcome = .busy } }).out));
}

test "a command's request is admitted while no shell call or turn of its agent runs" {
    const open = run(State.init(2, 2), &.{
        .{ .started = .{ .token = main_token, .agent = main_agent } },
        .{ .owner_added = .{ .owner = child, .token = child_token, .agent = child_agent, .session = child_session } },
    });
    try testing.expectEqual(Effect{ .authorize = .{ .id = rid(0), .owner = child } }, single(stepCopy(open, .{ .request = .{ .token = child_token, .version = 1 } }).out));
}

test "a check that needs a person waits for its agent's next turn, holding no room, and runs again when it starts" {
    const waiting = run(State.init(1, 3), &.{
        .{ .started = .{ .token = main_token, .agent = main_agent } },
        .{ .owner_added = .{ .owner = child, .token = child_token, .agent = child_agent, .session = child_session } },
        .{ .request = .{ .token = child_token, .version = 1 } },
        .{ .request = .{ .token = child_token, .version = 1 } },
        .{ .authorized = .{ .id = rid(0), .decision = .needs_turn } },
    });
    try testing.expectEqual(Stage.awaiting_turn, stageOf(&waiting, rid(0)).?);
    // It holds no room: the other request's call starts at once.
    try testing.expectEqual(Effect{ .call = .{ .id = rid(1), .owner = child } }, single(stepCopy(waiting, .{ .authorized = .{ .id = rid(1), .decision = .allow } }).out));
    // Another agent's turn does not wake it.
    const other = stepCopy(waiting, .{ .turn_started = main_agent });
    try testing.expectEqual(@as(usize, 0), other.out.len);
    try testing.expectEqual(Stage.awaiting_turn, stageOf(&other.state, rid(0)).?);
    // Its own agent's turn checks it again.
    const turn = stepCopy(other.state, .{ .turn_started = child_agent });
    try testing.expectEqual(Effect{ .authorize = .{ .id = rid(0), .owner = child } }, single(turn.out));
    try testing.expectEqual(Stage.authorizing, stageOf(&turn.state, rid(0)).?);
    try testing.expectEqual(Effect{ .call = .{ .id = rid(0), .owner = child } }, single(stepCopy(turn.state, .{ .authorized = .{ .id = rid(0), .decision = .allow } }).out));
    // A turn that already runs is not started again, and a turn's end wakes nothing.
    try testing.expectEqual(@as(usize, 0), stepCopy(turn.state, .{ .turn_started = child_agent }).out.len);
    try testing.expectEqual(@as(usize, 0), stepCopy(turn.state, .{ .turn_ended = child_agent }).out.len);
}

test "a check that needs a person while its agent's turn runs is checked again at once, so the turn is not missed" {
    const checking = run(State.init(2, 2), &.{
        .{ .started = .{ .token = main_token, .agent = main_agent } },
        .{ .owner_added = .{ .owner = child, .token = child_token, .agent = child_agent, .session = child_session } },
        .{ .request = .{ .token = child_token, .version = 1 } },
        // The turn starts while the check runs, before it answers.
        .{ .turn_started = child_agent },
    });
    const again = stepCopy(checking, .{ .authorized = .{ .id = rid(0), .decision = .needs_turn } });
    try testing.expectEqual(Effect{ .authorize = .{ .id = rid(0), .owner = child } }, single(again.out));
    try testing.expectEqual(Stage.authorizing, stageOf(&again.state, rid(0)).?);
    // After the turn ends, the same answer waits for the next one.
    const ended = run(again.state, &.{ .{ .turn_ended = child_agent }, .{ .authorized = .{ .id = rid(0), .decision = .needs_turn } } });
    try testing.expectEqual(Stage.awaiting_turn, stageOf(&ended, rid(0)).?);
}

test "a request that waits for a turn hears no_turn at its deadline, ends with its command, and leaves with its client" {
    const waiting = run(State.init(2, 2), &.{
        .{ .started = .{ .token = main_token, .agent = main_agent } },
        .{ .owner_added = .{ .owner = child, .token = child_token, .agent = child_agent, .session = child_session } },
        .{ .request = .{ .token = child_token, .version = 1 } },
        .{ .authorized = .{ .id = rid(0), .decision = .needs_turn } },
    });
    const timed_out = stepCopy(waiting, .{ .turn_wait_timeout = rid(0) });
    try testing.expectEqual(Effect{ .reply = .{ .id = rid(0), .outcome = .no_turn } }, single(timed_out.out));
    try testing.expectEqual(Stage.answering, stageOf(&timed_out.state, rid(0)).?);
    // A late deadline is stale.
    try testing.expectEqual(Effect{ .log = .{ .id = rid(0), .drop = .stale } }, single(stepCopy(timed_out.state, .{ .turn_wait_timeout = rid(0) }).out));

    const ended = stepCopy(waiting, .{ .owner_removed = child });
    try testing.expectEqual(Effect{ .reply = .{ .id = rid(0), .outcome = .ended } }, single(ended.out));

    const gone = stepCopy(waiting, .{ .client_gone = rid(0) });
    try testing.expectEqual(@as(usize, 0), gone.out.len);
    try testing.expectEqual(@as(?Stage, null), stageOf(&gone.state, rid(0)));
    // A check's answer for a request that waits for a turn is stale.
    try testing.expectEqual(Effect{ .log = .{ .id = rid(0), .drop = .stale } }, single(stepCopy(waiting, .{ .authorized = .{ .id = rid(0), .decision = .allow } }).out));
}

test "owner_removed ends a command and lets its call go" {
    const calling = run(State.init(2, 2), &.{
        .{ .started = .{ .token = main_token, .agent = main_agent } },
        .{ .owner_added = .{ .owner = child, .token = child_token, .agent = child_agent, .session = child_session } },
        .{ .request = .{ .token = child_token, .version = 1 } },
        .{ .authorized = .{ .id = rid(0), .decision = .allow } },
    });
    const ended = stepCopy(calling, .{ .owner_removed = child });
    try testing.expectEqual(Effect{ .cancel = rid(0) }, single(ended.out));
    try testing.expect(ownerSlot(&ended.state, child) == null);
    try testing.expectEqual(Effect{ .refuse = .unauthorized }, single(stepCopy(ended.state, .{ .request = .{ .token = child_token, .version = 1 } }).out));
}

test "each command's owner keeps the chat it was added in, and its end removes only its own" {
    const other_token: Token = @splat(0x44);
    const other: OwnerId = @fromBackingInt(2);
    const main_chat_child: SessionId = main_session;
    const both = run(State.init(2, 2), &.{
        .{ .started = .{ .token = main_token, .agent = main_agent } },
        .{ .owner_added = .{ .owner = child, .token = child_token, .agent = child_agent, .session = child_session } },
        .{ .owner_added = .{ .owner = other, .token = other_token, .agent = child_agent, .session = main_chat_child } },
    });
    const view = abstract(&both);
    try testing.expectEqual(@as(usize, 3), view.owners().len);
    try testing.expectEqual(main_session, view.owners()[0].session);
    try testing.expectEqual(child_session, view.owners()[1].session);
    try testing.expectEqual(main_chat_child, view.owners()[2].session);

    const ended = run(both, &.{.{ .owner_removed = child }});
    const after = abstract(&ended);
    try testing.expectEqual(@as(usize, 2), after.owners().len);
    try testing.expectEqual(other, after.owners()[1].id);
    try testing.expectEqual(main_chat_child, after.owners()[1].session);
}

test "a context request is answered at once with its owner's session and agent, even with a full table, and starts nothing" {
    const other_token: Token = @splat(0x44);
    const other: OwnerId = @fromBackingInt(2);
    // One entry fills the table, so a request would be refused busy.
    const full = run(State.init(1, 1), &.{
        .{ .started = .{ .token = main_token, .agent = main_agent } },
        .{ .owner_added = .{ .owner = child, .token = child_token, .agent = child_agent, .session = child_session } },
        .{ .owner_added = .{ .owner = other, .token = other_token, .agent = child_agent, .session = main_session } },
        .{ .request = .{ .token = main_token, .version = 1 } },
    });
    try testing.expectEqual(Effect{ .refuse = .busy }, single(stepCopy(full, .{ .request = .{ .token = child_token, .version = 1 } }).out));

    for ([_]ContextOp{ .hello, .info }) |op| {
        const asked = stepCopy(full, .{ .context_request = .{ .token = child_token, .version = 1, .op = op } });
        try testing.expectEqual(Effect{ .answer = .{ .op = op, .owner = child, .session = child_session, .agent = child_agent } }, single(asked.out));
        // It took no entry and no id, and changed nothing.
        try testing.expectEqualDeep(full, asked.state);
    }
    // Two sessions in one process each hear about their own.
    const main_chat = stepCopy(full, .{ .context_request = .{ .token = other_token, .version = 1, .op = .info } });
    try testing.expectEqual(Effect{ .answer = .{ .op = .info, .owner = other, .session = main_session, .agent = child_agent } }, single(main_chat.out));
    const bridge_own = stepCopy(full, .{ .context_request = .{ .token = main_token, .version = 1, .op = .hello } });
    try testing.expectEqual(Effect{ .answer = .{ .op = .hello, .owner = .main, .session = main_session, .agent = main_agent } }, single(bridge_own.out));
}

test "a context request is refused by the checks of a request but the last, and a refused one changes nothing" {
    const closed = State.init(2, 2);
    const shut = stepCopy(closed, .{ .context_request = .{ .token = main_token, .version = 1, .op = .status } });
    try testing.expectEqual(Effect{ .refuse = .closed }, single(shut.out));
    try testing.expectEqualDeep(closed, shut.state);

    const open = run(closed, &.{.{ .started = .{ .token = main_token, .agent = main_agent } }});
    for ([_]struct { token: Token, version: u32, reason: Refusal }{
        .{ .token = forged_token, .version = 1, .reason = .unauthorized },
        // The token is checked before the version, as for a request.
        .{ .token = forged_token, .version = 2, .reason = .unauthorized },
        .{ .token = main_token, .version = 2, .reason = .unsupported_version },
    }) |case| {
        const refused = stepCopy(open, .{ .context_request = .{ .token = case.token, .version = case.version, .op = .status } });
        try testing.expectEqual(Effect{ .refuse = case.reason }, single(refused.out));
        try testing.expectEqualDeep(open, refused.state);
    }
}

test "only status sets a status, one per owner, and it goes with the owner, a stop, and a new start" {
    const two = run(State.init(2, 2), &.{
        .{ .started = .{ .token = main_token, .agent = main_agent } },
        .{ .owner_added = .{ .owner = child, .token = child_token, .agent = child_agent, .session = child_session } },
        .{ .context_request = .{ .token = child_token, .version = 1, .op = .hello } },
        .{ .context_request = .{ .token = child_token, .version = 1, .op = .info } },
    });
    for (abstract(&two).owners()) |owner| try testing.expect(!owner.status);

    const set = run(two, &.{
        .{ .context_request = .{ .token = child_token, .version = 1, .op = .status } },
        .{ .context_request = .{ .token = child_token, .version = 1, .op = .status } },
    });
    const view = abstract(&set);
    try testing.expect(!view.owners()[0].status);
    try testing.expect(view.owners()[1].status);

    // A command's end takes its status and leaves the others'.
    const both = run(set, &.{.{ .context_request = .{ .token = main_token, .version = 1, .op = .status } }});
    const ended = abstract(&run(both, &.{.{ .owner_removed = child }}));
    try testing.expectEqual(@as(usize, 1), ended.owners().len);
    try testing.expect(ended.owners()[0].status);
    // Removing the bridge's own owner removes nothing and sets nothing.
    try testing.expectEqualDeep(set, run(set, &.{.{ .owner_removed = .main }}));
    // A stop takes every status, and the next start begins with none.
    const restarted = abstract(&run(both, &.{ .stopped, .{ .started = .{ .token = main_token, .agent = main_agent } } }));
    for (restarted.owners()) |owner| try testing.expect(!owner.status);
}

test "turnWaitOver reports true at and past the limit and false below it" {
    try testing.expect(!turnWaitOver(-1, turn_wait_ms));
    try testing.expect(!turnWaitOver(0, turn_wait_ms));
    try testing.expect(!turnWaitOver(turn_wait_ms - 1, turn_wait_ms));
    try testing.expect(turnWaitOver(turn_wait_ms, turn_wait_ms));
    try testing.expect(turnWaitOver(turn_wait_ms + 1, turn_wait_ms));
    try testing.expect(turnWaitOver(0, 0));
}
