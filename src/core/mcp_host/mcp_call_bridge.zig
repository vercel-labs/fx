//! The `fx mcp call` bridge: the shell around the pure core in
//! `mcp_call.zig`. A command that fx's shell tool runs can call the
//! session's MCP tools through it, so a large result can go to a file
//! instead of into the model's context.
//!
//! Each command the shell tool runs registers as an owner with its own token
//! for as long as it runs. The shell call that follows the command lends the
//! bridge its permission check and MCP call
//! (`../tooling/mcp_call_capability.zig`), so a call meets the same rules,
//! prompt, review, and access as a direct one by the same agent: first the
//! call that started the command, then each `interact` on its session. A
//! command can outlive the call that started it, when that call yields or
//! steering arrives, and its requests then wait before admission for the next
//! call that follows it. The bridge listens on one Unix socket in a private
//! directory while any command is registered, and closes it after the last one
//! ends.
//!
//! The core decides everything: admission, the order of the permission
//! check and the call, the queue for room in flight, one call and one reply
//! per request, and what to let go and log when a client or owner leaves. This file only runs its
//! effects and reports their results as events, under one mutex, so the
//! core has one writer. `tests/tla/mcp_call/` checks the core against its
//! model.
const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const poll_once = @import("../shared/poll_once.zig");
const text_utils = @import("../shared/text_utils.zig");
const command_runner = @import("../execution/command_runner.zig");
const capability_mod = @import("../tooling/mcp_call_capability.zig");
const mcp_call = @import("mcp_call.zig");
const wire = @import("mcp_call_wire.zig");

const Allocator = std.mem.Allocator;
const posix = std.posix;

/// Bridge state lives for the process, so it uses the process allocator.
pub const supported = capability_mod.supported;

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
/// lost, so a client that stops reading frees its call's room and its
/// follower's hold.
const reply_stall_ms: u32 = 30_000;

/// A test's follow-wait limit in milliseconds, or 0 for none. Atomic, because
/// serving tasks read it while the test sets it.
var test_follow_wait_ms: if (builtin.is_test) std.atomic.Value(u32) else void = if (builtin.is_test) .init(0) else {};
/// While set, a waiting request that wakes holds before it checks again, so a
/// test can make a follower return first, as a zero-wait `interact` can.
var test_hold_recheck: if (builtin.is_test) std.atomic.Value(bool) else void = if (builtin.is_test) .init(false) else {};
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

fn followWaitMs() u32 {
    if (builtin.is_test) {
        const ms = test_follow_wait_ms.load(.acquire);
        if (ms > 0) return ms;
    }
    return parseFollowWaitMs(io_mod.getenv("FX_TEST_MCP_CALL_FOLLOW_WAIT_MS"));
}

/// The follow-wait limit `text` names in milliseconds, or `mcp_call.follow_wait_ms`
/// when it is absent, not a number, or not a positive one that fits.
fn parseFollowWaitMs(text: ?[]const u8) u32 {
    const value = text orelse return mcp_call.follow_wait_ms;
    const ms = std.fmt.parseInt(u32, value, 10) catch return mcp_call.follow_wait_ms;
    return if (ms > 0) ms else mcp_call.follow_wait_ms;
}

/// One running command, registered as an owner. It ends when the command
/// has ended and no shell call follows it (`finishLocked`).
pub const Registration = struct {
    owner: mcp_call.OwnerId,
    /// The agent whose command registered this owner (`Capability.agent`),
    /// copied, since the command outlives the tool call that lent it.
    agent: []u8,
    /// What the shell call that follows the command lends, or null while
    /// none does. Guarded by the bridge mutex.
    capability: ?capability_mod.Capability,
    /// Whether a shell call follows the command: from `register` or
    /// `follow` until `unfollow`. Guarded by the bridge mutex.
    followed: bool = true,
    /// Whether the command still runs, until `commandEnded`. Guarded by the
    /// bridge mutex.
    command_running: bool = true,
    /// The owner's requests the bridge is working on. While above zero the
    /// shell call that follows the command does not yield
    /// (`managed_execution` `yield_hold`).
    hold: std.atomic.Value(u32) = .init(0),
    /// Requests whose work borrows `capability`. Guarded by the bridge mutex.
    in_use: u32 = 0,
    /// The command sent a request that the bridge admitted. Guarded by the
    /// bridge mutex.
    called: bool = false,
    /// The owner's requests in the follow wait (`admit`). The registration
    /// stays until they leave it. Guarded by the bridge mutex.
    waiters: u32 = 0,
    /// How many times a shell call has followed the command. Guarded by the
    /// bridge mutex.
    follows: u64 = 0,
    /// Waiting requests the latest `follow` woke that have not checked again.
    /// That follower's `unfollow` waits for them. Guarded by the bridge mutex.
    rechecks_due: u32 = 0,
    token_hex: [wire.token_hex_len]u8,
    variables: [2]command_runner.EnvironmentVariable = undefined,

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
    cancel: std.atomic.Value(bool) = .init(false),
    /// The core started this request's call and it has not run yet. Guarded
    /// by the bridge mutex.
    call: bool = false,
    /// The reply the core owes this request, and the core event that led to
    /// it. Guarded by the bridge mutex.
    reply: ?mcp_call.ReplyOutcome = null,
    reply_event: []const u8 = "",
};

const Phase = enum { idle, running, stopping };

const Bridge = struct {
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    /// One permission prompt at a time: an agent's worker shows one.
    prompt: std.Io.Mutex = .init,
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
    /// One task per open connection, cancelled and awaited when the bridge
    /// stops. Only the accept loop adds to it.
    connection_tasks: std.Io.Group = .init,
    stop: std.atomic.Value(bool) = .init(false),
    registrations: std.ArrayList(*Registration) = .empty,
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
    /// Requests that entered a pre-admission follow wait in this run. A test waits for one.
    waiting_follows: u32 = 0,
    /// Core steps in this run. A test counts them.
    steps: u64 = 0,
};

var bridge: Bridge = .{};
// Stored separately with all-zero initial value so the 10 KiB owner/slot table
// lives in .bss instead of .data; `startLocked` sets `capacity` and `entry_limit` on first start.
var bridge_state: mcp_call.State = .{ .capacity = 0, .entry_limit = 0 };

/// Registers a command a shell call is about to start, starting the bridge
/// if this is the first, with that call as its follower. The caller must
/// `unfollow` before `capability` goes away, and `commandEnded` must follow
/// the command's end (`managed_execution` `EndNotice`).
pub fn register(capability: capability_mod.Capability) !*Registration {
    const io = io_mod.getIo();
    bridge.mutex.lockUncancelable(io);
    defer bridge.mutex.unlock(io);
    while (bridge.phase == .stopping) bridge.changed.waitUncancelable(io, &bridge.mutex);
    if (bridge.phase == .idle) try startLocked(io);
    // The core holds the bridge's own registration and its owners.
    if (bridge.registrations.items.len + 1 >= mcp_call.max_owners) return error.McpCallBridgeFull;
    try bridge.registrations.ensureUnusedCapacity(gpa, 1);
    const agent = try gpa.dupe(u8, capability.agent);
    errdefer gpa.free(agent);
    const registration = try gpa.create(Registration);
    var token: mcp_call.Token = undefined;
    io.random(&token);
    registration.* = .{
        .owner = nextOwnerLocked(),
        .agent = agent,
        .capability = capability,
        .token_hex = wire.tokenHex(token),
    };
    registration.variables = .{
        .{ .name = wire.socket_env, .value = bridge.socket_path.? },
        .{ .name = wire.token_env, .value = &registration.token_hex },
    };
    bridge.registrations.appendAssumeCapacity(registration);
    _ = step(.{ .owner_added = .{ .owner = registration.owner, .token = token } });
    _ = step(.{ .owner_followed = registration.owner });
    return registration;
}

