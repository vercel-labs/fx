//! Shared MCP servers as the session sees them (8b of the plan,
//! `tests/tla/mcp_host/SharedServers.tla`): an adapter that speaks the owner's
//! wire and gives the runtime the same `engine.Event` values it gets from its
//! own engine. The runtime only routes by server name, so a shared server
//! needs no second event path.
//!
//! A shared server's calls get handles from `0x8000_0000 | n`: the engine's
//! handles count up from 1 and stay far below 2^31 in one process, so the two
//! never meet in the runtime's `calls` map.
const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const collections = @import("../shared/collections.zig");
const text_utils = @import("../shared/text_utils.zig");
const mcp = @import("../../mcp/mcp.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const process_group = @import("../shared/process_group.zig");
const owner_client = @import("owner_client.zig");
const owner_wire = @import("owner_wire.zig");
const owner_heal = @import("owner_heal.zig");
const share_key = @import("share_key.zig");
const json_decode = @import("../shared/json_decode.zig");

const Allocator = std.mem.Allocator;
const engine = mcp.engine;
const tools = mcp.tools;
const wire = owner_wire;

/// The list for a server this adapter does not have, as `Engine.toolList` returns.
const empty_list: tools.List = .{};

/// How long a session waits for an owner to start and accept it. The owner's
/// own start is all this covers; the server's start is the engine's later wait.
const owner_start_wait_ms: u32 = 3_000;

/// The bit that keeps a shared call's handle away from the engine's.
const handle_base: engine.Handle = 0x8000_0000;

pub const Error = Allocator.Error || error{
    /// No owner answered, or it answered with another wire version.
    SharingUnavailable,
};

pub const Options = struct {
    io: std.Io,
    gpa: Allocator,
    /// The profile's folder, `~/.fx` or `$FX_HOME`.
    fx_home: []const u8,
    /// Whether this session may start an owner; a test serves one instead.
    spawn_owner: bool = true,
    /// What this session can show a 2025 question, told to the owner so a
    /// server never asks a session that cannot answer.
    ask_form: bool = true,
    ask_url: bool = true,
    /// Wakes the runtime's owner thread when a frame arrives.
    wake: owner_client.Wake,
};

/// One shared server: its key, the config the owner runs, and what the owner
/// last said about it.
pub const Slot = struct {
    name: []const u8,
    key: share_key.Key,
    config: engine.Config,
    registered: bool = false,
    phase: engine.Phase = .idle,
    version: ?[]u8 = null,
    last_error: ?[]u8 = null,
    stderr_tail: ?[]u8 = null,
    instructions: ?[]u8 = null,
    /// Why the owner refused this server's last tool list, in its words; null
    /// while it refused none. A list it accepted clears them.
    list_refusal: ?[]u8 = null,
    /// The owner's engine waits for this server's first tool list, as its last status said: the session shows the
    /// server as loading until the list comes.
    tools_pending: bool = false,
    /// How many tools of the list the owner's engine left out, by reason, as the frame that brought the list said.
    dropped: tools.Dropped = .{},
    /// How the last process ended, and the stdout line that answered
    /// nothing, as the engine keeps them for a failure's text.
    exit: ?mcp.stdio.Exit = null,
    stray_line: ?[]u8 = null,
    tools_store: tools.Store = .{},
    /// The owner sent a tool list fx accepted at least once, so `tools_store` holds a list the server sent.
    tools_known: bool = false,
    needing: bool = false,
    /// The runtime needs the tools and no connection is open yet: the need
    /// goes once the connect task ends, and the slot shows connecting until then.
    want_need: bool = false,
    /// The server was ready, or listing, when the owner went away: the heal
    /// registers it and needs its tools again, with no call.
    relist: bool = false,
    /// The owner refused this key, so the session runs the server itself and
    /// never registers it again.
    refused: bool = false,
    /// Index of the most recent queued `.tools_stale` event for this slot in
    /// `Shared.pending` after any intervening `.tools` frame, or null.
    tools_stale_index: ?usize = null,
};

pub const Shared = struct {
    io: std.Io,
    gpa: Allocator,
    options: Options,
    client: owner_client.Client,
    slots: collections.List(Slot) = .empty,
    /// The owner's id for a call, to its server.
    calls: std.array_hash_map.Auto(u32, usize) = .empty,
    next_id: u32 = 1,
    /// Events built from the frame being taken; they share `arena`.
    pending: collections.List(engine.Event) = .empty,
    /// Read cursor into `pending` so `take` runs in O(1) instead of shifting.
    pending_head: usize = 0,
    arena: std.heap.ArenaAllocator,
    disconnected: bool = false,
    /// The join after an owner went away, while one waits or runs; null once
    /// joined, or once it gave up until the next need or call.
    heal: ?owner_heal.Heal = null,
    /// Keys the owner refused, as their server names, owned here: the runtime
    /// takes each one and runs that server in the session.
    refused: collections.List([]u8) = .empty,

    pub fn init(options: Options) Error!Shared {
        var client = owner_client.Client.init(options.io, options.gpa, options.fx_home, options.spawn_owner, options.wake) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.SharingUnavailable,
        };
        errdefer client.deinit();
        return .{
            .io = options.io,
            .gpa = options.gpa,
            .options = options,
            .client = client,
            .arena = .init(options.gpa),
        };
    }

    /// Starts a slot for one shared server. The config is the engine config
    /// `config.resolve` built, so the owner runs exactly what this session
    /// would have run.
    pub fn add(s: *Shared, name: []const u8, config: engine.Config) Allocator.Error!void {
        try s.slots.append(s.gpa, .{ .name = name, .key = share_key.of(config), .config = config });
    }

    pub fn has(s: *const Shared, name: []const u8) bool {
        return s.index(name) != null;
    }

    /// Whether `handle` is a call this adapter sent to the owner.
    pub fn owns(s: *Shared, handle: engine.Handle) bool {
        return s.slotOfHandle(handle) != null;
    }

    /// The key the server registered under: its launch config's.
    pub fn keyOf(s: *const Shared, name: []const u8) ?share_key.Key {
        for (s.slots.items) |slot| if (std.mem.eql(u8, slot.name, name)) return slot.key;
        return null;
    }

    /// The config the server registered, which runs in this session when the
    /// owner cannot.
    pub fn configOf(s: *const Shared, name: []const u8) ?engine.Config {
        for (s.slots.items) |slot| if (std.mem.eql(u8, slot.name, name)) return slot.config;
        return null;
    }

    /// Drops the server's slot: this session's calls on it end as cancelled,
    /// for `take`, and the owner keeps the server for every other session
    /// until this one says goodbye.
    pub fn remove(s: *Shared, name: []const u8) void {
        const i = s.index(name) orelse return;
        const slot = &s.slots.items[i];
        // It stops using the key: the owner cancels this session's calls there
        // and stops the server once no session is left on it.
        if (slot.registered and !s.disconnected) s.client.send(.{ .unregister = .{ .key = slot.key } }) catch |err| {
            // The owner stops the server when this connection closes; say the
            // unregister that would have stopped it sooner didn't go.
            debug_trace.logf("mcp", "shared unregister not sent server={s} err={s}", .{ name, @errorName(err) });
        };
        // A call that still waits ends as cancelled for `take`, and any late
        // answer from the owner names a call the adapter no longer has.
        while (true) {
            var found: ?u32 = null;
            var it = s.calls.iterator();
            while (it.next()) |entry| if (entry.value_ptr.* == i) {
                found = entry.key_ptr.*;
                break;
            };
            const id = found orelse break;
            _ = s.calls.swapRemove(id);
            // This session's call on the slot ends here; a dropped end leaves
            // its caller waiting out the deadline, and the queue's line says so.
            s.appendPending(.{ .server = slot.name, .kind = .{ .called = .{
                .call = handle_base | id,
                .outcome = .cancelled,
                .maybe_ran = true,
                .timed_out = false,
                .answer = null,
            } } });
        }
        slot.tools_store.deinit(s.gpa);
        if (slot.version) |v| s.gpa.free(v);
        if (slot.last_error) |v| s.gpa.free(v);
        if (slot.stderr_tail) |v| s.gpa.free(v);
        if (slot.instructions) |v| s.gpa.free(v);
        if (slot.list_refusal) |v| s.gpa.free(v);
        if (slot.stray_line) |v| s.gpa.free(v);
        _ = s.slots.orderedRemove(i);
        // The calls left point at slots after this one, which moved back.
        for (s.calls.values()) |*v| if (v.* > i) {
            v.* -= 1;
        };
        s.endHealUnlessWanted();
    }

    /// A heal exists only while a slot waits for it (`relist`): once the last
    /// one is gone, removed or handed to the session, no owner is joined or
    /// started for the servers left (`tests/tla/mcp_host/SharedServers.tla`
    /// HealOnlyForRelist).
    fn endHealUnlessWanted(s: *Shared) void {
        if (s.heal == null) return;
        for (s.slots.items) |slot| if (slot.relist) return;
        s.heal = null;
        debug_trace.logf("mcp", "shared owner rejoin stopped reason=no server waits to list again", .{});
    }

    fn index(s: *const Shared, name: []const u8) ?usize {
        for (s.slots.items, 0..) |slot, i| if (std.mem.eql(u8, slot.name, name)) return i;
        return null;
    }

    fn slotOf(s: *Shared, name: []const u8) ?*Slot {
        const i = s.index(name) orelse return null;
        return &s.slots.items[i];
    }

    fn slotOfHandle(s: *Shared, handle: engine.Handle) ?*Slot {
        if (handle & handle_base == 0) return null;
        const id: u32 = @intCast(handle & (handle_base - 1));
        const i = s.calls.get(id) orelse return null;
        return &s.slots.items[i];
    }

    /// Connects and registers the server, on the caller's thread: a call
    /// waits for a connect task that runs, with the deadline it has left
    /// (`tests/tla/mcp_host/SharedServers.tla` Connect).
    fn ensure(s: *Shared, name: []const u8) Error!*Slot {
        const i = s.index(name) orelse return error.SharingUnavailable;
        if (s.slots.items[i].refused) return error.SharingUnavailable;
        // A connection that closed since the last `take` is taken in first: its
        // calls end, every slot registers again, and the register below goes to
        // the next owner rather than a connection that is gone.
        s.handleDisconnect();
        if (s.slots.items[i].registered and s.linked()) return &s.slots.items[i];
        const joined = s.client.ensureReady(owner_start_wait_ms);
        s.afterConnect(if (joined) .connected else |_| .unavailable);
        joined catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                debug_trace.logf("mcp", "shared server unavailable server={s} reason={s}", .{ name, @errorName(err) });
                return error.SharingUnavailable;
            },
        };
        // The connect may have handed this slot back to the session.
        const slot = s.slotOf(name) orelse return error.SharingUnavailable;
        if (slot.refused) return error.SharingUnavailable;
        if (!slot.registered) try s.register(slot);
        return slot;
    }

    /// Whether a connection this adapter took in is open. Never reads the
    /// client's stream while its connect task runs.
    fn linked(s: *Shared) bool {
        return !s.client.isConnecting() and !s.disconnected and s.client.stream != null and !s.client.isClosed();
    }

    /// Registers the server on the open connection.
    fn register(s: *Shared, slot: *Slot) Error!void {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const config = try wireConfig(arena.allocator(), slot.config);
        s.client.send(.{ .register = .{
            .key = slot.key,
            .config = config,
            .ask_form = s.options.ask_form,
            .ask_url = s.options.ask_url,
        } }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.SharingUnavailable,
        };
        slot.registered = true;
    }

    fn sendNeed(s: *Shared, slot: *Slot) Error!void {
        slot.needing = true;
        s.client.send(.{ .need = .{ .key = slot.key } }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.SharingUnavailable,
        };
    }

    /// Needs the server's tools. With no connection it never waits: the
    /// connect runs as a task, the slot shows connecting, and the need goes
    /// when the task ends (`take`), so the runtime keeps serving every other
    /// request meanwhile (`RULES.md` R2.1).
    pub fn needTools(s: *Shared, name: []const u8) Error!void {
        const slot = s.slotOf(name) orelse return error.SharingUnavailable;
        if (slot.refused) return error.SharingUnavailable;
        s.handleDisconnect();
        if (s.linked()) {
            if (!slot.registered) try s.register(slot);
            return s.sendNeed(slot);
        }
        slot.want_need = true;
        slot.phase = .connecting;
        s.client.startConnect(owner_start_wait_ms);
        // A process that could start no task connected here already.
        s.driveConnect();
    }

    /// Takes the connect task's outcome once it ended, and starts the heal's
    /// next try when it is due.
    fn driveConnect(s: *Shared) void {
        if (s.client.takeConnect()) |outcome| s.afterConnect(outcome);
        s.endHealUnlessWanted();
        const heal = s.heal orelse return;
        if (s.client.isConnecting() or !heal.due(s.nowMs())) return;
        s.heal = heal.tried();
        debug_trace.logf("mcp", "shared owner rejoin try={d}", .{heal.failures + 1});
        s.client.startConnect(owner_start_wait_ms);
        if (s.client.takeConnect()) |outcome| s.afterConnect(outcome);
    }

    /// A connect ended. Joined: every slot that waits registers and needs its
    /// tools. Not joined: a slot the runtime needs runs in the session
    /// (`refused`), and a heal waits for its next try or gives up, leaving its
    /// slots idle until the next need or call.
    fn afterConnect(s: *Shared, outcome: owner_client.ConnectOutcome) void {
        switch (outcome) {
            .connected => {
                s.disconnected = false;
                s.heal = null;
                for (s.slots.items) |*slot| {
                    if (!slot.want_need and !slot.relist) continue;
                    slot.want_need = false;
                    slot.relist = false;
                    // A waiting slot shows connecting until the owner's frames
                    // say where the server is.
                    s.joinSlot(slot);
                }
            },
            .unavailable => {
                if (s.heal) |heal| {
                    const next = heal.failed(s.nowMs());
                    s.heal = if (next.due_ms == null) null else next;
                    if (s.heal == null) debug_trace.logf("mcp", "shared owner rejoin stopped reason=no owner after {d} tries", .{heal.failures + 1});
                }
                for (s.slots.items) |*slot| {
                    if (s.heal == null) slot.relist = false;
                    if (!slot.want_need) continue;
                    slot.want_need = false;
                    slot.phase = .idle;
                    s.refuseToSession(slot);
                }
                s.endHealUnlessWanted();
            },
        }
    }

    /// Registers a slot that waited for the connection and sends its need.
    /// One that cannot register runs in the session.
    fn joinSlot(s: *Shared, slot: *Slot) void {
        if (!slot.registered) s.register(slot) catch |err| {
            debug_trace.logf("mcp", "shared server not registered server={s} err={s}", .{ slot.name, @errorName(err) });
            return s.refuseToSession(slot);
        };
        s.sendNeed(slot) catch |err| {
            debug_trace.logf("mcp", "shared server need not sent server={s} err={s}", .{ slot.name, @errorName(err) });
        };
    }

    fn nowMs(s: *const Shared) i64 {
        return std.Io.Clock.awake.now(s.io).toMilliseconds();
    }

    /// How long until the heal's next try, for the runtime's wait.
    pub fn waitMs(s: *const Shared) ?i64 {
        const heal = s.heal orelse return null;
        return heal.waitMs(s.nowMs());
    }

    /// The server must list again after a new login: the owner's `need` asks
    /// for a fresh list, and registers again when the connection went away
    /// first.
    pub fn reconnect(s: *Shared, name: []const u8) Error!void {
        return s.needTools(name);
    }

    /// The tools the owner last published for this server.
    pub fn toolList(s: *Shared, name: []const u8) *const tools.List {
        const slot = s.slotOf(name) orelse return &empty_list;
        return &slot.tools_store.current;
    }

    pub fn call(s: *Shared, name: []const u8, tool: []const u8, arguments: ?[]const u8) Error!engine.Handle {
        const slot = try s.ensure(name);
        const id = s.next_id;
        s.next_id += 1;
        try s.calls.put(s.gpa, id, s.index(name).?);
        errdefer _ = s.calls.swapRemove(id);
        s.client.send(.{ .call = .{ .key = slot.key, .id = id, .tool = tool, .arguments = arguments } }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                _ = s.calls.swapRemove(id);
                return error.SharingUnavailable;
            },
        };
        return handle_base | id;
    }

    /// True at once: the owner keeps the call, and the host may answer its
    /// input request or cancel it from the moment it is sent, so waiting for
    /// a second round trip would only drop answers.
    pub fn callSent(_: *const Shared, _: engine.Handle) bool {
        return true;
    }

    pub fn cancel(s: *Shared, handle: engine.Handle) void {
        const id = sharedId(handle) orelse return;
        // The session asked to end this call: say when the owner didn't hear,
        // since the call then runs on for its deadline.
        s.client.send(.{ .cancel = .{ .id = id } }) catch |err| {
            debug_trace.logf("mcp", "shared cancel not sent id={d} err={s}", .{ id, @errorName(err) });
        };
    }

    pub fn respond(s: *Shared, alloc: Allocator, handle: engine.Handle, values: []const []const u8) Allocator.Error!void {
        const id = sharedId(handle) orelse return;
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        text_utils.writeJsonCompact(values, &out.writer) catch return error.OutOfMemory;
        // The session's answer to a 2026 input request: say when the owner
        // didn't hear, since the call then ends as unsupported input.
        s.client.send(.{ .respond = .{ .id = id, .values = out.written() } }) catch |err| {
            debug_trace.logf("mcp", "shared respond not sent id={d} err={s}", .{ id, @errorName(err) });
        };
    }

    pub fn answerElicitation(s: *Shared, name: []const u8, id: mcp.core.elicitation.Id, answer: mcp.elicitation.Answer) void {
        const slot = s.slotOf(name) orelse return;
        // The user's answer to a 2025 question: say when the owner didn't hear,
        // since the server waits for it until the question is withdrawn.
        s.client.send(.{ .answer = .{ .key = slot.key, .slot = id.slot, .n = id.n, .action = answer.action, .content = answer.content } }) catch |err| {
            debug_trace.logf("mcp", "shared answer not sent server={s} err={s}", .{ name, @errorName(err) });
        };
    }

    pub fn status(s: *Shared, name: []const u8) engine.Status {
        const slot = s.slotOf(name) orelse unreachable;
        return .{
            .name = name,
            .transport = .stdio,
            .phase = slot.phase,
            .version = slot.version,
            .tools = slot.tools_store.current.len(),
            .tools_known = slot.tools_known,
            .last_error = slot.last_error,
            .list_refusal = slot.list_refusal,
            .tools_pending = slot.tools_pending,
            .dropped = slot.dropped,
            .exit = slot.exit,
            .stray_line = slot.stray_line,
        };
    }

    pub fn stderrTail(s: *Shared, name: []const u8, out: *[mcp.stdio.tail_max]u8) ?[]const u8 {
        _ = out;
        const slot = s.slotOf(name) orelse return null;
        return slot.stderr_tail;
    }

    pub fn instructions(s: *Shared, name: []const u8) ?[]const u8 {
        const slot = s.slotOf(name) orelse return null;
        return slot.instructions;
    }

    /// The next server the owner refused, owned by the caller: the runtime
    /// runs it in the session from then on.
    pub fn nextRefused(s: *Shared) ?[]u8 {
        if (s.refused.items.len == 0) return null;
        return s.refused.orderedRemove(0);
    }

    /// The next event, or null. Event slices stay valid until the next take,
    /// like the engine's `next`.
    pub fn take(s: *Shared) ?engine.Event {
        while (true) {
            if (s.pending_head < s.pending.items.len) {
                const event = s.pending.items[s.pending_head];
                s.pending_head += 1;
                if (s.pending_head == s.pending.items.len) s.clearPending();
                return event;
            }
            _ = s.arena.reset(.retain_capacity);
            s.clearPending();
            var frames: std.ArrayList([]u8) = .empty;
            s.client.takeFrames(&frames);
            defer frames.deinit(s.gpa);
            if (frames.items.len == 0) {
                s.handleDisconnect();
                s.driveConnect();
                if (s.pending_head < s.pending.items.len) continue;
                return null;
            }
            for (frames.items) |payload| {
                defer s.gpa.free(payload);
                s.frame(payload);
            }
        }
    }

    fn clearPending(s: *Shared) void {
        s.pending.clearRetainingCapacity();
        s.pending_head = 0;
        for (s.slots.items) |*slot| slot.tools_stale_index = null;
    }

    /// The connection ended and the adapter has not taken it in yet: every
    /// slot registers again on the next owner, each call in flight may have
    /// run, and each listing in flight failed. Both `take` and `ensure` run
    /// it, so a server asked for before the next `take` never leaves another
    /// slot's call waiting on a connection that is gone.
    ///
    /// No slot shows ready after the loss: each shows idle, with the tools it
    /// had, and a slot that was ready or listing joins the next owner on its
    /// own, with no call (`tests/tla/mcp_host/SharedServers.tla`
    /// NoReadyAfterLoss, HealsWithoutCall).
    fn handleDisconnect(s: *Shared) void {
        if (s.client.isConnecting() or !s.client.isClosed() or s.disconnected) return;
        s.disconnected = true;
        // An owner that died is this session's child until it is waited for;
        // one not yet exited is reaped on a later pass of the runtime.
        process_group.reapOutliving();
        var heals = false;
        for (s.slots.items) |*slot| {
            if (slot.phase == .ready or slot.needing) slot.relist = true;
            heals = heals or slot.relist;
            slot.registered = false;
            slot.phase = .idle;
        }
        s.buildSlackEvents();
        if (heals) s.heal = owner_heal.Heal.start(s.nowMs());
        // The lost calls are the runtime's to end: it hears now, not at its
        // next timer.
        s.options.wake.wake(s.options.wake.context);
    }

    /// A dropped connection: each call in flight may have run, and each
    /// listing in flight failed.
    fn buildSlackEvents(s: *Shared) void {
        var it = s.calls.iterator();
        while (it.next()) |entry| {
            s.appendPending(.{
                .server = s.slots.items[entry.value_ptr.*].name,
                .kind = .{
                    .called = .{
                        .call = handle_base | entry.key_ptr.*,
                        .outcome = .lost,
                        .maybe_ran = true,
                        .timed_out = false,
                        .answer = null,
                        // The link the call was on went away with the owner.
                        .lost_why = .link_down,
                    },
                },
            });
        }
        s.calls.clearRetainingCapacity();
        for (s.slots.items) |*slot| {
            slot.tools_pending = false;
            if (!slot.needing) continue;
            slot.needing = false;
            // The failed listing never reaches the session, so its request for
            // tools waits for the next list instead.
            s.appendPending(.{ .server = slot.name, .kind = .{ .server = .{ .tools = .{ .ok = false, .fresh = false } } } });
        }
    }

    /// Queues one event for the runtime. A queue that cannot grow drops it,
    /// and the line names what was lost and why: the session hears nothing
    /// more for that step, so the trace is the only record of it.
    fn appendPending(s: *Shared, event: engine.Event) void {
        s.pending.append(s.gpa, event) catch |err| {
            debug_trace.logf("mcp", "shared event dropped server={s} kind={s} reason=out of memory err={s}", .{ event.server, @tagName(event.kind), @errorName(err) });
        };
    }

    fn frame(s: *Shared, payload: []const u8) void {
        const a = s.arena.allocator();
        const message = wire.decode(a, payload) catch {
            debug_trace.logf("mcp", "shared server frame dropped kind=unknown reason=malformed", .{});
            return;
        };
        const said = switch (message) {
            .owner => |from_owner| from_owner,
            .client => {
                debug_trace.logf("mcp", "shared server frame dropped kind=client reason=wrong direction", .{});
                return;
            },
        };
        switch (said) {
            .welcome => {},
            .phase => |update| {
                const i = s.indexByKey(update.key) orelse {
                    debug_trace.logf("mcp", "shared server frame dropped kind=phase reason=unknown key", .{});
                    return;
                };
                const slot = &s.slots.items[i];
                slot.phase = update.phase;
                // The runtime ends tool waiters and checks logins on a phase
                // event, so a failed start must reach it, not just the slot.
                s.appendPending(.{ .server = slot.name, .kind = .{ .phase = update.phase } });
            },
            .status => |update| {
                const i = s.indexByKey(update.key) orelse {
                    debug_trace.logf("mcp", "shared server frame dropped kind=status reason=unknown key", .{});
                    return;
                };
                const slot = &s.slots.items[i];
                slot.phase = update.phase;
                replace(s.gpa, &slot.version, update.version);
                replace(s.gpa, &slot.last_error, update.last_error);
                replace(s.gpa, &slot.stderr_tail, update.stderr_tail);
                replace(s.gpa, &slot.instructions, update.instructions);
                slot.exit = if (update.exit_code) |code| .{ .code = code } else if (update.exit_signal) |signal| .{ .signal = signal } else null;
                replace(s.gpa, &slot.stray_line, update.stray_line);
                // The words of a refused list stand until an accepted one
                // clears them, in a status as in a listing frame.
                replace(s.gpa, &slot.list_refusal, update.list_refusal);
                slot.tools_pending = update.tools_pending;
            },
            .tools => |page| {
                const i = s.indexByKey(page.key) orelse {
                    debug_trace.logf("mcp", "shared server frame dropped kind=tools reason=unknown key", .{});
                    return;
                };
                const slot = &s.slots.items[i];
                // Why the owner refused the list comes with the list it
                // answered: a refusal replaces the words, an accepted list
                // clears them, as the owner's status does.
                replace(s.gpa, &slot.list_refusal, page.list_refusal);
                slot.tools_pending = false;
                // A listing replaces the list, even with none: an old list
                // must not outlive the server saying it has no tools. A
                // listing fx could not read, or could not keep, changes
                // nothing: the last accepted list stays in place.
                if (page.ok) {
                    slot.tools_store.discard();
                    // The wire carries the raw tool objects; a page is a
                    // `tools/list` result, so wrap them as one.
                    const result = fmt_rt.allocPrint(a, "{{\"tools\":{s}}}", .{page.tools}) catch null;
                    const parsed = if (result) |text| tools.parsePage(text) catch null else null;
                    if (parsed) |parsed_page| {
                        if (slot.tools_store.addPage(s.gpa, parsed_page)) |_| {
                            slot.tools_store.publish();
                            slot.tools_known = true;
                            slot.dropped = page.dropped;
                        } else |err| {
                            // Only out of memory fails here; the session keeps
                            // the list it had.
                            debug_trace.logf("mcp", "shared tool list dropped server={s} reason=out of memory err={s}", .{ slot.name, @errorName(err) });
                        }
                    } else {
                        debug_trace.logf("mcp", "shared tool list dropped server={s} reason=unreadable page", .{slot.name});
                    }
                }
                slot.needing = false;
                // A newer tool list sits after any earlier queued `tools_stale`,
                // so a subsequent `tools_stale` must still be queued after it.
                slot.tools_stale_index = null;
                s.appendPending(.{ .server = slot.name, .kind = .{ .server = .{ .tools = .{ .ok = page.ok, .fresh = page.fresh, .needs_auth = page.needs_auth } } } });
            },
            .called => |called| {
                const i = s.calls.get(called.id) orelse {
                    debug_trace.logf("mcp", "shared server frame dropped kind=called reason=unknown call id={d}", .{called.id});
                    return;
                };
                _ = s.calls.swapRemove(called.id);
                const slot = &s.slots.items[i];
                var answer: ?tools.Call = null;
                var unreadable = false;
                if (called.answer) |text| {
                    if (json_decode.parseFromSlice(tools.Call, a, text, .{})) |parsed| {
                        answer = parsed.value;
                    } else |err| {
                        // The owner's answer is this build's own JSON, so this
                        // is a broken frame: the call ends as malformed now
                        // rather than waiting out its deadline.
                        debug_trace.logf("mcp", "shared call answer dropped server={s} reason=malformed answer err={s}", .{ slot.name, @errorName(err) });
                        unreadable = true;
                    }
                }
                s.appendPending(.{
                    .server = slot.name,
                    .kind = .{
                        .called = .{
                            .call = handle_base | called.id,
                            .outcome = if (unreadable) .malformed else called.outcome,
                            .maybe_ran = if (unreadable) true else called.maybe_ran,
                            .timed_out = called.timed_out,
                            .answer = answer,
                            .oversized = called.oversized,
                            .refused_bytes = called.refused_bytes,
                            .refused_body = called.refused_body,
                            // Why the owner's engine lost it, when it did.
                            .lost_why = called.lost_why,
                        },
                    },
                });
            },
            .progress => |progress| {
                const i = s.calls.get(progress.id) orelse {
                    debug_trace.logf("mcp", "shared server frame dropped kind=progress reason=unknown call id={d}", .{progress.id});
                    return;
                };
                s.appendPending(.{ .server = s.slots.items[i].name, .kind = .{ .progress = .{
                    .call = handle_base | progress.id,
                    .progress = progress.progress,
                    .total = progress.total,
                    .message = progress.message,
                } } });
            },
            .input => |input| {
                const i = s.calls.get(input.id) orelse {
                    debug_trace.logf("mcp", "shared server frame dropped kind=input reason=unknown call id={d}", .{input.id});
                    return;
                };
                const parsed = json_decode.parseFromSlice([]mcp.mrtr.Request, a, input.requests, .{}) catch {
                    debug_trace.logf("mcp", "shared server frame dropped kind=input reason=malformed requests", .{});
                    return;
                };
                s.appendPending(.{ .server = s.slots.items[i].name, .kind = .{ .input = .{
                    .call = handle_base | input.id,
                    .requests = parsed.value,
                } } });
            },
            .question => |question| {
                const i = s.indexByKey(question.key) orelse {
                    debug_trace.logf("mcp", "shared server frame dropped kind=question reason=unknown key", .{});
                    return;
                };
                s.appendPending(.{ .server = s.slots.items[i].name, .kind = .{ .server = .{ .elicit = .{
                    .id = .{ .slot = question.slot, .n = question.n },
                    .params = question.params,
                    .required = question.required,
                } } } });
            },
            .elicitation_complete => |done| {
                const i = s.indexByKey(done.key) orelse {
                    debug_trace.logf("mcp", "shared server frame dropped kind=elicitation_complete reason=unknown key", .{});
                    return;
                };
                s.appendPending(.{ .server = s.slots.items[i].name, .kind = .{ .server = .{ .elicitation_complete = done.slot } } });
            },
            .elicit_withdrawn => |gone| {
                const i = s.indexByKey(gone.key) orelse {
                    debug_trace.logf("mcp", "shared server frame dropped kind=elicit_withdrawn reason=unknown key", .{});
                    return;
                };
                s.appendPending(.{ .server = s.slots.items[i].name, .kind = .{ .server = .{ .elicit_withdrawn = gone.slot } } });
            },
            .stopped_idle => |stopped| {
                const i = s.indexByKey(stopped.key) orelse {
                    debug_trace.logf("mcp", "shared server frame dropped kind=stopped_idle reason=unknown key", .{});
                    return;
                };
                s.appendPending(.{ .server = s.slots.items[i].name, .kind = .stopped_idle });
            },
            .tools_stale => |stale| {
                const i = s.indexByKey(stale.key) orelse {
                    debug_trace.logf("mcp", "shared server frame dropped kind=tools_stale reason=unknown key", .{});
                    return;
                };
                const slot = &s.slots.items[i];
                if (slot.tools_stale_index) |idx| {
                    if (idx >= s.pending_head) return;
                    slot.tools_stale_index = null;
                }
                const idx = s.pending.items.len;
                s.appendPending(.{ .server = slot.name, .kind = .{ .server = .tools_stale } });
                if (s.pending.items.len > idx) slot.tools_stale_index = idx;
            },
            .refused => |refused| {
                // One request refused: a call ends as one the server never
                // got, and a key stops sharing, so the session runs that one
                // server itself and every other key keeps working.
                if (refused.call) |id| {
                    const i = s.calls.get(id) orelse {
                        debug_trace.logf("mcp", "shared refusal dropped reason=unknown call id={d}", .{id});
                        return;
                    };
                    _ = s.calls.swapRemove(id);
                    const slot = &s.slots.items[i];
                    s.appendPending(.{ .server = slot.name, .kind = .{ .called = .{
                        .call = handle_base | id,
                        .outcome = .transport_failed,
                        .maybe_ran = false,
                        .timed_out = false,
                        .answer = null,
                    } } });
                    return;
                }
                const key = refused.key orelse {
                    debug_trace.logf("mcp", "shared refusal dropped reason=unknown key reason={s}", .{@tagName(refused.reason)});
                    return;
                };
                const i = s.indexByKey(key) orelse {
                    debug_trace.logf("mcp", "shared refusal dropped reason=unknown key", .{});
                    return;
                };
                s.refuseToSession(&s.slots.items[i]);
            },
            // Only `fx mcp list` peeks, on a connection of its own.
            .peeked => debug_trace.logf("mcp", "shared server frame dropped kind=peeked reason=not asked", .{}),
        }
    }

    /// The server stops sharing: the runtime takes its name from `refused`
    /// and runs it in the session from then on.
    fn refuseToSession(s: *Shared, slot: *Slot) void {
        slot.refused = true;
        slot.registered = false;
        slot.needing = false;
        slot.tools_pending = false;
        // The session lists it from now on: no heal waits for it.
        slot.relist = false;
        const name = s.gpa.dupe(u8, slot.name) catch |err| {
            debug_trace.logf("mcp", "shared refusal dropped server={s} reason=out of memory err={s}", .{ slot.name, @errorName(err) });
            return;
        };
        s.refused.append(s.gpa, name) catch |err| {
            s.gpa.free(name);
            debug_trace.logf("mcp", "shared refusal dropped server={s} reason=out of memory err={s}", .{ slot.name, @errorName(err) });
        };
    }

    fn indexByKey(s: *Shared, key: share_key.Key) ?usize {
        for (s.slots.items, 0..) |slot, i| if (std.mem.eql(u8, &slot.key, &key)) return i;
        return null;
    }

    pub fn deinit(s: *Shared) void {
        s.client.deinit();
        for (s.refused.items) |name| s.gpa.free(name);
        s.refused.deinit(s.gpa);
        for (s.slots.items) |*slot| {
            slot.tools_store.deinit(s.gpa);
            if (slot.version) |v| s.gpa.free(v);
            if (slot.last_error) |v| s.gpa.free(v);
            if (slot.stderr_tail) |v| s.gpa.free(v);
            if (slot.instructions) |v| s.gpa.free(v);
            if (slot.list_refusal) |v| s.gpa.free(v);
            if (slot.stray_line) |v| s.gpa.free(v);
        }
        s.slots.deinit(s.gpa);
        s.calls.deinit(s.gpa);
        s.pending.deinit(s.gpa);
        s.arena.deinit();
    }
};

