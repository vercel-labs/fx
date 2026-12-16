//! The `fx mcp call` bridge: the shell around the pure core in
//! `core.zig`. A command that fx's shell tool runs can call the
//! session's MCP tools through it, so a large result can go to a file
//! instead of into the model's context.
//!
//! Each command the shell tool runs registers as an owner with its own token
//! for as long as it runs. The agent that ran the command lends the bridge
//! its permission check and MCP call for the command's whole life
//! (`capability.zig`), built from the agent's state at
//! each request, so a call meets the same rules, prompt, review, and access
//! as a direct one by that agent at that moment, whether or not a shell call
//! follows the command and whether or not a turn runs. A running call never
//! holds the shell call that follows its command. A check that needs a person
//! when none can answer waits for the agent's next turn. The bridge listens on
//! one Unix socket in a private directory while any command is registered, and
//! closes it after the last one ends.
//!
//! The core decides everything: admission, the order of the permission
//! check and the call, the queue for room in flight, one call and one reply
//! per request, and what to let go and log when a client or owner leaves. This file only runs its
//! effects and reports their results as events, under one mutex, so the
//! core has one writer. `tests/tla/mcp_call/` checks the core against its
//! model.
const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const poll_once = @import("../shared/poll_once.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const command_runner = @import("../execution/command_runner.zig");
const capability_mod = @import("capability.zig");
const edit_blocks = @import("edit_blocks.zig");
const mcp_call = @import("core.zig");
const wire = @import("wire.zig");
const sweep = @import("sweep.zig");

const Allocator = std.mem.Allocator;
const posix = std.posix;

/// Bridge state lives for the process, so it uses the process allocator.
pub const supported = capability_mod.supported;

/// The names of the variables `Registration.environment` adds to a command. The
/// bash session never saves these variables, so each name is listed for it.
pub const variable_names = [_][]const u8{ wire.socket_env, wire.token_env };

const gpa = std.heap.c_allocator;
/// Connections served at once: one for each request the core can hold. A
/// client past it waits in the listener's queue, in the order it came, until
/// one ends (`acceptLoop`).
const max_connections = mcp_call.max_entries;
const poll_ms = 100;
/// The longest a wait on a wake pipe sleeps when no wake byte comes. A stop or
/// a request's end always writes one, so this bounds only a wake that is lost.
const wake_safety_poll_ms = 1000;
/// How long a client may take to send its request line.
const request_deadline_ms: i64 = 10_000;
/// How long writing a reply may go without progress. Past it the reply is
/// lost, so a client that stops reading frees its call's room.
const reply_stall_ms: u32 = 30_000;

/// A test's turn-wait limit in milliseconds, or 0 for none. Atomic, because
/// serving tasks read it while the test sets it.
var test_turn_wait_ms: if (builtin.is_test) std.atomic.Value(u32) else void = if (builtin.is_test) .init(0) else {};
/// While set, a request whose call the core started holds before it runs the
/// call, so a test can let the request go first, as a client that leaves just
/// as room frees can.
var test_park_started_calls: if (builtin.is_test) std.atomic.Value(bool) else void = if (builtin.is_test) .init(false) else {};
/// A test's queue wait and reply stall limits in milliseconds, or 0 for none.
var test_room_wait_ms: if (builtin.is_test) std.atomic.Value(u32) else void = if (builtin.is_test) .init(0) else {};
var test_reply_stall_ms: if (builtin.is_test) std.atomic.Value(u32) else void = if (builtin.is_test) .init(0) else {};

/// How long an allowed request may wait in the queue for room.
fn roomWaitMs() u32 {
    if (builtin.is_test) {
        const ms = test_room_wait_ms.load(.acquire);
        if (ms > 0) return ms;
    }
    return capability_mod.roomWaitMs();
}

fn replyStallMs() u32 {
    if (builtin.is_test) {
        const ms = test_reply_stall_ms.load(.acquire);
        if (ms > 0) return ms;
    }
    return reply_stall_ms;
}

/// How long a request whose check needs a person may wait for a turn of its
/// agent: `mcp_call.turn_wait_ms`, or a shorter positive one that
/// `FX_TEST_MCP_CALL_TURN_WAIT_MS` names, for a test.
fn turnWaitMs() u32 {
    if (builtin.is_test) {
        const ms = test_turn_wait_ms.load(.acquire);
        if (ms > 0) return ms;
    }
    return parseTurnWaitMs(io_mod.getenv("FX_TEST_MCP_CALL_TURN_WAIT_MS"));
}

fn parseTurnWaitMs(text: ?[]const u8) u32 {
    const value = text orelse return mcp_call.turn_wait_ms;
    const ms = std.fmt.parseInt(u32, value, 10) catch return mcp_call.turn_wait_ms;
    return if (ms > 0) ms else mcp_call.turn_wait_ms;
}

/// What a command's `hello` and `info` requests answer about it, from the
/// shell that started it. `register` copies the strings it borrows;
/// `fx_version` must outlive the process.
pub const Facts = struct {
    /// The chat's id (`FX_SESSION_ID`), or null for a run with no chat.
    chat: ?[]const u8 = null,
    /// The subagent's name (`FX_AGENT`), or null for the chat's main agent.
    agent: ?[]const u8 = null,
    /// The folder the agent works in.
    workspace_root: ?[]const u8 = null,
    /// The version of the fx that runs the session.
    fx_version: []const u8 = "",
    /// Whether the session has MCP tools, so `call`, `list`, `search`, and
    /// `help` can find one.
    mcp_tools: bool = false,
    /// Whether the command is a bash tool program, which may change files through
    /// `fx tool`. Only such a program's requests get the file handler.
    file_ops: bool = false,
    /// The owner of a bash tool program's `fx tool view` images, set with `file_ops`. The
    /// registration takes it over: it is destroyed when the registration ends.
    images: ?capability_mod.ImageOwner = null,
};

/// One running command, registered as an owner. It ends when the command
/// has ended, no shell call follows it, and no request uses it
/// (`finishLocked`, `endUnusedLocked`). Only a follower's `unfollow` waits,
/// and only for the command's cancelled calls.
pub const Registration = struct {
    owner: mcp_call.OwnerId,
    /// The agent that ran the command. It outlives the command, so it serves
    /// every request of the registration.
    agent: capability_mod.AgentCapability,
    /// Whether a shell call follows the command and holds this registration:
    /// from `register` or `follow` until `unfollow`. Guarded by the bridge mutex.
    followed: bool = true,
    /// Where the rows of calls show while a shell call follows the command.
    /// Guarded by the bridge mutex.
    row: ?capability_mod.RowTarget,
    /// Whether the command still runs, until `commandEnded`. Guarded by the
    /// bridge mutex.
    command_running: bool = true,
    /// Requests whose work uses the agent's capability. The registration ends
    /// only after they end. Guarded by the bridge mutex.
    in_use: u32 = 0,
    /// The user's requests as the shell call that started the command saw
    /// them, owned, for each check's automatic review.
    root_user_intent_context: []u8,
    /// One permission check of this command at a time, so a person answers
    /// its prompts in the order its calls came. Another command's checks,
    /// or another agent's, never wait for these.
    prompt: std.Io.Mutex = .init,
    token_hex: [wire.token_hex_len]u8,
    variables: [2]command_runner.EnvironmentVariable = undefined,
    /// What `hello` and `info` answer, with owned copies of the strings.
    facts: Facts = .{},
    /// The usage of this command's bridged searches. The bash call reads it
    /// when its program ends, and a search finishing later counts for no call.
    usage: capability_mod.UsageTotal = .{},

    /// The variables a command needs to reach the bridge as this owner.
    /// Valid while the command runs or a shell call follows it.
    pub fn environment(self: *const Registration) []const command_runner.EnvironmentVariable {
        return &self.variables;
    }
};

/// A request being served, so the effects a step gives it reach it, whichever
/// task's step that was (`applyLocked`).
const Live = struct {
    id: mcp_call.RequestId,
    /// The request's command, which this request keeps (`in_use`).
    registration: *Registration,
    /// The agent of the request's command, whose end cancels the request.
    agent_id: u32,
    /// Its call runs, outside the bridge mutex. Guarded by the bridge mutex.
    running: bool = false,
    /// Set when the core cancels the request's running call, and when its
    /// agent ends, which also stops its check (`agentEnded`).
    cancel: std.atomic.Value(bool) = .init(false),
    /// The core started this request's call and it has not run yet. Guarded
    /// by the bridge mutex.
    call: bool = false,
    /// The core asks for this request's permission check again: a turn of its
    /// agent started while it waited for one. Guarded by the bridge mutex.
    recheck: bool = false,
    /// The reply the core owes this request, and the core event that led to
    /// it. Guarded by the bridge mutex.
    reply: ?mcp_call.ReplyOutcome = null,
    reply_event: []const u8 = "",
};

const Phase = enum { idle, running, stopping };

const Bridge = struct {
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    phase: Phase = .idle,
    dir_path: ?[]u8 = null,
    socket_path: ?[]u8 = null,
    /// The live file beside the socket and its open handle, which holds the
    /// file's exclusive lock while the bridge runs (`wire.live_file`).
    live_path: ?[]u8 = null,
    live_file: ?std.Io.File = null,
    listener: ?std.Io.net.Server = null,
    /// The accept loop, awaited when the bridge stops.
    accept_task: ?std.Io.Future(void) = null,
    /// The task that stops the bridge after its last registration went
    /// (`stopLocked`), awaited by the next start or by the end of the
    /// bridge's owner (`leaveStopForExit`).
    closer: ?std.Io.Future(void) = null,
    /// Whether the bridge's owner has collected its stop (`leaveStopForExit`)
    /// since the last registration. A registration that ends after that
    /// starts no stop, since nothing would collect its task (`stopLocked`).
    /// The next registration clears it, and its owner collects at its own end.
    owner_ended: bool = false,
    /// One task per open connection, cancelled and awaited when the bridge
    /// stops. Only the accept loop adds to it.
    connection_tasks: std.Io.Group = .init,
    stop: std.atomic.Value(bool) = .init(false),
    registrations: std.ArrayList(*Registration) = .empty,
    /// The chat of each session the core knows, owned, by session id minus
    /// one; "" stands for a run with no chat. A stop clears it, since no
    /// command is left then.
    chats: std.ArrayList([]u8) = .empty,
    live: std.ArrayList(*Live) = .empty,
    next_owner: u32 = 0,
    connections: u32 = 0,
    /// The pipe that ends the accept loop's wait: read end, then write end.
    /// It lives as long as the listener, and `closeListenerLocked` closes it.
    wake: ?[2]posix.fd_t = null,
    /// Passes of the accept loop's wait in this run. A test waits for one.
    accept_waits: u32 = 0,
    /// Passes of a request-line wait in this run. A test waits for one.
    request_polls: u32 = 0,
    /// Where each request's memory comes from. A test counts it.
    request_allocator: Allocator = gpa,
    /// Requests that started to wait for a turn in this run. A test waits for one.
    turn_waits: u32 = 0,
    /// Passes of `agentEnded`'s wait for the agent's requests in this run. A
    /// test waits for one.
    agent_end_waits: u32 = 0,
    /// Shell calls whose `unfollow` waited for their command's cancelled
    /// calls in this run. A test waits for one.
    follower_waits: u32 = 0,
    /// Core steps in this run. A test counts them.
    steps: u64 = 0,
};

var bridge: Bridge = .{};
// Stored separately with all-zero initial value so the 10 KiB owner/slot table
// lives in .bss instead of .data; `startLocked` sets `capacity` and `entry_limit` on first start.
var bridge_state: mcp_call.State = .{ .capacity = 0, .entry_limit = 0 };

/// Registers a command a shell call is about to start, starting the bridge
/// if this is the first, with that call as its follower and its calls' rows
/// in `row`'s group. `root_user_intent_context` is that call's, copied.
/// `chat` is the id of the chat the call runs in, null for a run with no
/// chat; the core keeps the command in that chat's session.
/// `agent.context` must stay until the agent's end calls `agentEnded`, which
/// waits for the requests that use it. The caller must `unfollow` when it
/// returns, and `commandEnded` must follow the command's end
/// (`managed_execution` `EndNotice`).
pub fn register(agent: capability_mod.AgentCapability, row: ?capability_mod.RowTarget, root_user_intent_context: []const u8, facts: Facts) !*Registration {
    // Until the registration takes the image owner, a failed registration destroys it.
    errdefer if (facts.images) |owner| owner.destroy_fn(owner.context);
    const io = io_mod.getIo();
    bridge.mutex.lockUncancelable(io);
    defer bridge.mutex.unlock(io);
    while (bridge.phase == .stopping) bridge.changed.waitUncancelable(io, &bridge.mutex);
    if (bridge.phase == .idle) try startLocked(io);
    // The core holds the bridge's own registration and its owners.
    if (bridge.registrations.items.len + 1 >= mcp_call.max_owners) return error.McpCallBridgeFull;
    try bridge.registrations.ensureUnusedCapacity(gpa, 1);
    const intent = try gpa.dupe(u8, root_user_intent_context);
    errdefer gpa.free(intent);
    const owned = try ownFacts(facts);
    errdefer freeFacts(owned);
    const session = try sessionLocked(facts.chat orelse "");
    const registration = try gpa.create(Registration);
    var token: mcp_call.Token = undefined;
    io.random(&token);
    registration.* = .{
        .owner = nextOwnerLocked(),
        .agent = agent,
        .row = row,
        .root_user_intent_context = intent,
        .token_hex = wire.tokenHex(token),
        .facts = owned,
    };
    registration.facts.images = facts.images;
    registration.variables = .{
        .{ .name = wire.socket_env, .value = bridge.socket_path.? },
        .{ .name = wire.token_env, .value = &registration.token_hex },
    };
    bridge.registrations.appendAssumeCapacity(registration);
    bridge.owner_ended = false;
    _ = step(.{ .owner_added = .{ .owner = registration.owner, .token = token, .agent = @fromBackingInt(agent.id), .session = session } });
    return registration;
}

fn ownFacts(facts: Facts) !Facts {
    var owned = facts;
    owned.images = null;
    owned.chat = null;
    owned.agent = null;
    owned.workspace_root = null;
    errdefer freeFacts(owned);
    if (facts.chat) |text| owned.chat = try gpa.dupe(u8, text);
    if (facts.agent) |text| owned.agent = try gpa.dupe(u8, text);
    if (facts.workspace_root) |text| owned.workspace_root = try gpa.dupe(u8, text);
    return owned;
}

fn freeFacts(facts: Facts) void {
    for ([_]?[]const u8{ facts.chat, facts.agent, facts.workspace_root }) |text| {
        if (text) |owned| gpa.free(owned);
    }
}

/// The session id of `chat`: the same one each time while the bridge runs,
/// so two chats in one process, as in ACP, have two
/// (`tests/tla/mcp_call/spec/McpCall.tla` `ContextNamesOwnSession`).
fn sessionLocked(chat: []const u8) !mcp_call.SessionId {
    for (bridge.chats.items, 1..) |known, id| {
        if (std.mem.eql(u8, known, chat)) return @fromBackingInt(@intCast(id));
    }
    try bridge.chats.ensureUnusedCapacity(gpa, 1);
    bridge.chats.appendAssumeCapacity(try gpa.dupe(u8, chat));
    return @fromBackingInt(@intCast(bridge.chats.items.len));
}

/// The id `follow` and `commandEnded` take for `registration`'s command.
pub fn commandId(registration: *const Registration) u64 {
    return @backingInt(registration.owner);
}

/// Shows the rows of the calls of the command `id` names in `row`'s group
/// while a later shell call of agent `agent_id`, an `interact` on its session,
/// follows it. Its calls run whether or not one does. Returns null when the
/// command has ended, is not registered, another call follows it, or it is
/// another agent's. The caller must `unfollow` the registration it returns.
pub fn follow(id: u64, agent_id: u32, row: ?capability_mod.RowTarget) ?*Registration {
    const io = io_mod.getIo();
    bridge.mutex.lockUncancelable(io);
    defer bridge.mutex.unlock(io);
    const registration = findLocked(id) orelse return null;
    if (registration.followed or !registration.command_running) return null;
    if (registration.agent.id != agent_id) {
        debug_trace.logf("mcp-call", "a shell call of another agent does not follow this command owner={d} owner_agent={d} caller_agent={d}", .{ id, registration.agent.id, agent_id });
        return null;
    }
    registration.followed = true;
    registration.row = row;
    debug_trace.logf("mcp-call", "a shell call follows command owner={d}; its calls' rows show in its group", .{id});
    return registration;
}

/// Ends a shell call's following of its command: a running call goes on, and
/// later calls show no row. When the command has ended, its end cancelled
/// its running calls, whose rows show in this shell call's group, so this
/// waits for them, which end soon, and then ends the registration, or leaves
/// that to its last request. It never waits for a check, which can wait for
/// a person's answer (test "a shell call that stops following an ended
/// command returns at once while the command's request is in its check").
pub fn unfollow(registration: *Registration) void {
    const io = io_mod.getIo();
    bridge.mutex.lockUncancelable(io);
    registration.row = null;
    if (registration.command_running) {
        registration.followed = false;
        bridge.mutex.unlock(io);
        return;
    }
    // Still followed while this waits, so no request's end frees it first.
    var waited = false;
    while (callRunsLocked(registration)) {
        // Once, so two waiting followers never wake each other in turn.
        if (!waited) {
            waited = true;
            bridge.follower_waits += 1;
            bridge.changed.broadcast(io);
        }
        bridge.changed.waitUncancelable(io, &bridge.mutex);
    }
    registration.followed = false;
    finishLocked(io, registration);
}

/// Whether a call of `registration`'s command runs. Called with
/// `bridge.mutex` held.
fn callRunsLocked(registration: *Registration) bool {
    for (bridge.live.items) |live| {
        if (live.registration == registration and live.running) return true;
    }
    return false;
}

/// Records that a turn of agent `agent_id` started, so a person can answer
/// its prompts: its requests that wait for a turn are checked again.
pub fn turnStarted(agent_id: u32) void {
    const io = io_mod.getIo();
    bridge.mutex.lockUncancelable(io);
    defer bridge.mutex.unlock(io);
    _ = step(.{ .turn_started = @fromBackingInt(agent_id) });
}

/// Records that the turn of agent `agent_id` ended.
pub fn turnEnded(agent_id: u32) void {
    const io = io_mod.getIo();
    bridge.mutex.lockUncancelable(io);
    defer bridge.mutex.unlock(io);
    _ = step(.{ .turn_ended = @fromBackingInt(agent_id) });
}

/// Records that the command `id` names has ended: revokes its token at once,
/// and ends the registration once no shell call follows it and no request
/// uses it, stopping the bridge after the last one. It never waits for a
/// request, which can wait for a person's answer, so a terminal's end, a stop,
/// or fx's exit can call it (`tests/e2e/mcp-stdio.test.ts` "a stop of a tty
/// command returns at once while its fx mcp call waits for a review"). A
/// duplicate call or one for a gone registration does nothing.
pub fn commandEnded(id: u64) void {
    const io = io_mod.getIo();
    bridge.mutex.lockUncancelable(io);
    const registration = findLocked(id) orelse {
        bridge.mutex.unlock(io);
        return;
    };
    if (!registration.command_running) {
        bridge.mutex.unlock(io);
        return;
    }
    registration.command_running = false;
    _ = step(.{ .owner_removed = registration.owner });
    bridge.changed.broadcast(io);
    if (registration.followed) {
        // The follower's `unfollow` calls `finishLocked`.
        bridge.mutex.unlock(io);
        return;
    }
    finishLocked(io, registration);
}

/// Records that agent `agent_id` ended while commands it ran may still run,
/// as an ACP session that closes leaves its commands running: each of their
/// registrations ends as at its command's end, so their waiting requests are
/// let go, a running call is cancelled, and later requests are refused. A
/// request in its check is cancelled too, which stops its automatic review
/// and its prompt. It returns once no request uses the agent, so the agent's
/// state can go: also a request of a command that ended before, whose
/// registration its last request or a follower's `unfollow` still ends. A
/// command's end never waits (`commandEnded`), so each agent's end calls
/// this before its state goes.
pub fn agentEnded(agent_id: u32) void {
    const io = io_mod.getIo();
    bridge.mutex.lockUncancelable(io);
    while (true) {
        const registration = for (bridge.registrations.items) |item| {
            if (item.agent.id == agent_id and item.command_running) break item;
        } else break;
        debug_trace.logf("mcp-call", "agent={d} ended before its command owner={d}; its requests are let go", .{ agent_id, @backingInt(registration.owner) });
        registration.command_running = false;
        stepNamed(.{ .owner_removed = registration.owner }, "agent_ended");
        // The follower's `unfollow` frees a followed one; the wait below
        // covers its requests.
        if (registration.followed) continue;
        finishLocked(io, registration);
        bridge.mutex.lockUncancelable(io);
    }
    // A check can wait minutes for a review or a person; a running call's
    // cancel came with the step above.
    for (bridge.live.items) |live| {
        if (live.agent_id != agent_id or live.cancel.load(.acquire)) continue;
        debug_trace.logf("mcp-call", "request={d} cancelled: its agent={d} ended", .{ @backingInt(live.id), agent_id });
        live.cancel.store(true, .release);
    }
    bridge.changed.broadcast(io);
    // The last request of an ended registration frees it (`endUnusedLocked`)
    // while this wait lets go of the mutex, so each pass reads the list again
    // and holds no registration across the wait.
    while (agentInUseLocked(agent_id)) {
        bridge.agent_end_waits += 1;
        bridge.changed.waitUncancelable(io, &bridge.mutex);
    }
    bridge.mutex.unlock(io);
}

/// How long a clean end with no exit deadline of its own, such as `fx ask`'s,
/// gives the bridge's stop (`leaveStopForExit`).
pub const clean_end_stop_ms: i64 = 2_000;

/// The end of the bridge's owner, after its agents ended (`agentEnded`) and
/// its commands' ends came: the terminal app's exit and `App.deinit`, the end
/// of `fx ask` and of an ACP server, and each test that registered a command.
/// Any end of a registration can stop the bridge after its last one, in a
/// task of the bridge's own (`stopLocked`), so this is the one place that
/// collects that task (RULES.md R3.9). It waits until every registration
/// whose command ended and that no shell call follows is gone, as its last
/// request ends it, and until a stop has closed the listener and removed the
/// socket, or until `deadline_ms` on the awake clock, then awaits the task,
/// which has ended. Returns false when the deadline came first: the stop is
/// left, the next start awaits it, and its sweep removes the folder
/// (`sweep.zig`). A bridge that still runs a command is left as it is, and
/// that command's end starts no stop (`owner_ended`): the bridge stays open
/// with no command until the next registration uses it or the process ends.
/// Never called on the terminal's input loop.
pub fn leaveStopForExit(deadline_ms: i64) bool {
    return collectStop(deadline_ms, .owner_end);
}

/// Whose end `collectStop` serves: the bridge's owner's, after which no end
/// starts a stop (`owner_ended`), or a test's wait for its command's end
/// (`settle`), after which the test can end another command.
const CollectFor = enum { owner_end, test_wait };

/// `leaveStopForExit`'s wait and collect, for `collect_for`.
fn collectStop(deadline_ms: i64, collect_for: CollectFor) bool {
    const io = io_mod.getIo();
    bridge.mutex.lockUncancelable(io);
    const owner_end = collect_for == .owner_end;
    const settled = while (true) {
        if (settledLocked()) break true;
        const remaining = deadline_ms - io_mod.awakeMilliTimestamp();
        if (remaining <= 0) break false;
        bridge.changed.waitTimeout(io, &bridge.mutex, .{ .duration = .{ .raw = .fromMilliseconds(remaining), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => {
                if (owner_end) bridge.owner_ended = true;
                bridge.mutex.unlock(io);
                io.recancel();
                return false;
            },
        };
    };
    // A registration that ends from here on, such as a command whose thread
    // a bounded join at exit missed and the exit's stop of every child ends
    // later, starts no stop: its task would outlive its owner.
    if (owner_end) bridge.owner_ended = true;
    if (!settled) {
        bridge.mutex.unlock(io);
        debug_trace.logf("mcp-call", "the bridge's stop did not end by its owner's deadline; the next start awaits it and removes its folder", .{});
        return false;
    }
    var closer = bridge.closer;
    bridge.closer = null;
    bridge.mutex.unlock(io);
    // The bridge is not stopping, so a closer has ended: the await only
    // collects it.
    if (closer) |*task| task.await(io);
    return true;
}

/// Whether the bridge's owner has nothing left to wait for: no registration
/// whose command ended and that no shell call follows, which its last
/// request still ends, and no stop in progress. Called with `bridge.mutex`
/// held.
fn settledLocked() bool {
    for (bridge.registrations.items) |item| {
        if (!item.command_running and !item.followed) return false;
    }
    return bridge.phase != .stopping;
}

/// Tests only: whether a stop's task is left for `leaveStopForExit` to
/// collect.
pub fn closerLeftForTest() bool {
    if (comptime !builtin.is_test) @compileError("closerLeftForTest is for tests");
    const io = io_mod.getIo();
    bridge.mutex.lockUncancelable(io);
    defer bridge.mutex.unlock(io);
    return bridge.closer != null;
}

/// Whether a request of a command of agent `agent_id` still uses the agent's
/// capability. Called with `bridge.mutex` held.
fn agentInUseLocked(agent_id: u32) bool {
    for (bridge.registrations.items) |item| {
        if (item.agent.id == agent_id and item.in_use > 0) return true;
    }
    return false;
}

fn findLocked(id: u64) ?*Registration {
    for (bridge.registrations.items) |registration| {
        if (commandId(registration) == id) return registration;
    }
    return null;
}

/// Ends a registration whose command has ended and that no shell call follows.
/// With no request using it, it goes at once, and the bridge stops after the
/// last one. Otherwise the last of those requests ends it (`endUnusedLocked`
/// in `serve`): a request can wait for a person's answer, and no caller, such
/// as a terminal's end or a stop, waits for one. Called with `bridge.mutex`
/// held, which it releases.
fn finishLocked(io: std.Io, registration: *Registration) void {
    if (registration.in_use > 0) {
        debug_trace.logf("mcp-call", "command owner={d} ended while {d} of its requests run; the last one ends it", .{ @backingInt(registration.owner), registration.in_use });
        bridge.mutex.unlock(io);
        return;
    }
    if (removeLocked(registration)) stopLocked(io);
    bridge.mutex.unlock(io);
}

/// Ends `registration` when its last request ends after its command ended
/// and no shell call follows it, and stops the bridge after the last one.
/// Called with `bridge.mutex` held.
fn endUnusedLocked(io: std.Io, registration: *Registration) void {
    if (removeLocked(registration)) stopLocked(io);
}

/// Stops the bridge after its last registration went, in a task of the
/// bridge's own (`closeBridge`) that the next start or its owner's end
/// (`leaveStopForExit`) awaits, since the stop waits for the accept loop and
/// every connection. No caller can wait for
/// them: a request's task is one of those connections, and an agent that
/// closes on the terminal's input loop ends its commands' registrations
/// there (`agentEnded`, RULES.md R2.1). When that task cannot start, or the
/// bridge's owner has collected its stop already (`owner_ended`), so nothing
/// would collect a new one, the bridge stays open with no command, and the
/// next registration uses it; a folder the process's end leaves is removed
/// by the next start's sweep (`sweep.zig`). Called with `bridge.mutex` held.
fn stopLocked(io: std.Io) void {
    if (bridge.owner_ended) {
        debug_trace.logf("mcp-call", "the bridge stays open with no command: its owner has ended, so no task may stop it", .{});
        return;
    }
    const closer = std.Io.concurrent(io, closeBridge, .{}) catch |err| {
        debug_trace.logf("mcp-call", "the bridge stays open with no command: its stop could not start err={s}", .{@errorName(err)});
        return;
    };
    std.debug.assert(bridge.closer == null);
    bridge.closer = closer;
    beginStopLocked(io);
}

/// Takes the images the command `id` names added since its last take, for the shell call that
/// follows the command, copied into `alloc`. Empty when no registration names `id`.
pub fn takeImages(id: u64, alloc: std.mem.Allocator) ![]types.ToolImage {
    const io = io_mod.getIo();
    bridge.mutex.lockUncancelable(io);
    defer bridge.mutex.unlock(io);
    const registration = findLocked(id) orelse return &.{};
    const owner = registration.facts.images orelse return &.{};
    return owner.take_fn(owner.context, alloc);
}

/// Takes `registration` out of the bridge and frees it. Returns whether it
/// was the last one. Called with `bridge.mutex` held.
fn removeLocked(registration: *Registration) bool {
    for (bridge.registrations.items, 0..) |item, index| {
        if (item == registration) {
            _ = bridge.registrations.swapRemove(index);
            break;
        }
    }
    gpa.free(registration.root_user_intent_context);
    if (registration.facts.images) |owner| {
        const pending = owner.pending_fn(owner.context);
        if (pending > 0) debug_trace.logf("mcp-call", "dropped {d} viewed images of command owner={d}: no shell call followed the command to take them", .{ pending, @backingInt(registration.owner) });
        owner.destroy_fn(owner.context);
    }
    freeFacts(registration.facts);
    registration.* = undefined;
    gpa.destroy(registration);
    return bridge.registrations.items.len == 0;
}

/// Marks the bridge stopping after its last registration went. `register`
/// waits until `closeBridge` makes it idle. Called with `bridge.mutex` held.
fn beginStopLocked(io: std.Io) void {
    _ = step(.stopped);
    bridge.phase = .stopping;
    bridge.stop.store(true, .release);
    if (bridge.wake) |wake| writeWakeByte(wake[1]);
    bridge.changed.broadcast(io);
}

/// The bridge's own task that stops a stopping bridge (`stopLocked`): its
/// accept loop, its connections, and its listener. The next start awaits it
/// (`startLocked`).
fn closeBridge() void {
    const io = io_mod.getIo();
    bridge.mutex.lockUncancelable(io);
    var accept_task = bridge.accept_task;
    bridge.accept_task = null;
    bridge.mutex.unlock(io);
    // The wake byte ends the accept loop's wait at once; after it ends nothing adds
    // a connection. No owner is left, so the connections still open are
    // unadmitted ones, or a request's that is ending; cancelling ends their
    // wait for a request line.
    if (accept_task) |*task| task.await(io);
    bridge.connection_tasks.cancel(io);
    bridge.mutex.lockUncancelable(io);
    defer bridge.mutex.unlock(io);
    closeListenerLocked(io);
    bridge.stop.store(false, .release);
    bridge.phase = .idle;
    bridge.changed.broadcast(io);
}

fn nextOwnerLocked() mcp_call.OwnerId {
    while (true) {
        const candidate = bridge.next_owner;
        bridge.next_owner +%= 1;
        if (candidate == 0) continue;
        const owner: mcp_call.OwnerId = @fromBackingInt(candidate);
        for (bridge.registrations.items) |registration| {
            if (registration.owner == owner) break;
        } else return owner;
    }
}

fn startLocked(io: std.Io) !void {
    // The bridge is idle, so a closer has made it so and holds nothing more:
    // the await only collects it.
    if (bridge.closer) |*closer| {
        closer.await(io);
        bridge.closer = null;
    }
    var suffix: [8]u8 = undefined;
    io.random(&suffix);
    const hex = std.fmt.bytesToHex(suffix, .lower);
    const tmp = std.mem.trimEnd(u8, io_mod.getenv("TMPDIR") orelse "/tmp", "/");
    // A Unix socket path is at most 104 bytes on macOS.
    const base = if (tmp.len + 40 < 100) tmp else "/tmp";
    // Before its own folder, so a killed fx's folders do not pile up
    // (`tests/tla/tool_bridge/SocketSweep.tla`).
    _ = sweep.sweep(io, base);
    const dir_path = try fmt_rt.allocPrint(gpa, "{s}/" ++ sweep.folder_prefix ++ "{s}", .{ base, &hex });
    errdefer gpa.free(dir_path);
    const socket_path = try fmt_rt.allocPrint(gpa, "{s}/" ++ sweep.socket_name, .{dir_path});
    errdefer gpa.free(socket_path);
    try std.Io.Dir.cwd().createDir(io, dir_path, .fromMode(0o700));
    errdefer std.Io.Dir.cwd().deleteDir(io, dir_path) catch {};
    var live_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const live_path = try gpa.dupe(u8, wire.livePath(&live_buffer, socket_path) orelse return error.NameTooLong);
    errdefer gpa.free(live_path);
    // Locked before the socket exists, so a client never meets a socket without it (`wire.live_file`).
    const live_file = try std.Io.Dir.cwd().createFile(io, live_path, .{ .exclusive = true, .lock = .exclusive, .lock_nonblocking = true, .permissions = .fromMode(0o600) });
    errdefer live_file.close(io);
    // Ignored: the start already fails with its own error.
    errdefer std.Io.Dir.cwd().deleteFile(io, live_path) catch {};
    const address = try std.Io.net.UnixAddress.init(socket_path);
    // Ignored: listen may fail before the file exists, and the start already fails with its own error.
    errdefer std.Io.Dir.cwd().deleteFile(io, socket_path) catch {};
    var listener = try address.listen(io, .{});
    errdefer listener.deinit(io);
    // Errdefers run in reverse: the listener closes, then the socket file goes, then the directory, which needs to be empty.
    // Close-on-exec, so the commands fx starts do not inherit the wake pipe.
    const wake = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    errdefer closeWake(wake);
    bridge.listener = listener;
    bridge.wake = wake;
    bridge.accept_waits = 0;
    bridge.request_polls = 0;
    bridge.turn_waits = 0;
    bridge.agent_end_waits = 0;
    bridge.follower_waits = 0;
    bridge.steps = 0;
    bridge.stop.store(false, .release);
    bridge.accept_task = std.Io.concurrent(io, acceptLoop, .{}) catch |err| {
        bridge.listener = null;
        bridge.wake = null;
        return err;
    };
    bridge.dir_path = dir_path;
    bridge.socket_path = socket_path;
    bridge.live_path = live_path;
    bridge.live_file = live_file;
    var main_token: mcp_call.Token = undefined;
    io.random(&main_token);
    // The bridge's own registration: no command ever receives this token, and
    // it acts for agent 0, which `nextAgentId` never gives out.
    if (bridge_state.capacity == 0) {
        bridge_state.capacity = mcp_call.default_capacity;
        bridge_state.entry_limit = mcp_call.max_entries;
    }
    _ = step(.{ .started = .{ .token = main_token, .agent = @fromBackingInt(0) } });
    bridge.phase = .running;
    debug_trace.logf("mcp-call", "bridge listening socket={s}", .{socket_path});
}

/// Writes the byte that ends a wait on a wake pipe. Each pipe gets one byte, so
/// it never fills and the write does not block. A failed write leaves the wait
/// to its safety poll, so it is only logged, with the errno name.
fn writeWakeByte(write_end: posix.fd_t) void {
    const byte = [1]u8{0};
    const rc = std.c.write(write_end, &byte, 1);
    if (rc == 1) return;
    const reason = if (rc < 0) @tagName(std.posix.errno(rc)) else "short write";
    debug_trace.logf("mcp-call", "bridge wake not written err={s}; the wait ends at its safety poll", .{reason});
}

fn closeWake(wake: [2]posix.fd_t) void {
    _ = std.c.close(wake[0]);
    _ = std.c.close(wake[1]);
}

fn closeListenerLocked(io: std.Io) void {
    if (bridge.listener) |*listener| listener.deinit(io);
    bridge.listener = null;
    if (bridge.wake) |wake| closeWake(wake);
    bridge.wake = null;
    if (bridge.socket_path) |path| {
        std.Io.Dir.cwd().deleteFile(io, path) catch |err| debug_trace.logf("mcp-call", "bridge socket not removed err={s}", .{@errorName(err)});
        gpa.free(path);
    }
    // After the socket, so a refused client that checks the lock meets no socket next.
    if (bridge.live_file) |file| file.close(io);
    bridge.live_file = null;
    if (bridge.live_path) |path| {
        std.Io.Dir.cwd().deleteFile(io, path) catch |err| debug_trace.logf("mcp-call", "bridge live file not removed err={s}", .{@errorName(err)});
        gpa.free(path);
    }
    bridge.live_path = null;
    if (bridge.dir_path) |path| {
        std.Io.Dir.cwd().deleteDir(io, path) catch |err| debug_trace.logf("mcp-call", "bridge directory not removed err={s}", .{@errorName(err)});
        gpa.free(path);
    }
    bridge.socket_path = null;
    bridge.dir_path = null;
    for (bridge.chats.items) |chat| gpa.free(chat);
    bridge.chats.clearAndFree(gpa);
    debug_trace.logf("mcp-call", "bridge closed", .{});
}

/// Takes the core's new state and runs its effects: cancels, withdrawals,
/// and logs here, and each call and reply handed to its request's serving
/// task. A step can start another request's queued call, let its waiting go,
/// drop it, or ask a waiting request's check again, so a step wakes the tasks
/// that wait on the bridge, unless it only refused or logged a stale answer,
/// which changes nothing.
/// `event` names the core event that led to the effects.
fn applyLocked(out: mcp_call.Output, event: []const u8) void {
    var changed = out.len == 0;
    for (out.effects()) |effect| switch (effect) {
        .refuse, .answer => {},
        .log => |log| if (log.drop != .stale) {
            changed = true;
        },
        else => changed = true,
    };
    for (out.effects()) |effect| switch (effect) {
        .cancel => |id| {
            debug_trace.logf("mcp-call", "request={d} running call cancelled after {s}; its result is dropped", .{ @backingInt(id), event });
            if (liveLocked(id)) |live| live.cancel.store(true, .release);
        },
        .withdraw => |id| debug_trace.logf("mcp-call", "request={d} client or owner gone; nothing runs, and a permission prompt that is already open stays until answered", .{@backingInt(id)}),
        .log => |log| debug_trace.logf("mcp-call", "request={d} dropped={s}", .{ @backingInt(log.id), @tagName(log.drop) }),
        .call => |work| if (liveLocked(work.id)) |live| {
            live.call = true;
        } else debug_trace.logf("mcp-call", "request={d} call not run: no task serves it", .{@backingInt(work.id)}),
        .reply => |reply| if (liveLocked(reply.id)) |live| {
            live.reply = reply.outcome;
            live.reply_event = event;
        } else debug_trace.logf("mcp-call", "request={d} reply not written: no task serves it", .{@backingInt(reply.id)}),
        // An admission's check is the admitting task's own; a check asked
        // again goes to the request's task, which waits for it.
        .authorize => |work| if (liveLocked(work.id)) |live| {
            live.recheck = true;
        },
        // The task that sent a refused request or a context request writes
        // its answer; no other task waits on it. The wire takes no context
        // request yet (`tests/tla/mcp_call/design/FINISH.md` F3).
        .refuse, .answer => {},
    };
    if (changed) bridge.changed.broadcast(io_mod.getIo());
}

fn liveLocked(id: mcp_call.RequestId) ?*Live {
    for (bridge.live.items) |live| {
        if (live.id == id) return live;
    }
    return null;
}

fn step(event: mcp_call.Event) mcp_call.Output {
    bridge.steps += 1;
    const out = mcp_call.step(&bridge_state, event);
    applyLocked(out, @tagName(event));
    return out;
}

/// `step`, with the cause its replies name given as `cause` rather than the
/// event's name (`endedText`).
fn stepNamed(event: mcp_call.Event, cause: []const u8) void {
    bridge.steps += 1;
    applyLocked(mcp_call.step(&bridge_state, event), cause);
}

fn acceptLoop() void {
    const io = io_mod.getIo();
    const listener = &bridge.listener.?;
    const wake_read = bridge.wake.?[0];
    while (!bridge.stop.load(.acquire)) {
        bridge.mutex.lockUncancelable(io);
        // At the most connections, new clients wait in the listener's queue,
        // unaccepted and costing fx nothing, until a connection ends.
        while (bridge.connections >= max_connections and !bridge.stop.load(.acquire)) {
            bridge.changed.waitTimeout(io, &bridge.mutex, .{ .duration = .{ .raw = .fromMilliseconds(wake_safety_poll_ms), .clock = .awake } }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => {
                    bridge.mutex.unlock(io);
                    debug_trace.logf("mcp-call", "bridge accept loop cancelled while full", .{});
                    return;
                },
            };
        }
        bridge.accept_waits += 1;
        bridge.changed.broadcast(io);
        bridge.mutex.unlock(io);
        if (bridge.stop.load(.acquire)) return;
        var fds = [_]posix.pollfd{
            .{ .fd = listener.socket.handle, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = wake_read, .events = posix.POLL.IN, .revents = 0 },
        };
        const ready = posix.poll(&fds, wake_safety_poll_ms) catch |err| {
            debug_trace.logf("mcp-call", "bridge accept loop ended err={s}", .{@errorName(err)});
            return;
        };
        if (fds[1].revents != 0) {
            if (fds[0].revents != 0) debug_trace.logf("mcp-call", "bridge accept loop ends on stop; a connection that arrived with the stop is not accepted", .{});
            return;
        }
        if (ready == 0) continue;
        const stream = listener.accept(io) catch |err| {
            debug_trace.logf("mcp-call", "bridge accept failed err={s}", .{@errorName(err)});
            continue;
        };
        // Only this loop adds a connection, and it waited for room above.
        bridge.mutex.lockUncancelable(io);
        bridge.connections += 1;
        bridge.mutex.unlock(io);
        bridge.connection_tasks.concurrent(io, serve, .{ stream, wake_read }) catch |err| {
            debug_trace.logf("mcp-call", "bridge connection dropped: no task err={s}", .{@errorName(err)});
            finishConnection(io, stream);
            continue;
        };
    }
}

fn finishConnection(io: std.Io, stream: std.Io.net.Stream) void {
    stream.close(io);
    bridge.mutex.lockUncancelable(io);
    defer bridge.mutex.unlock(io);
    bridge.connections -= 1;
    bridge.changed.broadcast(io);
}

const ReadError = error{ TooLarge, Silent, Closed, ReadFailed, OutOfMemory, Canceled };

/// Reads one request line within the deadline, without its newline. Ends
/// with `error.Canceled` when the bridge stops first: the wake byte that
/// `beginStopLocked` writes ends the wait at once.
fn readRequestLine(arena: Allocator, fd: posix.socket_t, wake_read: posix.fd_t) ReadError![]const u8 {
    const io = io_mod.getIo();
    var line: std.ArrayList(u8) = .empty;
    const deadline = io_mod.milliTimestamp() + request_deadline_ms;
    var chunk: [16 * 1024]u8 = undefined;
    while (true) {
        try io.checkCancel();
        const remaining = deadline - io_mod.milliTimestamp();
        if (remaining <= 0) return error.Silent;
        bridge.mutex.lockUncancelable(io);
        bridge.request_polls += 1;
        bridge.changed.broadcast(io);
        bridge.mutex.unlock(io);
        var fds = [_]posix.pollfd{
            .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = wake_read, .events = posix.POLL.IN, .revents = 0 },
        };
        const outcome = poll_once.pollOnce(&fds, @min(remaining, wake_safety_poll_ms)) catch return error.ReadFailed;
        if (outcome == .interrupted) continue;
        if (fds[1].revents != 0) return error.Canceled;
        if (outcome == .timed_out or fds[0].revents == 0) continue;
        const rc = std.c.recv(fd, &chunk, chunk.len, 0);
        if (rc < 0) {
            if (posix.errno(rc) == .INTR or posix.errno(rc) == .AGAIN) continue;
            return error.ReadFailed;
        }
        const n: usize = @intCast(rc);
        if (n == 0) return error.Closed;
        if (std.mem.findScalar(u8, chunk[0..n], '\n')) |end| {
            if (line.items.len + end > wire.max_request_bytes) return error.TooLarge;
            try line.appendSlice(arena, chunk[0..end]);
            return line.items;
        }
        if (line.items.len + n > wire.max_request_bytes) return error.TooLarge;
        try line.appendSlice(arena, chunk[0..n]);
    }
}

/// Writes one reply. Returns whether the client got all of it: false when
/// the client left, or when the write went `replyStallMs` without progress
/// (`tests/tla/mcp_call/spec/McpCall.tla` ReplyDone with `delivered` false).
fn writeReply(stream: std.Io.net.Stream, status: wire.Status, reason: ?wire.Reason, bytes: []const u8) bool {
    return writeReplyAs(stream, .{ .status = status, .reason = reason }, bytes);
}

/// A reply's header but its length, which its bytes give.
const ReplyHead = struct {
    status: wire.Status,
    reason: ?wire.Reason = null,
    too_large: bool = false,
    /// A one-line diagnostic, already bounded by `wire.boundedNotice`.
    notice: ?[]const u8 = null,
};

/// `writeReply` with every header field. The header holds a bounded notice,
/// so its buffer is as long as a header may be.
fn writeReplyAs(stream: std.Io.net.Stream, head: ReplyHead, bytes: []const u8) bool {
    var buffer: [wire.max_header_bytes]u8 = undefined;
    var header: std.Io.Writer = .fixed(&buffer);
    wire.writeHeader(&header, .{ .status = head.status, .reason = head.reason, .too_large = head.too_large, .notice = head.notice, .bytes = bytes.len }) catch return false;
    const fd = stream.socket.handle;
    // macOS can block a large `send` on a Unix socket whose client does not
    // read, even with MSG_DONTWAIT, so the stall limit needs a non-blocking socket.
    setNonBlocking(fd) catch |err| debug_trace.logf("mcp-call", "reply write may block: the socket could not be made non-blocking err={s}", .{@errorName(err)});
    const stall_ms = replyStallMs();
    return sendAll(fd, header.buffered(), stall_ms) and sendAll(fd, bytes, stall_ms);
}

fn setNonBlocking(fd: posix.socket_t) error{FileControlFailed}!void {
    const flags = while (true) {
        const rc = posix.system.fcntl(fd, posix.F.GETFL, @as(usize, 0));
        switch (posix.errno(rc)) {
            .SUCCESS => break @as(usize, @intCast(rc)),
            .INTR => continue,
            else => return error.FileControlFailed,
        }
    };
    const nonblock = @as(usize, 1) << @bitOffsetOf(posix.O, "NONBLOCK");
    while (true) switch (posix.errno(posix.system.fcntl(fd, posix.F.SETFL, flags | nonblock))) {
        .SUCCESS => return,
        .INTR => continue,
        else => return error.FileControlFailed,
    };
}

/// Sends all of `bytes` to `fd`. Gives up when the client left, or when
/// `stall_ms` pass with no byte taken. Uses `send` and `poll` directly,
/// because a socket writer that waits on its own cannot be given a limit.
fn sendAll(fd: posix.socket_t, bytes: []const u8, stall_ms: u32) bool {
    var sent: usize = 0;
    var progress_ms = io_mod.awakeMilliTimestamp();
    while (sent < bytes.len) {
        const rc = std.c.send(fd, bytes[sent..].ptr, bytes.len - sent, posix.MSG.NOSIGNAL | posix.MSG.DONTWAIT);
        if (rc > 0) {
            sent += @intCast(rc);
            progress_ms = io_mod.awakeMilliTimestamp();
            continue;
        }
        if (rc < 0) switch (posix.errno(rc)) {
            .AGAIN, .INTR => {},
            else => |err| {
                debug_trace.logf("mcp-call", "reply write ended after {d} of {d} bytes err={s}", .{ sent, bytes.len, @tagName(err) });
                return false;
            },
        };
        const left = @as(i64, stall_ms) - (io_mod.awakeMilliTimestamp() - progress_ms);
        if (left <= 0) {
            debug_trace.logf("mcp-call", "reply write stalled for {d} ms after {d} of {d} bytes; the client stopped reading", .{ stall_ms, sent, bytes.len });
            return false;
        }
        var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
        _ = poll_once.pollOnce(&fds, @min(left, wake_safety_poll_ms)) catch |err| {
            debug_trace.logf("mcp-call", "reply write ended: poll failed err={s}", .{@errorName(err)});
            return false;
        };
    }
    return true;
}

fn refusalMessage(reason: wire.Reason) []const u8 {
    return switch (reason) {
        .closed => "The fx session that started this command has ended.",
        .unauthorized => "This command was not started by fx's shell tool, or it has ended.",
        .unsupported_version => "This fx mcp call is from another fx version than the running session. Run the fx that started the session, or restart the session with this one.",
        .busy => entries_full_text,
        .malformed => "The request was not an fx mcp call request. Send requests with the fx that started the session.",
        .too_large => "The request is over 1 MiB. Pass smaller arguments.",
        .file_tool_unavailable => capability_mod.file_tool_unavailable_text,
    };
}

/// The core's busy refusal, past `max_entries` requests. Each request has its
/// connection and the bridge accepts no more than that, so a client meets it
/// only if that ever changes.
const entries_full_text = std.fmt.comptimePrint("fx already has {d} fx mcp call requests open in this process, the most it takes at once. Nothing ran; run it again when one finishes.", .{mcp_call.max_entries});

/// What a client the core refused is told.
fn refusalText(refusal: mcp_call.Refusal) []const u8 {
    return refusalMessage(wire.Reason.fromRefusal(refusal));
}

/// What a request whose check needed a person, and whose agent had no turn
/// in `wait_ms` to ask one, is told. It goes out as the wire reason
/// `unauthorized` with these words, since older clients read a reason they
/// do not know as a lost connection.
fn noTurnText(arena: Allocator, wait_ms: u32) []const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    text.writer.writeAll("This call needs a person's approval, and the agent that ran this command had no turn in ") catch return no_turn_fallback;
    capability_mod.formatWait(wait_ms, &text.writer) catch return no_turn_fallback;
    text.writer.writeAll(" to ask. Nothing ran; run it again while the agent works on a prompt.") catch return no_turn_fallback;
    return text.written();
}

const no_turn_fallback = "This call needs a person's approval, and the agent that ran this command had no turn to ask. Nothing ran.";

/// What a client socket shows after a poll.
const Peek = union(enum) {
    /// The client closed or reset its end.
    gone,
    /// Nothing to read.
    quiet,
    /// The client sent bytes after its request line.
    bytes,
    /// The peek itself failed.
    failed: posix.E,
};

/// Peeks at client socket `fd`, given the events a poll reported on it.
fn peekClient(fd: posix.socket_t, revents: i16) Peek {
    if ((revents & (posix.POLL.HUP | posix.POLL.ERR | posix.POLL.NVAL)) != 0) return .gone;
    if ((revents & posix.POLL.IN) == 0) return .quiet;
    var probe: [1]u8 = undefined;
    const rc = std.c.recv(fd, &probe, 1, posix.MSG.PEEK | posix.MSG.DONTWAIT);
    if (rc == 0) return .gone;
    if (rc < 0) {
        const err = posix.errno(rc);
        return if (err == .AGAIN or err == .INTR) .quiet else .{ .failed = err };
    }
    return .bytes;
}

/// Watches a served connection and reports its client leaving.
const Watch = struct {
    fd: posix.socket_t,
    id: mcp_call.RequestId,
    /// The pipe that ends `run`: read end, then write end. `serve` closes it.
    wake: [2]posix.fd_t,
    done: std.atomic.Value(bool) = .init(false),
    /// Set once the watch has logged why it cannot watch its client: bytes sent after the request line, or a failed peek. Each watch logs one such line.
    extra_logged: bool = false,

    fn run(self: *Watch) void {
        const io = io_mod.getIo();
        while (!self.done.load(.acquire)) {
            var fds = [_]posix.pollfd{
                .{ .fd = self.fd, .events = posix.POLL.IN, .revents = 0 },
                .{ .fd = self.wake[0], .events = posix.POLL.IN, .revents = 0 },
            };
            const ready = posix.poll(&fds, wake_safety_poll_ms) catch |err| {
                debug_trace.logf("mcp-call", "request={d} disconnect watch ended: poll failed err={s}", .{ @backingInt(self.id), @errorName(err) });
                return;
            };
            if (fds[1].revents != 0) return;
            if (ready == 0) continue;
            const seen = peekClient(self.fd, fds[0].revents);
            if (seen == .gone) {
                bridge.mutex.lockUncancelable(io);
                _ = step(.{ .client_gone = self.id });
                bridge.mutex.unlock(io);
                return;
            }
            // The client sent more than its one line: not ours to read. Log it once,
            // then wait on the wake byte alone, so the unread bytes do not spin this loop.
            if (!self.extra_logged and seen != .quiet) {
                self.extra_logged = true;
                switch (seen) {
                    .failed => |err| debug_trace.logf("mcp-call", "request={d} disconnect watch could not peek the client err={s}; it checks again every 100 ms", .{ @backingInt(self.id), @tagName(err) }),
                    else => debug_trace.logf("mcp-call", "request={d} client sent bytes after its request line; the watch leaves them unread", .{@backingInt(self.id)}),
                }
            }
            var wake_only = [_]posix.pollfd{.{ .fd = self.wake[0], .events = posix.POLL.IN, .revents = 0 }};
            _ = posix.poll(&wake_only, poll_ms) catch |err| {
                debug_trace.logf("mcp-call", "request={d} disconnect watch ended: poll failed err={s}", .{ @backingInt(self.id), @errorName(err) });
                return;
            };
            if (wake_only[0].revents != 0) return;
        }
    }
};

/// A request the core admitted. `admit` returns it with `bridge.mutex` held
/// and room for its entry in `bridge.live`.
const Admitted = struct {
    work: mcp_call.Work,
    registration: *Registration,
};

/// Admits `request`. Returns with `bridge.mutex` held when the core admits
/// it. Otherwise it answers the client, releases the mutex, and returns null.
fn admit(io: std.Io, stream: std.Io.net.Stream, request: wire.Request) ?Admitted {
    const token: mcp_call.Token = request.token orelse @splat(0);
    bridge.mutex.lockUncancelable(io);
    // Room for the request's entry, taken in the same lock hold as its
    // admission, so a request served meanwhile cannot take it.
    bridge.live.ensureUnusedCapacity(gpa, 1) catch {
        bridge.mutex.unlock(io);
        debug_trace.logf("mcp-call", "bridge request dropped op={s}: no memory for its entry", .{@tagName(request.operation)});
        _ = writeReply(stream, .failed, null, "fx could not take this request: out of memory.");
        return null;
    };
    const out = step(.{ .request = .{ .token = token, .version = request.version } });
    for (out.effects()) |effect| switch (effect) {
        .authorize => |work| {
            const registration = for (bridge.registrations.items) |item| {
                if (item.owner == work.owner) break item;
            } else unreachable; // the core admits only registered owners
            return .{ .work = work, .registration = registration };
        },
        .refuse => |refusal| {
            bridge.mutex.unlock(io);
            refuse(stream, request.operation, refusal);
            return null;
        },
        else => {},
    };
    bridge.mutex.unlock(io);
    debug_trace.logf("mcp-call", "bridge request dropped op={s}: the core neither admitted nor refused it", .{@tagName(request.operation)});
    return null;
}

/// Answers a context request, `hello` or `info`, at once. The core checks it
/// as a request but takes no entry, so it never waits, takes no room, and
/// starts no check or call (`tests/tla/mcp_call/spec/McpCall.tla`
/// ContextNeverWaits, ContextNeverActs), and the answer names the token's own
/// command (ContextNamesOwnSession).
fn answerContext(io: std.Io, arena: Allocator, stream: std.Io.net.Stream, request: wire.Request, op: mcp_call.ContextOp) void {
    const token: mcp_call.Token = request.token orelse @splat(0);
    bridge.mutex.lockUncancelable(io);
    const out = step(.{ .context_request = .{ .token = token, .version = request.version, .op = op } });
    for (out.effects()) |effect| switch (effect) {
        .refuse => |refusal| {
            bridge.mutex.unlock(io);
            refuse(stream, request.operation, refusal);
            return;
        },
        .answer => |answer| {
            const registration = registrationLocked(answer.owner) orelse {
                bridge.mutex.unlock(io);
                // Only the bridge's own owner has no registration, and no command holds its token.
                debug_trace.logf("mcp-call", "bridge op={s} not answered: no command holds the token of owner={d}", .{ @tagName(op), @backingInt(answer.owner) });
                _ = writeReply(stream, .failed, null, "fx has no command for this token.");
                return;
            };
            const bytes = contextJson(arena, op, registration.facts) catch {
                bridge.mutex.unlock(io);
                debug_trace.logf("mcp-call", "bridge op={s} not answered: no memory for the reply", .{@tagName(op)});
                _ = writeReply(stream, .failed, null, "fx could not answer: out of memory.");
                return;
            };
            bridge.mutex.unlock(io);
            debug_trace.logf("mcp-call", "bridge answered op={s} owner={d}", .{ @tagName(op), @backingInt(answer.owner) });
            _ = writeReply(stream, .ok, null, bytes);
            return;
        },
        else => {},
    };
    bridge.mutex.unlock(io);
    debug_trace.logf("mcp-call", "bridge op={s} dropped: the core neither answered nor refused it", .{@tagName(op)});
}

fn registrationLocked(owner: mcp_call.OwnerId) ?*Registration {
    for (bridge.registrations.items) |item| {
        if (item.owner == owner) return item;
    }
    return null;
}

/// The limits a command's requests meet, which `hello` reports.
const ContextLimits = struct { request_bytes: usize, calls_in_flight: u8, entries: u8 };

/// `hello`'s answer, and `info`'s with the command's own facts after it.
/// The result borrows nothing from `facts`.
fn contextJson(arena: Allocator, op: mcp_call.ContextOp, facts: Facts) Allocator.Error![]u8 {
    const all_ops = [_][]const u8{ "hello", "info", "call", "list", "search", "help" };
    const ops: []const []const u8 = if (facts.mcp_tools) &all_ops else all_ops[0..2];
    const limits: ContextLimits = .{ .request_bytes = wire.max_request_bytes, .calls_in_flight = bridge_state.capacity, .entries = bridge_state.entry_limit };
    var out: std.Io.Writer.Allocating = .init(arena);
    const options: std.json.Stringify.Options = .{ .emit_null_optional_fields = true };
    const written = switch (op) {
        .hello => std.json.Stringify.value(.{ .protocol = mcp_call.protocol_version, .fx_version = facts.fx_version, .ops = ops, .limits = limits }, options, &out.writer),
        .info, .status => std.json.Stringify.value(.{
            .protocol = mcp_call.protocol_version,
            .fx_version = facts.fx_version,
            .ops = ops,
            .limits = limits,
            .session_id = facts.chat,
            .agent = facts.agent,
            .workspace_root = facts.workspace_root,
        }, options, &out.writer),
    };
    written catch return error.OutOfMemory;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

/// Answers a request the core refused, and logs why.
fn refuse(stream: std.Io.net.Stream, operation: wire.Operation, refusal: mcp_call.Refusal) void {
    debug_trace.logf("mcp-call", "bridge refused op={s} reason={s}", .{ @tagName(operation), @tagName(refusal) });
    _ = writeReply(stream, .refused, wire.Reason.fromRefusal(refusal), refusalText(refusal));
}

// `closeBridge` awaits this task before closeListenerLocked closes wake_read.
fn serve(stream: std.Io.net.Stream, wake_read: posix.fd_t) void {
    const io = io_mod.getIo();
    defer finishConnection(io, stream);
    var arena_state = std.heap.ArenaAllocator.init(bridge.request_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const line = readRequestLine(arena, stream.socket.handle, wake_read) catch |err| {
        debug_trace.logf("mcp-call", "bridge request not read err={s}", .{@errorName(err)});
        if (err == error.TooLarge) _ = writeReply(stream, .refused, .too_large, refusalMessage(.too_large));
        if (err == error.Silent) _ = writeReply(stream, .refused, .malformed, refusalMessage(.malformed));
        return;
    };
    const request = wire.parseRequest(arena, line) catch |err| {
        debug_trace.logf("mcp-call", "bridge request malformed err={s}", .{@errorName(err)});
        _ = writeReply(stream, .refused, .malformed, refusalMessage(.malformed));
        return;
    };

    if (request.operation.context()) |op| return answerContext(io, arena, stream, request, op);
    const admitted = admit(io, stream, request) orelse return;
    const registration = admitted.registration;
    const work = admitted.work;
    var live: Live = .{ .id = work.id, .registration = registration, .agent_id = registration.agent.id };
    bridge.live.appendAssumeCapacity(&live);
    registration.in_use += 1;
    bridge.mutex.unlock(io);
    defer {
        bridge.mutex.lockUncancelable(io);
        for (bridge.live.items, 0..) |item, index| {
            if (item == &live) {
                _ = bridge.live.swapRemove(index);
                break;
            }
        }
        registration.in_use -= 1;
        bridge.changed.broadcast(io);
        // The command ended and no shell call follows it while this request
        // ran: the registration ends with its last request.
        if (registration.in_use == 0 and !registration.command_running and !registration.followed) endUnusedLocked(io, registration);
        bridge.mutex.unlock(io);
    }

    var watch: Watch = .{ .fd = stream.socket.handle, .id = work.id, .wake = undefined };
    var watcher: ?std.Io.Future(void) = null;
    if (std.Io.Threaded.pipe2(.{ .CLOEXEC = true })) |wake| {
        watch.wake = wake;
        watcher = std.Io.concurrent(io, Watch.run, .{&watch}) catch |err| blk: {
            debug_trace.logf("mcp-call", "request={d} runs without a disconnect watch err={s}", .{ @backingInt(work.id), @errorName(err) });
            closeWake(wake);
            break :blk null;
        };
    } else |err| {
        debug_trace.logf("mcp-call", "request={d} runs without a disconnect watch: no wake pipe err={s}", .{ @backingInt(work.id), @errorName(err) });
    }
    defer if (watcher) |*task| {
        watch.done.store(true, .release);
        writeWakeByte(watch.wake[1]);
        task.await(io);
        closeWake(watch.wake);
    };

    const request_id = fmt_rt.allocPrint(arena, "fx-mcp-call-{d}", .{@backingInt(work.id)}) catch "fx-mcp-call";
    var kept: ?KeptOutcome = null;
    defer if (kept) |outcome| outcome.deinit();
    const wait_ms = roomWaitMs();
    const turn_wait_limit_ms = turnWaitMs();
    // Every period the request waits for a turn counts toward its limit.
    var turn_waited_ms: i64 = 0;
    // A question holds the prompt lock from its admission until its request ends, so the
    // question and any permission prompt show one at a time, and the session's one question
    // slot is never filled twice (tests/tla/tool_bridge/AskWait.tla Show). Every other
    // request holds the lock only for its permission check, inside gatedCheck.
    const holds_prompt = std.meta.activeTag(request.operation) == .ask;
    if (holds_prompt) registration.prompt.lockUncancelable(io);
    defer if (holds_prompt) registration.prompt.unlock(io);
    var check = Check.run(arena, registration, work.id, request_id, request.operation, &live.cancel, holds_prompt);
    bridge.mutex.lockUncancelable(io);
    // Each pass is one permission check, built from the agent's state now; a
    // turn of the agent that starts while the request waits for one asks for
    // it again (`applyLocked`).
    while (true) {
        live.recheck = false;
        _ = step(.{ .authorized = .{ .id = work.id, .decision = check.decision() } });
        if (check.authorization != .needs_turn) break;
        // A turn of the agent already runs: the core asked for the check again.
        if (!live.recheck) {
            // Gone: its client left during the check, so nothing ran and nothing is owed.
            if (mcp_call.stageOf(&bridge_state, work.id) != .awaiting_turn) break;
            bridge.turn_waits += 1;
            bridge.changed.broadcast(io);
            debug_trace.logf("mcp-call", "request={d} needs a person and waits for a turn of its agent agent={d}", .{ @backingInt(work.id), registration.agent.id });
            const started_ms = io_mod.awakeMilliTimestamp();
            while (!live.recheck and live.reply == null and mcp_call.stageOf(&bridge_state, work.id) != null) {
                const waited_ms = turn_waited_ms + (io_mod.awakeMilliTimestamp() - started_ms);
                if (mcp_call.turnWaitOver(waited_ms, turn_wait_limit_ms)) {
                    debug_trace.logf("mcp-call", "request={d} waited {d} ms for a turn of its agent; nothing ran", .{ @backingInt(work.id), waited_ms });
                    _ = step(.{ .turn_wait_timeout = work.id });
                    break;
                }
                const slice_ms = @min(@as(i64, turn_wait_limit_ms) - waited_ms, wake_safety_poll_ms);
                bridge.changed.waitTimeout(io, &bridge.mutex, .{ .duration = .{ .raw = .fromMilliseconds(slice_ms), .clock = .awake } }) catch |err| switch (err) {
                    error.Timeout => {},
                    error.Canceled => {
                        debug_trace.logf("mcp-call", "request={d} stopped waiting for a turn: the bridge stopped; nothing ran", .{@backingInt(work.id)});
                        _ = step(.{ .client_gone = work.id });
                        break;
                    },
                };
            }
            turn_waited_ms += io_mod.awakeMilliTimestamp() - started_ms;
            if (!live.recheck) break;
        }
        bridge.mutex.unlock(io);
        check = Check.run(arena, registration, work.id, request_id, request.operation, &live.cancel, holds_prompt);
        bridge.mutex.lockUncancelable(io);
    }
    const capability = check.capability;
    const authorization = check.authorization;
    const file_refused = check.file_refused;
    // A reply owed already came while the request waited for a turn.
    const waited_for: Wait = if (live.reply != null) .turn else .room;
    const queued_ms = io_mod.awakeMilliTimestamp();
    if (live.reply == null and mcp_call.stageOf(&bridge_state, work.id) == .queued) {
        debug_trace.logf("mcp-call", "request={d} waits for room", .{@backingInt(work.id)});
    }
    // The core starts the call when it has room, first in first out, or owes
    // a reply, or drops the request when its client leaves (`applyLocked`).
    while (live.reply == null) {
        if (live.call) {
            live.call = false;
            if (builtin.is_test) while (test_park_started_calls.load(.acquire)) bridge.changed.waitUncancelable(io, &bridge.mutex);
            // Another task's step started this call, and a later step let it go
            // before this task woke: nothing has run, so nothing is sent.
            if (mcp_call.stageOf(&bridge_state, work.id) != .calling) {
                debug_trace.logf("mcp-call", "request={d} call not started: its client or command ended first; nothing ran", .{@backingInt(work.id)});
                _ = step(.{ .call_finished = .{ .id = work.id, .outcome = .failed } });
                break;
            }
            live.running = true;
            bridge.mutex.unlock(io);
            kept = runKeepingOutcome(capability.?, request_id, request.operation, authorization.allow, &live.cancel);
            bridge.mutex.lockUncancelable(io);
            live.running = false;
            // A follower's `unfollow` waits for this call.
            bridge.changed.broadcast(io);
            // A result too large holds no data, as a failed call's.
            _ = step(.{ .call_finished = .{ .id = work.id, .outcome = switch (kept.?.status) {
                .ok => .ok,
                .tool_error => .tool_error,
                .failed, .too_large => .failed,
                .busy => .busy,
            } } });
            // The core logs a dropped result unless the call ran nothing, as a
            // cancelled call does, so that drop is logged here.
            if (live.reply == null and (kept.?.status == .failed or kept.?.status == .too_large)) debug_trace.logf("mcp-call", "request={d} failed result dropped: its client or command ended first", .{@backingInt(work.id)});
            break;
        }
        // Gone: its client left while it waited, so nothing ran and nothing is owed.
        if (mcp_call.stageOf(&bridge_state, work.id) == null) {
            debug_trace.logf("mcp-call", "request={d} let go: its client left while it waited; nothing ran", .{@backingInt(work.id)});
            break;
        }
        const waited_ms = io_mod.awakeMilliTimestamp() - queued_ms;
        if (waited_ms >= wait_ms) {
            debug_trace.logf("mcp-call", "request={d} waited {d} ms for room; nothing ran", .{ @backingInt(work.id), waited_ms });
            _ = step(.{ .queue_timeout = work.id });
            continue;
        }
        const slice_ms = @min(@as(i64, wait_ms) - waited_ms, wake_safety_poll_ms);
        bridge.changed.waitTimeout(io, &bridge.mutex, .{ .duration = .{ .raw = .fromMilliseconds(slice_ms), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => {
                debug_trace.logf("mcp-call", "request={d} left the queue: the bridge stopped; nothing ran", .{@backingInt(work.id)});
                _ = step(.{ .client_gone = work.id });
                break;
            },
        };
    }
    const reply = live.reply;
    const reply_event = live.reply_event;
    bridge.mutex.unlock(io);
    const outcome = reply orelse return;
    const answer: struct { status: wire.Status, reason: ?wire.Reason = null, too_large: bool = false, notice: ?[]const u8 = null, bytes: []const u8 } = switch (outcome) {
        .ok => .{ .status = .ok, .notice = kept.?.notice, .bytes = kept.?.bytes },
        .tool_error => .{ .status = .tool_error, .notice = kept.?.notice, .bytes = kept.?.bytes },
        // A client from before `too_large` reads it as a failure with these words.
        .failed => .{ .status = .failed, .too_large = kept.?.status == .too_large, .notice = kept.?.notice, .bytes = kept.?.bytes },
        .denied => if (file_refused) .{ .status = .refused, .reason = .file_tool_unavailable, .bytes = authorization.deny } else .{ .status = .denied, .bytes = authorization.deny },
        // Its server had no room or a target was busy (the call's own words), or the queue's wait ran out.
        .busy => if (kept) |value| .{ .status = .busy, .bytes = value.bytes } else .{ .status = .refused, .reason = .busy, .bytes = queueFullText(arena, wait_ms) },
        .ended => .{ .status = .refused, .reason = .closed, .bytes = endedText(reply_event, waited_for) },
        .no_turn => .{ .status = .refused, .reason = .unauthorized, .bytes = noTurnText(arena, turn_wait_limit_ms) },
    };
    const delivered = writeReplyAs(stream, .{ .status = answer.status, .reason = answer.reason, .too_large = answer.too_large, .notice = answer.notice }, answer.bytes);
    bridge.mutex.lockUncancelable(io);
    _ = step(.{ .reply_done = .{ .id = work.id, .delivery = if (delivered) .delivered else .lost } });
    bridge.mutex.unlock(io);
}

/// What a request that waited its full time in the queue is told.
fn queueFullText(arena: Allocator, wait_ms: u32) []const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    fmt_rt.print(&text.writer, "fx already runs {d} fx mcp call requests at once in this process, and this one waited ", .{mcp_call.default_capacity}) catch return queue_full_fallback;
    capability_mod.formatWait(wait_ms, &text.writer) catch return queue_full_fallback;
    text.writer.writeAll(" for one to finish. Nothing ran; run it again when they finish.") catch return queue_full_fallback;
    return text.written();
}

const queue_full_fallback = "fx already runs as many fx mcp call requests as it takes at once, and this one waited too long for room. Nothing ran.";

/// What a request is told when the agent that ran its command has ended: an
/// ACP session that closed, or a subagent's run outside the terminal app.
const agent_ended_text = "The session or run that started this command has ended, so fx can't check this call for it. Nothing ran.";

/// What a request let go while it waited for room or for a turn is told, by
/// the core event that let it go.
fn endedText(event: []const u8, wait: Wait) []const u8 {
    if (std.mem.eql(u8, event, "agent_ended")) return switch (wait) {
        .room => "The session or run that started this command ended while the call waited for room. Nothing ran.",
        .turn => "The session or run that started this command ended while the call waited for a turn of its agent. Nothing ran.",
    };
    const command_ended = std.mem.eql(u8, event, "owner_removed");
    return switch (wait) {
        .room => if (command_ended)
            "The command that ran this call ended while the call waited for room. Nothing ran."
        else
            "fx stopped serving fx mcp call while this call waited for room. Nothing ran.",
        .turn => if (command_ended)
            "The command that ran this call ended while the call waited for a turn of its agent. Nothing ran."
        else
            "fx stopped serving fx mcp call while this call waited for a turn of its agent. Nothing ran.",
    };
}

/// What a request waited for when it was let go.
const Wait = enum { room, turn };

/// One permission check of a request: the capability its agent opened for
/// it, and what the check decided.
const Check = struct {
    /// Null when the agent could not open one; the check then denies.
    capability: ?capability_mod.Capability,
    authorization: capability_mod.Authorization,
    /// A file change from a command that is not a bash tool program: refused as
    /// fx tool's, with no check.
    file_refused: bool = false,

    /// Opens the agent's capability with the rows in the follower's group, if
    /// one follows the command, and checks the call. A lookup reads tool
    /// metadata only, like the agent's own toolbox search, so it has no
    /// check to wait for. `cancel` is the request's, which its agent's end
    /// sets to stop the check.
    fn run(arena: Allocator, registration: *Registration, id: mcp_call.RequestId, request_id: []const u8, operation: wire.Operation, cancel: *std.atomic.Value(bool), prompt_held: bool) Check {
        const io = io_mod.getIo();
        bridge.mutex.lockUncancelable(io);
        const row = registration.row;
        bridge.mutex.unlock(io);
        const capability = registration.agent.open(arena, .{
            .agent_id = registration.agent.id,
            .row = row,
            .root_user_intent_context = registration.root_user_intent_context,
            .cancel = cancel,
            .file_ops = registration.facts.file_ops,
            .images = if (registration.facts.images) |owner| owner.sink else null,
            .usage = &registration.usage,
        }) catch |err| return .{
            .capability = null,
            .authorization = .{ .deny = if (err == error.AgentEnded)
                agent_ended_text
            else
                fmt_rt.allocPrint(arena, "fx could not check this call for its agent: {s}", .{@errorName(err)}) catch "fx could not check this call for its agent." },
        };
        const file_refused = switch (operation) {
            .edit, .write => capability.authorize_file_fn == null,
            .skill_list, .skill_open, .agent_message, .agent_wait, .agent_status, .agent_stop, .agent_close, .web_fetch, .web_search, .view, .ask, .tty_start, .tty_send, .tty_stop => capability.authorize_bash_tool_fn == null,
            .call, .list, .search, .help, .hello, .info => false,
        };
        return .{
            .capability = capability,
            .file_refused = file_refused,
            .authorization = if (file_refused) .{ .deny = capability_mod.file_tool_unavailable_text } else switch (operation) {
                .call, .edit, .write, .skill_list, .skill_open, .agent_message, .agent_wait, .agent_status, .agent_stop, .agent_close, .web_fetch, .web_search, .view, .ask, .tty_start, .tty_send, .tty_stop => gatedCheck(arena, capability, registration, id, request_id, operation, prompt_held),
                .list, .search, .help => .{ .allow = .{} },
                // `serve` answers a context request before it is admitted.
                .hello, .info => .{ .deny = "fx answers a question about the session without a check." },
            },
        };
    }

    fn decision(self: Check) mcp_call.Decision {
        return switch (self.authorization) {
            .allow => .allow,
            .deny => .deny,
            .needs_turn => .needs_turn,
        };
    }
};

/// Checks a call or a file change under the prompt lock, so one prompt runs at
/// a time. The request waits here for the lock; if its client left while it
/// waited, no prompt opens for it, and the core frees its slot with the answer.
fn gatedCheck(
    arena: Allocator,
    capability: capability_mod.Capability,
    registration: *Registration,
    id: mcp_call.RequestId,
    request_id: []const u8,
    operation: wire.Operation,
    /// True when the worker loop already holds the prompt lock, as a question does.
    prompt_held: bool,
) capability_mod.Authorization {
    const io = io_mod.getIo();
    if (!prompt_held) registration.prompt.lockUncancelable(io);
    defer if (!prompt_held) registration.prompt.unlock(io);
    bridge.mutex.lockUncancelable(io);
    const waiting = mcp_call.stageOf(&bridge_state, id) == .authorizing;
    bridge.mutex.unlock(io);
    if (!waiting) return .{ .deny = "The request left before its permission check." };
    const checked = switch (operation) {
        .call => |value| capability.authorize(arena, request_id, value.tool, value.arguments_json),
        .edit => |value| capability.authorizeFile(arena, request_id, .{ .edit = value }),
        .write => |value| capability.authorizeFile(arena, request_id, .{ .write = value }),
        .skill_list => capability.authorizeBashTool(arena, request_id, .skill_list),
        .skill_open => |value| capability.authorizeBashTool(arena, request_id, .{ .skill_open = value }),
        .agent_message => |value| capability.authorizeBashTool(arena, request_id, .{ .agent_message = value }),
        .agent_wait => capability.authorizeBashTool(arena, request_id, .agent_wait),
        .agent_status => |agent| capability.authorizeBashTool(arena, request_id, .{ .agent_status = agent }),
        .agent_stop => |agent| capability.authorizeBashTool(arena, request_id, .{ .agent_stop = agent }),
        .agent_close => |agent| capability.authorizeBashTool(arena, request_id, .{ .agent_close = agent }),
        .web_fetch => |value| capability.authorizeBashTool(arena, request_id, .{ .web_fetch = value }),
        .web_search => |value| capability.authorizeBashTool(arena, request_id, .{ .web_search = value }),
        .view => |value| capability.authorizeBashTool(arena, request_id, .{ .view = value }),
        .ask => |value| capability.authorizeBashTool(arena, request_id, .{ .ask = value }),
        .tty_start => |value| capability.authorizeBashTool(arena, request_id, .{ .tty_start = value }),
        .tty_send => |value| capability.authorizeBashTool(arena, request_id, .{ .tty_send = value }),
        .tty_stop => |value| capability.authorizeBashTool(arena, request_id, .{ .tty_stop = value }),
        .list, .search, .help, .hello, .info => unreachable, // no check for a lookup or a context request
    };
    return checked catch |err| .{ .deny = checkFailedText(arena, operation, err) };
}

/// Why the permission check of `operation` failed, for the calling command,
/// which prints it where the model reads it.
fn checkFailedText(arena: Allocator, operation: wire.Operation, err: anyerror) []const u8 {
    const fallback = "The permission check failed.";
    const shown = operation.shownSubject(arena) catch return fallback;
    return arena.print("The permission check for {f} failed: {s}", .{ text_utils.terminalSafe(shown), @errorName(err) }) catch fallback;
}

const KeptOutcome = struct {
    status: capability_mod.CallStatus,
    bytes: []const u8,
    /// Whether `bytes` is `bridge.request_allocator`'s, rather than a fixed message.
    owned: bool,
    /// The bounded notice for the reply header, in `bridge.request_allocator`'s memory.
    notice: ?[]const u8 = null,

    fn deinit(self: KeptOutcome) void {
        if (self.owned) bridge.request_allocator.free(self.bytes);
        if (self.notice) |notice| bridge.request_allocator.free(notice);
    }
};

/// The notice a call's outcome keeps: bounded and terminal-safe, in the
/// request's own memory. A notice is a diagnostic, so when that memory is out
/// it is dropped and the data still reaches the client.
fn keptNotice(work: Allocator, raw: []const u8) ?[]const u8 {
    const bounded = wire.boundedNotice(work, raw) catch return null;
    return bridge.request_allocator.dupe(u8, bounded) catch null;
}

/// Runs an admitted request's work in an arena of its own, and keeps one
/// copy of its outcome's bytes. The arena goes before the reply is written,
/// so a reply that waits for a slow client holds the result and nothing else
/// of the call (test "a reply that waits for its client holds one copy of
/// its result, and nothing else of the call").
fn runKeepingOutcome(
    capability: capability_mod.Capability,
    request_id: []const u8,
    operation: wire.Operation,
    allowed: @FieldType(capability_mod.Authorization, "allow"),
    cancel: *std.atomic.Value(bool),
) KeptOutcome {
    var work_state = std.heap.ArenaAllocator.init(bridge.request_allocator);
    defer work_state.deinit();
    const work = work_state.allocator();
    const outcome = runOperation(work, capability, request_id, operation, allowed, cancel) catch |err|
        capability_mod.CallOutcome{ .status = .failed, .bytes = fmt_rt.allocPrint(work, "The MCP call failed: {s}", .{@errorName(err)}) catch "The MCP call failed." };
    const bytes = bridge.request_allocator.dupe(u8, outcome.bytes) catch {
        debug_trace.logf("mcp-call", "request={s} dropped=result bytes={d} reason=no memory to keep it for the reply", .{ request_id, outcome.bytes.len });
        return .{ .status = .failed, .bytes = "fx could not keep the result: out of memory.", .owned = false };
    };
    const notice = if (outcome.notice) |raw| keptNotice(work, raw) else null;
    return .{ .status = outcome.status, .bytes = bytes, .owned = true, .notice = notice };
}

/// Runs an admitted request's work: its MCP call, its file change, or its lookup.
fn runOperation(
    arena: Allocator,
    capability: capability_mod.Capability,
    request_id: []const u8,
    operation: wire.Operation,
    allowed: @FieldType(capability_mod.Authorization, "allow"),
    cancel: *std.atomic.Value(bool),
) anyerror!capability_mod.CallOutcome {
    if (operation.lookup()) |question| return capability.lookup(arena, question, cancel);
    return switch (operation) {
        .call => |value| capability.call(arena, request_id, value.tool, value.arguments_json, allowed, cancel),
        // A file change's or a gated bash-tool operation's authority holds its call, so the tool and arguments are empty.
        .edit, .write, .skill_list, .skill_open, .agent_message, .agent_wait, .agent_status, .agent_stop, .agent_close, .web_fetch, .web_search, .view, .ask, .tty_start, .tty_send, .tty_stop => capability.call(arena, request_id, operation.subject(), "", allowed, cancel),
        .list, .search, .help, .hello, .info => unreachable, // answered by the lookup above, or before admission
    };
}

/// An agent whose permission check and call the test controls.
const FakeTool = struct {
    agent_id: u32 = 1,
    allow: bool = true,
    /// While set, the permission check answers that it needs a person whom
    /// no one can ask until a turn of the agent starts.
    needs_turn: std.atomic.Value(bool) = .init(false),
    /// Permission checks run, each on a capability opened for its request.
    checks: std.atomic.Value(u32) = .init(0),
    opens: std.atomic.Value(u32) = .init(0),
    /// The permission check ends in an error instead of a decision.
    fail: bool = false,
    /// While set, the permission check waits, as for a prompt.
    gate: std.atomic.Value(bool) = .init(false),
    /// When set, the check's wait ends at its cancel, as a review's does.
    cancel_stops_check: bool = false,
    /// The cancel of the check opened last, kept while `cancel_stops_check`.
    check_cancel: std.atomic.Value(?*std.atomic.Value(bool)) = .init(null),
    authorizing: std.atomic.Value(bool) = .init(false),
    /// File permission checks begun, and file changes run. The fake changes nothing.
    file_authorize_calls: std.atomic.Value(u32) = .init(0),
    file_calls: std.atomic.Value(u32) = .init(0),
    /// Bash-tool operation checks begun, each on a capability opened for it.
    bash_tool_authorize_calls: std.atomic.Value(u32) = .init(0),
    /// The registration offers no file handler, as a shell command's does.
    no_files: bool = false,
    /// The `file_calls` count when the last bash-tool check began, to order requests on the prompt lock.
    calls_at_last_bash_check: std.atomic.Value(u32) = .init(0),
    calls: std.atomic.Value(u32) = .init(0),
    /// The notice each ordinary call's reply carries.
    notice: ?[]const u8 = null,
    /// When above zero, a call answers with this many bytes, after it asks
    /// its arena for `work_bytes` more, as a real call's copies do.
    result_bytes: usize = 0,
    work_bytes: usize = 0,
    /// While set, a call runs until it is cancelled, as a long MCP call does.
    long_call: std.atomic.Value(bool) = .init(false),
    /// While set, a cancelled call does not end yet, as one whose server
    /// answers its cancel late.
    linger: std.atomic.Value(bool) = .init(false),
    calling: std.atomic.Value(bool) = .init(false),
    /// While set, each call waits until it is cleared or the call is cancelled.
    hold: std.atomic.Value(bool) = .init(false),
    /// Calls running now, and the most that ran at once.
    running: std.atomic.Value(u32) = .init(0),
    most_running: std.atomic.Value(u32) = .init(0),
    /// Once set, the agent has ended, and every open fails.
    ended: std.atomic.Value(bool) = .init(false),
    /// What the last open was given as the user's requests, kept by the
    /// test's thread only after the request ends.
    last_intent: [64]u8 = undefined,
    last_intent_len: std.atomic.Value(usize) = .init(0),

    fn agentCapability(self: *FakeTool) capability_mod.AgentCapability {
        return .{ .context = @ptrCast(self), .id = self.agent_id, .open_fn = open };
    }

    fn open(raw: *anyopaque, arena: Allocator, opening: capability_mod.Opening) anyerror!capability_mod.Capability {
        _ = arena;
        const self: *FakeTool = @ptrCast(@alignCast(raw));
        _ = self.opens.fetchAdd(1, .acq_rel);
        if (self.ended.load(.acquire)) return error.AgentEnded;
        if (self.cancel_stops_check) self.check_cancel.store(opening.cancel, .release);
        const intent = opening.root_user_intent_context[0..@min(opening.root_user_intent_context.len, self.last_intent.len)];
        @memcpy(self.last_intent[0..intent.len], intent);
        self.last_intent_len.store(intent.len, .release);
        return .{ .context = raw, .authorize_fn = authorize, .authorize_file_fn = if (self.no_files) null else authorizeFile, .authorize_bash_tool_fn = if (self.no_files) null else authorizeBashTool, .call_fn = run, .lookup_fn = lookup };
    }

    fn authorizeBashTool(raw: *anyopaque, arena: Allocator, request_id: []const u8, operation: capability_mod.BashToolRequest) anyerror!capability_mod.Authorization {
        _ = .{ arena, request_id, operation };
        const self: *FakeTool = @ptrCast(@alignCast(raw));
        const io = io_mod.getIo();
        self.authorizing.store(true, .release);
        _ = self.bash_tool_authorize_calls.fetchAdd(1, .acq_rel);
        self.calls_at_last_bash_check.store(self.file_calls.load(.acquire), .release);
        // The check holds until the test opens the gate (`releaseGate` wakes it).
        bridge.mutex.lockUncancelable(io);
        bridge.changed.broadcast(io);
        while (self.gate.load(.acquire)) bridge.changed.waitUncancelable(io, &bridge.mutex);
        bridge.mutex.unlock(io);
        if (self.fail) return error.PermissionCheckFailed;
        return if (self.allow) .{ .allow = .{ .prepared = @ptrCast(self) } } else .{ .deny = "Denied by the test." };
    }

    fn authorizeFile(raw: *anyopaque, arena: Allocator, request_id: []const u8, file: capability_mod.FileRequest) anyerror!capability_mod.Authorization {
        _ = .{ arena, request_id, file };
        const self: *FakeTool = @ptrCast(@alignCast(raw));
        self.authorizing.store(true, .release);
        {
            const io = io_mod.getIo();
            bridge.mutex.lockUncancelable(io);
            defer bridge.mutex.unlock(io);
            _ = self.file_authorize_calls.fetchAdd(1, .acq_rel);
            // Tells a test that waits for file checks that one began.
            bridge.changed.broadcast(io);
            // `releaseGate` and the check's cancel (`agentEnded`) each wake this wait.
            while (self.gate.load(.acquire)) {
                if (self.check_cancel.load(.acquire)) |cancel| if (cancel.load(.acquire)) return error.Cancelled;
                bridge.changed.waitTimeout(io, &bridge.mutex, .{ .duration = .{ .raw = .fromMilliseconds(wake_safety_poll_ms), .clock = .awake } }) catch |err| switch (err) {
                    error.Timeout => {},
                    error.Canceled => return err,
                };
            }
        }
        if (self.fail) return error.PermissionCheckFailed;
        return if (self.allow) .{ .allow = .{ .prepared = @ptrCast(self) } } else .{ .deny = "Denied by the test." };
    }

    fn lookup(raw: *anyopaque, arena: Allocator, question: capability_mod.Lookup, cancel: *std.atomic.Value(bool)) anyerror!capability_mod.CallOutcome {
        _ = .{ raw, cancel };
        return switch (question) {
            .list, .search, .help => |text| .{ .status = .ok, .bytes = try fmt_rt.allocPrint(arena, "{s} {s}\n", .{ @tagName(question), text }) },
        };
    }

    fn authorize(raw: *anyopaque, arena: Allocator, request_id: []const u8, tool: []const u8, arguments_json: []const u8) anyerror!capability_mod.Authorization {
        _ = .{ arena, request_id, tool, arguments_json };
        const self: *FakeTool = @ptrCast(@alignCast(raw));
        self.authorizing.store(true, .release);
        while (self.gate.load(.acquire)) {
            if (self.check_cancel.load(.acquire)) |cancel| if (cancel.load(.acquire)) return error.Cancelled;
            io_mod.sleep(5 * std.time.ns_per_ms);
        }
        _ = self.checks.fetchAdd(1, .acq_rel);
        if (self.fail) return error.PermissionCheckFailed;
        if (self.needs_turn.load(.acquire)) return .needs_turn;
        return if (self.allow) .{ .allow = .{} } else .{ .deny = "Denied by the test." };
    }

    fn run(raw: *anyopaque, arena: Allocator, request_id: []const u8, tool: []const u8, arguments_json: []const u8, allowed: @FieldType(capability_mod.Authorization, "allow"), cancel: *std.atomic.Value(bool)) anyerror!capability_mod.CallOutcome {
        _ = request_id;
        const self: *FakeTool = @ptrCast(@alignCast(raw));
        if (allowed.prepared != null) {
            _ = self.file_calls.fetchAdd(1, .acq_rel);
            return .{ .status = .ok, .bytes = try arena.print("file {s}\n", .{tool}) };
        }
        _ = self.calls.fetchAdd(1, .acq_rel);
        self.calling.store(true, .release);
        _ = self.most_running.fetchMax(self.running.fetchAdd(1, .acq_rel) + 1, .acq_rel);
        defer _ = self.running.fetchSub(1, .acq_rel);
        {
            const io = io_mod.getIo();
            bridge.mutex.lockUncancelable(io);
            defer bridge.mutex.unlock(io);
            // Tells a test that waits for calls that one started.
            bridge.changed.broadcast(io);
            // `releaseHold` and a cancel each wake this wait (`applyLocked`).
            while (self.hold.load(.acquire) and !cancel.load(.acquire)) {
                bridge.changed.waitTimeout(io, &bridge.mutex, .{ .duration = .{ .raw = .fromMilliseconds(wake_safety_poll_ms), .clock = .awake } }) catch |err| switch (err) {
                    error.Timeout => {},
                    error.Canceled => return err,
                };
            }
        }
        if (self.long_call.load(.acquire)) {
            const io = io_mod.getIo();
            bridge.mutex.lockUncancelable(io);
            defer bridge.mutex.unlock(io);
            // A cancel sets the flag under the bridge mutex and wakes this wait (`applyLocked`).
            while (!cancel.load(.acquire)) {
                bridge.changed.waitTimeout(io, &bridge.mutex, .{ .duration = .{ .raw = .fromMilliseconds(wake_safety_poll_ms), .clock = .awake } }) catch |err| switch (err) {
                    error.Timeout => {},
                    error.Canceled => return err,
                };
            }
        }
        if (cancel.load(.acquire)) {
            const io = io_mod.getIo();
            bridge.mutex.lockUncancelable(io);
            defer bridge.mutex.unlock(io);
            // `releaseLinger` wakes this wait.
            while (self.linger.load(.acquire)) bridge.changed.waitUncancelable(io, &bridge.mutex);
            return .{ .status = .failed, .bytes = "Cancelled by the test." };
        }
        if (self.result_bytes > 0) {
            @memset(try arena.alloc(u8, self.work_bytes), 'w');
            const result = try arena.alloc(u8, self.result_bytes);
            @memset(result, 'r');
            return .{ .status = .ok, .bytes = result };
        }
        return .{ .status = .ok, .bytes = try fmt_rt.allocPrint(arena, "{s} {s}\n", .{ tool, arguments_json }), .notice = self.notice };
    }
};

fn waitFor(flag: *const std.atomic.Value(bool)) !void {
    var waited: u32 = 0;
    while (!flag.load(.acquire)) : (waited += 1) {
        if (waited > 1000) return error.TestTimedOut;
        io_mod.sleep(5 * std.time.ns_per_ms);
    }
}

const client = @import("client.zig");

/// Ends the command and its shell call's following, then settles the bridge.
fn endCommandAndUnfollow(registration: *Registration) void {
    commandEnded(commandId(registration));
    unfollow(registration);
    settle() catch |err| std.debug.panic("the bridge did not settle after a command's end: {t}", .{err});
}

/// The end of a test's command: waits, for at most 5 s, until the bridge
/// settles and collects the task that stopped it, as `leaveStopForExit`
/// does, so the next test starts with nothing of this one left. It is no
/// owner's end, since the test can end another command after it.
fn settle() !void {
    if (!collectStop(io_mod.awakeMilliTimestamp() + 5_000, .test_wait)) return error.TestTimedOut;
}

test "a shell call's command reaches its MCP tool, and a forged token reaches nothing" {
    if (!supported) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tool: FakeTool = .{};
    const registration = try register(tool.agentCapability(), null, "", .{});
    defer endCommandAndUnfollow(registration);
    const variables = registration.environment();
    try std.testing.expectEqualStrings(wire.socket_env, variables[0].name);
    const socket_path = variables[0].value;
    const token = wire.parseToken(variables[1].value).?;

    const reply = try client.call(arena, std.testing.io, socket_path, token, .{ .call = .{ .tool = "mcp_linear_list_issues", .arguments_json = "{\"team\":\"ENG\"}" } });
    try std.testing.expectEqual(wire.Status.ok, reply.header.status);
    try std.testing.expectEqualStrings("mcp_linear_list_issues {\"team\":\"ENG\"}\n", reply.bytes);

    const forged = try client.call(arena, std.testing.io, socket_path, @splat(7), .{ .call = .{ .tool = "mcp_linear_list_issues", .arguments_json = "{}" } });
    try std.testing.expectEqual(wire.Status.refused, forged.header.status);
    try std.testing.expectEqual(wire.Reason.unauthorized, forged.header.reason.?);
    try std.testing.expectEqual(@as(u32, 1), tool.calls.load(.acquire));
}

/// The bytes an allocator holds now, counted from every thread that uses it.
const HeldBytes = struct {
    child: Allocator,
    held: std.atomic.Value(usize) = .init(0),

    fn allocator(self: *HeldBytes) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn grew(self: *HeldBytes, from: usize, to: usize) void {
        if (to >= from) _ = self.held.fetchAdd(to - from, .acq_rel) else _ = self.held.fetchSub(from - to, .acq_rel);
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *HeldBytes = @ptrCast(@alignCast(context));
        const memory = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.grew(0, len);
        return memory;
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *HeldBytes = @ptrCast(@alignCast(context));
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.grew(memory.len, new_len);
        return true;
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *HeldBytes = @ptrCast(@alignCast(context));
        const moved = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.grew(memory.len, new_len);
        return moved;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *HeldBytes = @ptrCast(@alignCast(context));
        self.child.rawFree(memory, alignment, ret_addr);
        self.grew(memory.len, 0);
    }
};

test "a reply that waits for its client holds one copy of its result, and nothing else of the call" {
    if (!supported) return error.SkipZigTest;
    const result_bytes = 1024 * 1024;
    var counted: HeldBytes = .{ .child = std.heap.c_allocator };
    bridge.request_allocator = counted.allocator();
    defer bridge.request_allocator = gpa;
    var tool: FakeTool = .{ .result_bytes = result_bytes, .work_bytes = 8 * result_bytes };
    const registration = try register(tool.agentCapability(), null, "", .{});
    defer endCommandAndUnfollow(registration);
    const variables = registration.environment();
    const token = wire.parseToken(variables[1].value).?;

    const io = std.testing.io;
    const address = try std.Io.net.UnixAddress.init(variables[0].value);
    const stream = try address.connect(io);
    defer stream.close(io);
    var write_buffer: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    try wire.writeRequest(&writer.interface, token, .{ .call = .{ .tool = "mcp_s_t", .arguments_json = "{}" } });
    try writer.interface.flush();
    // The client reads the header and then stops: the reply now waits on it.
    var read_buffer: [wire.max_header_bytes]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    const header_line = (try reader.interface.takeDelimiter('\n')).?;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const header = try wire.parseHeader(arena_state.allocator(), header_line);
    try std.testing.expectEqual(wire.Status.ok, header.status);
    const held = counted.held.load(.acquire);
    // The reply's one copy, and the request's own few bytes.
    const request_bytes = 64 * 1024;
    if (held > result_bytes + request_bytes) {
        std.debug.print("a waiting reply holds {d} bytes, over {d}\n", .{ held, result_bytes + request_bytes });
        return error.TestHeldTooMuch;
    }
    const bytes = try reader.interface.readAllocAll(arena_state.allocator(), @intCast(header.bytes));
    try std.testing.expectEqual(@as(usize, result_bytes), bytes.len);
    try std.testing.expect(std.mem.allEqual(u8, bytes, 'r'));
}

test "a denied call does not run" {
    if (!supported) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tool: FakeTool = .{ .allow = false };
    const registration = try register(tool.agentCapability(), null, "", .{});
    defer endCommandAndUnfollow(registration);
    const variables = registration.environment();
    const reply = try client.call(arena, std.testing.io, variables[0].value, wire.parseToken(variables[1].value).?, .{ .call = .{ .tool = "mcp_s_t", .arguments_json = "{}" } });
    try std.testing.expectEqual(wire.Status.denied, reply.header.status);
    try std.testing.expectEqualStrings("Denied by the test.", reply.bytes);
    try std.testing.expectEqual(@as(u32, 0), tool.calls.load(.acquire));
}

test "a failed permission check names the tool as visible escapes, not raw bytes" {
    if (!supported) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tool: FakeTool = .{ .fail = true };
    const registration = try register(tool.agentCapability(), null, "", .{});
    defer endCommandAndUnfollow(registration);
    const variables = registration.environment();
    // The name is a word from a command line, so it can hold any byte.
    const reply = try client.call(arena, std.testing.io, variables[0].value, wire.parseToken(variables[1].value).?, .{ .call = .{ .tool = "mcp_s_\x1b]0;x\x07\x00t", .arguments_json = "{}" } });
    try std.testing.expectEqual(wire.Status.denied, reply.header.status);
    try std.testing.expectEqualStrings("The permission check for mcp_s_\\x1b]0;x\\x07\\x00t failed: PermissionCheckFailed", reply.bytes);
    try std.testing.expectEqual(@as(u32, 0), tool.calls.load(.acquire));
}

test "a failed permission check names a web page without its credentials or signed query values" {
    if (!supported) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tool: FakeTool = .{ .fail = true };
    const registration = try register(tool.agentCapability(), null, "", .{});
    defer endCommandAndUnfollow(registration);
    const variables = registration.environment();
    const token = wire.parseToken(variables[1].value).?;
    // A program can read the URL from a variable the model never saw, and its
    // output goes back to the model and into the saved session.
    const url = "https://user:SECRET_PASS@example.com/p?X-Amz-Signature=SECRET_SIG&token=SECRET_TOK";
    const reply = try client.call(arena, std.testing.io, variables[0].value, token, .{ .web_fetch = .{ .url = url } });
    try std.testing.expectEqual(wire.Status.denied, reply.header.status);
    try std.testing.expectEqualStrings("The permission check for https://[redacted]@example.com/p?X-Amz-Signature=[redacted]&token=[redacted] failed: PermissionCheckFailed", reply.bytes);
    for ([_][]const u8{ "SECRET_PASS", "SECRET_SIG", "SECRET_TOK" }) |secret| try std.testing.expect(std.mem.find(u8, reply.bytes, secret) == null);

    // Other subjects show as sent, with their control bytes as visible escapes.
    const named = [_]struct { operation: wire.Operation, text: []const u8 }{
        .{ .operation = .{ .write = .{ .path = "a\x1b]0;x\x07.txt", .content = "" } }, .text = "The permission check for a\\x1b]0;x\\x07.txt failed: PermissionCheckFailed" },
        .{ .operation = .{ .skill_open = .{ .name = "sk\x1b[2Jill" } }, .text = "The permission check for sk\\x1b[2Jill failed: PermissionCheckFailed" },
        .{ .operation = .{ .agent_stop = "ag\x07ent" }, .text = "The permission check for ag\\x07ent failed: PermissionCheckFailed" },
    };
    for (named) |case| {
        const named_reply = try client.call(arena, std.testing.io, variables[0].value, token, case.operation);
        try std.testing.expectEqual(wire.Status.denied, named_reply.header.status);
        try std.testing.expectEqualStrings(case.text, named_reply.bytes);
    }
    try std.testing.expectEqual(@as(u32, 0), tool.calls.load(.acquire));
}

test "a lookup answers without a permission check, and a forged token gets none" {
    if (!supported) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A permission check would wait forever, and would deny.
    var tool: FakeTool = .{ .allow = false };
    tool.gate.store(true, .release);
    defer tool.gate.store(false, .release);
    const registration = try register(tool.agentCapability(), null, "", .{});
    defer endCommandAndUnfollow(registration);
    const variables = registration.environment();
    const token = wire.parseToken(variables[1].value).?;
    for ([_]wire.Operation{ .{ .list = "linear" }, .{ .search = "open issues" }, .{ .help = "mcp_linear_list_issues" } }) |operation| {
        const reply = try client.call(arena, std.testing.io, variables[0].value, token, operation);
        try std.testing.expectEqual(wire.Status.ok, reply.header.status);
        try std.testing.expectEqualStrings(try arena.print("{s} {s}\n", .{ @tagName(operation), operation.subject() }), reply.bytes);
        const forged = try client.call(arena, std.testing.io, variables[0].value, @splat(7), operation);
        try std.testing.expectEqual(wire.Reason.unauthorized, forged.header.reason.?);
    }
    try std.testing.expect(!tool.authorizing.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), tool.calls.load(.acquire));
}

test "hello and info answer at once for the token's own command, with no check, and a forged token or an ended command gets none" {
    if (!supported) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A permission check would wait forever, and would deny.
    var tool: FakeTool = .{ .allow = false };
    tool.gate.store(true, .release);
    defer tool.gate.store(false, .release);
    const main_chat = try register(tool.agentCapability(), null, "", .{ .chat = "chat-a", .workspace_root = "/w/a", .fx_version = "9.9.9", .mcp_tools = true });
    defer endCommandAndUnfollow(main_chat);
    const subagent = try register(tool.agentCapability(), null, "", .{ .chat = "chat-b", .agent = "reviewer", .fx_version = "9.9.9" });
    var subagent_running = true;
    defer if (subagent_running) endCommandAndUnfollow(subagent);
    const socket_path = try arena.dupe(u8, main_chat.environment()[0].value);
    const main_token = wire.parseToken(main_chat.environment()[1].value).?;
    const sub_token = wire.parseToken(subagent.environment()[1].value).?;
    const limits = try arena.print(",\"limits\":{{\"request_bytes\":{d},\"calls_in_flight\":{d},\"entries\":{d}}}", .{ wire.max_request_bytes, mcp_call.default_capacity, mcp_call.max_entries });

    // Each command hears about its own chat and agent, and only a session with MCP tools lists them.
    const info = try client.call(arena, std.testing.io, socket_path, main_token, .info);
    try std.testing.expectEqual(wire.Status.ok, info.header.status);
    try std.testing.expectEqualStrings(try std.mem.concat(arena, u8, &.{ "{\"protocol\":1,\"fx_version\":\"9.9.9\",\"ops\":[\"hello\",\"info\",\"call\",\"list\",\"search\",\"help\"]", limits, ",\"session_id\":\"chat-a\",\"agent\":null,\"workspace_root\":\"/w/a\"}" }), info.bytes);
    const sub_info = try client.call(arena, std.testing.io, socket_path, sub_token, .info);
    try std.testing.expectEqualStrings(try std.mem.concat(arena, u8, &.{ "{\"protocol\":1,\"fx_version\":\"9.9.9\",\"ops\":[\"hello\",\"info\"]", limits, ",\"session_id\":\"chat-b\",\"agent\":\"reviewer\",\"workspace_root\":null}" }), sub_info.bytes);
    const hello = try client.call(arena, std.testing.io, socket_path, sub_token, .hello);
    try std.testing.expectEqualStrings(try std.mem.concat(arena, u8, &.{ "{\"protocol\":1,\"fx_version\":\"9.9.9\",\"ops\":[\"hello\",\"info\"]", limits, "}" }), hello.bytes);

    const forged = try client.call(arena, std.testing.io, socket_path, @splat(7), .info);
    try std.testing.expectEqual(wire.Status.refused, forged.header.status);
    try std.testing.expectEqual(wire.Reason.unauthorized, forged.header.reason.?);
    try std.testing.expect(!tool.authorizing.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), tool.calls.load(.acquire));

    // A command's end takes its token's answers with it.
    endCommandAndUnfollow(subagent);
    subagent_running = false;
    const ended = try client.call(arena, std.testing.io, socket_path, sub_token, .info);
    try std.testing.expectEqual(wire.Status.refused, ended.header.status);
    try std.testing.expectEqual(wire.Reason.unauthorized, ended.header.reason.?);
}

/// The session the core keeps for `registration`'s command.
fn sessionOf(registration: *const Registration) !mcp_call.SessionId {
    const io = std.testing.io;
    bridge.mutex.lockUncancelable(io);
    defer bridge.mutex.unlock(io);
    const view = mcp_call.abstract(&bridge_state);
    for (view.owners()) |owner| {
        if (owner.id == registration.owner) return owner.session;
    }
    return error.TestUnexpectedResult;
}

test "two chats in one process get two sessions, and a chat keeps its own" {
    if (!supported) return error.SkipZigTest;
    var tool: FakeTool = .{};
    const first = try register(tool.agentCapability(), null, "", .{ .chat = "chat-a" });
    defer endCommandAndUnfollow(first);
    const second = try register(tool.agentCapability(), null, "", .{ .chat = "chat-b" });
    defer endCommandAndUnfollow(second);
    const again = try register(tool.agentCapability(), null, "", .{ .chat = "chat-a" });
    defer endCommandAndUnfollow(again);
    try std.testing.expectEqual(try sessionOf(first), try sessionOf(again));
    try std.testing.expect(try sessionOf(first) != try sessionOf(second));
}

test "a bridge that stopped numbers the chats from 1 again" {
    if (!supported) return error.SkipZigTest;
    var tool: FakeTool = .{};
    // A failed check must still end both commands, or the bridge stays open
    // and the test never returns.
    const first = try register(tool.agentCapability(), null, "", .{ .chat = "chat-a" });
    var first_running = true;
    defer if (first_running) endCommandAndUnfollow(first);
    const second = try register(tool.agentCapability(), null, "", .{ .chat = "chat-b" });
    var second_running = true;
    defer if (second_running) endCommandAndUnfollow(second);
    try std.testing.expectEqual(@as(u32, 2), @backingInt(try sessionOf(second)));
    endCommandAndUnfollow(first);
    first_running = false;
    // The last command's end stops the bridge, which forgets its chats.
    endCommandAndUnfollow(second);
    second_running = false;
    const later = try register(tool.agentCapability(), null, "", .{ .chat = "chat-b" });
    defer endCommandAndUnfollow(later);
    try std.testing.expectEqual(@as(u32, 1), @backingInt(try sessionOf(later)));
}

test "a call after its command ended says why" {
    if (!supported) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tool: FakeTool = .{};
    const first = try register(tool.agentCapability(), null, "", .{});
    const second = try register(tool.agentCapability(), null, "", .{});
    defer endCommandAndUnfollow(second);
    const socket_path = try arena.dupe(u8, first.environment()[0].value);
    const token = wire.parseToken(first.environment()[1].value).?;
    endCommandAndUnfollow(first);
    const reply = try client.call(arena, std.testing.io, socket_path, token, .{ .call = .{ .tool = "mcp_s_t", .arguments_json = "{}" } });
    try std.testing.expectEqual(wire.Status.refused, reply.header.status);
    try std.testing.expectEqual(wire.Reason.unauthorized, reply.header.reason.?);
    try std.testing.expect(std.mem.find(u8, reply.bytes, "has ended") != null);
    try std.testing.expect(std.mem.find(u8, reply.bytes, "each check as its own shell call") == null);
}

test "refusals explain why the call did not run without short-checks advice" {
    const refusals = [_]mcp_call.Refusal{ .closed, .unauthorized };
    for (refusals) |refusal| {
        const text = refusalText(refusal);
        try std.testing.expect(std.mem.find(u8, text, "each check as its own shell call") == null);
    }
    try std.testing.expectEqualStrings("The fx session that started this command has ended.", refusalText(.closed));
    try std.testing.expectEqualStrings("This command was not started by fx's shell tool, or it has ended.", refusalText(.unauthorized));
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqualStrings(
        "This call needs a person's approval, and the agent that ran this command had no turn in 2 minutes to ask. Nothing ran; run it again while the agent works on a prompt.",
        noTurnText(arena_state.allocator(), mcp_call.turn_wait_ms),
    );
}

test "a command that leaves while its call waits for permission runs nothing" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var tool: FakeTool = .{};
    tool.gate.store(true, .release);
    const registration = try register(tool.agentCapability(), null, "", .{});
    const variables = registration.environment();
    const address = try std.Io.net.UnixAddress.init(variables[0].value);
    const stream = try address.connect(io);
    var buffer: [512]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    try wire.writeRequest(&writer.interface, wire.parseToken(variables[1].value).?, .{ .call = .{ .tool = "mcp_s_t", .arguments_json = "{}" } });
    try writer.interface.flush();
    try waitFor(&tool.authorizing);
    stream.close(io);
    // The watcher notices within its poll interval; the prompt stays.
    io_mod.sleep(4 * poll_ms * std.time.ns_per_ms);
    tool.gate.store(false, .release);
    endCommandAndUnfollow(registration);
    try std.testing.expectEqual(@as(u32, 0), tool.calls.load(.acquire));
}

test "two bridged asks queue on the prompt lock, and the second is checked only after the first request ends" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var tool: FakeTool = .{};
    tool.gate.store(true, .release);
    const registration = try register(tool.agentCapability(), null, "", .{});
    errdefer {
        releaseGate(&tool);
        endCommandAndUnfollow(registration);
    }
    const variables = registration.environment();
    const address = try std.Io.net.UnixAddress.init(variables[0].value);
    const token = wire.parseToken(variables[1].value).?;
    const options = [_][]const u8{ "A", "B" };

    // The first ask's check holds on the gate while its request holds the prompt lock.
    const first = try address.connect(io);
    defer first.close(io);
    var first_buffer: [512]u8 = undefined;
    var first_writer = first.writer(io, &first_buffer);
    try wire.writeRequest(&first_writer.interface, token, .{ .ask = .{ .question = "First?", .options = &options } });
    try first_writer.interface.flush();
    try waitForAtLeast(&tool.bash_tool_authorize_calls, 1);

    // The second ask waits for that lock while it is still authorizing, so its check cannot start before the first ends.
    const second = try address.connect(io);
    defer second.close(io);
    var second_buffer: [512]u8 = undefined;
    var second_writer = second.writer(io, &second_buffer);
    try wire.writeRequest(&second_writer.interface, token, .{ .ask = .{ .question = "Second?", .options = &options } });
    try second_writer.interface.flush();
    try waitOnBridge(@as(usize, 2), struct {
        fn done(want: usize) bool {
            return entriesInLocked(.authorizing) == want;
        }
    }.done);

    releaseGate(&tool);
    try waitOnBridge(&registration.in_use, struct {
        fn done(in_use: *u32) bool {
            return in_use.* == 0;
        }
    }.done);
    endCommandAndUnfollow(registration);
    try std.testing.expectEqual(@as(u32, 2), tool.bash_tool_authorize_calls.load(.acquire));
    // The second check began after the first call had run: the lock was held across it.
    try std.testing.expectEqual(@as(u32, 1), tool.calls_at_last_bash_check.load(.acquire));
    try std.testing.expectEqual(@as(u32, 2), tool.file_calls.load(.acquire));
}