/// The id `follow` and `commandEnded` take for `registration`'s command.
pub fn commandId(registration: *const Registration) u64 {
    return @backingInt(registration.owner);
}

/// Lends `capability` to the command `id` names while a later shell call,
/// an `interact` on its session, follows it. Returns null when the command
/// has ended, is not registered, another call follows it, or `capability`
/// belongs to another agent. The caller must `unfollow` the registration it
/// returns before `capability` goes away.
pub fn follow(id: u64, capability: capability_mod.Capability) ?*Registration {
    const io = io_mod.getIo();
    bridge.mutex.lockUncancelable(io);
    defer bridge.mutex.unlock(io);
    const registration = findLocked(id) orelse return null;
    if (registration.followed or !registration.command_running) return null;
    if (!std.mem.eql(u8, capability.agent, registration.agent)) {
        debug_trace.logf("mcp-call", "a shell call of another agent does not follow this command owner={d} owner_agent={s} caller_agent={s}", .{ id, agentName(registration.agent), agentName(capability.agent) });
        return null;
    }
    std.debug.assert(registration.in_use == 0);
    registration.followed = true;
    registration.capability = capability;
    registration.follows +%= 1;
    registration.rechecks_due = registration.waiters;
    _ = step(.{ .owner_followed = registration.owner });
    bridge.changed.broadcast(io);
    return registration;
}

/// How the trace names an agent (`Capability.agent`).
fn agentName(agent: []const u8) []const u8 {
    return if (agent.len == 0) "main" else agent;
}

/// How a shell call that follows a command ends.
pub const FollowEnd = enum {
    /// It returned: its wait ended, or the command ended.
    returned,
    /// Its turn was cancelled, so the call it lends stops too.
    cancelled,
};

/// Ends a shell call's following of its command. A follower that returns
/// first lets the requests its `follow` woke check again, so a zero-wait
/// `interact` still runs them. When the command still runs, its token stays
/// valid and this returns once no request borrows the call's capability. When
/// the command has ended, this finishes the registration.
pub fn unfollow(registration: *Registration, end: FollowEnd) void {
    const io = io_mod.getIo();
    bridge.mutex.lockUncancelable(io);
    switch (end) {
        .returned => while (registration.rechecks_due > 0) {
            if (builtin.is_test) {
                test_hold_recheck.store(false, .release);
                bridge.changed.broadcast(io);
            }
            bridge.changed.waitUncancelable(io, &bridge.mutex);
        },
        .cancelled => registration.rechecks_due = 0,
    }
    _ = step(.{ .owner_unfollowed = .{ .owner = registration.owner, .cancel = end == .cancelled } });
    while (registration.in_use > 0) bridge.changed.waitUncancelable(io, &bridge.mutex);
    registration.capability = null;
    registration.followed = false;
    if (registration.command_running) {
        bridge.mutex.unlock(io);
        return;
    }
    finishLocked(io, registration);
}

/// Records that the command `id` names has ended: revokes its token, frees the
/// registration once no shell call follows it, and stops the bridge after the
/// last one. A duplicate call or one for a gone registration does nothing.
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
        // A follower's `unfollow` drains any borrowed work and calls `finishLocked`.
        bridge.mutex.unlock(io);
        return;
    }
    finishLocked(io, registration);
}

fn findLocked(id: u64) ?*Registration {
    for (bridge.registrations.items) |registration| {
        if (commandId(registration) == id) return registration;
    }
    return null;
}

/// Ends a registration once its command has ended and no shell call follows it.
/// Its waiting requests leave first: the core now refuses them as unauthorized.
/// Called with `bridge.mutex` held, which it releases.
fn finishLocked(io: std.Io, registration: *Registration) void {
    while (registration.in_use > 0 or registration.waiters > 0) bridge.changed.waitUncancelable(io, &bridge.mutex);
    for (bridge.registrations.items, 0..) |item, index| {
        if (item == registration) {
            _ = bridge.registrations.swapRemove(index);
            break;
        }
    }
    const last = bridge.registrations.items.len == 0;
    var accept_task: ?std.Io.Future(void) = null;
    if (last) {
        _ = step(.stopped);
        bridge.phase = .stopping;
        bridge.stop.store(true, .release);
        if (bridge.wake) |wake| writeWakeByte(wake[1]);
        bridge.changed.broadcast(io);
        accept_task = bridge.accept_task;
        bridge.accept_task = null;
    }
    bridge.mutex.unlock(io);
    gpa.free(registration.agent);
    gpa.destroy(registration);
    if (!last) return;
    // The wake byte ends the accept loop's wait at once; after it ends nothing adds
    // a connection. No owner is left, so the connections still open are
    // unadmitted ones; cancelling ends their wait for a request line.
    if (accept_task) |*task| task.await(io);
    bridge.connection_tasks.cancel(io);
    bridge.mutex.lockUncancelable(io);
    defer bridge.mutex.unlock(io);
    closeListenerLocked(io);
    bridge.stop.store(false, .release);
    bridge.phase = .idle;
    bridge.changed.broadcast(io);
}

/// Whether the command of `registration` has sent a request that the
/// bridge admitted. Valid while a shell call follows `registration`.
pub fn commandCalled(registration: *Registration) bool {
    const io = io_mod.getIo();
    bridge.mutex.lockUncancelable(io);
    defer bridge.mutex.unlock(io);
    return registration.called;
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
    var suffix: [8]u8 = undefined;
    io.random(&suffix);
    const hex = std.fmt.bytesToHex(suffix, .lower);
    const tmp = std.mem.trimEnd(u8, io_mod.getenv("TMPDIR") orelse "/tmp", "/");
    // A Unix socket path is at most 104 bytes on macOS.
    const base = if (tmp.len + 40 < 100) tmp else "/tmp";
    const dir_path = try gpa.print("{s}/fx-mcp-{s}", .{ base, &hex });
    errdefer gpa.free(dir_path);
    const socket_path = try gpa.print("{s}/s", .{dir_path});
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
    bridge.waiting_follows = 0;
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
    // The bridge's own registration: no command ever receives this token.
    if (bridge_state.capacity == 0) {
        bridge_state.capacity = mcp_call.default_capacity;
        bridge_state.entry_limit = mcp_call.max_entries;
    }
    _ = step(.{ .started = main_token });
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
    debug_trace.logf("mcp-call", "bridge closed", .{});
}