fn sharedId(handle: engine.Handle) ?u32 {
    if (handle & handle_base == 0) return null;
    return @intCast(handle & (handle_base - 1));
}

/// Replaces a slot's text, freeing what it held: a status frame may come
/// many times for one server.
fn replace(gpa: Allocator, field: *?[]u8, text: ?[]const u8) void {
    const next = dupOrNull(gpa, text);
    if (field.*) |old| gpa.free(old);
    field.* = next;
}

fn dupOrNull(gpa: Allocator, text: ?[]const u8) ?[]u8 {
    const value = text orelse return null;
    return gpa.dupe(u8, value) catch null;
}

/// The engine config as the owner's register message carries it.
fn wireConfig(a: Allocator, config: engine.Config) Allocator.Error!wire.ServerConfig {
    const stdio = config.transport.stdio;
    var env: collections.List(wire.ServerConfig.Entry) = .empty;
    if (stdio.environ_map) |map| {
        var it = map.iterator();
        // check_alloc_literals: `a` is `arena.allocator()` in this function's only caller.
        while (it.next()) |entry| try env.append(a, .{ .name = try a.dupe(u8, entry.key_ptr.*), .value = try a.dupe(u8, entry.value_ptr.*) });
    }
    // check_alloc_literals: `a` is `arena.allocator()` in this function's only caller.
    return .{
        .argv = try a.dupe([]const u8, stdio.argv),
        .env = env.items,
        .cwd = if (stdio.cwd) |cwd| try a.dupe(u8, cwd) else null,
        .timeouts = if (config.timeouts) |t| .{
            .start_ms = t.start_ms,
            .idle_ms = t.idle_ms,
            .hard_ms = t.hard_ms,
            .reset_idle_on_progress = t.reset_idle_on_progress,
            .refresh_ms = t.refresh_ms,
            .refused_ms = t.refused_ms,
        } else null,
        // check_alloc_literals: `a` is `arena.allocator()` in this function's only caller.
        .auth = .{
            .client_id = if (config.auth.client_id) |v| try a.dupe(u8, v) else null,
            .client_secret = if (config.auth.client_secret) |v| try a.dupe(u8, v) else null,
            .client_metadata_url = if (config.auth.client_metadata_url) |v| try a.dupe(u8, v) else null,
            .resource = if (config.auth.resource) |v| try a.dupe(u8, v) else null,
            .scopes = if (config.auth.scopes) |v| try a.dupe(u8, v) else null,
            .client_name = try a.dupe(u8, config.auth.client_name),
        },
    };
}