test "an edit and a write go through their permission check, then their call" {
    if (!supported) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tool: FakeTool = .{};
    const registration = try register(tool.agentCapability(), null, "", .{});
    const variables = registration.environment();
    const socket_path = variables[0].value;
    const token = wire.parseToken(variables[1].value).?;
    const blocks = [_]edit_blocks.Edit{
        .{ .search = "a\n", .replace = "b\n" },
        .{ .search = "c\n", .replace = "" },
    };

    const edit = try client.call(arena, std.testing.io, socket_path, token, .{ .edit = .{ .path = "notes.txt", .blocks = &blocks } });
    try std.testing.expectEqual(wire.Status.ok, edit.header.status);
    try std.testing.expectEqualStrings("file notes.txt\n", edit.bytes);

    const write = try client.call(arena, std.testing.io, socket_path, token, .{ .write = .{ .path = "new.txt", .content = "" } });
    try std.testing.expectEqual(wire.Status.ok, write.header.status);
    try std.testing.expectEqualStrings("file new.txt\n", write.bytes);

    try std.testing.expectEqual(@as(u32, 2), tool.file_authorize_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 2), tool.file_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), tool.calls.load(.acquire));
    endCommandAndUnfollow(registration);
}

test "a file change on a registration with no file handler is refused as fx tool's, and no check runs" {
    if (!supported) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tool: FakeTool = .{ .no_files = true };
    const registration = try register(tool.agentCapability(), null, "", .{});
    const variables = registration.environment();
    const socket_path = variables[0].value;
    const token = wire.parseToken(variables[1].value).?;
    const blocks = [_]edit_blocks.Edit{.{ .search = "a\n", .replace = "b\n" }};

    const edit = try client.call(arena, std.testing.io, socket_path, token, .{ .edit = .{ .path = "notes.txt", .blocks = &blocks } });
    try std.testing.expectEqual(wire.Status.refused, edit.header.status);
    try std.testing.expectEqual(wire.Reason.file_tool_unavailable, edit.header.reason.?);
    const write = try client.call(arena, std.testing.io, socket_path, token, .{ .write = .{ .path = "new.txt", .content = "x" } });
    try std.testing.expectEqual(wire.Reason.file_tool_unavailable, write.header.reason.?);

    try std.testing.expectEqual(@as(u32, 0), tool.file_authorize_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), tool.file_calls.load(.acquire));
    endCommandAndUnfollow(registration);
}