/// Takes the core's new state and runs its effects: cancels, withdrawals,
/// and logs here, and each call and reply handed to its request's serving
/// task. A step can start another request's queued call, let its waiting go,
/// or drop it, so a step wakes the tasks that wait on the bridge, unless it
/// only refused or logged a stale answer, which changes nothing: a request in
/// the follow wait steps again each time it wakes, and must not wake the
/// others.
/// `event` names the core event that led to the effects.
fn applyLocked(out: mcp_call.Output, event: []const u8) void {
    var changed = out.len == 0;
    for (out.effects()) |effect| switch (effect) {
        .refuse => {},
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
        .withdraw => |id| debug_trace.logf("mcp-call", "request={d} client or owner gone; its permission prompt stays until answered, and nothing runs", .{@backingInt(id)}),
        .log => |log| debug_trace.logf("mcp-call", "request={d} dropped={s}", .{ @backingInt(log.id), @tagName(log.drop) }),
        .call => |work| if (liveLocked(work.id)) |live| {
            live.call = true;
        } else debug_trace.logf("mcp-call", "request={d} call not run: no task serves it", .{@backingInt(work.id)}),
        .reply => |reply| if (liveLocked(reply.id)) |live| {
            live.reply = reply.outcome;
            live.reply_event = event;
        } else debug_trace.logf("mcp-call", "request={d} reply not written: no task serves it", .{@backingInt(reply.id)}),
        .refuse, .authorize => {},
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
/// `finishLocked` writes ends the wait at once.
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
    var buffer: [256]u8 = undefined;
    var header: std.Io.Writer = .fixed(&buffer);
    wire.writeHeader(&header, .{ .status = status, .reason = reason, .bytes = bytes.len }) catch return false;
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
    };
}

/// The core's busy refusal, past `max_entries` requests. Each request has its
/// connection and the bridge accepts no more than that, so a client meets it
/// only if that ever changes.
const entries_full_text = std.fmt.comptimePrint("fx already has {d} fx mcp call requests open in this process, the most it takes at once. Nothing ran; run it again when one finishes.", .{mcp_call.max_entries});

/// What a client the core refused is told. A request that no shell call
/// followed in time goes out as `unauthorized` (`wire.Reason.fromRefusal`),
/// so its words come from here.
fn refusalText(refusal: mcp_call.Refusal) []const u8 {
    return switch (refusal) {
        .not_followed => "This call did not run, because no fx shell call checked on its command for 2 minutes. Check on the command with shell interact, then run the call again.",
        else => refusalMessage(wire.Reason.fromRefusal(refusal)),
    };
}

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