const testing = std.testing;
const owner = @import("owner.zig");
const fake_server = @import("fake_server.zig");

/// Removes a test's folder. Cleanup only: a folder that won't go leaves
/// nothing the test asserts on, and the system clears /tmp.
fn removeTestDir(path: []const u8) void {
    std.Io.Dir.cwd().deleteTree(testing.io, path) catch {}; // Cleanup only: nothing the test asserts on depends on the folder.
}

fn shortHome(alloc: Allocator, tag: []const u8) ![]u8 {
    const path = try fmt_rt.allocPrint(alloc, "/tmp/fx-shared-{s}-{d}", .{ tag, std.c.getpid() });
    removeTestDir(path);
    try std.Io.Dir.cwd().createDir(testing.io, path, .fromMode(0o700));
    return path;
}

fn serveOnThread(io: std.Io, gpa: Allocator, home: []const u8, stop: *std.atomic.Value(bool)) void {
    // An owner that ends with an error is what a test's stop asks for; the
    // test fails on the state it checks, not on this thread.
    owner.serve(io, gpa, home, stop, owner.test_client_version) catch {};
}

fn waitForSocket(alloc: Allocator, home: []const u8) ![]u8 {
    const path = try owner.socketPathForTest(alloc, home);
    errdefer alloc.free(path);
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 5_000;
    while (std.Io.Clock.awake.now(testing.io).toMilliseconds() < deadline) {
        const address = std.Io.net.UnixAddress.init(path) catch return error.NameTooLong;
        if (address.connect(testing.io)) |stream| {
            stream.close(testing.io);
            return path;
        } else |_| {
            // Polls for the socket the test's owner thread is opening.
            testing.io.sleep(.fromMilliseconds(20), .awake) catch {};
        }
    }
    return error.SocketNeverAppeared;
}