test "an edit whose client leaves while its permission check waits applies nothing" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var tool: FakeTool = .{};
    tool.gate.store(true, .release);
    const registration = try register(tool.agentCapability(), null, "", .{});
    const variables = registration.environment();
    const address = try std.Io.net.UnixAddress.init(variables[0].value);
    const blocks = [_]edit_blocks.Edit{.{ .search = "a\n", .replace = "b\n" }};
    const stream = try address.connect(io);
    var buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    try wire.writeRequest(&writer.interface, wire.parseToken(variables[1].value).?, .{ .edit = .{ .path = "notes.txt", .blocks = &blocks } });
    try writer.interface.flush();
    try waitForAtLeast(&tool.file_authorize_calls, 1);

    // The check waits on the gate, as for a prompt. The client leaves, and the
    // request leaves its permission check, so the change must never run.
    stream.close(io);
    try waitOnBridge(@as(usize, 0), struct {
        fn done(want: usize) bool {
            return entriesInLocked(.authorizing) == want;
        }
    }.done);
    releaseGate(&tool);
    try waitOnBridge(&registration.in_use, struct {
        fn done(in_use: *u32) bool {
            return in_use.* == 0;
        }
    }.done);
    endCommandAndUnfollow(registration);

    try std.testing.expectEqual(@as(u32, 0), tool.file_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), tool.calls.load(.acquire));
}