/// Whether a waiting request's client has left, so the request ends without
/// a reply. A poll or peek that fails ends it too. Logs which happened.
fn waitingClientGone(fd: posix.socket_t) bool {
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    const ready = posix.poll(&fds, 0) catch |err| {
        debug_trace.logf("mcp-call", "waiting request dropped: its client could not be polled err={s}", .{@errorName(err)});
        return true;
    };
    if (ready == 0) return false;
    switch (peekClient(fd, fds[0].revents)) {
        .quiet, .bytes => return false,
        .gone => {
            debug_trace.logf("mcp-call", "waiting request dropped: its client disconnected before a shell call followed", .{});
            return true;
        },
        .failed => |err| {
            debug_trace.logf("mcp-call", "waiting request dropped: its client could not be peeked err={s}", .{@tagName(err)});
            return true;
        },
    }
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

/// A request in the follow wait, counted on its command's registration, so a
/// follower that returns at once still lets it check again (`unfollow`).
const Waiting = struct {
    registration: ?*Registration,
    started_ms: i64,
    /// The registration's `follows` when this request last checked.
    seen_follows: u64,
};

/// Admits `request`, and while no shell call follows its command, waits before
/// admission up to the follow-wait limit. Returns with `bridge.mutex` held when
/// the core admits the request. Otherwise it answers the client when one is
/// owed, releases the mutex, and returns null.
fn admit(io: std.Io, stream: std.Io.net.Stream, request: wire.Request) ?Admitted {
    const token: mcp_call.Token = request.token orelse @splat(0);
    const limit_ms = followWaitMs();
    var waiting: ?Waiting = null;
    bridge.mutex.lockUncancelable(io);
    while (true) {
        // Room for the request's entry, taken in the same lock hold as its
        // admission, so a request served while this one waited cannot take it.
        bridge.live.ensureUnusedCapacity(gpa, 1) catch {
            leaveWaitLocked(io, &waiting);
            bridge.mutex.unlock(io);
            debug_trace.logf("mcp-call", "bridge request dropped op={s}: no memory for its entry", .{@tagName(request.operation)});
            _ = writeReply(stream, .failed, null, "fx could not take this request: out of memory.");
            return null;
        };
        if (waiting) |*current| {
            if (waitingClientGone(stream.socket.handle)) {
                leaveWaitLocked(io, &waiting);
                bridge.mutex.unlock(io);
                return null;
            }
            noteRecheckLocked(io, current);
        }
        const out = step(.{ .request = .{ .token = token, .version = request.version } });
        const outcome: union(enum) { authorized: mcp_call.Work, refused: mcp_call.Refusal, none } = for (out.effects()) |effect| switch (effect) {
            .authorize => |value| break .{ .authorized = value },
            .refuse => |refusal| break .{ .refused = refusal },
            else => {},
        } else .none;
        switch (outcome) {
            .authorized => |work| {
                leaveWaitLocked(io, &waiting);
                const registration = for (bridge.registrations.items) |item| {
                    if (item.owner == work.owner) break item;
                } else unreachable; // the core admits only registered owners
                return .{ .work = work, .registration = registration };
            },
            .refused => |refusal| {
                if (refusal != .not_followed) {
                    leaveWaitLocked(io, &waiting);
                    bridge.mutex.unlock(io);
                    refuse(stream, request.operation, refusal);
                    return null;
                }
                if (waiting == null) {
                    waiting = startWaitLocked(io, token);
                    if (waitingClientGone(stream.socket.handle)) {
                        leaveWaitLocked(io, &waiting);
                        bridge.mutex.unlock(io);
                        return null;
                    }
                }
                const elapsed_ms = io_mod.awakeMilliTimestamp() - waiting.?.started_ms;
                if (mcp_call.followWaitOver(elapsed_ms, limit_ms)) {
                    leaveWaitLocked(io, &waiting);
                    bridge.mutex.unlock(io);
                    refuse(stream, request.operation, .not_followed);
                    return null;
                }
                const slice_ms: i64 = @max(1, @min(@as(i64, limit_ms) - elapsed_ms, poll_ms));
                bridge.changed.waitTimeout(io, &bridge.mutex, .{ .duration = .{ .raw = .fromMilliseconds(slice_ms), .clock = .awake } }) catch |err| switch (err) {
                    error.Timeout => {},
                    error.Canceled => {
                        leaveWaitLocked(io, &waiting);
                        bridge.mutex.unlock(io);
                        debug_trace.logf("mcp-call", "waiting request dropped op={s}: the bridge stopped", .{@tagName(request.operation)});
                        return null;
                    },
                };
                if (builtin.is_test) {
                    while (test_hold_recheck.load(.acquire)) {
                        bridge.changed.waitTimeout(io, &bridge.mutex, .{ .duration = .{ .raw = .fromMilliseconds(poll_ms), .clock = .awake } }) catch break;
                    }
                }
            },
            .none => {
                leaveWaitLocked(io, &waiting);
                bridge.mutex.unlock(io);
                debug_trace.logf("mcp-call", "bridge request dropped op={s}: the core neither admitted nor refused it", .{@tagName(request.operation)});
                return null;
            },
        }
    }
}

/// Starts a request's follow wait. Called with `bridge.mutex` held.
fn startWaitLocked(io: std.Io, token: mcp_call.Token) Waiting {
    const owner = mcp_call.ownerOf(&bridge_state, token);
    const owner_id: u32 = if (owner) |id| @backingInt(id) else 0;
    var registration: ?*Registration = null;
    if (owner) |id| {
        for (bridge.registrations.items) |item| {
            if (item.owner == id) {
                registration = item;
                break;
            }
        }
    }
    if (registration) |item| item.waiters += 1;
    debug_trace.logf("mcp-call", "request waits for a shell call to follow its command owner={d}", .{owner_id});
    bridge.waiting_follows += 1;
    bridge.changed.broadcast(io);
    return .{
        .registration = registration,
        .started_ms = io_mod.awakeMilliTimestamp(),
        .seen_follows = if (registration) |item| item.follows else 0,
    };
}

/// Records that a waiting request checks again after a follow woke it, so the
/// follower's `unfollow` can go on. Called with `bridge.mutex` held.
fn noteRecheckLocked(io: std.Io, current: *Waiting) void {
    const registration = current.registration orelse return;
    if (registration.follows == current.seen_follows) return;
    current.seen_follows = registration.follows;
    registration.rechecks_due -|= 1;
    bridge.changed.broadcast(io);
}

/// Ends a request's follow wait, if it has one. Called with `bridge.mutex` held.
fn leaveWaitLocked(io: std.Io, waiting: *?Waiting) void {
    if (waiting.*) |*current| {
        noteRecheckLocked(io, current);
        if (current.registration) |registration| registration.waiters -= 1;
        bridge.changed.broadcast(io);
    }
    waiting.* = null;
}

/// Answers a request the core refused, and logs why.
fn refuse(stream: std.Io.net.Stream, operation: wire.Operation, refusal: mcp_call.Refusal) void {
    debug_trace.logf("mcp-call", "bridge refused op={s} reason={s}", .{ @tagName(operation), @tagName(refusal) });
    _ = writeReply(stream, .refused, wire.Reason.fromRefusal(refusal), refusalText(refusal));
}

// finishLocked awaits this task before closeListenerLocked closes wake_read.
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

    const admitted = admit(io, stream, request) orelse return;
    const registration = admitted.registration;
    const work = admitted.work;
    const capability = registration.capability.?;
    var live: Live = .{ .id = work.id };
    bridge.live.appendAssumeCapacity(&live);
    registration.in_use += 1;
    registration.called = true;
    _ = registration.hold.fetchAdd(1, .acq_rel);
    bridge.mutex.unlock(io);
    defer {
        bridge.mutex.lockUncancelable(io);
        for (bridge.live.items, 0..) |item, index| {
            if (item == &live) {
                _ = bridge.live.swapRemove(index);
                break;
            }
        }
        _ = registration.hold.fetchSub(1, .acq_rel);
        registration.in_use -= 1;
        bridge.changed.broadcast(io);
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

    const request_id = arena.print("fx-mcp-call-{d}", .{@backingInt(work.id)}) catch "fx-mcp-call";
    // A lookup reads tool metadata only, like the agent's own toolbox
    // search, so it has no permission check to wait for.
    const authorization: capability_mod.Authorization = switch (request.operation) {
        .call => |value| blk: {
            bridge.prompt.lockUncancelable(io);
            defer bridge.prompt.unlock(io);
            break :blk capability.authorize(arena, request_id, value.tool, value.arguments_json) catch |err|
                .{ .deny = arena.print("The permission check for {f} failed: {s}", .{ text_utils.terminalSafe(value.tool), @errorName(err) }) catch "The permission check failed." };
        },
        .list, .search, .help => .{ .allow = .{} },
    };
    var kept: ?KeptOutcome = null;
    defer if (kept) |outcome| outcome.deinit();
    const wait_ms = roomWaitMs();
    const queued_ms = io_mod.awakeMilliTimestamp();
    bridge.mutex.lockUncancelable(io);
    _ = step(.{ .authorized = .{ .id = work.id, .decision = if (authorization == .allow) .allow else .deny } });
    // The core starts the call when it has room, first in first out, or owes
    // a reply, or drops the request when its client leaves (`applyLocked`).
    while (live.reply == null) {
        if (live.call) {
            live.call = false;
            if (builtin.is_test) while (test_park_started_calls.load(.acquire)) bridge.changed.waitUncancelable(io, &bridge.mutex);
            // Another task's step started this call, and a later step let it go
            // before this task woke: nothing has run, so nothing is sent.
            if (mcp_call.stageOf(&bridge_state, work.id) != .calling) {
                debug_trace.logf("mcp-call", "request={d} call not started: its client, command, follower, or session ended first; nothing ran", .{@backingInt(work.id)});
                _ = step(.{ .call_finished = .{ .id = work.id, .outcome = .failed } });
                break;
            }
            bridge.mutex.unlock(io);
            kept = runKeepingOutcome(capability, request_id, request.operation, authorization.allow, &live.cancel);
            bridge.mutex.lockUncancelable(io);
            _ = step(.{ .call_finished = .{ .id = work.id, .outcome = switch (kept.?.status) {
                .ok => .ok,
                .tool_error => .tool_error,
                .failed => .failed,
                .busy => .busy,
            } } });
            // The core logs a dropped result unless the call ran nothing, as a
            // cancelled call does, so that drop is logged here.
            if (live.reply == null and kept.?.status == .failed) debug_trace.logf("mcp-call", "request={d} failed result dropped: its client, command, follower, or session ended first", .{@backingInt(work.id)});
            break;
        }
        // Gone: its client left while it waited, so nothing ran and nothing is owed.
        if (mcp_call.stageOf(&bridge_state, work.id) == null) break;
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
    const answer: struct { status: wire.Status, reason: ?wire.Reason = null, bytes: []const u8 } = switch (outcome) {
        .ok => .{ .status = .ok, .bytes = kept.?.bytes },
        .tool_error => .{ .status = .tool_error, .bytes = kept.?.bytes },
        .failed => .{ .status = .failed, .bytes = kept.?.bytes },
        .denied => .{ .status = .denied, .bytes = authorization.deny },
        // Its server had no room (the call's own words), or the queue's wait ran out.
        .busy => .{ .status = .refused, .reason = .busy, .bytes = if (kept) |value| value.bytes else queueFullText(arena, wait_ms) },
        .ended => .{ .status = .refused, .reason = .closed, .bytes = endedText(reply_event) },
    };
    const delivered = writeReply(stream, answer.status, answer.reason, answer.bytes);
    bridge.mutex.lockUncancelable(io);
    _ = step(.{ .reply_done = .{ .id = work.id, .delivery = if (delivered) .delivered else .lost } });
    bridge.mutex.unlock(io);
}

/// What a request that waited its full time in the queue is told.
fn queueFullText(arena: Allocator, wait_ms: u32) []const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    text.writer.print("fx already runs {d} fx mcp call requests at once in this process, and this one waited ", .{mcp_call.default_capacity}) catch return queue_full_fallback;
    capability_mod.formatWait(wait_ms, &text.writer) catch return queue_full_fallback;
    text.writer.writeAll(" for one to finish. Nothing ran; run it again when they finish.") catch return queue_full_fallback;
    return text.written();
}

const queue_full_fallback = "fx already runs as many fx mcp call requests as it takes at once, and this one waited too long for room. Nothing ran.";

/// What a queued request that was let go is told, by the core event that let it go.
fn endedText(event: []const u8) []const u8 {
    if (std.mem.eql(u8, event, "stopped")) return "The fx session ended while this call waited for room. Nothing ran.";
    if (std.mem.eql(u8, event, "owner_removed")) return "The command that ran this call ended while the call waited for room. Nothing ran.";
    return "The fx shell call that follows this command was cancelled while this call waited for room. Nothing ran.";
}

/// An admitted request's outcome, kept after the work that made it is freed.
const KeptOutcome = struct {
    status: capability_mod.CallStatus,
    bytes: []const u8,
    /// Whether `bytes` is `bridge.request_allocator`'s, rather than a fixed message.
    owned: bool,

    fn deinit(self: KeptOutcome) void {
        if (self.owned) bridge.request_allocator.free(self.bytes);
    }
};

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
        capability_mod.CallOutcome{ .status = .failed, .bytes = work.print("The MCP call failed: {s}", .{@errorName(err)}) catch "The MCP call failed." };
    const bytes = bridge.request_allocator.dupe(u8, outcome.bytes) catch {
        debug_trace.logf("mcp-call", "request={s} dropped=result bytes={d} reason=no memory to keep it for the reply", .{ request_id, outcome.bytes.len });
        return .{ .status = .failed, .bytes = "fx could not keep the result: out of memory.", .owned = false };
    };
    return .{ .status = outcome.status, .bytes = bytes, .owned = true };
}