/// Welcomes one client and holds the connection: the test feeds the frames
/// after the welcome and sets `stop` when it is done with it, so no owner or
/// server process runs for it.
fn welcomingOwner(io: std.Io, path: []const u8, stop: *std.Io.Event) void {
    const address = std.Io.net.UnixAddress.init(path) catch return;
    var server = address.listen(io, .{}) catch return;
    defer server.deinit(io);
    // The first connection is `waitForSocket`'s probe for the socket: it sends
    // nothing and is closed here, so the next one is the client's.
    const probe = server.accept(io) catch return;
    probe.close(io);
    const stream = server.accept(io) catch return;
    defer stream.close(io);
    var storage: [256]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&storage);
    const welcome: wire.OwnerMessage = .{ .welcome = .{ .owner = 1 } };
    const frame = wire.encode(fixed.allocator(), welcome) catch return;
    var buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    writer.interface.writeAll(frame) catch return;
    writer.interface.flush() catch return;
    stop.waitUncancelable(io);
}

fn wakeNothing(_: *anyopaque) void {}

fn wakeEvent(context: *anyopaque) void {
    const event: *std.Io.Event = @ptrCast(@alignCast(context));
    event.set(testing.io);
}

/// Waits for `client.isClosed()` using its `Wake` event. Resets `woken` before
/// `isClosed()` so a wake from `markClosed` (which sets `closed` under mutex
/// before calling `wake`) cannot be lost (RULES.md R7.3).
fn waitClosed(client: *owner_client.Client, woken: *std.Io.Event, limit_ms: i64) !void {
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + limit_ms;
    while (true) {
        woken.reset();
        if (client.isClosed()) return;
        const left = deadline - std.Io.Clock.awake.now(testing.io).toMilliseconds();
        if (left <= 0) return error.ClientNeverClosed;
        woken.waitTimeout(testing.io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(left) } }) catch {};
    }
}