test "a reply notice is one terminal-safe line, and its header stays under the limit" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var raw: std.Io.Writer.Allocating = .init(arena);
    try raw.writer.writeAll("\x1b[31m\nnote ");
    try raw.writer.splatByteAll('"', 5000);
    const bounded = try wire.boundedNotice(arena, raw.written());
    var out: std.Io.Writer.Allocating = .init(arena);
    try wire.writeHeader(&out.writer, .{ .status = .ok, .bytes = 4, .notice = bounded });
    const written = out.written();
    try std.testing.expect(written.len < wire.max_header_bytes);
    const header = try wire.parseHeader(arena, written[0 .. written.len - 1]);
    const notice = header.notice orelse return error.TestUnexpectedResult;
    try std.testing.expect(notice.len <= wire.max_notice_bytes);
    try std.testing.expect(std.mem.findScalar(u8, notice, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, notice, '\n') == null);
}

test "a handler's notice reaches the reply header, and its data follows" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tool: FakeTool = .{ .notice = "fx could not read one line of the page." };
    const registration = try register(tool.agentCapability(), null, "", .{});
    defer endCommandAndUnfollow(registration);
    const variables = registration.environment();
    const address = try std.Io.net.UnixAddress.init(variables[0].value);
    const token = wire.parseToken(variables[1].value).?;

    const stream = try address.connect(io);
    defer stream.close(io);
    var write_buffer: [512]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    try wire.writeRequest(&writer.interface, token, .{ .call = .{ .tool = "mcp_s_notice", .arguments_json = "{}" } });
    try writer.interface.flush();
    var read_buffer: [wire.max_header_bytes]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    const line = (try reader.interface.takeDelimiter('\n')) orelse return error.TestUnexpectedResult;
    const header = try wire.parseHeader(arena, line);
    try std.testing.expectEqual(wire.Status.ok, header.status);
    try std.testing.expectEqualStrings("fx could not read one line of the page.", header.notice orelse return error.TestUnexpectedResult);
    const bytes = try reader.interface.readAllocAll(arena, @intCast(header.bytes));
    try std.testing.expectEqualStrings("mcp_s_notice {}\n", bytes);
}