/// Runs an admitted request's work: its MCP call, or its lookup.
fn runOperation(
    arena: Allocator,
    capability: capability_mod.Capability,
    request_id: []const u8,
    operation: wire.Operation,
    allowed: @FieldType(capability_mod.Authorization, "allow"),
    cancel: *std.atomic.Value(bool),
) anyerror!capability_mod.CallOutcome {
    if (operation.lookup()) |question| return capability.lookup(arena, question, cancel);
    return capability.call(arena, request_id, operation.call.tool, operation.call.arguments_json, allowed, cancel);
}

/// A capability whose permission check and call the test controls.
const FakeTool = struct {
    agent: []const u8 = "",
    allow: bool = true,
    /// The permission check ends in an error instead of a decision.
    fail: bool = false,
    /// While set, the permission check waits, as for a prompt.
    gate: std.atomic.Value(bool) = .init(false),
    authorizing: std.atomic.Value(bool) = .init(false),
    calls: std.atomic.Value(u32) = .init(0),
    /// When above zero, a call answers with this many bytes, after it asks
    /// its arena for `work_bytes` more, as a real call's copies do.
    result_bytes: usize = 0,
    work_bytes: usize = 0,
    /// While set, a call runs until it is cancelled, as a long MCP call does.
    long_call: std.atomic.Value(bool) = .init(false),
    calling: std.atomic.Value(bool) = .init(false),
    /// While set, each call waits until it is cleared or the call is cancelled.
    hold: std.atomic.Value(bool) = .init(false),
    /// Calls running now, and the most that ran at once.
    running: std.atomic.Value(u32) = .init(0),
    most_running: std.atomic.Value(u32) = .init(0),

    fn capability(self: *FakeTool) capability_mod.Capability {
        return .{ .context = @ptrCast(self), .agent = self.agent, .authorize_fn = authorize, .call_fn = run, .lookup_fn = lookup };
    }

    fn lookup(raw: *anyopaque, arena: Allocator, question: capability_mod.Lookup, cancel: *std.atomic.Value(bool)) anyerror!capability_mod.CallOutcome {
        _ = .{ raw, cancel };
        return switch (question) {
            .list, .search, .help => |text| .{ .status = .ok, .bytes = try arena.print("{s} {s}\n", .{ @tagName(question), text }) },
        };
    }

    fn authorize(raw: *anyopaque, arena: Allocator, request_id: []const u8, tool: []const u8, arguments_json: []const u8) anyerror!capability_mod.Authorization {
        _ = .{ arena, request_id, tool, arguments_json };
        const self: *FakeTool = @ptrCast(@alignCast(raw));
        self.authorizing.store(true, .release);
        while (self.gate.load(.acquire)) io_mod.sleep(5 * std.time.ns_per_ms);
        if (self.fail) return error.PermissionCheckFailed;
        return if (self.allow) .{ .allow = .{} } else .{ .deny = "Denied by the test." };
    }

    fn run(raw: *anyopaque, arena: Allocator, request_id: []const u8, tool: []const u8, arguments_json: []const u8, allowed: @FieldType(capability_mod.Authorization, "allow"), cancel: *std.atomic.Value(bool)) anyerror!capability_mod.CallOutcome {
        _ = .{ request_id, allowed };
        const self: *FakeTool = @ptrCast(@alignCast(raw));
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
        if (cancel.load(.acquire)) return .{ .status = .failed, .bytes = "Cancelled by the test." };
        if (self.result_bytes > 0) {
            @memset(try arena.alloc(u8, self.work_bytes), 'w');
            const result = try arena.alloc(u8, self.result_bytes);
            @memset(result, 'r');
            return .{ .status = .ok, .bytes = result };
        }
        return .{ .status = .ok, .bytes = try arena.print("{s} {s}\n", .{ tool, arguments_json }) };
    }
};

fn waitFor(flag: *const std.atomic.Value(bool)) !void {
    var waited: u32 = 0;
    while (!flag.load(.acquire)) : (waited += 1) {
        if (waited > 1000) return error.TestTimedOut;
        io_mod.sleep(5 * std.time.ns_per_ms);
    }
}

const client = @import("mcp_call_client.zig");

fn endCommandAndUnfollow(registration: *Registration) void {
    commandEnded(commandId(registration));
    unfollow(registration, .returned);
}