/// Waits until the fake server records at least one "slow" call.
/// Kept sleep: the fake server is a separate `sh` process that appends to a file.
fn waitForSlowCall(fixture: *const fake_server.Fixture) !void {
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 10_000;
    while (fixture.slowCalls() == 0) {
        if (std.Io.Clock.awake.now(testing.io).toMilliseconds() > deadline) return error.CallNeverReachedServer;
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
}

fn sharedFor(alloc: Allocator, home: []const u8, woken: *u8) !Shared {
    return Shared.init(.{
        .io = testing.io,
        .gpa = alloc,
        .fx_home = home,
        .spawn_owner = false,
        .wake = .{ .context = woken, .wake = wakeNothing },
    });
}

/// The next event for `name`, whatever it is, or null at the deadline.
fn takeFor(s: *Shared, name: []const u8, deadline_ms: i64) ?engine.Event {
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + deadline_ms;
    while (std.Io.Clock.awake.now(testing.io).toMilliseconds() < deadline) {
        if (s.take()) |event| {
            if (std.mem.eql(u8, event.server, name)) return event;
        } else {
            // Polls for the next event from the owner, bounded above.
            testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }
    return null;
}

fn takeTools(s: *Shared, name: []const u8) !bool {
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 10_000;
    while (std.Io.Clock.awake.now(testing.io).toMilliseconds() < deadline) {
        const event = takeFor(s, name, 200) orelse continue;
        switch (event.kind) {
            .server => |server| switch (server) {
                .tools => |tools_event| return tools_event.ok,
                else => {},
            },
            else => {},
        }
    }
    return error.NoToolsEvent;
}

fn takeCalled(s: *Shared, name: []const u8, handle: engine.Handle) !engine.Event {
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 10_000;
    while (std.Io.Clock.awake.now(testing.io).toMilliseconds() < deadline) {
        const event = takeFor(s, name, 200) orelse continue;
        switch (event.kind) {
            .called => |called| if (called.call == handle) return event,
            else => {},
        }
    }
    return error.NoCalledEvent;
}

fn resultContent(event: engine.Event) ![]const u8 {
    return switch (event.kind.called.answer.?) {
        .result => |result| result.content,
        else => error.NotAResult,
    };
}

fn pidOf(content: []const u8) ![]const u8 {
    const at = std.mem.find(u8, content, "pid=") orelse return error.NoPid;
    const rest = content[at + 4 ..];
    const end = std.mem.findNone(u8, rest, "0123456789") orelse rest.len;
    return rest[0..end];
}

test "a shared server lists its tools through the owner" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "tools");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveOnThread, .{ testing.io, alloc, home, &stop });
    var joined = false;
    defer if (!joined) {
        stop.store(true, .release);
        thread.join();
    };
    const path = try waitForSocket(alloc, home);
    defer alloc.free(path);

    var woken: u8 = 0;
    var shared = try sharedFor(alloc, home, &woken);
    defer shared.deinit();
    const argv = [_][]const u8{fixture.server};
    try shared.add("fake", .{ .name = "fake", .transport = .{ .stdio = .{ .argv = &argv } }, .timeouts = .{ .start_ms = 15_000 } });
    try shared.needTools("fake");
    try testing.expect(try takeTools(&shared, "fake"));
    try testing.expect(shared.toolList("fake").find("echo") != null);
    // Every pending event is taken before the phase is read: a status frame
    // can arrive after the tool list.
    while (shared.take()) |_| {}
    try testing.expectEqual(engine.Phase.ready, shared.status("fake").phase);

    stop.store(true, .release);
    thread.join();
    joined = true;
}