test "a request that leaves while it waits for the prompt lock opens no prompt" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var tool: FakeTool = .{};
    tool.gate.store(true, .release);
    const registration = try register(tool.agentCapability(), null, "", .{});
    const variables = registration.environment();
    const address = try std.Io.net.UnixAddress.init(variables[0].value);
    const token = wire.parseToken(variables[1].value).?;

    // Client A's call takes the prompt lock, and its permission check waits on the gate.
    const first = try address.connect(io);
    defer first.close(io);
    var first_buffer: [512]u8 = undefined;
    var first_writer = first.writer(io, &first_buffer);
    try wire.writeRequest(&first_writer.interface, token, .{ .call = .{ .tool = "mcp_s_first", .arguments_json = "{}" } });
    try first_writer.interface.flush();
    try waitFor(&tool.authorizing);

    // Client B's call opens its check, then waits for the prompt lock.
    const second = try address.connect(io);
    var second_buffer: [512]u8 = undefined;
    var second_writer = second.writer(io, &second_buffer);
    try wire.writeRequest(&second_writer.interface, token, .{ .call = .{ .tool = "mcp_s_second", .arguments_json = "{}" } });
    try second_writer.interface.flush();
    try waitForAtLeast(&tool.opens, 2);

    // Client B leaves, so its request is withdrawn before A's check answers.
    second.close(io);
    try waitOnBridge(@as(usize, 1), struct {
        fn done(want: usize) bool {
            return entriesInLocked(.authorizing) == want;
        }
    }.done);
    tool.gate.store(false, .release);
    try waitOnBridge(&registration.in_use, struct {
        fn done(in_use: *u32) bool {
            return in_use.* == 0;
        }
    }.done);
    endCommandAndUnfollow(registration);

    // Only A's check ran, so no prompt opened for B, and only A's call ran.
    try std.testing.expectEqual(@as(u32, 1), tool.checks.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), tool.calls.load(.acquire));
}