test "a shell call's command reaches its MCP tool, and a forged token reaches nothing" {
    if (!supported) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tool: FakeTool = .{};
    const registration = try register(tool.capability());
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
    const registration = try register(tool.capability());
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
    const registration = try register(tool.capability());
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
    const registration = try register(tool.capability());
    defer endCommandAndUnfollow(registration);
    const variables = registration.environment();
    // The name is a word from a command line, so it can hold any byte.
    const reply = try client.call(arena, std.testing.io, variables[0].value, wire.parseToken(variables[1].value).?, .{ .call = .{ .tool = "mcp_s_\x1b]0;x\x07\x00t", .arguments_json = "{}" } });
    try std.testing.expectEqual(wire.Status.denied, reply.header.status);
    try std.testing.expectEqualStrings("The permission check for mcp_s_\\x1b]0;x\\x07\\x00t failed: PermissionCheckFailed", reply.bytes);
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
    const registration = try register(tool.capability());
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

test "a registration records once its command has called the bridge" {
    if (!supported) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tool: FakeTool = .{};
    const registration = try register(tool.capability());
    defer endCommandAndUnfollow(registration);
    const variables = registration.environment();
    try std.testing.expect(!commandCalled(registration));
    const reply = try client.call(arena, std.testing.io, variables[0].value, wire.parseToken(variables[1].value).?, .{ .call = .{ .tool = "mcp_s_t", .arguments_json = "{}" } });
    try std.testing.expectEqual(wire.Status.ok, reply.header.status);
    try std.testing.expect(commandCalled(registration));
}

test "a call after its command ended says why" {
    if (!supported) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tool: FakeTool = .{};
    const first = try register(tool.capability());
    const second = try register(tool.capability());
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
    const refusals = [_]mcp_call.Refusal{ .closed, .unauthorized, .not_followed };
    for (refusals) |refusal| {
        const text = refusalText(refusal);
        try std.testing.expect(std.mem.find(u8, text, "each check as its own shell call") == null);
    }
    try std.testing.expectEqualStrings("The fx session that started this command has ended.", refusalText(.closed));
    try std.testing.expectEqualStrings("This command was not started by fx's shell tool, or it has ended.", refusalText(.unauthorized));
    try std.testing.expectEqualStrings(
        "This call did not run, because no fx shell call checked on its command for 2 minutes. Check on the command with shell interact, then run the call again.",
        refusalText(.not_followed),
    );
}

test "a command that leaves while its call waits for permission runs nothing, and holds the yield meanwhile" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var tool: FakeTool = .{};
    tool.gate.store(true, .release);
    const registration = try register(tool.capability());
    const id = commandId(registration);
    const variables = registration.environment();
    const address = try std.Io.net.UnixAddress.init(variables[0].value);
    const stream = try address.connect(io);
    var buffer: [512]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    try wire.writeRequest(&writer.interface, wire.parseToken(variables[1].value).?, .{ .call = .{ .tool = "mcp_s_t", .arguments_json = "{}" } });
    try writer.interface.flush();
    try waitFor(&tool.authorizing);
    try std.testing.expectEqual(@as(u32, 1), registration.hold.load(.acquire));
    stream.close(io);
    // The watcher notices within its poll interval; the prompt stays.
    io_mod.sleep(4 * poll_ms * std.time.ns_per_ms);
    tool.gate.store(false, .release);
    commandEnded(id);
    unfollow(registration, .returned);
    try std.testing.expectEqual(@as(u32, 0), tool.calls.load(.acquire));
}

test "the bridge removes its socket after the last command ends" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tool: FakeTool = .{};
    const first = try register(tool.capability());
    const second = try register(tool.capability());
    const id1 = commandId(first);
    const id2 = commandId(second);
    const socket_path = try arena_state.allocator().dupe(u8, first.environment()[0].value);
    try std.testing.expectEqualStrings(socket_path, second.environment()[0].value);
    unfollow(first, .returned);
    unfollow(second, .returned);
    try std.Io.Dir.cwd().access(io, socket_path, .{});
    commandEnded(id1);
    try std.Io.Dir.cwd().access(io, socket_path, .{});
    commandEnded(id2);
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
    const registration = try register(tool.capability());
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
    const registration = try register(tool.capability());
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
    const registration = try register(tool.capability());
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

test "a command's token stays valid after its shell call returns" {
    if (!supported) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var started: FakeTool = .{};
    var later: FakeTool = .{};
    const registration = try register(started.capability());
    const id = commandId(registration);
    errdefer commandEnded(id);
    const socket_path = try arena.dupe(u8, registration.environment()[0].value);
    const token = wire.parseToken(registration.environment()[1].value).?;
    unfollow(registration, .returned);

    const followed = follow(id, later.capability()) orelse return error.TestUnexpectedResult;
    {
        defer unfollow(followed, .returned);
        const reply = try client.call(arena, std.testing.io, socket_path, token, .{ .call = .{ .tool = "mcp_s_t", .arguments_json = "{}" } });
        try std.testing.expectEqual(wire.Status.ok, reply.header.status);
        try std.testing.expectEqualStrings("mcp_s_t {}\n", reply.bytes);
    }
    try std.testing.expectEqual(@as(u32, 0), started.calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), later.calls.load(.acquire));
    commandEnded(id);
}

test "a request that comes while no shell call follows waits and the next follower runs it" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var started: FakeTool = .{};
    var later: FakeTool = .{};
    const registration = try register(started.capability());
    const id = commandId(registration);
    var pending: PendingCall = .{
        .arena_state = .init(std.testing.allocator),
        .socket_path = registration.environment()[0].value,
        .token = wire.parseToken(registration.environment()[1].value).?,
    };
    defer pending.arena_state.deinit();
    unfollow(registration, .returned);
    const thread = try std.Thread.spawn(.{}, PendingCall.run, .{&pending});
    defer thread.join();
    errdefer commandEnded(id);
    try waitForCount(io, &bridge.waiting_follows);
    try std.testing.expect(!pending.done.load(.acquire));
    try std.testing.expect(!started.authorizing.load(.acquire));
    try std.testing.expect(!later.authorizing.load(.acquire));

    const followed = follow(id, later.capability()) orelse return error.TestUnexpectedResult;
    errdefer unfollow(followed, .returned);
    try std.testing.expectEqual(registration, followed);
    try waitFor(&pending.done);
    try std.testing.expectEqual(@as(?anyerror, null), pending.err);
    try std.testing.expectEqual(wire.Status.ok, pending.reply.?.header.status);
    try std.testing.expectEqualStrings("mcp_s_t {}\n", pending.reply.?.bytes);
    try std.testing.expectEqual(@as(u32, 0), started.calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), later.calls.load(.acquire));
    try std.testing.expect(commandCalled(followed));
    try std.testing.expectEqual(@as(?*Registration, null), follow(id, started.capability()));
    commandEnded(id);
    unfollow(followed, .returned);
}

test "a waiting request never runs after the command ends" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tool: FakeTool = .{};
    const other = try register(tool.capability());
    defer {
        commandEnded(commandId(other));
        unfollow(other, .returned);
    }
    const registration = try register(tool.capability());
    const id = commandId(registration);
    const token = wire.parseToken(registration.environment()[1].value).?;
    var pending: PendingCall = .{
        .arena_state = .init(std.testing.allocator),
        .socket_path = registration.environment()[0].value,
        .token = token,
    };
    defer pending.arena_state.deinit();
    unfollow(registration, .returned);
    const thread = try std.Thread.spawn(.{}, PendingCall.run, .{&pending});
    {
        errdefer {
            commandEnded(id);
            thread.join();
        }
        try waitForCount(io, &bridge.waiting_follows);
    }

    commandEnded(id);
    thread.join();
    try std.testing.expectEqual(@as(?anyerror, null), pending.err);
    try std.testing.expectEqual(wire.Status.refused, pending.reply.?.header.status);
    try std.testing.expectEqual(wire.Reason.unauthorized, pending.reply.?.header.reason.?);
    try std.testing.expectEqual(@as(u32, 0), tool.calls.load(.acquire));
    const late = try client.call(arena_state.allocator(), io, other.environment()[0].value, token, .{ .call = .{ .tool = "mcp_s_t", .arguments_json = "{}" } });
    try std.testing.expectEqual(wire.Reason.unauthorized, late.header.reason.?);
    try std.testing.expectEqual(@as(?*Registration, null), follow(id, tool.capability()));
}