/// Feeds one owner message to a shared adapter as the frame the owner writes.
fn feedOwner(s: *Shared, a: Allocator, message: wire.OwnerMessage) !void {
    const encoded = try wire.encode(a, message);
    s.frame(encoded[wire.header_bytes..]);
}

test "a refused tool list's words reach this session's status, and an accepted list clears them" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "refusal");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    var woken: u8 = 0;
    var shared = try sharedFor(alloc, home, &woken);
    defer shared.deinit();
    const argv = [_][]const u8{"true"};
    try shared.add("fake", .{ .name = "fake", .transport = .{ .stdio = .{ .argv = &argv } } });
    const key = shared.slots.items[0].key;
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    // The owner answers a list it refused: the words come with the list, so a
    // session says why fx refused it, as one that runs the server itself does.
    const refused: wire.OwnerMessage = .{ .tools = .{ .key = key, .ok = false, .fresh = false, .needs_auth = false, .list_refusal = "\"tools\" is not a list" } };
    try feedOwner(&shared, a, refused);
    try testing.expectEqualStrings("\"tools\" is not a list", shared.status("fake").list_refusal.?);

    // A status carries them too, for a session that never asked for the list.
    const refusing: wire.OwnerMessage = .{ .status = .{ .key = key, .phase = .ready, .list_refusal = "a field is written twice" } };
    try feedOwner(&shared, a, refusing);
    try testing.expectEqualStrings("a field is written twice", shared.status("fake").list_refusal.?);

    // A list it accepted clears them.
    const accepted: wire.OwnerMessage = .{ .tools = .{ .key = key, .ok = true, .fresh = true, .needs_auth = false, .tools = "[]" } };
    try feedOwner(&shared, a, accepted);
    try testing.expectEqual(@as(?[]const u8, null), shared.status("fake").list_refusal);
}

test "a shared server that waits for its first tool list shows as pending until the list comes or the owner goes" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "pending");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    var woken: u8 = 0;
    var shared = try sharedFor(alloc, home, &woken);
    defer shared.deinit();
    const argv = [_][]const u8{"true"};
    try shared.add("fake", .{ .name = "fake", .transport = .{ .stdio = .{ .argv = &argv } } });
    const key = shared.slots.items[0].key;
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expect(!shared.status("fake").tools_pending);
    try feedOwner(&shared, a, .{ .status = .{ .key = key, .phase = .ready, .tools_pending = true } });
    try testing.expect(shared.status("fake").tools_pending);
    // The list comes: nothing waits any more.
    try feedOwner(&shared, a, .{ .tools = .{ .key = key, .ok = true, .fresh = true, .needs_auth = false, .tools = "[]" } });
    try testing.expect(!shared.status("fake").tools_pending);

    // The owner goes while the list is on its way: the listing ends with it.
    try feedOwner(&shared, a, .{ .status = .{ .key = key, .phase = .ready, .tools_pending = true } });
    try testing.expect(shared.status("fake").tools_pending);
    shared.client.close();
    while (shared.take()) |_| {}
    try testing.expect(!shared.status("fake").tools_pending);
}

test "a shared server the owner refuses stops showing its tool list as pending" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "refusedpending");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    var woken: u8 = 0;
    var shared = try sharedFor(alloc, home, &woken);
    defer shared.deinit();
    const argv = [_][]const u8{"true"};
    try shared.add("fake", .{ .name = "fake", .transport = .{ .stdio = .{ .argv = &argv } } });
    const key = shared.slots.items[0].key;
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    try feedOwner(&shared, a, .{ .status = .{ .key = key, .phase = .ready, .tools_pending = true } });
    try testing.expect(shared.status("fake").tools_pending);
    // The session runs the server itself from now on: the owner's listing is
    // none of its business any more.
    try feedOwner(&shared, a, .{ .refused = .{ .reason = .too_many_keys, .key = key } });
    try testing.expect(!shared.status("fake").tools_pending);
}