test "the bridge removes its socket after the last command ends" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tool: FakeTool = .{};
    const first = try register(tool.agentCapability(), null, "", .{});
    const second = try register(tool.agentCapability(), null, "", .{});
    const id1 = commandId(first);
    const id2 = commandId(second);
    const socket_path = try arena_state.allocator().dupe(u8, first.environment()[0].value);
    try std.testing.expectEqualStrings(socket_path, second.environment()[0].value);
    unfollow(first);
    unfollow(second);
    try std.Io.Dir.cwd().access(io, socket_path, .{});
    commandEnded(id1);
    try std.Io.Dir.cwd().access(io, socket_path, .{});
    commandEnded(id2);
    // The bridge's own task removes it.
    try settle();
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, socket_path, .{}));
}

test "a command that ends after its owner collected the bridge's stop starts no stop, and the next command uses the open bridge" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tool: FakeTool = .{};
    // A command still runs at its owner's end, as one whose thread a bounded
    // join at exit missed.
    const late = try register(tool.agentCapability(), null, "", .{});
    const late_id = commandId(late);
    const socket_path = try arena_state.allocator().dupe(u8, late.environment()[0].value);
    unfollow(late);
    try std.testing.expect(leaveStopForExit(io_mod.awakeMilliTimestamp() + 5_000));
    // The exit's stop of every child ends it after the collect.
    commandEnded(late_id);
    try std.testing.expect(!closerLeftForTest());
    try std.Io.Dir.cwd().access(io, socket_path, .{});
    const next = try register(tool.agentCapability(), null, "", .{});
    try std.testing.expectEqualStrings(socket_path, next.environment()[0].value);
    endCommandAndUnfollow(next);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, socket_path, .{}));
}

/// Waits until a counter on the bridge has moved past zero, or fails after five
/// seconds. A timed wait on the bridge's condition, not a sleep.
fn waitForCount(io: std.Io, count: *const u32) !void {
    const deadline = io_mod.milliTimestamp() + 5_000;
    bridge.mutex.lockUncancelable(io);
    defer bridge.mutex.unlock(io);
    while (count.* == 0) {
        const remaining = deadline - io_mod.milliTimestamp();
        if (remaining <= 0) return error.TestTimedOut;
        bridge.changed.waitTimeout(io, &bridge.mutex, .{ .duration = .{ .raw = .fromMilliseconds(remaining), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => |e| return e,
        };
    }
}

test "the bridge ends its accept loop when it stops, not at the loop's safety poll" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var tool: FakeTool = .{};
    const registration = try register(tool.agentCapability(), null, "", .{});
    // The stop below must be the one that would sit out a full safety poll,
    // so wait until the accept loop has begun its wait.
    waitForCount(io, &bridge.accept_waits) catch |err| {
        endCommandAndUnfollow(registration);
        return err;
    };
    const started = io_mod.milliTimestamp();
    endCommandAndUnfollow(registration);
    // Without the wake byte this stop waits out wake_safety_poll_ms (1000 ms),
    // so the bound is half of it.
    try std.testing.expect(io_mod.milliTimestamp() - started < 500);
}

test "the bridge stops at once, and ends a silent client's connection with it" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var tool: FakeTool = .{};
    const registration = try register(tool.agentCapability(), null, "", .{});
    const address = try std.Io.net.UnixAddress.init(registration.environment()[0].value);
    const stream = try address.connect(io);
    defer stream.close(io);
    // The stop must find the connection inside its request-line wait, so wait
    // until the connection has begun one.
    waitForCount(io, &bridge.request_polls) catch |err| {
        endCommandAndUnfollow(registration);
        return err;
    };
    const started = io_mod.milliTimestamp();
    endCommandAndUnfollow(registration);
    // Without the wake byte this stop waits for the request poll's safety timeout (wake_safety_poll_ms).
    try std.testing.expect(io_mod.milliTimestamp() - started < 500);
    try std.testing.expectEqual(@as(u32, 0), bridge.connections);
    try std.testing.expectEqual(@as(u32, 0), tool.calls.load(.acquire));
}

test "a client that stays connected after its lookup does not hold the bridge's stop" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tool: FakeTool = .{};
    const registration = try register(tool.agentCapability(), null, "", .{});
    var stopped = false;
    errdefer if (!stopped) endCommandAndUnfollow(registration);
    const variables = registration.environment();
    const address = try std.Io.net.UnixAddress.init(variables[0].value);
    const stream = try address.connect(io);
    defer stream.close(io);
    var write_buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    try wire.writeRequest(&writer.interface, wire.parseToken(variables[1].value).?, .{ .help = "mcp_linear_list_issues" });
    try writer.interface.flush();
    // Read the whole reply and keep the socket open: the request's watch must end
    // without the client leaving.
    var read_buffer: [wire.max_header_bytes]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    const line = (try reader.interface.takeDelimiter('\n')) orelse return error.TestUnexpectedResult;
    const header = try wire.parseHeader(arena, line);
    try std.testing.expectEqual(wire.Status.ok, header.status);
    _ = try reader.interface.readAllocAll(arena, @intCast(header.bytes));
    const started = io_mod.milliTimestamp();
    stopped = true;
    endCommandAndUnfollow(registration);
    // endCommandAndUnfollow waits for this request's watch to end, which needs the watch's
    // wake byte. Without it the watch would wait out wake_safety_poll_ms (1000 ms).
    try std.testing.expect(io_mod.milliTimestamp() - started < 500);
    try std.testing.expectEqual(@as(u32, 0), bridge.connections);
}

const PendingCall = struct {
    arena_state: std.heap.ArenaAllocator,
    socket_path: []const u8,
    token: mcp_call.Token,
    reply: ?client.Reply = null,
    err: ?anyerror = null,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *PendingCall) void {
        defer {
            self.done.store(true, .release);
            // Wakes a test that waits on the bridge for a call to end.
            const io = io_mod.getIo();
            bridge.mutex.lockUncancelable(io);
            bridge.changed.broadcast(io);
            bridge.mutex.unlock(io);
        }
        self.reply = client.call(self.arena_state.allocator(), io_mod.getIo(), self.socket_path, self.token, .{ .call = .{ .tool = "mcp_s_t", .arguments_json = "{}" } }) catch |err| {
            self.err = err;
            return;
        };
    }
};