test "a follower's cancel cancels the call it runs and keeps the token" {
    if (!supported) return error.SkipZigTest;
    var tool: FakeTool = .{};
    tool.long_call.store(true, .release);
    const registration = try register(tool.capability());
    const id = commandId(registration);
    var pending: PendingCall = .{
        .arena_state = .init(std.testing.allocator),
        .socket_path = registration.environment()[0].value,
        .token = wire.parseToken(registration.environment()[1].value).?,
    };
    defer pending.arena_state.deinit();
    const thread = try std.Thread.spawn(.{}, PendingCall.run, .{&pending});
    defer thread.join();
    {
        errdefer {
            commandEnded(id);
            unfollow(registration, .cancelled);
        }
        try waitFor(&tool.calling);
    }

    unfollow(registration, .cancelled);
    errdefer commandEnded(id);
    try waitFor(&pending.done);
    try std.testing.expectEqual(@as(?anyerror, error.ConnectionLost), pending.err);
    var later: FakeTool = .{};
    const followed = follow(id, later.capability()) orelse return error.TestUnexpectedResult;
    {
        defer unfollow(followed, .returned);
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const reply = try client.call(arena_state.allocator(), std.testing.io, followed.environment()[0].value, wire.parseToken(followed.environment()[1].value).?, .{ .call = .{ .tool = "mcp_s_t", .arguments_json = "{}" } });
        try std.testing.expectEqual(wire.Status.ok, reply.header.status);
    }
    try std.testing.expectEqual(@as(u32, 1), later.calls.load(.acquire));
    commandEnded(id);
}

test "a waiting request whose client leaves never runs" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var tool: FakeTool = .{};
    const registration = try register(tool.capability());
    const id = commandId(registration);
    errdefer commandEnded(id);
    const variables = registration.environment();
    const socket_path = variables[0].value;
    const token = wire.parseToken(variables[1].value).?;
    unfollow(registration, .returned);

    const address = try std.Io.net.UnixAddress.init(socket_path);
    const stream = try address.connect(io);
    var buffer: [512]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    try wire.writeRequest(&writer.interface, token, .{ .call = .{ .tool = "mcp_s_t", .arguments_json = "{}" } });
    try writer.interface.flush();
    try waitForCount(io, &bridge.waiting_follows);
    stream.close(io);
    try waitForConnectionsZero(io);

    const followed = follow(id, tool.capability()) orelse return error.TestUnexpectedResult;
    commandEnded(id);
    unfollow(followed, .returned);
    try std.testing.expect(!tool.authorizing.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), tool.calls.load(.acquire));
}

/// The refusal reasons that `fx mcp call` in fx v0.0.18 knows. That client
/// reads a reply with any other reason as a lost connection that may have run
/// the call, and exits 1.
const v0_0_18_reasons = [_][]const u8{ "closed", "unauthorized", "unsupported_version", "busy", "malformed", "too_large" };

test "a request that waits past the limit gets a refusal fx v0.0.18 clients can read" {
    if (!supported) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const prev_limit = test_follow_wait_ms.load(.acquire);
    test_follow_wait_ms.store(20, .release);
    defer test_follow_wait_ms.store(prev_limit, .release);
    var tool: FakeTool = .{};
    const registration = try register(tool.capability());
    const id = commandId(registration);
    defer commandEnded(id);
    const socket_path = try arena_state.allocator().dupe(u8, registration.environment()[0].value);
    const token = wire.parseToken(registration.environment()[1].value).?;
    unfollow(registration, .returned);

    const reply = try client.call(arena_state.allocator(), std.testing.io, socket_path, token, .{ .call = .{ .tool = "mcp_s_t", .arguments_json = "{}" } });
    try std.testing.expectEqual(wire.Status.refused, reply.header.status);
    const reason = @tagName(reply.header.reason.?);
    for (v0_0_18_reasons) |known| {
        if (std.mem.eql(u8, known, reason)) break;
    } else {
        std.debug.print("reason {s} is not one fx v0.0.18 knows\n", .{reason});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(std.mem.find(u8, reply.bytes, "2 minutes") != null);
    try std.testing.expect(std.mem.find(u8, reply.bytes, "shell interact") != null);
    try std.testing.expectEqual(@as(u32, 0), tool.calls.load(.acquire));
}

test "the follow-wait limit is two minutes unless a positive number of milliseconds is given" {
    try std.testing.expectEqual(mcp_call.follow_wait_ms, parseFollowWaitMs(null));
    try std.testing.expectEqual(@as(u32, 300), parseFollowWaitMs("300"));
    try std.testing.expectEqual(mcp_call.follow_wait_ms, parseFollowWaitMs("0"));
    try std.testing.expectEqual(mcp_call.follow_wait_ms, parseFollowWaitMs("-5"));
    try std.testing.expectEqual(mcp_call.follow_wait_ms, parseFollowWaitMs("abc"));
    try std.testing.expectEqual(mcp_call.follow_wait_ms, parseFollowWaitMs(""));
    try std.testing.expectEqual(mcp_call.follow_wait_ms, parseFollowWaitMs("99999999999"));
}

test "a shell call of another agent does not follow a command, so its calls keep waiting" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var subagent: FakeTool = .{ .agent = "child-a" };
    var parent: FakeTool = .{};
    const registration = try register(subagent.capability());
    const id = commandId(registration);
    var pending: PendingCall = .{
        .arena_state = .init(std.testing.allocator),
        .socket_path = registration.environment()[0].value,
        .token = wire.parseToken(registration.environment()[1].value).?,
    };
    defer pending.arena_state.deinit();
    unfollow(registration, .returned);
    const thread = try std.Thread.spawn(.{}, PendingCall.run, .{&pending});
    defer thread.join();
    errdefer commandEnded(id);
    try waitForCount(io, &bridge.waiting_follows);

    if (follow(id, parent.capability())) |wrong| {
        unfollow(wrong, .returned);
        return error.TestExpectedEqual;
    }
    try std.testing.expect(!pending.done.load(.acquire));
    try std.testing.expect(!parent.authorizing.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), parent.calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), subagent.calls.load(.acquire));

    const followed = follow(id, subagent.capability()) orelse return error.TestUnexpectedResult;
    errdefer unfollow(followed, .returned);
    try waitFor(&pending.done);
    try std.testing.expectEqual(@as(?anyerror, null), pending.err);
    try std.testing.expectEqual(wire.Status.ok, pending.reply.?.header.status);
    try std.testing.expectEqual(@as(u32, 1), subagent.calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), parent.calls.load(.acquire));
    commandEnded(id);
    unfollow(followed, .returned);
}