test "a tools page fx cannot read leaves the last good list in place, and the list stays known" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "badpage");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    var woken: u8 = 0;
    var shared = try sharedFor(alloc, home, &woken);
    defer shared.deinit();
    const argv = [_][]const u8{"true"};
    try shared.add("fake", .{ .name = "fake", .transport = .{ .stdio = .{ .argv = &argv } } });
    const key = shared.slots.items[0].key;
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    // No list yet, and a refused one is none: the status knows no count.
    try testing.expect(!shared.status("fake").tools_known);
    try feedOwner(&shared, a, .{ .tools = .{ .key = key, .ok = false, .fresh = false, .needs_auth = false, .list_refusal = "\"tools\" is not a list" } });
    try testing.expect(!shared.status("fake").tools_known);

    // A list the owner accepted.
    const good: wire.OwnerMessage = .{ .tools = .{ .key = key, .ok = true, .fresh = true, .needs_auth = false, .tools = "[{\"name\":\"echo\",\"inputSchema\":{\"type\":\"object\"}}]" } };
    try feedOwner(&shared, a, good);
    try testing.expectEqual(@as(usize, 1), shared.toolList("fake").len());
    try testing.expect(shared.status("fake").tools_known);

    // A page that is no tool list at all: the list it had stays.
    const bad: wire.OwnerMessage = .{ .tools = .{ .key = key, .ok = true, .fresh = true, .needs_auth = false, .tools = "7" } };
    try feedOwner(&shared, a, bad);
    try testing.expectEqual(@as(usize, 1), shared.toolList("fake").len());

    // So does a page whose tools are not listed as one.
    const worse: wire.OwnerMessage = .{ .tools = .{ .key = key, .ok = true, .fresh = true, .needs_auth = false, .tools = "{\"name\":\"echo\"}" } };
    try feedOwner(&shared, a, worse);
    try testing.expectEqual(@as(usize, 1), shared.toolList("fake").len());

    // An accepted empty list does replace it: the server said it has none.
    const empty: wire.OwnerMessage = .{ .tools = .{ .key = key, .ok = true, .fresh = true, .needs_auth = false, .tools = "[]" } };
    try feedOwner(&shared, a, empty);
    try testing.expectEqual(@as(usize, 0), shared.toolList("fake").len());
    // A list of no tools is a known list; the server going idle changes neither.
    try feedOwner(&shared, a, .{ .phase = .{ .key = key, .phase = .idle } });
    try testing.expect(shared.status("fake").tools_known);
    try testing.expectEqual(@as(usize, 0), shared.status("fake").tools);
}

test "a call in flight when the connection closes ends as lost, and its server registers again on the next owner" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "redial");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var stop = std.atomic.Value(bool).init(false);
    const first_owner = try std.Thread.spawn(.{}, serveOnThread, .{ testing.io, alloc, home, &stop });
    var first_joined = false;
    defer if (!first_joined) {
        stop.store(true, .release);
        first_owner.join();
    };
    const path = try waitForSocket(alloc, home);
    defer alloc.free(path);

    var woken: std.Io.Event = .unset;
    var shared = try Shared.init(.{
        .io = testing.io,
        .gpa = alloc,
        .fx_home = home,
        .spawn_owner = false,
        .wake = .{ .context = &woken, .wake = wakeEvent },
    });
    defer shared.deinit();
    const argv = [_][]const u8{fixture.server};
    // Two servers with two keys, so the second one's registration can come
    // after the connection that carried the first one's call is gone.
    try shared.add("a", .{ .name = "a", .transport = .{ .stdio = .{ .argv = &argv } }, .timeouts = .{ .start_ms = 15_000 } });
    try shared.add("b", .{ .name = "b", .transport = .{ .stdio = .{ .argv = &argv } }, .timeouts = .{ .start_ms = 15_000 } });
    try shared.needTools("a");
    try testing.expect(try takeTools(&shared, "a"));

    // A call that never answers, so it is in flight when the owner goes.
    const handle = try shared.call("a", "slow", "{}");
    try waitForSlowCall(&fixture);

    // The owner goes away with the call in flight.
    stop.store(true, .release);
    first_owner.join();
    first_joined = true;
    try waitClosed(&shared.client, &woken, 5_000);

    // A new owner serves the same fx home.
    var stop_next = std.atomic.Value(bool).init(false);
    const next_owner = try std.Thread.spawn(.{}, serveOnThread, .{ testing.io, alloc, home, &stop_next });
    defer {
        stop_next.store(true, .release);
        next_owner.join();
    }
    const next_path = try waitForSocket(alloc, home);
    alloc.free(next_path);

    // The session asks for the other server first: the closed connection is
    // taken in before it registers, so this slot's call ends now.
    try shared.needTools("b");
    var ended = false;
    for (0..100) |_| {
        const event = takeFor(&shared, "a", 200) orelse continue;
        if (event.kind != .called) continue;
        if (event.kind.called.call != handle) continue;
        ended = event.kind.called.outcome == .lost;
        break;
    }
    try testing.expect(ended);

    // The first server registers again on the new owner, which lists it.
    try shared.needTools("a");
    try testing.expect(try takeTools(&shared, "a"));
}

test "a call through the owner answers, and two sessions get one process" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "call");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveOnThread, .{ testing.io, alloc, home, &stop });
    defer {
        stop.store(true, .release);
        thread.join();
    }
    const path = try waitForSocket(alloc, home);
    defer alloc.free(path);

    var woken_a: u8 = 0;
    var woken_b: u8 = 0;
    var first = try sharedFor(alloc, home, &woken_a);
    defer first.deinit();
    var second = try sharedFor(alloc, home, &woken_b);
    defer second.deinit();
    const argv = [_][]const u8{fixture.server};
    try first.add("fake", .{ .name = "fake", .transport = .{ .stdio = .{ .argv = &argv } }, .timeouts = .{ .start_ms = 15_000 } });
    try second.add("fake", .{ .name = "fake", .transport = .{ .stdio = .{ .argv = &argv } }, .timeouts = .{ .start_ms = 15_000 } });
    const first_call = try first.call("fake", "echo", "{\"text\":\"pid\"}");
    const first_event = try takeCalled(&first, "fake", first_call);
    const second_call = try second.call("fake", "echo", "{\"text\":\"pid\"}");
    const second_event = try takeCalled(&second, "fake", second_call);
    try testing.expectEqualStrings(try pidOf(try resultContent(first_event)), try pidOf(try resultContent(second_event)));
}

test "an owner that goes away ends a call in flight as lost" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "lost");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveOnThread, .{ testing.io, alloc, home, &stop });
    var joined = false;
    defer if (!joined) {
        stop.store(true, .release);
        thread.join();
    };
    const path = try waitForSocket(alloc, home);
    defer alloc.free(path);

    var woken: u8 = 0;
    var shared = try sharedFor(alloc, home, &woken);
    defer shared.deinit();
    const argv = [_][]const u8{fixture.server};
    try shared.add("fake", .{ .name = "fake", .transport = .{ .stdio = .{ .argv = &argv } }, .timeouts = .{ .start_ms = 15_000 } });
    const handle = try shared.call("fake", "echo", "{\"text\":\"slow\"}");
    // Wait until the call reaches the fake server before stopping the owner.
    try waitForSlowCall(&fixture);
    stop.store(true, .release);
    thread.join();
    joined = true;

    const event = try takeCalled(&shared, "fake", handle);
    try testing.expectEqual(engine.Outcome.lost, event.kind.called.outcome);
    try testing.expect(event.kind.called.maybe_ran);
}