fn waitForConnectionsZero(io: std.Io) !void {
    const deadline = io_mod.milliTimestamp() + 5_000;
    bridge.mutex.lockUncancelable(io);
    defer bridge.mutex.unlock(io);
    while (bridge.connections > 0) {
        const remaining = deadline - io_mod.milliTimestamp();
        if (remaining <= 0) return error.TestTimedOut;
        bridge.changed.waitTimeout(io, &bridge.mutex, .{ .duration = .{ .raw = .fromMilliseconds(remaining), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => |e| return e,
        };
    }
}

test "a command's call runs after its shell call returns, and only a shell call of its own agent follows it" {
    if (!supported) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tool: FakeTool = .{};
    const registration = try register(tool.agentCapability(), null, "", .{});
    const id = commandId(registration);
    errdefer commandEnded(id);
    const socket_path = try arena.dupe(u8, registration.environment()[0].value);
    const token = wire.parseToken(registration.environment()[1].value).?;
    unfollow(registration);

    // No shell call follows the command, and no turn runs: the call runs (B13).
    const reply = try client.call(arena, std.testing.io, socket_path, token, .{ .call = .{ .tool = "mcp_s_t", .arguments_json = "{}" } });
    try std.testing.expectEqual(wire.Status.ok, reply.header.status);
    try std.testing.expectEqualStrings("mcp_s_t {}\n", reply.bytes);
    try std.testing.expectEqual(@as(u32, 1), tool.calls.load(.acquire));

    try std.testing.expectEqual(@as(?*Registration, null), follow(id, tool.agent_id + 1, null));
    const followed = follow(id, tool.agent_id, null) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?*Registration, null), follow(id, tool.agent_id, null));
    unfollow(followed);
    commandEnded(id);
    try settle();
}

const Unfollower = struct {
    registration: *Registration,
    returned: std.atomic.Value(bool) = .init(false),

    fn run(self: *Unfollower) void {
        unfollow(self.registration);
        const io = io_mod.getIo();
        bridge.mutex.lockUncancelable(io);
        defer bridge.mutex.unlock(io);
        self.returned.store(true, .release);
        bridge.changed.broadcast(io);
    }
};

test "a shell call that follows a command returns at once while the command's call runs, and the call still replies" {
    if (!supported) return error.SkipZigTest;
    var tool: FakeTool = .{};
    tool.hold.store(true, .release);
    const registration = try register(tool.agentCapability(), null, "", .{});
    const id = commandId(registration);
    var calls: [1]PendingCall = undefined;
    var threads: [1]std.Thread = undefined;
    try startCalls(&calls, &threads, registration);
    try waitFor(&tool.calling);
    // The shell call yields, returns, or takes a steer while the call runs (B7).
    var unfollower: Unfollower = .{ .registration = registration };
    const returner = try std.Thread.spawn(.{}, Unfollower.run, .{&unfollower});
    const at_once = waitFor(&unfollower.returned);
    releaseHold(&tool);
    returner.join();
    for (threads) |thread| thread.join();
    defer for (&calls) |*pending| pending.arena_state.deinit();
    commandEnded(id);
    try settle();
    try at_once;
    try std.testing.expectEqual(@as(u32, 1), tool.calls.load(.acquire));
    try std.testing.expectEqual(wire.Status.ok, calls[0].reply.?.header.status);
}

fn requestStage(id: mcp_call.RequestId) ?mcp_call.Stage {
    return mcp_call.stageOf(&bridge_state, id);
}

/// The id of the one request the core holds.
fn onlyRequest() mcp_call.RequestId {
    const view = mcp_call.abstract(&bridge_state);
    std.debug.assert(view.entries().len == 1);
    return view.entries()[0].id;
}

test "a check that needs a person waits for a turn of its agent, and runs once that turn's check allows it" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var tool: FakeTool = .{};
    tool.needs_turn.store(true, .release);
    const registration = try register(tool.agentCapability(), null, "", .{});
    const id = commandId(registration);
    unfollow(registration);
    var calls: [1]PendingCall = undefined;
    var threads: [1]std.Thread = undefined;
    try startCalls(&calls, &threads, registration);
    try waitForCount(io, &bridge.turn_waits);
    {
        bridge.mutex.lockUncancelable(io);
        defer bridge.mutex.unlock(io);
        try std.testing.expectEqual(mcp_call.Stage.awaiting_turn, requestStage(onlyRequest()).?);
    }
    // Another agent's turn wakes nothing.
    turnStarted(tool.agent_id + 1);
    {
        bridge.mutex.lockUncancelable(io);
        defer bridge.mutex.unlock(io);
        try std.testing.expectEqual(mcp_call.Stage.awaiting_turn, requestStage(onlyRequest()).?);
    }
    turnEnded(tool.agent_id + 1);
    tool.needs_turn.store(false, .release);
    turnStarted(tool.agent_id);
    for (threads) |thread| thread.join();
    defer for (&calls) |*pending| pending.arena_state.deinit();
    turnEnded(tool.agent_id);
    commandEnded(id);
    try settle();
    try std.testing.expectEqual(wire.Status.ok, calls[0].reply.?.header.status);
    try std.testing.expectEqual(@as(u32, 1), tool.calls.load(.acquire));
    // The turn's check is a new one, on a capability opened for it.
    try std.testing.expectEqual(@as(u32, 2), tool.checks.load(.acquire));
    try std.testing.expectEqual(@as(u32, 2), tool.opens.load(.acquire));
}

test "a request whose wait for a turn runs out hears that it needed a person, in words an fx v0.0.18 client reads, and runs nothing" {
    if (!supported) return error.SkipZigTest;
    const prev_limit = test_turn_wait_ms.load(.acquire);
    test_turn_wait_ms.store(50, .release);
    defer test_turn_wait_ms.store(prev_limit, .release);
    var tool: FakeTool = .{};
    tool.needs_turn.store(true, .release);
    const registration = try register(tool.agentCapability(), null, "", .{});
    const id = commandId(registration);
    unfollow(registration);
    var calls: [1]PendingCall = undefined;
    var threads: [1]std.Thread = undefined;
    try startCalls(&calls, &threads, registration);
    for (threads) |thread| thread.join();
    defer for (&calls) |*pending| pending.arena_state.deinit();
    commandEnded(id);
    try settle();
    const reply = calls[0].reply.?;
    try std.testing.expectEqual(wire.Status.refused, reply.header.status);
    try std.testing.expectEqual(wire.Reason.unauthorized, reply.header.reason.?);
    var known = false;
    for (v0_0_18_reasons) |name| known = known or std.mem.eql(u8, name, @tagName(reply.header.reason.?));
    try std.testing.expect(known);
    try std.testing.expectEqualStrings("This call needs a person's approval, and the agent that ran this command had no turn in 50 ms to ask. Nothing ran; run it again while the agent works on a prompt.", reply.bytes);
    try std.testing.expectEqual(@as(u32, 0), tool.calls.load(.acquire));
}

fn noRequests(_: void) bool {
    return mcp_call.abstract(&bridge_state).entries().len == 0;
}

test "a request that waits for a turn runs nothing when its command ends or its client leaves" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var tool: FakeTool = .{};
    tool.needs_turn.store(true, .release);

    const ending = try register(tool.agentCapability(), null, "", .{});
    unfollow(ending);
    var calls: [1]PendingCall = undefined;
    var threads: [1]std.Thread = undefined;
    try startCalls(&calls, &threads, ending);
    try waitForCount(io, &bridge.turn_waits);
    // The bridge stops with the last command, so a second one keeps it open.
    var other: FakeTool = .{ .agent_id = 2 };
    const keeper = try register(other.agentCapability(), null, "", .{});
    defer endCommandAndUnfollow(keeper);
    commandEnded(commandId(ending));
    for (threads) |thread| thread.join();
    defer for (&calls) |*pending| pending.arena_state.deinit();
    try std.testing.expectEqual(wire.Status.refused, calls[0].reply.?.header.status);
    try std.testing.expectEqual(wire.Reason.closed, calls[0].reply.?.header.reason.?);
    try std.testing.expectEqualStrings("The command that ran this call ended while the call waited for a turn of its agent. Nothing ran.", calls[0].reply.?.bytes);

    const leaving = try register(tool.agentCapability(), null, "", .{});
    defer endCommandAndUnfollow(leaving);
    const variables = leaving.environment();
    const address = try std.Io.net.UnixAddress.init(variables[0].value);
    const stream = try address.connect(io);
    var buffer: [512]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    const before = bridge.turn_waits;
    try wire.writeRequest(&writer.interface, wire.parseToken(variables[1].value).?, .{ .call = .{ .tool = "mcp_s_t", .arguments_json = "{}" } });
    try writer.interface.flush();
    try waitOnBridge(before, struct {
        fn done(count: u32) bool {
            return bridge.turn_waits > count;
        }
    }.done);
    stream.close(io);
    try waitOnBridge({}, noRequests);
    const checks = tool.checks.load(.acquire);
    tool.needs_turn.store(false, .release);
    turnStarted(tool.agent_id);
    defer turnEnded(tool.agent_id);
    try std.testing.expectEqual(checks, tool.checks.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), tool.calls.load(.acquire));
}

test "an agent that ends before its commands lets their requests go, refuses later ones, and returns once none runs" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Two commands of one agent: one call waits for a turn, one runs.
    var waiting: FakeTool = .{ .agent_id = 7 };
    waiting.needs_turn.store(true, .release);
    var running: FakeTool = .{ .agent_id = 7 };
    running.long_call.store(true, .release);
    var other: FakeTool = .{ .agent_id = 8 };
    const keeper = try register(other.agentCapability(), null, "", .{});
    defer endCommandAndUnfollow(keeper);
    const first = try register(waiting.agentCapability(), null, "", .{});
    unfollow(first);
    const second = try register(running.agentCapability(), null, "", .{});
    unfollow(second);
    const first_id = commandId(first);
    const second_id = commandId(second);
    const socket_path = try arena.dupe(u8, first.environment()[0].value);
    const first_token = wire.parseToken(first.environment()[1].value).?;
    var calls: [2]PendingCall = undefined;
    var threads: [2]std.Thread = undefined;
    try startCalls(calls[0..1], threads[0..1], first);
    try startCalls(calls[1..2], threads[1..2], second);
    try waitForCount(io, &bridge.turn_waits);
    try waitFor(&running.calling);

    waiting.ended.store(true, .release);
    running.ended.store(true, .release);
    agentEnded(7);
    // It returns only after the running call ended, so the agent can go.
    try std.testing.expectEqual(@as(u32, 0), running.running.load(.acquire));
    for (threads) |thread| thread.join();
    defer for (&calls) |*pending| pending.arena_state.deinit();
    try std.testing.expectEqual(wire.Status.refused, calls[0].reply.?.header.status);
    try std.testing.expectEqual(wire.Reason.closed, calls[0].reply.?.header.reason.?);
    try std.testing.expectEqualStrings("The session or run that started this command ended while the call waited for a turn of its agent. Nothing ran.", calls[0].reply.?.bytes);
    // A running call that is let go owes no reply: its client hears that the
    // connection was lost, and that the call may have run.
    try std.testing.expect(calls[1].reply == null);
    try std.testing.expectEqual(@as(?anyerror, error.ConnectionLost), calls[1].err);

    // A later request of the ended agent's command is refused, and the
    // commands' own ends change nothing.
    const later = try client.call(arena, io, socket_path, first_token, .{ .call = .{ .tool = "mcp_s_t", .arguments_json = "{}" } });
    try std.testing.expectEqual(wire.Status.refused, later.header.status);
    try std.testing.expectEqual(wire.Reason.unauthorized, later.header.reason.?);
    commandEnded(first_id);
    commandEnded(second_id);
    try std.testing.expectEqual(@as(u32, 0), waiting.calls.load(.acquire));

    // Another agent's command still runs its calls.
    const kept = try client.call(arena, io, socket_path, wire.parseToken(keeper.environment()[1].value).?, .{ .call = .{ .tool = "mcp_s_t", .arguments_json = "{}" } });
    try std.testing.expectEqual(wire.Status.ok, kept.header.status);
}

/// Calls `commandEnded` on its own thread, so a test sees whether it waits.
const CommandEnder = struct {
    id: u64,
    returned: std.atomic.Value(bool) = .init(false),

    fn run(self: *CommandEnder) void {
        commandEnded(self.id);
        const io = io_mod.getIo();
        bridge.mutex.lockUncancelable(io);
        defer bridge.mutex.unlock(io);
        self.returned.store(true, .release);
        bridge.changed.broadcast(io);
    }

    fn hasReturned(self: *CommandEnder) bool {
        return self.returned.load(.acquire);
    }
};

fn unfollowerReturned(self: *Unfollower) bool {
    return self.returned.load(.acquire);
}

test "a command that ends while its request is in its check returns at once, and that request's end ends the registration and stops the bridge" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tool: FakeTool = .{};
    tool.gate.store(true, .release);
    const registration = try register(tool.agentCapability(), null, "", .{});
    const id = commandId(registration);
    const socket_path = try arena_state.allocator().dupe(u8, registration.environment()[0].value);
    var calls: [1]PendingCall = undefined;
    var threads: [1]std.Thread = undefined;
    try startCalls(&calls, &threads, registration);
    defer finishCalls(&calls, &threads);
    try waitFor(&tool.authorizing);
    // No shell call follows the command, as after its run returned. Its end,
    // such as a terminal's, comes while the request waits in its check.
    unfollow(registration);
    var ender: CommandEnder = .{ .id = id };
    const thread = try std.Thread.spawn(.{}, CommandEnder.run, .{&ender});
    const returned_at_once = waitOnBridge(&ender, CommandEnder.hasReturned);
    tool.gate.store(false, .release);
    thread.join();
    try returned_at_once;
    try settle();
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, socket_path, .{}));
    try std.testing.expectEqual(@as(u32, 0), tool.calls.load(.acquire));
}

test "a shell call that stops following its ended command waits for the command's cancelled call, whose row is in its group, and then ends the registration" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tool: FakeTool = .{};
    tool.long_call.store(true, .release);
    tool.linger.store(true, .release);
    const registration = try register(tool.agentCapability(), null, "", .{});
    const socket_path = try arena_state.allocator().dupe(u8, registration.environment()[0].value);
    var calls: [1]PendingCall = undefined;
    var threads: [1]std.Thread = undefined;
    try startCalls(&calls, &threads, registration);
    defer finishCalls(&calls, &threads);
    try waitFor(&tool.calling);
    // The command ends while its shell call follows it, as when the user
    // cancels the turn: its end cancels the call.
    commandEnded(commandId(registration));
    var unfollower: Unfollower = .{ .registration = registration };
    const thread = try std.Thread.spawn(.{}, Unfollower.run, .{&unfollower});
    const waits = waitOnBridge({}, struct {
        fn done(_: void) bool {
            return bridge.follower_waits > 0;
        }
    }.done);
    const returned_early = unfollower.returned.load(.acquire);
    releaseLinger(&tool);
    thread.join();
    try waits;
    try settle();
    try std.testing.expect(!returned_early);
    try std.testing.expect(unfollower.returned.load(.acquire));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, socket_path, .{}));
}

test "a shell call that stops following an ended command returns at once while the command's request is in its check" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tool: FakeTool = .{};
    tool.gate.store(true, .release);
    const registration = try register(tool.agentCapability(), null, "", .{});
    const socket_path = try arena_state.allocator().dupe(u8, registration.environment()[0].value);
    var calls: [1]PendingCall = undefined;
    var threads: [1]std.Thread = undefined;
    try startCalls(&calls, &threads, registration);
    defer finishCalls(&calls, &threads);
    try waitFor(&tool.authorizing);
    commandEnded(commandId(registration));
    var unfollower: Unfollower = .{ .registration = registration };
    const thread = try std.Thread.spawn(.{}, Unfollower.run, .{&unfollower});
    const returned_at_once = waitOnBridge(&unfollower, unfollowerReturned);
    tool.gate.store(false, .release);
    thread.join();
    try returned_at_once;
    try settle();
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, socket_path, .{}));
}

const AgentEnder = struct {
    agent_id: u32,
    returned: std.atomic.Value(bool) = .init(false),

    fn run(self: *AgentEnder) void {
        agentEnded(self.agent_id);
        const io = io_mod.getIo();
        bridge.mutex.lockUncancelable(io);
        defer bridge.mutex.unlock(io);
        self.returned.store(true, .release);
        bridge.changed.broadcast(io);
    }

    fn returnedOrWaits(self: *AgentEnder) bool {
        return self.returned.load(.acquire) or bridge.agent_end_waits > 0;
    }

    /// Waits until it returned, for at most 5 s, and says whether it did.
    fn awaitReturn(self: *AgentEnder) bool {
        waitOnBridge(self, struct {
            fn done(ender: *AgentEnder) bool {
                return ender.returned.load(.acquire);
            }
        }.done) catch |err| {
            // A wait that times out leaves `returned` unset, which the caller
            // asserts; it then leaves the stuck thread unjoined.
            std.debug.assert(err == error.TestTimedOut or err == error.Canceled);
        };
        return self.returned.load(.acquire);
    }
};

test "an agent that ends while a request of its ended command is in its check returns only after that request ends" {
    if (!supported) return error.SkipZigTest;
    var tool: FakeTool = .{ .agent_id = 9 };
    tool.gate.store(true, .release);
    const registration = try register(tool.agentCapability(), null, "", .{});
    var calls: [1]PendingCall = undefined;
    var threads: [1]std.Thread = undefined;
    try startCalls(&calls, &threads, registration);
    defer finishCalls(&calls, &threads);
    try waitFor(&tool.authorizing);
    // The command ends while its shell call still follows it: its registration
    // stays, no longer running, with the request inside its check.
    commandEnded(commandId(registration));
    var ender: AgentEnder = .{ .agent_id = tool.agent_id };
    const thread = try std.Thread.spawn(.{}, AgentEnder.run, .{&ender});
    const seen = waitOnBridge(&ender, AgentEnder.returnedOrWaits);
    const returned_early = ender.returned.load(.acquire);
    tool.gate.store(false, .release);
    const returned = ender.awaitReturn();
    if (returned) thread.join();
    unfollow(registration);
    try settle();
    try seen;
    // It must not return while the request still uses the agent, whose state
    // its caller frees next.
    try std.testing.expect(!returned_early);
    try std.testing.expect(returned);
    try std.testing.expectEqual(@as(u32, 1), tool.checks.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), tool.calls.load(.acquire));
}

test "an agent that ends while its command's request waits in its review stops that review, and returns once the request ended" {
    if (!supported) return error.SkipZigTest;
    var tool: FakeTool = .{ .agent_id = 11, .cancel_stops_check = true };
    tool.gate.store(true, .release);
    const registration = try register(tool.agentCapability(), null, "", .{});
    var calls: [1]PendingCall = undefined;
    var threads: [1]std.Thread = undefined;
    try startCalls(&calls, &threads, registration);
    defer finishCalls(&calls, &threads);
    try waitFor(&tool.authorizing);
    // The shell call returned; the command still runs when its agent ends.
    unfollow(registration);
    var ender: AgentEnder = .{ .agent_id = tool.agent_id };
    const thread = try std.Thread.spawn(.{}, AgentEnder.run, .{&ender});
    // The gate stays shut, as a review that no answer ends: only the cancel
    // ends the check.
    const returned = ender.awaitReturn();
    tool.gate.store(false, .release);
    thread.join();
    try std.testing.expect(returned);
    try settle();
    try std.testing.expectEqual(@as(u32, 0), tool.calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), tool.checks.load(.acquire));
}

test "an agent that ends while a shell call follows its command waits for the command's request without holding the registration the follower frees" {
    if (!supported) return error.SkipZigTest;
    // Which of the two waiters wakes first is the scheduler's choice, so the
    // race runs many times.
    for (0..20) |_| {
        var tool: FakeTool = .{ .agent_id = 10 };
        tool.gate.store(true, .release);
        const registration = try register(tool.agentCapability(), null, "", .{});
        var calls: [1]PendingCall = undefined;
        var threads: [1]std.Thread = undefined;
        try startCalls(&calls, &threads, registration);
        defer finishCalls(&calls, &threads);
        try waitFor(&tool.authorizing);
        var ender: AgentEnder = .{ .agent_id = tool.agent_id };
        const ending = try std.Thread.spawn(.{}, AgentEnder.run, .{&ender});
        // Under the mutex, a registration no longer running means `agentEnded`
        // waits: it holds the mutex from that change until its wait.
        try waitOnBridge(registration, struct {
            fn done(value: *Registration) bool {
                return !value.command_running;
            }
        }.done);
        var unfollower: Unfollower = .{ .registration = registration };
        const leaving = try std.Thread.spawn(.{}, Unfollower.run, .{&unfollower});
        // The follower's `unfollow` returns at once: once it no longer
        // follows, the request frees the registration when it ends.
        try waitOnBridge(registration, struct {
            fn done(value: *Registration) bool {
                return !value.followed;
            }
        }.done);
        tool.gate.store(false, .release);
        const returned = ender.awaitReturn();
        leaving.join();
        if (!returned) return error.TestUnexpectedResult;
        ending.join();
        try settle();
        try std.testing.expect(unfollower.returned.load(.acquire));
        try std.testing.expectEqual(@as(u32, 1), tool.checks.load(.acquire));
    }
}