test "a subagent's later turn follows the command its first turn started, and another subagent does not" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    // Each turn lends its own capability; only the child id is the same.
    const first_turn_agent = try std.testing.allocator.dupe(u8, "child-a");
    var first_turn: FakeTool = .{ .agent = first_turn_agent };
    const registration = try register(first_turn.capability());
    const id = commandId(registration);
    var pending: PendingCall = .{
        .arena_state = .init(std.testing.allocator),
        .socket_path = registration.environment()[0].value,
        .token = wire.parseToken(registration.environment()[1].value).?,
    };
    defer pending.arena_state.deinit();
    unfollow(registration, .returned);
    // The first turn has ended, and what it lent with it.
    std.testing.allocator.free(first_turn_agent);
    const thread = try std.Thread.spawn(.{}, PendingCall.run, .{&pending});
    defer thread.join();
    errdefer commandEnded(id);
    try waitForCount(io, &bridge.waiting_follows);

    var other: FakeTool = .{ .agent = "child-b" };
    if (follow(id, other.capability())) |wrong| {
        unfollow(wrong, .returned);
        return error.TestExpectedEqual;
    }
    var later_turn: FakeTool = .{ .agent = "child-a" };
    const followed = follow(id, later_turn.capability()) orelse return error.TestUnexpectedResult;
    errdefer unfollow(followed, .returned);
    try waitFor(&pending.done);
    try std.testing.expectEqual(@as(?anyerror, null), pending.err);
    try std.testing.expectEqual(wire.Status.ok, pending.reply.?.header.status);
    try std.testing.expectEqual(@as(u32, 1), later_turn.calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), other.calls.load(.acquire));
    commandEnded(id);
    unfollow(followed, .returned);
}

test "a waiting request admitted after the live list filled meanwhile still runs" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var started: FakeTool = .{};
    var later: FakeTool = .{};
    const registration = try register(started.capability());
    const id = commandId(registration);
    var pending: PendingCall = .{
        .arena_state = .init(std.testing.allocator),
        .socket_path = registration.environment()[0].value,
        .token = wire.parseToken(registration.environment()[1].value).?,
    };
    defer pending.arena_state.deinit();
    unfollow(registration, .returned);
    const thread = try std.Thread.spawn(.{}, PendingCall.run, .{&pending});
    defer thread.join();
    defer commandEnded(id);
    try waitForCount(io, &bridge.waiting_follows);

    // Other requests take every free entry of the live list while this one
    // waits, as served requests of other commands can.
    bridge.mutex.lockUncancelable(io);
    const fillers = std.testing.allocator.alloc(Live, bridge.live.capacity - bridge.live.items.len) catch |err| {
        bridge.mutex.unlock(io);
        return err;
    };
    for (fillers, 0..) |*filler, index| {
        filler.* = .{ .id = @fromBackingInt(std.math.maxInt(u64) - index) };
        bridge.live.appendAssumeCapacity(filler);
    }
    bridge.mutex.unlock(io);
    defer {
        bridge.mutex.lockUncancelable(io);
        for (fillers) |*filler| {
            for (bridge.live.items, 0..) |item, index| {
                if (item == filler) {
                    _ = bridge.live.swapRemove(index);
                    break;
                }
            }
        }
        bridge.mutex.unlock(io);
        std.testing.allocator.free(fillers);
    }

    const followed = follow(id, later.capability()) orelse return error.TestUnexpectedResult;
    defer unfollow(followed, .returned);
    try waitFor(&pending.done);
    try std.testing.expectEqual(@as(?anyerror, null), pending.err);
    try std.testing.expectEqual(wire.Status.ok, pending.reply.?.header.status);
    try std.testing.expectEqual(@as(u32, 1), later.calls.load(.acquire));
}

test "a follower that returns at once still runs the request that waited for it" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var started: FakeTool = .{};
    var later: FakeTool = .{};
    const registration = try register(started.capability());
    const id = commandId(registration);
    var pending: PendingCall = .{
        .arena_state = .init(std.testing.allocator),
        .socket_path = registration.environment()[0].value,
        .token = wire.parseToken(registration.environment()[1].value).?,
    };
    defer pending.arena_state.deinit();
    unfollow(registration, .returned);
    const thread = try std.Thread.spawn(.{}, PendingCall.run, .{&pending});
    defer thread.join();
    defer commandEnded(id);
    try waitForCount(io, &bridge.waiting_follows);

    // The waiting request wakes at the follow but holds before it checks
    // again, so the follower returns first, as a zero-wait interact can.
    test_hold_recheck.store(true, .release);
    defer test_hold_recheck.store(false, .release);
    const followed = follow(id, later.capability()) orelse return error.TestUnexpectedResult;
    unfollow(followed, .returned);
    test_hold_recheck.store(false, .release);
    commandEnded(id);
    try waitFor(&pending.done);
    try std.testing.expectEqual(@as(?anyerror, null), pending.err);
    try std.testing.expectEqual(wire.Status.ok, pending.reply.?.header.status);
    try std.testing.expectEqual(@as(u32, 1), later.calls.load(.acquire));
}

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
    const registration = try register(tool.capability());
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
    const registration = try register(tool.capability());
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
    const registration = try register(tool.capability());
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

test "a reply its client stops reading is given up after the stall limit, and frees its room and hold" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    const prev_stall = test_reply_stall_ms.load(.acquire);
    test_reply_stall_ms.store(150, .release);
    defer test_reply_stall_ms.store(prev_stall, .release);
    var tool: FakeTool = .{ .result_bytes = 8 * 1024 * 1024 };
    const registration = try register(tool.capability());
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
    try std.testing.expectEqual(@as(u32, 0), registration.hold.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), mcp_call.abstract(&bridge_state).entries().len);
}

test "a queued request its command's end lets go hears that it ended, and runs nothing" {
    if (!supported) return error.SkipZigTest;
    var tool: FakeTool = .{};
    tool.hold.store(true, .release);
    const registration = try register(tool.capability());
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
        errdefer unfollow(registration, .returned);
        for (&calls) |*pending| try waitFor(&pending.done);
    }
    unfollow(registration, .returned);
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
    const registration = try register(tool.capability());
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
    const registration = try register(tool.capability());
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
    const registration = try register(tool.capability());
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

test "requests that wait for a shell call to follow do not wake each other" {
    if (!supported) return error.SkipZigTest;
    var tool: FakeTool = .{};
    const other = try register(tool.capability());
    defer endCommandAndUnfollow(other);
    const registration = try register(tool.capability());
    const id = commandId(registration);
    unfollow(registration, .returned);
    var calls: [32]PendingCall = undefined;
    var threads: [calls.len]std.Thread = undefined;
    try startCalls(&calls, &threads, registration);
    defer finishCalls(&calls, &threads);
    {
        errdefer commandEnded(id);
        try waitForWaitingFollows(calls.len);
        const before = stepsNow();
        // The measure is a rate, so it is taken over a fixed window.
        io_mod.sleep(500 * std.time.ns_per_ms);
        const taken = stepsNow() - before;
        // Each checks again once per poll slice, about 5 times in 500 ms. Waiters
        // that woke each other would take thousands of steps.
        if (taken > calls.len * 20) {
            std.debug.print("{d} waiting requests took {d} steps in 500 ms\n", .{ calls.len, taken });
            return error.TestWaitersWokeEachOther;
        }
    }
    commandEnded(id);
    for (&calls) |*pending| try waitFor(&pending.done);
    for (&calls) |*pending| try std.testing.expectEqual(wire.Reason.unauthorized, pending.reply.?.header.reason.?);
    try std.testing.expectEqual(@as(u32, 0), tool.calls.load(.acquire));
}