test "a refused call ends as never run, and the other calls stay in flight" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "refcall");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    const run = try std.Io.Dir.path.join(alloc, &.{ home, owner.run_dir_name });
    defer alloc.free(run);
    try std.Io.Dir.cwd().createDir(testing.io, run, .fromMode(0o700));
    const path = try owner.socketPathForTest(alloc, home);
    defer alloc.free(path);
    var stop: std.Io.Event = .unset;
    const thread = try std.Thread.spawn(.{}, welcomingOwner, .{ testing.io, path, &stop });
    var joined = false;
    defer if (!joined) {
        stop.set(testing.io);
        thread.join();
    };
    const socket = try waitForSocket(alloc, home);
    alloc.free(socket);

    var woken: u8 = 0;
    var shared = try sharedFor(alloc, home, &woken);
    defer shared.deinit();
    const argv = [_][]const u8{"true"};
    try shared.add("fake", .{ .name = "fake", .transport = .{ .stdio = .{ .argv = &argv } } });
    const key = shared.slots.items[0].key;

    // Two calls are in flight on the one shared server.
    const first = try shared.call("fake", "slow", "{}");
    const second = try shared.call("fake", "slow", "{}");
    try testing.expectEqual(@as(usize, 2), shared.calls.count());

    // The owner refuses the first: it ends as a call that never went out.
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const refused: wire.OwnerMessage = .{ .refused = .{ .reason = .too_many_calls, .key = key, .call = sharedId(first).? } };
    try feedOwner(&shared, a, refused);
    const ended = try takeCalled(&shared, "fake", first);
    try testing.expectEqual(engine.Outcome.transport_failed, ended.kind.called.outcome);
    try testing.expect(!ended.kind.called.maybe_ran);
    try testing.expect(!ended.kind.called.timed_out);
    try testing.expect(ended.kind.called.answer == null);

    // The other call is still in flight, and ends normally when its frame comes.
    try testing.expectEqual(@as(usize, 1), shared.calls.count());
    try testing.expect(shared.calls.get(sharedId(second).?) != null);
    const answered: wire.OwnerMessage = .{ .called = .{
        .id = sharedId(second).?,
        .outcome = .result,
        .maybe_ran = true,
        .timed_out = false,
    } };
    try feedOwner(&shared, a, answered);
    const done = try takeCalled(&shared, "fake", second);
    try testing.expectEqual(engine.Outcome.result, done.kind.called.outcome);
    try testing.expectEqual(@as(usize, 0), shared.calls.count());

    // A refused call is not a refused key: this server stays the shared one.
    try testing.expect(shared.slots.items[0].registered);
    try testing.expect(!shared.slots.items[0].refused);
    try testing.expect(shared.nextRefused() == null);

    stop.set(testing.io);
    thread.join();
    joined = true;
}

/// A session whose owner went away while server `a` was ready and `b` had
/// never started: its reader saw the connection end, and the session took
/// the loss in, so `a` waits to list again and a heal waits to rejoin.
fn lostWithOneReady(alloc: Allocator, home: []const u8, woken: *u8) !Shared {
    var shared = try sharedFor(alloc, home, woken);
    errdefer shared.deinit();
    const argv = [_][]const u8{"/bin/true"};
    try shared.add("a", .{ .name = "a", .transport = .{ .stdio = .{ .argv = &argv } } });
    try shared.add("b", .{ .name = "b", .transport = .{ .stdio = .{ .argv = &argv } } });
    shared.slots.items[0].phase = .ready;
    shared.client.closed = true;
    shared.handleDisconnect();
    try testing.expect(shared.slots.items[0].relist);
    try testing.expect(!shared.slots.items[1].relist);
    try testing.expect(shared.heal != null);
    return shared;
}

test "removing the last server that waits to list again ends the heal, so no owner is joined for the rest" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "heal-remove");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    var woken: u8 = 0;
    var shared = try lostWithOneReady(alloc, home, &woken);
    defer shared.deinit();
    // A config reload drops `a`; `b` stays, but it never waited to list.
    shared.remove("a");
    try testing.expectEqual(@as(?owner_heal.Heal, null), shared.heal);
    try testing.expectEqual(@as(?i64, null), shared.waitMs());
    shared.driveConnect();
    try testing.expect(!shared.client.isConnecting());
}

test "a server handed to the session after a failed rejoin ends the heal once no other server waits for it" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "heal-refuse");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    var woken: u8 = 0;
    var shared = try lostWithOneReady(alloc, home, &woken);
    defer shared.deinit();
    // A call needs `a` while the heal's try runs, and the try finds no
    // owner: `a` runs in the session from now on, as the runtime's
    // `runHere` takes it from the refused list and removes its slot.
    shared.heal = shared.heal.?.tried();
    shared.slots.items[0].want_need = true;
    shared.afterConnect(.unavailable);
    const refused = shared.nextRefused() orelse return error.NotHandedToSession;
    defer alloc.free(refused);
    try testing.expectEqualStrings("a", refused);
    try testing.expectEqual(@as(?owner_heal.Heal, null), shared.heal);
    shared.remove("a");
    try testing.expectEqual(@as(?owner_heal.Heal, null), shared.heal);
    try testing.expectEqual(@as(?i64, null), shared.waitMs());
    shared.driveConnect();
    try testing.expect(!shared.client.isConnecting());
}

test "a tools_stale frame queues a server tools_stale event for its slot and ignores unknown keys" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "tools-stale");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    var woken: u8 = 0;
    var shared = try sharedFor(alloc, home, &woken);
    defer shared.deinit();
    const argv = [_][]const u8{"/bin/true"};
    try shared.add("a", .{ .name = "a", .transport = .{ .stdio = .{ .argv = &argv } } });
    const known_key = shared.slots.items[0].key;
    const unknown_key: share_key.Key = @splat('f');

    const unknown_frame = try wire.encode(alloc, wire.OwnerMessage{ .tools_stale = .{ .key = unknown_key } });
    defer alloc.free(unknown_frame);
    shared.frame(unknown_frame[wire.header_bytes..]);
    try testing.expect(shared.take() == null);

    const known_frame = try wire.encode(alloc, wire.OwnerMessage{ .tools_stale = .{ .key = known_key } });
    defer alloc.free(known_frame);
    shared.frame(known_frame[wire.header_bytes..]);
    const event = shared.take() orelse return error.MissingToolsStaleEvent;
    try testing.expectEqualStrings("a", event.server);
    try testing.expect(event.kind == .server and event.kind.server == .tools_stale);
    try testing.expect(shared.take() == null);

    // A burst of `tools_stale` frames deduplicates to one pending entry in O(1).
    for (0..10_000) |_| shared.frame(known_frame[wire.header_bytes..]);
    try testing.expectEqual(@as(usize, 1), shared.pending.items.len - shared.pending_head);
    try testing.expect(shared.take() != null);
    try testing.expect(shared.take() == null);
    try testing.expectEqual(@as(usize, 0), shared.pending_head);

    // An intervening `tools` frame allows a following `tools_stale` to queue while keeping order.
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    try feedOwner(&shared, a, .{ .tools_stale = .{ .key = known_key } });
    try feedOwner(&shared, a, .{ .tools_stale = .{ .key = known_key } });
    try feedOwner(&shared, a, .{ .tools = .{ .key = known_key, .ok = true, .fresh = true, .needs_auth = false, .tools = "[]" } });
    try feedOwner(&shared, a, .{ .tools_stale = .{ .key = known_key } });
    try feedOwner(&shared, a, .{ .tools_stale = .{ .key = known_key } });
    const first = shared.take() orelse return error.MissingToolsStaleEvent;
    try testing.expect(first.kind == .server and first.kind.server == .tools_stale);
    // Feeding another `tools_stale` while the trailing one is still pending is ignored.
    try feedOwner(&shared, a, .{ .tools_stale = .{ .key = known_key } });
    const second = shared.take() orelse return error.MissingToolsEvent;
    try testing.expect(second.kind == .server and second.kind.server == .tools);
    const third = shared.take() orelse return error.MissingToolsStaleEvent;
    try testing.expect(third.kind == .server and third.kind.server == .tools_stale);
    try testing.expect(shared.take() == null);
    try testing.expectEqual(@as(usize, 0), shared.pending_head);
}

test "an fx home whose socket path is too long cannot share" {
    // The adapter refuses it at start, so the session runs every server
    // itself rather than failing.
    const long = "/tmp/xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx/home";
    var woken: u8 = 0;
    try testing.expectError(error.SharingUnavailable, sharedFor(testing.allocator, long, &woken));
}