test "each check of a command's request is given the user's requests that its shell call saw" {
    if (!supported) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tool: FakeTool = .{};
    var intent_buffer = "current_request: post the summary\n".*;
    const registration = try register(tool.agentCapability(), null, &intent_buffer, .{});
    defer endCommandAndUnfollow(registration);
    // The bridge keeps its own copy.
    @memset(&intent_buffer, 'x');
    const reply = try client.call(arena, std.testing.io, registration.environment()[0].value, wire.parseToken(registration.environment()[1].value).?, .{ .call = .{ .tool = "mcp_s_t", .arguments_json = "{}" } });
    try std.testing.expectEqual(wire.Status.ok, reply.header.status);
    try std.testing.expectEqualStrings("current_request: post the summary\n", tool.last_intent[0..tool.last_intent_len.load(.acquire)]);
}

test "the turn-wait limit is two minutes unless a positive number of milliseconds is given" {
    try std.testing.expectEqual(mcp_call.turn_wait_ms, parseTurnWaitMs(null));
    try std.testing.expectEqual(@as(u32, 300), parseTurnWaitMs("300"));
    try std.testing.expectEqual(mcp_call.turn_wait_ms, parseTurnWaitMs("0"));
    try std.testing.expectEqual(mcp_call.turn_wait_ms, parseTurnWaitMs("-5"));
    try std.testing.expectEqual(mcp_call.turn_wait_ms, parseTurnWaitMs("abc"));
    try std.testing.expectEqual(mcp_call.turn_wait_ms, parseTurnWaitMs(""));
    try std.testing.expectEqual(mcp_call.turn_wait_ms, parseTurnWaitMs("99999999999"));
}

/// The refusal reasons that `fx mcp call` in fx v0.0.18 knows. That client
/// reads a reply with any other reason as a lost connection that may have run
/// the call, and exits 1.
const v0_0_18_reasons = [_][]const u8{ "closed", "unauthorized", "unsupported_version", "busy", "malformed", "too_large" };

/// Starts one call per entry of `calls`, each on its own thread, as the
/// command of `registration`.
fn startCalls(calls: []PendingCall, threads: []std.Thread, registration: *Registration) !void {
    for (calls) |*pending| pending.* = .{
        .arena_state = .init(std.testing.allocator),
        .socket_path = registration.environment()[0].value,
        .token = wire.parseToken(registration.environment()[1].value).?,
    };
    for (calls, threads) |*pending, *thread| thread.* = try std.Thread.spawn(.{}, PendingCall.run, .{pending});
}

fn finishCalls(calls: []PendingCall, threads: []std.Thread) void {
    for (threads) |thread| thread.join();
    for (calls) |*pending| pending.arena_state.deinit();
}

/// Waits on `bridge.changed` until `done` holds, for at most 5 s. `done`
/// runs with the bridge mutex held.
fn waitOnBridge(context: anytype, comptime done: fn (@TypeOf(context)) bool) !void {
    const io = io_mod.getIo();
    const deadline = io_mod.milliTimestamp() + 5_000;
    bridge.mutex.lockUncancelable(io);
    defer bridge.mutex.unlock(io);
    while (!done(context)) {
        const remaining = deadline - io_mod.milliTimestamp();
        if (remaining <= 0) return error.TestTimedOut;
        bridge.changed.waitTimeout(io, &bridge.mutex, .{ .duration = .{ .raw = .fromMilliseconds(remaining), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => |e| return e,
        };
    }
}

/// Lets `tool`'s cancelled calls end, and wakes them.
fn releaseLinger(tool: *FakeTool) void {
    const io = io_mod.getIo();
    bridge.mutex.lockUncancelable(io);
    defer bridge.mutex.unlock(io);
    tool.linger.store(false, .release);
    bridge.changed.broadcast(io);
}

/// Opens `tool`'s permission gate and wakes the file checks that wait on it.
fn releaseGate(tool: *FakeTool) void {
    const io = io_mod.getIo();
    bridge.mutex.lockUncancelable(io);
    defer bridge.mutex.unlock(io);
    tool.gate.store(false, .release);
    bridge.changed.broadcast(io);
}

/// Ends the hold on `tool`'s calls and wakes them.
fn releaseHold(tool: *FakeTool) void {
    const io = io_mod.getIo();
    bridge.mutex.lockUncancelable(io);
    defer bridge.mutex.unlock(io);
    tool.hold.store(false, .release);
    bridge.changed.broadcast(io);
}

fn waitForAtLeast(value: *const std.atomic.Value(u32), want: u32) !void {
    const Context = struct { value: *const std.atomic.Value(u32), want: u32 };
    try waitOnBridge(Context{ .value = value, .want = want }, struct {
        fn done(context: Context) bool {
            return context.value.load(.acquire) >= context.want;
        }
    }.done);
}

/// The requests the core holds now in `stage`. Called with the bridge mutex held.
fn entriesInLocked(stage: mcp_call.Stage) usize {
    const view = mcp_call.abstract(&bridge_state);
    var count: usize = 0;
    for (view.entries()) |entry| count += @intFromBool(entry.stage == stage);
    return count;
}

fn waitForEntriesIn(stage: mcp_call.Stage, want: usize) !void {
    const Context = struct { stage: mcp_call.Stage, want: usize };
    try waitOnBridge(Context{ .stage = stage, .want = want }, struct {
        fn done(context: Context) bool {
            return entriesInLocked(context.stage) == context.want;
        }
    }.done);
}

fn waitForConnections(io: std.Io, want: u32) !void {
    const deadline = io_mod.milliTimestamp() + 5_000;
    bridge.mutex.lockUncancelable(io);
    defer bridge.mutex.unlock(io);
    while (bridge.connections != want) {
        const remaining = deadline - io_mod.milliTimestamp();
        if (remaining <= 0) return error.TestTimedOut;
        bridge.changed.waitTimeout(io, &bridge.mutex, .{ .duration = .{ .raw = .fromMilliseconds(remaining), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => |e| return e,
        };
    }
}

test "an allowed request past the calls in flight waits its turn and runs when one ends" {
    if (!supported) return error.SkipZigTest;
    var tool: FakeTool = .{};
    tool.hold.store(true, .release);
    const registration = try register(tool.agentCapability(), null, "", .{});
    defer endCommandAndUnfollow(registration);
    var calls: [mcp_call.default_capacity + 1]PendingCall = undefined;
    var threads: [calls.len]std.Thread = undefined;
    try startCalls(&calls, &threads, registration);
    defer finishCalls(&calls, &threads);
    errdefer releaseHold(&tool);

    try waitForAtLeast(&tool.calls, mcp_call.default_capacity);
    try waitForEntriesIn(.queued, 1);
    // A fixed window is the point: no event announces a refusal or a call that never comes.
    io_mod.sleep(100 * std.time.ns_per_ms);
    // The seventeenth waits: no refusal, and no seventeenth call.
    try std.testing.expectEqual(@as(u32, mcp_call.default_capacity), tool.calls.load(.acquire));
    for (&calls) |*pending| try std.testing.expect(!pending.done.load(.acquire));

    releaseHold(&tool);
    for (&calls) |*pending| try waitFor(&pending.done);
    for (&calls) |*pending| {
        try std.testing.expectEqual(@as(?anyerror, null), pending.err);
        try std.testing.expectEqual(wire.Status.ok, pending.reply.?.header.status);
    }
    try std.testing.expectEqual(@as(u32, calls.len), tool.calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, mcp_call.default_capacity), tool.most_running.load(.acquire));
}

test "a request that waits past the queue's limit hears busy, with the limit, and runs nothing" {
    if (!supported) return error.SkipZigTest;
    const prev_limit = test_room_wait_ms.load(.acquire);
    test_room_wait_ms.store(150, .release);
    defer test_room_wait_ms.store(prev_limit, .release);
    var tool: FakeTool = .{};
    tool.hold.store(true, .release);
    const registration = try register(tool.agentCapability(), null, "", .{});
    defer endCommandAndUnfollow(registration);
    var calls: [mcp_call.default_capacity + 1]PendingCall = undefined;
    var threads: [calls.len]std.Thread = undefined;
    try startCalls(&calls, &threads, registration);
    defer finishCalls(&calls, &threads);
    defer releaseHold(&tool);

    try waitForAtLeast(&tool.calls, mcp_call.default_capacity);
    // One request waited out its limit; find its reply.
    try waitOnBridge(@as([]PendingCall, &calls), struct {
        fn done(context: []PendingCall) bool {
            for (context) |*pending| if (pending.done.load(.acquire)) return true;
            return false;
        }
    }.done);
    const refused = for (&calls) |*pending| {
        if (pending.done.load(.acquire)) break pending;
    } else unreachable;
    const reply = refused.reply orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(wire.Status.refused, reply.header.status);
    try std.testing.expectEqual(wire.Reason.busy, reply.header.reason.?);
    try std.testing.expect(std.mem.find(u8, reply.bytes, "16 fx mcp call requests at once") != null);
    try std.testing.expect(std.mem.find(u8, reply.bytes, "waited 150 ms") != null);
    try std.testing.expect(std.mem.find(u8, reply.bytes, "Nothing ran") != null);
    try std.testing.expectEqual(@as(u32, mcp_call.default_capacity), tool.calls.load(.acquire));
}

test "a client past the most connections the bridge serves waits until one ends, then runs" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var tool: FakeTool = .{};
    const registration = try register(tool.agentCapability(), null, "", .{});
    defer endCommandAndUnfollow(registration);
    const variables = registration.environment();
    const address = try std.Io.net.UnixAddress.init(variables[0].value);
    // Silent clients take every connection while they wait to send.
    var silent: [max_connections]std.Io.net.Stream = undefined;
    var opened: usize = 0;
    defer for (silent[0..opened]) |stream| stream.close(io);
    while (opened < silent.len) : (opened += 1) silent[opened] = try address.connect(io);
    try waitForConnections(io, max_connections);

    var calls: [1]PendingCall = undefined;
    var threads: [1]std.Thread = undefined;
    try startCalls(&calls, &threads, registration);
    defer finishCalls(&calls, &threads);
    // A fixed window is the point: no event announces an accept that never comes.
    io_mod.sleep(200 * std.time.ns_per_ms);
    // It waits, unaccepted: not refused, and not run.
    try std.testing.expect(!calls[0].done.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), tool.calls.load(.acquire));

    opened -= 1;
    silent[opened].close(io);
    try waitFor(&calls[0].done);
    try std.testing.expectEqual(@as(?anyerror, null), calls[0].err);
    try std.testing.expectEqual(wire.Status.ok, calls[0].reply.?.header.status);
    try std.testing.expectEqual(@as(u32, 1), tool.calls.load(.acquire));
}

test "a reply its client stops reading is given up after the stall limit, and frees its room" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    const prev_stall = test_reply_stall_ms.load(.acquire);
    test_reply_stall_ms.store(150, .release);
    defer test_reply_stall_ms.store(prev_stall, .release);
    var tool: FakeTool = .{ .result_bytes = 8 * 1024 * 1024 };
    const registration = try register(tool.agentCapability(), null, "", .{});
    defer endCommandAndUnfollow(registration);
    const variables = registration.environment();
    const address = try std.Io.net.UnixAddress.init(variables[0].value);
    const stream = try address.connect(io);
    defer stream.close(io);
    var buffer: [512]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    try wire.writeRequest(&writer.interface, wire.parseToken(variables[1].value).?, .{ .call = .{ .tool = "mcp_s_t", .arguments_json = "{}" } });
    try writer.interface.flush();
    // The client never reads. The write stalls, and its connection ends while the client still holds it.
    try waitForAtLeast(&tool.calls, 1);
    try waitForConnections(io, 0);
    try std.testing.expectEqual(@as(usize, 0), mcp_call.abstract(&bridge_state).entries().len);
}

test "a queued request its command's end lets go hears that it ended, and runs nothing" {
    if (!supported) return error.SkipZigTest;
    var tool: FakeTool = .{};
    tool.hold.store(true, .release);
    const registration = try register(tool.agentCapability(), null, "", .{});
    const id = commandId(registration);
    var calls: [mcp_call.default_capacity + 1]PendingCall = undefined;
    var threads: [calls.len]std.Thread = undefined;
    try startCalls(&calls, &threads, registration);
    defer finishCalls(&calls, &threads);
    {
        errdefer {
            releaseHold(&tool);
            endCommandAndUnfollow(registration);
        }
        try waitForAtLeast(&tool.calls, mcp_call.default_capacity);
        try waitForEntriesIn(.queued, 1);
    }

    commandEnded(id);
    {
        errdefer unfollow(registration);
        for (&calls) |*pending| try waitFor(&pending.done);
    }
    unfollow(registration);
    try settle();
    var ended: usize = 0;
    for (&calls) |*pending| {
        const reply = pending.reply orelse continue;
        if (reply.header.status != .refused) continue;
        try std.testing.expectEqual(wire.Reason.closed, reply.header.reason.?);
        try std.testing.expect(std.mem.find(u8, reply.bytes, "ended while the call waited for room. Nothing ran.") != null);
        ended += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), ended);
    try std.testing.expectEqual(@as(u32, mcp_call.default_capacity), tool.calls.load(.acquire));
}

test "a queued request whose client leaves gives up its place and never runs" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var tool: FakeTool = .{};
    tool.hold.store(true, .release);
    const registration = try register(tool.agentCapability(), null, "", .{});
    defer endCommandAndUnfollow(registration);
    var calls: [mcp_call.default_capacity]PendingCall = undefined;
    var threads: [calls.len]std.Thread = undefined;
    try startCalls(&calls, &threads, registration);
    defer finishCalls(&calls, &threads);
    defer releaseHold(&tool);
    try waitForAtLeast(&tool.calls, mcp_call.default_capacity);

    const variables = registration.environment();
    const address = try std.Io.net.UnixAddress.init(variables[0].value);
    const stream = try address.connect(io);
    var buffer: [512]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    try wire.writeRequest(&writer.interface, wire.parseToken(variables[1].value).?, .{ .call = .{ .tool = "mcp_s_t", .arguments_json = "{}" } });
    try writer.interface.flush();
    try waitForEntriesIn(.queued, 1);
    stream.close(io);
    try waitForEntriesIn(.queued, 0);

    releaseHold(&tool);
    for (&calls) |*pending| try waitFor(&pending.done);
    try waitForConnections(io, 0);
    try std.testing.expectEqual(@as(u32, mcp_call.default_capacity), tool.calls.load(.acquire));
}

fn parkStartedCalls(park: bool) void {
    const io = io_mod.getIo();
    bridge.mutex.lockUncancelable(io);
    defer bridge.mutex.unlock(io);
    test_park_started_calls.store(park, .release);
    bridge.changed.broadcast(io);
}

test "a queued call let go after the core starts it, but before its task runs it, sends nothing" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var tool: FakeTool = .{};
    tool.hold.store(true, .release);
    const registration = try register(tool.agentCapability(), null, "", .{});
    defer endCommandAndUnfollow(registration);
    var calls: [mcp_call.default_capacity]PendingCall = undefined;
    var threads: [calls.len]std.Thread = undefined;
    try startCalls(&calls, &threads, registration);
    defer finishCalls(&calls, &threads);
    defer releaseHold(&tool);
    try waitForAtLeast(&tool.calls, mcp_call.default_capacity);

    const variables = registration.environment();
    const address = try std.Io.net.UnixAddress.init(variables[0].value);
    const stream = try address.connect(io);
    var open = true;
    defer if (open) stream.close(io);
    var buffer: [512]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    try wire.writeRequest(&writer.interface, wire.parseToken(variables[1].value).?, .{ .call = .{ .tool = "mcp_s_t", .arguments_json = "{}" } });
    try writer.interface.flush();
    try waitForEntriesIn(.queued, 1);

    // Room frees: the core starts the seventeenth call, and its task holds before it runs it.
    parkStartedCalls(true);
    defer parkStartedCalls(false);
    releaseHold(&tool);
    for (&calls) |*pending| try waitFor(&pending.done);
    try waitForEntriesIn(.calling, 1);
    // Its client leaves first, so the core lets the call go.
    stream.close(io);
    open = false;
    try waitForEntriesIn(.abandoned_call, 1);

    parkStartedCalls(false);
    try waitForConnections(io, 0);
    try std.testing.expectEqual(@as(u32, mcp_call.default_capacity), tool.calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), mcp_call.abstract(&bridge_state).entries().len);
}

test "the bridge holds the lock on its live file while it runs, and removes the file when it stops" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var tool: FakeTool = .{};
    const registration = try register(tool.agentCapability(), null, "", .{});
    var ended = false;
    defer if (!ended) endCommandAndUnfollow(registration);
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const live_path = wire.livePath(&path_buffer, registration.environment()[0].value).?;
    const live = try std.Io.Dir.cwd().openFile(io, live_path, .{});
    defer live.close(io);
    // A client's shared lock fails while fx runs.
    try std.testing.expect(!(try live.tryLock(io, .shared)));

    endCommandAndUnfollow(registration);
    ended = true;
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, live_path, .{}));
}

fn stepsNow() u64 {
    const io = io_mod.getIo();
    bridge.mutex.lockUncancelable(io);
    defer bridge.mutex.unlock(io);
    return bridge.steps;
}

fn waitForWaitingFollows(want: u32) !void {
    try waitOnBridge(want, struct {
        fn done(context: u32) bool {
            return bridge.waiting_follows >= context;
        }
    }.done);
}

test "new skill and agent operations go through authorizeBashTool and never run when denied or unavailable" {
    if (!supported) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ops = [_]wire.Operation{
        .skill_list,
        .{ .skill_open = .{ .name = "zig", .resource = "SKILL.md" } },
        .{ .agent_message = .{ .agent = "worker", .message = "hi" } },
        .agent_wait,
        .{ .agent_status = null },
        .{ .agent_stop = "worker" },
        .{ .agent_close = "worker" },
        .{ .web_fetch = .{ .url = "https://example.com/" } },
        .{ .web_search = .{ .query = "zig", .allowed_domains = &.{"ziglang.org"} } },
    };

    // Allowed: each operation is checked by authorizeBashTool, then runs.
    {
        var tool: FakeTool = .{};
        const registration = try register(tool.agentCapability(), null, "", .{});
        const variables = registration.environment();
        const socket_path = variables[0].value;
        const token = wire.parseToken(variables[1].value).?;
        for (ops) |op| {
            const reply = try client.call(arena, std.testing.io, socket_path, token, op);
            try std.testing.expectEqual(wire.Status.ok, reply.header.status);
        }
        try std.testing.expectEqual(@as(u32, ops.len), tool.bash_tool_authorize_calls.load(.acquire));
        try std.testing.expectEqual(@as(u32, ops.len), tool.file_calls.load(.acquire));
        try std.testing.expectEqual(@as(u32, 0), tool.calls.load(.acquire));
        endCommandAndUnfollow(registration);
    }

    // Denied: the check refuses each one, and nothing runs.
    {
        var tool: FakeTool = .{ .allow = false };
        const registration = try register(tool.agentCapability(), null, "", .{});
        const variables = registration.environment();
        const socket_path = variables[0].value;
        const token = wire.parseToken(variables[1].value).?;
        for (ops) |op| {
            const reply = try client.call(arena, std.testing.io, socket_path, token, op);
            try std.testing.expectEqual(wire.Status.denied, reply.header.status);
            try std.testing.expectEqualStrings("Denied by the test.", reply.bytes);
        }
        try std.testing.expectEqual(@as(u32, ops.len), tool.bash_tool_authorize_calls.load(.acquire));
        try std.testing.expectEqual(@as(u32, 0), tool.file_calls.load(.acquire));
        try std.testing.expectEqual(@as(u32, 0), tool.calls.load(.acquire));
        endCommandAndUnfollow(registration);
    }

    // No bash-tool handler, as a shell command's registration has: refused as fx tool's, and no check runs.
    {
        var tool: FakeTool = .{ .no_files = true };
        const registration = try register(tool.agentCapability(), null, "", .{});
        const variables = registration.environment();
        const socket_path = variables[0].value;
        const token = wire.parseToken(variables[1].value).?;
        for (ops) |op| {
            const reply = try client.call(arena, std.testing.io, socket_path, token, op);
            try std.testing.expectEqual(wire.Status.refused, reply.header.status);
            try std.testing.expectEqual(wire.Reason.file_tool_unavailable, reply.header.reason.?);
        }
        try std.testing.expectEqual(@as(u32, 0), tool.bash_tool_authorize_calls.load(.acquire));
        try std.testing.expectEqual(@as(u32, 0), tool.file_calls.load(.acquire));
        endCommandAndUnfollow(registration);
    }
}
