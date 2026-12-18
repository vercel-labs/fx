//! The engine: every configured server, each started only when something
//! needs it (LazyConnect), the host's permission before every tool call,
//! and one stream of events for the host. Each server is a
//! `server.zig` Server behind its `core/engine.zig` gate. It is created on
//! first use and kept until the host reloads without it, so its process
//! outlives any one task or conversation. The host calls
//! everything from one thread; only `wake` may come from another.

const std = @import("std");
const core = @import("core/engine.zig");
const era = @import("core/era.zig");
const request = @import("core/request.zig");
const server_mod = @import("server.zig");
const tools = @import("protocol/tools.zig");
const mrtr = @import("protocol/mrtr.zig");
const wire = @import("protocol/wire.zig");
const elicitation = @import("protocol/elicitation.zig");
const elicit_core = @import("core/elicitation.zig");
const auth_client = @import("auth/client.zig");
const trace = @import("io/trace.zig");
const process = @import("io/process.zig");
const Bell = @import("io/bell.zig").Bell;
const Wiping = @import("io/wiping.zig").Wiping;
const Host = @import("host.zig").Host;

pub const Phase = core.Phase;
pub const Handle = core.Handle;

pub const Transport = union(enum) {
    /// The engine keeps its own copy of `environ_map`; `cwd` is
    /// where the server starts, the host's own directory when null.
    stdio: struct { argv: []const []const u8, environ_map: ?*const std.process.Environ.Map = null, cwd: ?[]const u8 = null },
    http: struct { url: []const u8, headers: []const std.http.Header = &.{} },
};

/// One server as the host resolved it; the engine reads no config files.
pub const Config = struct {
    name: []const u8,
    transport: Transport,
    auth: auth_client.Options = .{},
    /// This server's own limits; null for the engine's.
    timeouts: ?request.Timeouts = null,
    /// Host-owned identifier passed back to `Host.slot_destroyed` when this
    /// slot is destroyed (`tests/tla/mods/ModServe.tla` ServersPinned); ignored
    /// by `same()`.
    host_tag: u64 = 0,
};

pub const Options = struct {
    client: era.Client,
    era: era.Config = .{},
    gate: core.Config = .{},
    timeouts: request.Timeouts = .{},
    /// Listen for tool list changes on 2026 servers.
    listen_tools: bool = true,
    /// The host's reading of each tool that passes the structure check: a tool it refuses is left out and takes no name,
    /// so a later tool of the name can be kept. With none, the engine keeps every such tool.
    judge: ?tools.Judge = null,
    trace: ?*trace.Writer = null,
};

/// How a call ended: the server's outcomes, and the engine's own.
pub const Outcome = enum { result, failure, lost, http_failure, cancelled, rounds_exceeded, unsupported_input, malformed, needs_auth, auth_unavailable, denied, transport_failed };

pub const Event = struct {
    /// The server's name, valid until the next `reload`.
    server: []const u8,
    kind: union(enum) {
        phase: Phase,
        /// A call ended. `answer` is set when the server answered, valid
        /// until the next `next`.
        /// `oversized`: a lost call's answer was over the message limit.
        /// `refused_bytes`, `refused_body`: the length of what fx could not read, for a `malformed`
        /// call, and whether it was an HTTP body (else a line); see `server.Event.called`.
        /// `lost_why` and `status` are as there. `restarted`: the call's step took the link from ready to idle.
        /// The protocol version the call used, read before a restart clears it.
        called: struct { call: Handle, outcome: Outcome, maybe_ran: bool, timed_out: bool, answer: ?tools.Call, oversized: bool = false, refused_bytes: u32 = 0, refused_body: bool = false, lost_why: ?server_mod.LostWhy = null, status: u16 = 0, restarted: bool = false, protocol: ?[]const u8 = null },
        /// A call's server reported progress; `message` is terminal-safe and
        /// valid until the next `next`.
        progress: struct { call: Handle, progress: f64, total: ?f64, message: ?[]const u8 },
        /// A call needs the host's answers to its input requests:
        /// `respond`, or `cancel`. Valid until then.
        input: struct { call: Handle, requests: []const mrtr.Request },
        /// The rest as the server says it: tool lists, sign-in,
        /// subscriptions, detection failures, and 2025 elicitations.
        server: server_mod.Event,
        /// It held nothing for its idle limit, so its process stopped. It
        /// starts again when something next needs it.
        stopped_idle,
    },
};

pub const Status = struct {
    name: []const u8,
    transport: std.meta.Tag(Transport),
    phase: Phase,
    version: ?[]const u8,
    tools: usize,
    /// fx accepted a tool list of this server at least once (`Server.hasToolList`), so `tools` counts a list the
    /// server sent, also while it is idle. A server can list no tools, so `tools > 0` does not say it.
    tools_known: bool = false,
    last_error: ?[]const u8,
    /// Why fx refused the last list the server answered (`Server.listRefusal`), in the words of `tools.Refusal`,
    /// which may name the HTTP status fx read; null when it did not. It is no failure of the server: `phase` and
    /// `last_error` do not change. The words are lent from the server's buffer until its next refused page, so a
    /// reader that keeps them copies them.
    list_refusal: ?[]const u8 = null,
    /// The HTTP status behind `list_refusal` when it says the server is temporarily unavailable (429, 503), else 0.
    /// A number, so it copies like one. Only an HTTP server has one, and the shared owner runs stdio servers only.
    list_unavailable: u16 = 0,
    /// The first tool list of the server's process is on its way (`Server.listingFirstTools`): `tools` says 0 only
    /// because none came yet.
    tools_pending: bool = false,
    /// How many tools of the list the server serves fx left out, by reason (`Server.droppedTools`). Plain counts: it
    /// holds no words and copies like a number.
    dropped: tools.Dropped = .{},
    /// How the last process ended, and the last stdout line that answered
    /// nothing since the server was last ready, until it starts again.
    exit: ?process.Exit,
    stray_line: ?[]const u8,
};

pub const Error = server_mod.Error || error{ UnknownServer, UnknownCall, TooManyCalls };

const Call = struct {
    handle: Handle,
    /// The server's handle, once it was handed over.
    sent: ?server_mod.Handle = null,
    name: []u8,
    arguments: ?[]u8,
    /// Sent once more after -32022 switched the version.
    resent: bool = false,
};

const Slot = struct {
    engine: *Engine,
    arena: std.heap.ArenaAllocator,
    config: Config,
    gate: core.Gate,
    server: ?*server_mod.Server = null,
    tracer: trace.Writer = undefined,
    calls: std.ArrayList(Call) = .empty,
    backoff_due: ?i64 = null,
    /// When a ready server's tries start over.
    stable_due: ?i64 = null,
    /// When a server that holds nothing stops.
    idle_due: ?i64 = null,
    last_error: ?[]const u8 = null,
    /// Dropped by `reload`: freed once it is down and the host read its events.
    retired_at: i64 = 0,
};

const empty_list: tools.List = .{};

pub const Engine = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    /// `gpa` for each slot's copy of its server's config, wiping each block
    /// before it goes back: its headers, client secret, and saved login can
    /// be credentials (`RULES.md` R4.8).
    wiping: Wiping,
    host: Host,
    options: Options,
    slots: std.ArrayList(*Slot) = .empty,
    retired: std.ArrayList(*Slot) = .empty,
    bell: Bell,
    /// Set by `wake`, so a `next` that wakes up empty returns.
    woken: std.atomic.Value(bool) = .init(false),
    next_handle: Handle = 1,
    /// Where the next read starts, so one busy server can't starve the rest.
    cursor: usize = 0,
    /// Room for a step that ends every call of a server, and its phase.
    events: [2 * core.max_calls + 8]Event = undefined,
    event_count: usize = 0,

    pub fn init(e: *Engine, io: std.Io, gpa: std.mem.Allocator, host: Host, options: Options, servers: []const Config) Error!void {
        e.* = .{ .io = io, .gpa = gpa, .wiping = .{ .child = gpa }, .host = host, .options = options, .bell = undefined };
        e.bell.init(io);
        errdefer e.deinit();
        for (servers) |c| {
            const slot = try e.newSlot(c);
            errdefer e.dropNewSlot(slot);
            try e.slots.append(gpa, slot);
        }
    }

    /// Stdio servers stop together; whatever is still up after 3.5 s is killed.
    pub fn deinit(e: *Engine) void {
        for (e.slots.items) |slot| {
            if (slot.server) |s| s.close() catch {};
            slot.retired_at = e.now();
        }
        e.retired.appendSlice(e.gpa, e.slots.items) catch for (e.slots.items) |slot| e.destroySlot(slot);
        e.slots.clearRetainingCapacity();
        const deadline = e.now() + 3500;
        while (e.retired.items.len > 0 and e.now() < deadline) {
            e.event_count = 0;
            e.sweep() catch break;
            if (e.retired.items.len > 0) e.bell.wait(50) catch break;
        }
        for (e.retired.items) |slot| e.destroySlot(slot);
        e.retired.deinit(e.gpa);
        e.slots.deinit(e.gpa);
    }

    /// Takes a new list of servers. One whose config is unchanged keeps
    /// running; the rest are dropped, their calls ending cancelled, and new
    /// ones are added, in the new order. A reload that fails changes nothing,
    /// so `slots` keeps the order the host reads it by (`status`, `stderrTail`).
    pub fn reload(e: *Engine, servers: []const Config) Error!void {
        var kept: std.ArrayList(*Slot) = .empty;
        {
            errdefer kept.deinit(e.gpa);
            try kept.ensureTotalCapacity(e.gpa, servers.len);
            var made: std.ArrayList(*Slot) = .empty;
            defer made.deinit(e.gpa);
            try made.ensureTotalCapacity(e.gpa, servers.len);
            errdefer for (made.items) |slot| e.dropNewSlot(slot);
            try e.retired.ensureUnusedCapacity(e.gpa, e.slots.items.len);
            for (servers) |c| {
                const old = for (e.slots.items) |slot| {
                    if (same(slot.config, c) and std.mem.findScalar(*Slot, kept.items, slot) == null) break slot;
                } else null;
                const slot = old orelse made: {
                    const fresh = try e.newSlot(c);
                    made.appendAssumeCapacity(fresh);
                    break :made fresh;
                };
                kept.appendAssumeCapacity(slot);
            }
        }
        // Nothing below fails: every slot is in one list, before and after.
        var old_slots = e.slots;
        defer old_slots.deinit(e.gpa);
        e.slots = kept;
        for (old_slots.items) |slot| if (std.mem.findScalar(*Slot, e.slots.items, slot) == null) e.retire(slot);
    }

    /// Moves a slot `reload` dropped to `retired`, where `sweep` frees it once
    /// its server is down.
    fn retire(e: *Engine, slot: *Slot) void {
        // The gate's own step cannot fail, so the drop fails only at its trace
        // or in the server's teardown, before it carries out the rest of what
        // the gate decided: the calls it let go end here, each once, and the
        // host hears the refused tool list need and the phase as a drop that
        // worked says them (`stepFor`, `tests/tla/mcp/Engine.tla` AskedHasNeed).
        const phase_before = slot.gate.phase;
        const needed = slot.gate.need;
        e.step(slot, .{ .drop = .{ .keep = false } }) catch {
            for (slot.calls.items) |x| e.emit(slot, .{ .called = .{ .call = x.handle, .outcome = .cancelled, .maybe_ran = false, .timed_out = false, .answer = null } });
            if (needed) e.emit(slot, .{ .server = .{ .tools = .{ .ok = false, .fresh = false } } });
            if (slot.gate.phase != phase_before) e.emit(slot, .{ .phase = slot.gate.phase });
        };
        // A server that does not stop here is killed when `sweep` frees its slot, 3.5 s on at most.
        if (slot.server) |s| s.close() catch {};
        slot.retired_at = e.now();
        e.retired.appendAssumeCapacity(slot);
    }

    /// Whether `reload` keeps a server with exactly this config running.
    pub fn keeps(e: *const Engine, c: Config) bool {
        for (e.slots.items) |slot| if (same(slot.config, c)) return true;
        return false;
    }

    /// Whether a server `reload` dropped under this name isn't gone yet, so a
    /// new one of that name would run beside it.
    pub fn stopping(e: *const Engine, name: []const u8) bool {
        for (e.retired.items) |slot| if (std.mem.eql(u8, slot.config.name, name)) return true;
        return false;
    }

    pub fn len(e: *const Engine) usize {
        return e.slots.items.len;
    }

    /// The config server `index` runs from, in the engine's own copy: valid until the next `reload`.
    pub fn configOf(e: *const Engine, index: usize) Config {
        return e.slots.items[index].config;
    }

    pub fn status(e: *const Engine, index: usize) Status {
        const slot = e.slots.items[index];
        return .{
            .name = slot.config.name,
            .transport = std.meta.activeTag(slot.config.transport),
            .phase = slot.gate.phase,
            .version = if (slot.server) |s| s.protocolVersion() else null,
            .tools = if (slot.server) |s| s.toolList().len() else 0,
            .tools_known = if (slot.server) |s| s.hasToolList() else false,
            .last_error = slot.last_error,
            .list_refusal = if (slot.server) |s| s.listRefusal() else null,
            .list_unavailable = if (slot.server) |s| s.listUnavailable() else 0,
            .tools_pending = if (slot.server) |s| s.listingFirstTools() else false,
            .dropped = if (slot.server) |s| s.droppedTools() else .{},
            .exit = if (slot.server) |s| s.exitStatus() else null,
            .stray_line = if (slot.server) |s| s.strayLine() else null,
        };
    }

    /// The last stderr lines of server `index`'s current or last process,
    /// in `out`, until it starts again.
    pub fn stderrTail(e: *const Engine, index: usize, out: *[process.tail_max]u8) ?[]const u8 {
        const s = e.slots.items[index].server orelse return null;
        return s.stderrTail(out);
    }

    /// The server's tools as it advertised them, valid until the next `next`.
    pub fn toolList(e: *Engine, name: []const u8) Error!*const tools.List {
        const slot = try e.find(name);
        return if (slot.server) |s| s.toolList() else &empty_list;
    }

    /// The host needs the tool list: the server starts if it must, and a
    /// `tools` event follows.
    pub fn needTools(e: *Engine, name: []const u8) Error!void {
        try e.step(try e.find(name), .need);
    }

    pub fn disconnect(e: *Engine, name: []const u8) Error!void {
        try e.step(try e.find(name), .{ .drop = .{ .keep = false } });
    }

    /// Drops the link and starts the server again, with its tries in a row
    /// back to none.
    pub fn reconnect(e: *Engine, name: []const u8) Error!void {
        const slot = try e.find(name);
        try e.step(slot, .{ .drop = .{ .keep = true } });
        try e.step(slot, .need);
    }

    /// Calls `tool` on server `name` with a JSON object, or null for none;
    /// both are copied. The host's `allow` answers first. Every
    /// call ends with one `called` event, a refused one too.
    pub fn call(e: *Engine, name: []const u8, tool: []const u8, arguments: ?[]const u8) Error!Handle {
        const slot = try e.find(name);
        const allowed = e.host.allow(e.host.context, slot.config.name, tool, arguments);
        const handle = e.next_handle;
        e.next_handle = if (e.next_handle == std.math.maxInt(Handle)) 1 else e.next_handle + 1;
        if (allowed) {
            const name_copy = try e.gpa.dupe(u8, tool);
            errdefer e.gpa.free(name_copy);
            const arguments_copy = if (arguments) |a| try e.gpa.dupe(u8, a) else null;
            errdefer if (arguments_copy) |a| e.gpa.free(a);
            try slot.calls.append(e.gpa, .{ .handle = handle, .name = name_copy, .arguments = arguments_copy });
        }
        // The gate takes the call before the step's one effect, starting the
        // server or sending the call, can fail. Its state goes back with the
        // call, so the slot holds no call that never went out and is not left
        // connecting with no server for the next call.
        const gate_before = slot.gate;
        e.step(slot, .{ .asked = .{ .call = handle, .allowed = allowed } }) catch |err| {
            slot.gate = gate_before;
            if (allowed) free(e.gpa, slot.calls.pop().?);
            return err;
        };
        return handle;
    }

    /// Whether call `handle` went to its server, so it may have run there.
    pub fn callSent(e: *Engine, handle: Handle) bool {
        const slot, const i = e.findCall(handle) orelse return false;
        return slot.calls.items[i].sent != null;
    }

    /// Cancels a call: one waiting ends here, one in flight goes to its server.
    pub fn cancel(e: *Engine, handle: Handle) Error!void {
        const slot, const i = e.findCall(handle) orelse return;
        if (slot.calls.items[i].sent) |h| return slot.server.?.cancel(h);
        try e.step(slot, .{ .cancel = handle });
    }

    /// Answers a call's input requests, as `server.zig` `respond`.
    pub fn respond(e: *Engine, handle: Handle, values: []const []const u8) Error!void {
        const slot, const i = e.findCall(handle) orelse return error.UnknownCall;
        const h = slot.calls.items[i].sent orelse return error.UnknownCall;
        try slot.server.?.respond(h, values);
    }

    /// Answers a 2025 server's elicitation, as `server.zig` does.
    pub fn answerElicitation(e: *Engine, name: []const u8, id: elicit_core.Id, answer: elicitation.Answer) Error!void {
        const s = (try e.find(name)).server orelse return error.UnknownElicitation;
        try s.answerElicitation(id, answer);
    }

    /// Sign-in, as `server.zig` does; a server that never started
    /// is created for it.
    pub fn signIn(e: *Engine, name: []const u8, redirect_uri: []const u8) Error!void {
        try (try e.ensureServer(try e.find(name))).signIn(redirect_uri);
    }

    /// `callback_url` must stay valid until the sign-in ends: the code in it
    /// is read when it is redeemed.
    pub fn finishSignIn(e: *Engine, name: []const u8, callback_url: []const u8) Error!void {
        try (try e.ensureServer(try e.find(name))).finishSignIn(callback_url);
    }

    pub fn cancelSignIn(e: *Engine, name: []const u8) Error!void {
        try (try e.ensureServer(try e.find(name))).cancelSignIn();
    }

    /// Hands server `name` a credential its host found saved since, as after
    /// a sign-in, and starts the server; false when the server can't
    /// use it, so it is still signed out and nothing starts.
    pub fn useCredential(e: *Engine, name: []const u8, saved: []const u8) Error!bool {
        if (!try e.adoptCredential(name, saved)) return false;
        try e.step(try e.find(name), .need);
        return true;
    }

    /// `useCredential` without starting the server, so a sign-out that
    /// follows revokes that credential and nothing is sent with it first.
    pub fn adoptCredential(e: *Engine, name: []const u8, saved: []const u8) Error!bool {
        return (try e.ensureServer(try e.find(name))).useCredential(saved);
    }

    /// Sends the refresh server `name` said was due.
    pub fn refresh(e: *Engine, name: []const u8) Error!void {
        const server = (try e.find(name)).server orelse return;
        try server.refresh();
    }

    pub fn signOut(e: *Engine, name: []const u8) Error!void {
        try (try e.ensureServer(try e.find(name))).signOut();
    }

    /// Forgets the tokens a sign-in brought and the server refused: nothing
    /// is revoked or saved.
    pub fn discardLogin(e: *Engine, name: []const u8) Error!void {
        try (try e.ensureServer(try e.find(name))).discardLogin();
    }

    /// The 401 server `name` gave to a request that carried its login's token, with the words its
    /// challenge named, when the server has accepted nothing since: null when there is none. A
    /// failed refresh after the 401 leaves it. Valid until the next call into the engine.
    pub fn loginRejected(e: *Engine, name: []const u8) ?auth_client.Rejected {
        const server = (e.find(name) catch return null).server orelse return null;
        return server.loginRejection();
    }

    /// What server `name` said to tell the model about it, from its
    /// last discover or initialize result; null when it said nothing. Valid
    /// until the next call into the engine.
    pub fn instructions(e: *Engine, name: []const u8) ?[]const u8 {
        const s = (e.find(name) catch return null).server orelse return null;
        return s.instructions;
    }

    /// Server `name`'s sign-out is still revoking its token, so a host
    /// whose program exits next can wait for the answer first.
    pub fn revoking(e: *Engine, name: []const u8) bool {
        const s = (e.find(name) catch return false).server orelse return false;
        return s.revoking();
    }

    /// Server `name`'s `Server.revocationAnswer`; null when no server `name`
    /// is running.
    pub fn revocationAnswer(e: *Engine, name: []const u8) ?u16 {
        const s = (e.find(name) catch return null).server orelse return null;
        return s.revocationAnswer();
    }

    /// Server `name`'s `Server.lostLogin`, borrowing its buffers until the
    /// next call into the engine: why the credential `saveCredential` no
    /// longer writes was dropped.
    pub fn lostLogin(e: *Engine, name: []const u8) Error!@FieldType(server_mod.Event, "auth_required") {
        const s = (try e.find(name)).server orelse return .{ .step_up = false };
        return s.lostLogin();
    }

    /// Writes server `name`'s sign-in credential for the host to keep
    /// securely, and pass back in `Config.auth.saved`; false when there is
    /// none to keep. A `credential` event says when it changed.
    pub fn saveCredential(e: *Engine, name: []const u8, w: *std.Io.Writer) Error!bool {
        const s = (try e.find(name)).server orelse return false;
        return s.saveCredential(w);
    }

    /// Writes the credential server `name`'s next `signOut` revokes, as
    /// `saveCredential` writes it: the one it holds, or, before it starts,
    /// the one `restoreCredential` gave it. False when there is none.
    pub fn writeSignOutCredential(e: *Engine, name: []const u8, w: *std.Io.Writer) Error!bool {
        const slot = try e.find(name);
        if (slot.server) |s| return s.saveCredential(w);
        const saved = slot.config.auth.saved orelse return false;
        try w.writeAll(saved);
        return true;
    }

    /// Gives server `name` the credential `saveCredential` wrote, as
    /// `Config.auth.saved` does, for a host that reads it after `init`.
    /// `saved` is copied. Call it before anything starts the server: a
    /// running server keeps the sign-in it has.
    pub fn restoreCredential(e: *Engine, name: []const u8, saved: []const u8) Error!void {
        const slot = try e.find(name);
        std.debug.assert(slot.server == null);
        slot.config.auth.saved = try slot.arena.allocator().dupe(u8, saved);
    }

    /// Wakes a `next` that waits, from any thread: it returns null early, so
    /// the host can act on what it was woken for.
    pub fn wake(e: *Engine) void {
        e.woken.store(true, .release);
        e.bell.ring();
    }

    /// The next event, waiting at most `timeout_ms`; null when none came, or
    /// when `wake` was called. Events already waiting come first.
    pub fn next(e: *Engine, timeout_ms: u32) Error!?Event {
        const deadline = e.now() + timeout_ms;
        while (true) {
            if (e.take()) |event| return event;
            try e.sweep();
            const count = e.slots.items.len;
            for (0..count) |k| {
                const slot = e.slots.items[(e.cursor + k) % count];
                if (slot.backoff_due) |due| if (due <= e.now()) {
                    slot.backoff_due = null;
                    try e.step(slot, .backoff_over);
                    // A subscription waiting to listen again is demand.
                    if (slot.server) |s| if (s.waiting()) try e.step(slot, .need);
                };
                if (slot.stable_due) |due| if (due <= e.now()) {
                    slot.stable_due = null;
                    try e.step(slot, .stable);
                };
                if (slot.idle_due) |due| if (due <= e.now()) {
                    slot.idle_due = null;
                    try e.step(slot, .idle_over);
                };
                // What the host should see goes out before that server is
                // read again, so the slices in it stay valid. What the same
                // read queued is taken with it, so the gate is current when
                // the host acts: a process exit's lost calls and its `down`
                // are one step, as in the model.
                if (slot.server) |s| while (e.event_count == 0) {
                    try e.onServer(slot, try s.poll() orelse break);
                    while (s.pending()) |more| try e.onServer(slot, more);
                };
                if (e.event_count > 0) {
                    e.cursor = (e.cursor + k + 1) % count;
                    break;
                }
            }
            if (e.event_count > 0) continue;
            const at = e.now();
            if (at >= deadline) return null;
            var wait = deadline;
            for (e.slots.items) |slot| {
                if (slot.backoff_due) |due| wait = @min(wait, due);
                if (slot.stable_due) |due| wait = @min(wait, due);
                if (slot.idle_due) |due| wait = @min(wait, due);
                if (slot.server) |s| {
                    if (s.dueMs()) |due| wait = @min(wait, due);
                }
            }
            try e.bell.wait(@intCast(@max(0, wait - at)));
            if (e.woken.swap(false, .acq_rel)) return null;
        }
    }

    fn onServer(e: *Engine, slot: *Slot, event: server_mod.Event) Error!void {
        switch (event) {
            .ready => try e.step(slot, .up),
            .failed => |f| {
                slot.last_error = switch (f) {
                    .era => |why| @tagName(why),
                    .session => "session",
                    .initialized_timed_out => "initialized_timed_out",
                    .needs_auth => "needs_auth",
                    .auth_unavailable => "auth_unavailable",
                };
                // A request whose trusted roots did not load never reached the
                // server, so that is why it failed, not what fx made of the silence.
                if (slot.server.?.rootsError()) |err| slot.last_error = @errorName(err);
                // One that needs a sign-in is dropped, as the host would,
                // and what waits ends needs_auth; once signed in, the next
                // need starts it again.
                if (f == .needs_auth) return e.stepFor(slot, .{ .drop = .{ .keep = false } }, .needs_auth);
                try e.step(slot, .down);
            },
            .down => {
                slot.last_error = if (slot.server.?.spawnError()) |err| @errorName(err) else "process";
                try e.step(slot, .down);
            },
            .tools => |result| {
                // The gate waits for the list too: until it ends the server is
                // busy and its idle timer stops nothing (Engine.tla).
                try e.step(slot, .{ .listed = result.ok });
                e.emit(slot, .{ .server = event });
            },
            .called => |c| {
                const i = for (slot.calls.items, 0..) |x, i| {
                    if (x.sent != null and x.sent.? == c.handle) break i;
                } else return;
                const s = slot.server.?;
                const x = &slot.calls.items[i];
                // -32022 after detection switched versions; the call
                // goes out once more, with the new one.
                if (c.answer) |a| if (a == .failure and a.failure.code == wire.code.unsupported_protocol_version and !x.resent and s.protocolVersion() != null) {
                    x.resent = true;
                    x.sent = try s.call(x.name, x.arguments);
                    return;
                };
                const done = slot.calls.orderedRemove(i);
                free(e.gpa, done);
                // Only a broken or ended stream counts toward a restart: a stdio loss means a dead process, which down restarts,
                // and a reply too large to read shows the link works.
                const ended: core.Event = if (c.outcome == .lost and !c.oversized and slot.config.transport == .http) .{ .lost = done.handle } else .{ .answered = done.handle };
                // A lost call has no answer, so a restart's reset frees nothing `c` reads.
                const was_ready = slot.gate.phase == .ready;
                const protocol = s.protocolVersion();
                try e.step(slot, ended);
                const restarted = was_ready and slot.gate.phase == .idle;
                e.emit(slot, .{ .called = .{
                    .call = done.handle,
                    .outcome = switch (c.outcome) {
                        inline else => |tag| @field(Outcome, @tagName(tag)),
                    },
                    .maybe_ran = c.maybe_ran,
                    .timed_out = c.timed_out,
                    .answer = c.answer,
                    .oversized = c.oversized,
                    .refused_bytes = c.refused_bytes,
                    .refused_body = c.refused_body,
                    .lost_why = c.lost_why,
                    .status = c.status,
                    .restarted = restarted,
                    .protocol = protocol,
                } });
            },
            .input => |q| for (slot.calls.items) |x| if (x.sent != null and x.sent.? == q.handle) {
                return e.emit(slot, .{ .input = .{ .call = x.handle, .requests = q.requests } });
            },
            .progress => |p| for (slot.calls.items) |x| if (x.sent != null and x.sent.? == p.handle) {
                return e.emit(slot, .{ .progress = .{ .call = x.handle, .progress = p.progress, .total = p.total, .message = p.message } });
            },
            .timeout => unreachable, // `poll` never says it
            else => e.emit(slot, .{ .server = event }),
        }
    }

    fn step(e: *Engine, slot: *Slot, event: core.Event) Error!void {
        return e.stepFor(slot, event, null);
    }

    /// Steps the gate and carries out its effects; `why` replaces the
    /// outcome of the calls it cancels.
    fn stepFor(e: *Engine, slot: *Slot, event: core.Event, why: ?Outcome) Error!void {
        const before = slot.gate.phase;
        var out: core.Output = .{};
        try slot.gate.step(event, &out);
        if (trace.on(e.options.trace)) |t| try core.writeTrace(t, slot.config.name, &slot.gate, event, &out);
        for (out.effects()) |effect| switch (effect) {
            .connect => try (try e.ensureServer(slot)).connect(),
            .send => |handle| for (slot.calls.items) |*x| if (x.handle == handle) {
                x.sent = try slot.server.?.call(x.name, x.arguments);
            },
            .end => |end| {
                for (slot.calls.items, 0..) |x, i| if (x.handle == end.call) {
                    free(e.gpa, slot.calls.orderedRemove(i));
                    break;
                };
                e.emit(slot, .{ .called = .{
                    .call = end.call,
                    .outcome = if (why != null and end.end == .cancelled) why.? else switch (end.end) {
                        .denied => .denied,
                        .failed => .transport_failed,
                        .cancelled => .cancelled,
                        .lost => .lost,
                    },
                    .maybe_ran = end.end == .lost,
                    .timed_out = false,
                    .answer = null,
                    .lost_why = if (end.end == .lost) .link_down else null,
                } });
            },
            .list => try slot.server.?.needTools(),
            .refuse_need => e.emit(slot, .{ .server = .{ .tools = .{ .ok = false, .fresh = false, .needs_auth = why == .needs_auth } } }),
            .arm_backoff => |ms| slot.backoff_due = e.now() + ms,
            .arm_stable => |ms| slot.stable_due = e.now() + ms,
            .arm_idle => |ms| slot.idle_due = e.now() + ms,
            .list_kept => e.emit(slot, .{ .server = .{ .tools = .{ .ok = true, .fresh = false } } }),
            .teardown => {
                slot.backoff_due = null;
                slot.idle_due = null;
                if (slot.server) |s| try s.reset();
            },
        };
        // An idle stop is not a failure: the host hears it to log, and the
        // server starts again when something next needs it (LazyConnect).
        if (event == .idle_over and !out.ignored) e.emit(slot, .stopped_idle);
        if (slot.gate.phase != before) e.emit(slot, .{ .phase = slot.gate.phase });
    }

    fn ensureServer(e: *Engine, slot: *Slot) Error!*server_mod.Server {
        if (slot.server) |s| return s;
        const tracer: ?*trace.Writer = if (trace.on(e.options.trace)) |t| blk: {
            slot.tracer = t.child(slot.config.name);
            break :blk &slot.tracer;
        } else null;
        const s = try e.gpa.create(server_mod.Server);
        errdefer e.gpa.destroy(s);
        try s.init(e.io, e.gpa, .{
            .link = switch (slot.config.transport) {
                .http => |h| .{ .http = .{ .url = h.url, .headers = h.headers, .bell = &e.bell, .prepare_tls = e.host.prepare_tls, .proxy = e.host.proxy } },
                .stdio => |p| .{ .stdio = .{
                    .argv = p.argv,
                    .environ_map = p.environ_map,
                    .cwd = p.cwd,
                    .trace = tracer,
                    .bell = &e.bell,
                    .stderr = .{ .context = slot, .line = logLine },
                    .spawner = e.host.spawner,
                } },
            },
            .client = e.options.client,
            .era = e.options.era,
            .auth = slot.config.auth,
            .listen_tools = e.options.listen_tools,
            .judge = e.options.judge,
            .timeouts = slot.config.timeouts orelse e.options.timeouts,
            .trace = tracer,
        });
        slot.server = s;
        return s;
    }

    fn logLine(context: *anyopaque, line: []const u8) void {
        const slot: *Slot = @ptrCast(@alignCast(context));
        const host = slot.engine.host;
        host.log(host.context, slot.config.name, line);
    }

    /// Frees retired servers once they are down and nothing the host hasn't
    /// read names them; after 3.5 s whatever still runs is killed.
    fn sweep(e: *Engine) Error!void {
        var i: usize = 0;
        while (i < e.retired.items.len) {
            const slot = e.retired.items[i];
            if (slot.server) |s| while (try s.poll()) |_| {};
            const late = e.now() - slot.retired_at > 3500;
            const busy = if (slot.server) |s| s.stopping() else false;
            if (e.event_count == 0 and (!busy or late)) {
                e.destroySlot(slot);
                _ = e.retired.swapRemove(i);
            } else i += 1;
        }
    }

    fn newSlot(e: *Engine, c: Config) Error!*Slot {
        const slot = try e.gpa.create(Slot);
        errdefer e.gpa.destroy(slot);
        slot.* = .{ .engine = e, .arena = .init(e.wiping.allocator()), .config = undefined, .gate = .init(gateConfig(e.options.gate, c.transport)) };
        errdefer slot.arena.deinit();
        const a = slot.arena.allocator();
        // check_alloc_literals: `a` is `slot.arena.allocator()`, the slot's `std.heap.ArenaAllocator`.
        slot.config = .{
            .name = try a.dupe(u8, c.name),
            .transport = switch (c.transport) {
                // check_alloc_literals: `a` is `slot.arena.allocator()`, the slot's `std.heap.ArenaAllocator`.
                .stdio => |p| .{ .stdio = .{ .argv = try dupeAll(a, p.argv), .environ_map = if (p.environ_map) |m| try cloneEnv(a, m) else null, .cwd = if (p.cwd) |dir| try a.dupe(u8, dir) else null } },
                .http => |h| blk: {
                    const headers = try a.alloc(std.http.Header, h.headers.len);
                    // check_alloc_literals: `a` is `slot.arena.allocator()`, the slot's `std.heap.ArenaAllocator`.
                    for (h.headers, headers) |from, *to| to.* = .{ .name = try a.dupe(u8, from.name), .value = try a.dupe(u8, from.value) };
                    break :blk .{ .http = .{ .url = try a.dupe(u8, h.url), .headers = headers } };
                },
            },
            .auth = c.auth,
            .timeouts = c.timeouts,
            .host_tag = c.host_tag,
        };
        const auth = &slot.config.auth;
        auth.client_name = try a.dupe(u8, c.auth.client_name);
        inline for (.{ "client_id", "client_secret", "client_metadata_url", "saved", "resource", "scopes" }) |field| {
            if (@field(c.auth, field)) |v| @field(auth, field) = try a.dupe(u8, v);
        }
        return slot;
    }

    /// Frees a slot `newSlot` made that never joined `slots`: it has no
    /// server or calls yet, and the host never heard of it. Its arena wipes
    /// the config copy, credentials included, as it goes back (`wiping`).
    fn dropNewSlot(e: *Engine, slot: *Slot) void {
        slot.arena.deinit();
        e.gpa.destroy(slot);
    }

    fn destroySlot(e: *Engine, slot: *Slot) void {
        const tag = slot.config.host_tag;
        if (slot.server) |s| {
            s.deinit();
            e.gpa.destroy(s);
        }
        for (slot.calls.items) |x| free(e.gpa, x);
        slot.calls.deinit(e.gpa);
        slot.arena.deinit();
        e.gpa.destroy(slot);
        if (e.host.slot_destroyed) |cb| cb(e.host.context, tag);
    }

    fn find(e: *Engine, name: []const u8) Error!*Slot {
        for (e.slots.items) |slot| if (std.mem.eql(u8, slot.config.name, name)) return slot;
        return error.UnknownServer;
    }

    fn findCall(e: *Engine, handle: Handle) ?struct { *Slot, usize } {
        for (e.slots.items) |slot| for (slot.calls.items, 0..) |x, i| if (x.handle == handle) return .{ slot, i };
        return null;
    }

    fn emit(e: *Engine, slot: *Slot, kind: @FieldType(Event, "kind")) void {
        if (e.event_count == e.events.len) return; // the host stopped reading; the newest are dropped
        e.events[e.event_count] = .{ .server = slot.config.name, .kind = kind };
        e.event_count += 1;
    }

    fn take(e: *Engine) ?Event {
        if (e.event_count == 0) return null;
        const event = e.events[0];
        @memmove(e.events[0 .. e.event_count - 1], e.events[1..e.event_count]);
        e.event_count -= 1;
        return event;
    }

    fn now(e: *const Engine) i64 {
        return std.Io.Clock.awake.now(e.io).toMilliseconds();
    }
};

fn free(gpa: std.mem.Allocator, x: Call) void {
    gpa.free(x.name);
    if (x.arguments) |a| gpa.free(a);
}

/// The gate's limits for one server. An HTTP server never stops by idle: it
/// holds no process, and stopping it would only drop its connection
/// (`tests/tla/mcp/Engine.tla` IdleFire covers a server with a process).
fn gateConfig(gate: core.Config, transport: Transport) core.Config {
    var config = gate;
    if (transport == .http) config.idle_ms = 0;
    return config;
}

fn dupeAll(a: std.mem.Allocator, items: []const []const u8) ![]const []const u8 {
    const copies = try a.alloc([]const u8, items.len);
    for (items, copies) |item, *copy| copy.* = try a.dupe(u8, item);
    return copies;
}

fn cloneEnv(a: std.mem.Allocator, m: *const std.process.Environ.Map) std.mem.Allocator.Error!*const std.process.Environ.Map {
    const copy = try a.create(std.process.Environ.Map);
    copy.* = try m.clone(a);
    return copy;
}

/// The same variables with the same values, whichever map holds them.
fn sameEnv(a: ?*const std.process.Environ.Map, b: ?*const std.process.Environ.Map) bool {
    const x = a orelse return b == null;
    const y = b orelse return false;
    if (x.count() != y.count()) return false;
    var it = x.iterator();
    while (it.next()) |entry| {
        const value = y.get(entry.key_ptr.*) orelse return false;
        if (!std.mem.eql(u8, entry.value_ptr.*, value)) return false;
    }
    return true;
}

/// Whether two servers launch the same way: the same name, transport, argv,
/// environment, directory, auth, and limits. A reload keeps the running one
/// when this holds (`keeps`), and `src/core/mcp_host/share_key.zig` hashes
/// exactly those fields, the name included, so two sessions agree on what one
/// copy is.
pub fn same(a: Config, b: Config) bool {
    if (!std.mem.eql(u8, a.name, b.name) or std.meta.activeTag(a.transport) != std.meta.activeTag(b.transport)) return false;
    switch (a.transport) {
        .stdio => |p| {
            const q = b.transport.stdio;
            if (!sameEnv(p.environ_map, q.environ_map) or p.argv.len != q.argv.len) return false;
            if (!std.mem.eql(u8, p.cwd orelse "", q.cwd orelse "") or (p.cwd == null) != (q.cwd == null)) return false;
            for (p.argv, q.argv) |x, y| if (!std.mem.eql(u8, x, y)) return false;
        },
        .http => |h| {
            const g = b.transport.http;
            if (!std.mem.eql(u8, h.url, g.url) or h.headers.len != g.headers.len) return false;
            for (h.headers, g.headers) |x, y| if (!std.mem.eql(u8, x.name, y.name) or !std.mem.eql(u8, x.value, y.value)) return false;
        },
    }
    inline for (.{ "client_id", "client_secret", "client_metadata_url", "resource", "scopes" }) |field| {
        const x = @field(a.auth, field);
        const y = @field(b.auth, field);
        if ((x == null) != (y == null)) return false;
        if (x != null and !std.mem.eql(u8, x.?, y.?)) return false;
    }
    return std.mem.eql(u8, a.auth.client_name, b.auth.client_name) and std.meta.eql(a.auth.flow, b.auth.flow) and
        std.meta.eql(a.timeouts, b.timeouts);
}

test {
    // Behavior is tested by the Bun driver through tools/labs/engine_lab.zig;
    // this makes sure everything compiles.
    std.testing.refAllDecls(Engine);
}

/// A host that allows everything and logs nothing, for the tests below.
const TestHost = struct {
    var context: u8 = 0;
    fn allow(_: *anyopaque, _: []const u8, _: []const u8, _: ?[]const u8) bool {
        return true;
    }
    fn log(_: *anyopaque, _: []const u8, _: []const u8) void {}
    fn start(e: *Engine) !void {
        try e.init(std.testing.io, std.testing.allocator, .{ .context = &context, .allow = allow, .log = log }, .{
            .client = .{ .info = .{ .name = "test", .version = "0" } },
        }, &.{});
    }
};

test "wake from another thread ends a waiting next early" {
    const Fake = struct {
        fn wakeLater(e: *Engine) void {
            std.Io.sleep(e.io, .fromMilliseconds(30), .awake) catch {};
            e.wake();
        }
    };
    var e: Engine = undefined;
    try TestHost.start(&e);
    defer e.deinit();

    const started = e.now();
    const thread = try std.Thread.spawn(.{}, Fake.wakeLater, .{&e});
    defer thread.join();
    try std.testing.expectEqual(@as(?Event, null), try e.next(10_000));
    try std.testing.expect(e.now() - started < 5_000);

    // A wake before `next` is not lost: the next wait returns at once.
    e.wake();
    try std.testing.expectEqual(@as(?Event, null), try e.next(10_000));
    try std.testing.expect(e.now() - started < 5_000);
}

test "a credential restored after init is the one the server starts with" {
    const Fake = struct {
        fn allow(_: *anyopaque, _: []const u8, _: []const u8, _: ?[]const u8) bool {
            return true;
        }
        fn log(_: *anyopaque, _: []const u8, _: []const u8) void {}
    };
    var context: u8 = 0;
    var e: Engine = undefined;
    const servers = [_]Config{.{ .name = "web", .transport = .{ .http = .{ .url = "https://web.example.invalid/mcp" } } }};
    try e.init(std.testing.io, std.testing.allocator, .{ .context = &context, .allow = Fake.allow, .log = Fake.log }, .{
        .client = .{ .info = .{ .name = "test", .version = "0" } },
    }, &servers);
    defer e.deinit();

    var saved = "{\"access\":\"w1\"}".*;
    try e.restoreCredential("web", &saved);
    // The engine keeps its own copy.
    @memset(&saved, 0);
    try std.testing.expectEqualStrings("{\"access\":\"w1\"}", e.slots.items[0].config.auth.saved.?);
    try std.testing.expectError(error.UnknownServer, e.restoreCredential("nope", "{}"));
}

test "a saved credential the server can't use starts nothing, and the host hears so" {
    const Fake = struct {
        fn allow(_: *anyopaque, _: []const u8, _: []const u8, _: ?[]const u8) bool {
            return true;
        }
        fn log(_: *anyopaque, _: []const u8, _: []const u8) void {}
    };
    var context: u8 = 0;
    var e: Engine = undefined;
    const servers = [_]Config{.{ .name = "web", .transport = .{ .http = .{ .url = "https://web.example.invalid/mcp" } } }};
    try e.init(std.testing.io, std.testing.allocator, .{ .context = &context, .allow = Fake.allow, .log = Fake.log }, .{
        .client = .{ .info = .{ .name = "test", .version = "0" } },
    }, &servers);
    defer e.deinit();
    const before = e.status(0).phase;
    try std.testing.expect(!try e.useCredential("web", "not json"));
    try std.testing.expect(!try e.useCredential("web", "{\"access\":\"w1\"}"));
    try std.testing.expectEqual(before, e.status(0).phase);
}

test "a stdio server's environment counts by its variables, not the map that holds them" {
    const gpa = std.testing.allocator;
    var first: std.process.Environ.Map = .init(gpa);
    defer first.deinit();
    try first.put("MODE", "one");
    var e: Engine = undefined;
    try TestHost.start(&e);
    defer e.deinit();
    const argv = [_][]const u8{"/bin/cat"};
    try e.reload(&.{.{ .name = "s", .transport = .{ .stdio = .{ .argv = &argv, .environ_map = &first } } }});
    // The engine has its own copy: the map it was given may go.
    first.deinit();
    first = .init(gpa);

    var again: std.process.Environ.Map = .init(gpa);
    defer again.deinit();
    try again.put("MODE", "one");
    try std.testing.expect(e.keeps(.{ .name = "s", .transport = .{ .stdio = .{ .argv = &argv, .environ_map = &again } } }));
    try again.put("MODE", "two");
    try std.testing.expect(!e.keeps(.{ .name = "s", .transport = .{ .stdio = .{ .argv = &argv, .environ_map = &again } } }));
    try again.put("MODE", "one");
    try again.put("EXTRA", "1");
    try std.testing.expect(!e.keeps(.{ .name = "s", .transport = .{ .stdio = .{ .argv = &argv, .environ_map = &again } } }));
    try std.testing.expect(!e.keeps(.{ .name = "s", .transport = .{ .stdio = .{ .argv = &argv } } }));
    try std.testing.expectEqualStrings("one", e.slots.items[0].config.transport.stdio.environ_map.?.get("MODE").?);
}

test "a stdio server's directory is part of its config, so a new one restarts it" {
    const argv = [_][]const u8{ "node", "s.js" };
    const a: Config = .{ .name = "x", .transport = .{ .stdio = .{ .argv = &argv, .cwd = "/a" } } };
    var b = a;
    try std.testing.expect(same(a, b));
    b.transport.stdio.cwd = "/b";
    try std.testing.expect(!same(a, b));
    b.transport.stdio.cwd = null;
    try std.testing.expect(!same(a, b));
}

test "a slot copies every auth string, so the host may free its configs" {
    var e: Engine = undefined;
    try TestHost.start(&e);
    defer e.deinit();
    const info = @typeInfo(auth_client.Options).@"struct";
    var text = "borrowed".*;
    var auth: auth_client.Options = .{};
    inline for (info.field_names, info.field_types) |name, T| switch (T) {
        []const u8, ?[]const u8 => @field(auth, name) = &text,
        else => {},
    };
    const argv = [_][]const u8{"x"};
    const slot = try e.newSlot(.{ .name = "x", .transport = .{ .stdio = .{ .argv = &argv } }, .auth = auth });
    defer e.destroySlot(slot);
    @memset(&text, 'U');
    inline for (info.field_names, info.field_types) |name, T| switch (T) {
        []const u8 => try std.testing.expectEqualStrings("borrowed", @field(slot.config.auth, name)),
        ?[]const u8 => try std.testing.expectEqualStrings("borrowed", @field(slot.config.auth, name).?),
        else => {},
    };
}

test "a server's slot gives back wiped every block that held its header, its client secret, or its saved login" {
    // Safe build modes overwrite every block `free` gives back, so this test
    // tells a wipe from that overwrite only in ReleaseFast and ReleaseSmall builds.
    const http = @import("io/http.zig");
    var scan: http.ReleaseScan = .{ .needle = "SECRET_MARK" };
    {
        var e: Engine = undefined;
        const headers = [_]std.http.Header{.{ .name = "authorization", .value = "Bearer SECRET_MARK-header" }};
        const servers = [_]Config{.{
            .name = "web",
            .transport = .{ .http = .{ .url = "http://127.0.0.1:9/mcp", .headers = &headers } },
            .auth = .{ .client_id = "cid", .client_secret = "SECRET_MARK-secret" },
        }};
        try e.init(std.testing.io, scan.allocator(), .{ .context = &TestHost.context, .allow = TestHost.allow, .log = TestHost.log }, .{
            .client = .{ .info = .{ .name = "test", .version = "0" } },
        }, &servers);
        defer e.deinit();
        try e.restoreCredential("web", "{\"access\":\"SECRET_MARK-saved\"}");
    }
    try scan.expectWiped();
}

const oom_test_host: Host = .{ .context = &TestHost.context, .allow = TestHost.allow, .log = TestHost.log };
const oom_test_options: Options = .{ .client = .{ .info = .{ .name = "test", .version = "0" } } };

test "a stdio server's slot gives back wiped every block that held a secret in its environment" {
    // Safe build modes overwrite every block `free` gives back, so this test
    // tells a wipe from that overwrite only in ReleaseFast and ReleaseSmall builds.
    const http = @import("io/http.zig");
    var scan: http.ReleaseScan = .{ .needle = "SECRET_MARK" };
    {
        // The host's map: the slot keeps a copy of its own.
        var env: std.process.Environ.Map = .init(std.testing.allocator);
        defer env.deinit();
        try env.put("API_TOKEN", "SECRET_MARK-env");
        const argv = [_][]const u8{"/bin/cat"};
        const servers = [_]Config{.{ .name = "s", .transport = .{ .stdio = .{ .argv = &argv, .environ_map = &env } } }};
        var e: Engine = undefined;
        try e.init(std.testing.io, scan.allocator(), oom_test_host, oom_test_options, &servers);
        defer e.deinit();
        try std.testing.expectEqualStrings("SECRET_MARK-env", e.slots.items[0].config.transport.stdio.environ_map.?.get("API_TOKEN").?);
    }
    try scan.expectWiped();
}
const oom_test_headers = [_]std.http.Header{.{ .name = "authorization", .value = "Bearer SECRET_MARK-header" }};
const oom_test_web: Config = .{
    .name = "web",
    .transport = .{ .http = .{ .url = "http://127.0.0.1:9/mcp", .headers = &oom_test_headers } },
    .auth = .{ .client_id = "cid", .client_secret = "SECRET_MARK-secret", .saved = "{\"access\":\"SECRET_MARK-saved\"}" },
};

test "a server's slot that init cannot list for want of memory goes back wiped, not leaked" {
    // Safe build modes overwrite every block `free` gives back, so the scan
    // tells a wipe from that overwrite only in ReleaseFast and ReleaseSmall builds.
    const http = @import("io/http.zig");
    const servers = [_]Config{oom_test_web};
    // The list's room for the slot is init's last allocation. The count runs
    // on a scan too, which never resizes, so both runs allocate alike.
    var count_scan: http.ReleaseScan = .{ .needle = "SECRET_MARK" };
    var counting: std.testing.FailingAllocator = .init(count_scan.allocator(), .{});
    var counted: Engine = undefined;
    try counted.init(std.testing.io, counting.allocator(), oom_test_host, oom_test_options, &servers);
    const allocations = counting.alloc_index;
    counted.deinit();

    var scan: http.ReleaseScan = .{ .needle = "SECRET_MARK" };
    var failing: std.testing.FailingAllocator = .init(scan.allocator(), .{ .fail_index = allocations - 1 });
    var e: Engine = undefined;
    try std.testing.expectError(error.OutOfMemory, e.init(std.testing.io, failing.allocator(), oom_test_host, oom_test_options, &servers));
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    try scan.expectWiped();
}

test "a reload that runs out of memory at any allocation keeps the servers it had and leaks no slot it made" {
    const http = @import("io/http.zig");
    const argv = [_][]const u8{"x"};
    const running: Config = .{ .name = "running", .transport = .{ .stdio = .{ .argv = &argv } } };
    const servers = [_]Config{ running, oom_test_web, .{ .name = "other", .transport = .{ .stdio = .{ .argv = &argv } } } };
    // Each run refuses every allocation of the reload from the `fail_index`th
    // on, until a reload asks for fewer and succeeds.
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var scan: http.ReleaseScan = .{ .needle = "SECRET_MARK" };
        var failing: std.testing.FailingAllocator = .init(scan.allocator(), .{});
        var e: Engine = undefined;
        try e.init(std.testing.io, failing.allocator(), oom_test_host, oom_test_options, &.{running});
        failing.fail_index = failing.alloc_index + fail_index;
        const reloaded = e.reload(&servers);
        failing.fail_index = std.math.maxInt(usize);
        const listed = e.len();
        const still_running = e.keeps(running);
        e.deinit();
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        try scan.expectWiped();
        if (reloaded) |_| {
            try std.testing.expectEqual(@as(usize, 3), listed);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            // Nothing changed: the server it had runs on, and no new one is listed.
            try std.testing.expectEqual(@as(usize, 1), listed);
            try std.testing.expect(still_running);
        }
    }
    try std.testing.expect(fail_index > 0);
}

/// Counts how often the engine destroys each slot, by its `host_tag`.
const DestroyCount = struct {
    times: [5]u8 = @splat(0),

    fn host(d: *DestroyCount) Host {
        return .{ .context = d, .allow = TestHost.allow, .log = TestHost.log, .slot_destroyed = count };
    }

    fn count(context: *anyopaque, tag: u64) void {
        const d: *DestroyCount = @ptrCast(@alignCast(context));
        d.times[tag] += 1;
    }
};

/// Checks that no slot is in both lists, that `slots` lists the servers
/// `listed` in that order, and that `retired` holds each of `gone` once.
fn expectLists(e: *const Engine, listed: []const []const u8, gone: []const []const u8) !void {
    for (e.slots.items) |slot| try std.testing.expect(std.mem.findScalar(*Slot, e.retired.items, slot) == null);
    try std.testing.expectEqual(listed.len, e.slots.items.len);
    for (listed, e.slots.items) |name, slot| try std.testing.expectEqualStrings(name, slot.config.name);
    try std.testing.expectEqual(gone.len, e.retired.items.len);
    for (gone) |name| {
        var times: usize = 0;
        for (e.retired.items) |slot| times += @intFromBool(std.mem.eql(u8, slot.config.name, name));
        try std.testing.expectEqual(@as(usize, 1), times);
    }
}

test "a reload whose drop fails at any point retires each dropped slot once, lists the new servers in order, and ends each dropped call once" {
    const argv = [_][]const u8{"x"};
    const before = [_]Config{
        .{ .name = "a", .transport = .{ .stdio = .{ .argv = &argv } }, .host_tag = 0 },
        .{ .name = "b", .transport = .{ .stdio = .{ .argv = &argv } }, .host_tag = 1 },
        .{ .name = "c", .transport = .{ .stdio = .{ .argv = &argv } }, .host_tag = 2 },
        .{ .name = "d", .transport = .{ .stdio = .{ .argv = &argv } }, .host_tag = 3 },
    };
    const after = [_]Config{ before[3], .{ .name = "n", .transport = .{ .stdio = .{ .argv = &argv } }, .host_tag = 4 } };
    // The reload keeps "d", adds "n", and drops "a", "b", and "c". "a" and "b"
    // each have a server and a call in flight, so each drop writes the gate's
    // trace line, then its process's in the server's teardown, before it ends
    // the call. A trace with `room` bytes left fails the drop at the first line
    // that does not fit; the sweep grows `room` until every line fits.
    var room: usize = 0;
    while (true) : (room += 1) {
        errdefer std.debug.print("room: {d}\n", .{room});
        var buffer: [8192]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buffer);
        var tracer: trace.Writer = .init(&out);
        var options = oom_test_options;
        options.trace = &tracer;
        var destroyed: DestroyCount = .{};
        var e: Engine = undefined;
        try e.init(std.testing.io, std.testing.allocator, destroyed.host(), options, &before);
        for (e.slots.items[0..2], [_]Handle{ 1, 2 }) |slot, handle| {
            _ = try e.ensureServer(slot);
            slot.gate.phase = .ready;
            try sendCall(&e, slot, handle, 100 + handle);
        }
        const start = out.end;
        out.buffer = buffer[0 .. start + room];
        const reloaded = e.reload(&after);
        // A full trace fills its room, so a run that left room spare wrote every line.
        const wrote = out.end - start;
        out.buffer = &buffer;

        try expectLists(&e, &.{ "d", "n" }, &.{ "a", "b", "c" });
        try reloaded;
        for ([_]Handle{ 1, 2 }) |handle| {
            var ends: usize = 0;
            for (e.events[0..e.event_count]) |event| if (event.kind == .called and event.kind.called.call == handle) {
                try std.testing.expectEqual(Outcome.cancelled, event.kind.called.outcome);
                ends += 1;
            };
            try std.testing.expectEqual(@as(usize, 1), ends);
        }
        // Once the host read the events, `sweep` frees each dropped slot, and
        // `deinit` the listed ones, each once.
        e.event_count = 0;
        try e.sweep();
        try std.testing.expectEqualSlices(u8, &.{ 1, 1, 1, 0, 0 }, &destroyed.times);
        e.deinit();
        try std.testing.expectEqualSlices(u8, &.{ 1, 1, 1, 1, 1 }, &destroyed.times);
        if (wrote < room) break;
    }
}

test "a reload that runs out of memory at any allocation keeps the servers in the order the host reads them by" {
    const http = @import("io/http.zig");
    const argv = [_][]const u8{"x"};
    const alpha: Config = .{ .name = "alpha", .transport = .{ .stdio = .{ .argv = &argv } } };
    const beta: Config = .{ .name = "beta", .transport = .{ .stdio = .{ .argv = &argv } } };
    const gamma: Config = .{ .name = "gamma", .transport = .{ .stdio = .{ .argv = &argv } } };
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        errdefer std.debug.print("fail_index: {d}\n", .{fail_index});
        var scan: http.ReleaseScan = .{ .needle = "SECRET_MARK" };
        var failing: std.testing.FailingAllocator = .init(scan.allocator(), .{});
        var e: Engine = undefined;
        try e.init(std.testing.io, failing.allocator(), oom_test_host, oom_test_options, &.{ alpha, beta });
        failing.fail_index = failing.alloc_index + fail_index;
        const reloaded = e.reload(&.{ alpha, gamma });
        failing.fail_index = std.math.maxInt(usize);
        // `status` and `stderrTail` take the index of the server in the host's list.
        try std.testing.expectEqualStrings("alpha", e.status(0).name);
        if (reloaded) |_| {
            try std.testing.expectEqualStrings("gamma", e.status(1).name);
            try expectLists(&e, &.{ "alpha", "gamma" }, &.{"beta"});
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqualStrings("beta", e.status(1).name);
            try expectLists(&e, &.{ "alpha", "beta" }, &.{});
        }
        e.deinit();
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        if (reloaded) |_| break else |_| {}
    }
    try std.testing.expect(fail_index > 0);
}

test "init with several servers that runs out of memory at any allocation leaks nothing and wipes every secret" {
    // Safe build modes overwrite every block `free` gives back, so the scan
    // tells a wipe from that overwrite only in ReleaseFast and ReleaseSmall builds.
    const http = @import("io/http.zig");
    const argv = [_][]const u8{"x"};
    const servers = [_]Config{ .{ .name = "running", .transport = .{ .stdio = .{ .argv = &argv } } }, oom_test_web, .{ .name = "other", .transport = .{ .stdio = .{ .argv = &argv } } } };
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        errdefer std.debug.print("fail_index: {d}\n", .{fail_index});
        var scan: http.ReleaseScan = .{ .needle = "SECRET_MARK" };
        var failing: std.testing.FailingAllocator = .init(scan.allocator(), .{ .fail_index = fail_index });
        var e: Engine = undefined;
        const started = e.init(std.testing.io, failing.allocator(), oom_test_host, oom_test_options, &servers);
        if (started) |_| e.deinit() else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        try std.testing.expectEqual(@as(usize, 0), scan.holding.load(.monotonic));
        if (started) |_| break else |_| {}
    }
    try std.testing.expect(fail_index > 0);
}

test "a call that runs out of memory before it reaches its server frees its copies of the tool and the arguments" {
    const http = @import("io/http.zig");
    const argv = [_][]const u8{"x"};
    // The call copies its tool, then its arguments, then grows the slot's call
    // list; then its step makes the slot's server.
    for (0..4) |fail_at| {
        errdefer std.debug.print("fail_at: {d}\n", .{fail_at});
        var scan: http.ReleaseScan = .{ .needle = "SECRET_MARK" };
        var failing: std.testing.FailingAllocator = .init(scan.allocator(), .{});
        var e: Engine = undefined;
        try e.init(std.testing.io, failing.allocator(), oom_test_host, oom_test_options, &.{.{ .name = "s", .transport = .{ .stdio = .{ .argv = &argv } } }});
        failing.fail_index = failing.alloc_index + fail_at;
        try std.testing.expectError(error.OutOfMemory, e.call("s", "tool", "{}"));
        failing.fail_index = std.math.maxInt(usize);
        e.deinit();
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

/// A 2025 MCP server in sh for the tests below: discovery gets an error, so the
/// engine falls back to `initialize`, and every call is answered "hi".
const test_server_script =
    \\while IFS= read -r line; do
    \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
    \\  case "$line" in
    \\    *'"method":"server/discover"'*) printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32601,"message":"Method not found"}}\n' "$id" ;;
    \\    *'"method":"initialize"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{}},"serverInfo":{"name":"fake","version":"1"}}}\n' "$id" ;;
    \\    *'"method":"tools/call"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"hi"}]}}\n' "$id" ;;
    \\  esac
    \\done
;

test "a call that runs out of memory after its gate took it leaves the server to the next call, which connects and is answered" {
    const argv = [_][]const u8{ "/bin/sh", "-c", test_server_script };
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    var e: Engine = undefined;
    try e.init(std.testing.io, failing.allocator(), oom_test_host, oom_test_options, &.{.{ .name = "s", .transport = .{ .stdio = .{ .argv = &argv } } }});
    defer e.deinit();
    // The call copies its tool, then its arguments, then grows the slot's call
    // list; then the gate takes it, and its step makes the slot's server.
    failing.fail_index = failing.alloc_index + 3;
    try std.testing.expectError(error.OutOfMemory, e.call("s", "tool", "{}"));
    try std.testing.expect(failing.has_induced_failure);
    failing.fail_index = std.math.maxInt(usize);
    const slot = e.slots.items[0];
    try std.testing.expectEqual(core.Phase.idle, slot.gate.phase);
    for (slot.gate.calls) |c| try std.testing.expect(!c.used);
    // The server's own tasks allocate from here on, on other threads, so the
    // engine takes the thread-safe testing allocator the failing one wraps.
    e.gpa = std.testing.allocator;

    const handle = try e.call("s", "tool", "{}");
    const deadline = e.now() + 10_000;
    const called = while (e.now() < deadline) {
        const event = (try e.next(100)) orelse continue;
        if (event.kind == .called and event.kind.called.call == handle) break event.kind.called;
    } else return error.Timeout;
    try std.testing.expectEqual(Outcome.result, called.outcome);
}

test "a reload whose drop fails refuses a tool list need waiting on the dropped server, and the host hears it go idle, as a drop that works says" {
    const argv = [_][]const u8{"x"};
    const before = [_]Config{
        .{ .name = "a", .transport = .{ .stdio = .{ .argv = &argv } } },
        .{ .name = "b", .transport = .{ .stdio = .{ .argv = &argv } } },
    };
    // The reload drops "a" while a direct caller waits on its tool list. A
    // trace with `room` bytes left fails the drop at the first line that does
    // not fit, the gate's or the server's teardown's; the sweep grows `room`
    // until every line fits, so the last run is a drop that works.
    var room: usize = 0;
    while (true) : (room += 1) {
        errdefer std.debug.print("room: {d}\n", .{room});
        var buffer: [8192]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buffer);
        var tracer: trace.Writer = .init(&out);
        var options = oom_test_options;
        options.trace = &tracer;
        var e: Engine = undefined;
        try e.init(std.testing.io, std.testing.allocator, oom_test_host, options, &before);
        defer e.deinit();
        const slot = e.slots.items[0];
        _ = try e.ensureServer(slot);
        slot.gate.phase = .connecting;
        slot.gate.need = true;
        const start = out.end;
        out.buffer = buffer[0 .. start + room];
        try e.reload(before[1..]);
        const wrote = out.end - start;
        out.buffer = &buffer;

        var refused: usize = 0;
        var idle: usize = 0;
        for (e.events[0..e.event_count]) |event| {
            if (!std.mem.eql(u8, event.server, "a")) continue;
            switch (event.kind) {
                .server => |s| if (s == .tools and !s.tools.ok) {
                    refused += 1;
                },
                .phase => |p| if (p == .idle) {
                    idle += 1;
                },
                else => {},
            }
        }
        try std.testing.expectEqual(@as(usize, 1), refused);
        try std.testing.expectEqual(@as(usize, 1), idle);
        if (wrote < room) break;
    }
}

test "the resource is part of a server's config, so a new one restarts it" {
    const argv = [_][]const u8{"x"};
    const a: Config = .{ .name = "x", .transport = .{ .stdio = .{ .argv = &argv } }, .auth = .{ .resource = "https://a.example/" } };
    var b = a;
    try std.testing.expect(same(a, b));
    b.auth.resource = "https://b.example/";
    try std.testing.expect(!same(a, b));
    b.auth.resource = null;
    try std.testing.expect(!same(a, b));
}

test "the scopes are part of a server's config, so new ones restart it" {
    const argv = [_][]const u8{"x"};
    const a: Config = .{ .name = "x", .transport = .{ .stdio = .{ .argv = &argv } }, .auth = .{ .scopes = "a.read" } };
    var b = a;
    try std.testing.expect(same(a, b));
    b.auth.scopes = "a.write";
    try std.testing.expect(!same(a, b));
    b.auth.scopes = null;
    try std.testing.expect(!same(a, b));
}

test "an HTTP server never stops by idle, though a stdio server keeps the limit" {
    var e: Engine = undefined;
    const argv = [_][]const u8{"x"};
    const servers = [_]Config{
        .{ .name = "web", .transport = .{ .http = .{ .url = "https://web.example.invalid/mcp" } } },
        .{ .name = "cli", .transport = .{ .stdio = .{ .argv = &argv } } },
    };
    try e.init(std.testing.io, std.testing.allocator, .{ .context = &TestHost.context, .allow = TestHost.allow, .log = TestHost.log }, .{
        .client = .{ .info = .{ .name = "test", .version = "0" } },
        .gate = .{ .idle_ms = 600_000 },
    }, &servers);
    defer e.deinit();
    // An idle stop saves nothing for a server with no process, and dropping
    // its connection would only make the next call pay for it.
    try std.testing.expectEqual(@as(u32, 0), e.slots.items[0].gate.config.idle_ms);
    try std.testing.expectEqual(@as(u32, 600_000), e.slots.items[1].gate.config.idle_ms);
}

test "a server's own timeouts replace the engine's, and the others keep the engine's" {
    var e: Engine = undefined;
    const servers = [_]Config{
        .{ .name = "plain", .transport = .{ .http = .{ .url = "https://plain.example.invalid/mcp" } } },
        .{ .name = "tuned", .transport = .{ .http = .{ .url = "https://tuned.example.invalid/mcp" } }, .timeouts = .{ .start_ms = 5_000, .idle_ms = 90_000 } },
    };
    try e.init(std.testing.io, std.testing.allocator, .{ .context = &TestHost.context, .allow = TestHost.allow, .log = TestHost.log }, .{
        .client = .{ .info = .{ .name = "test", .version = "0" } },
        .timeouts = .{ .start_ms = 20_000 },
    }, &servers);
    defer e.deinit();

    const plain = try e.ensureServer(e.slots.items[0]);
    const tuned = try e.ensureServer(e.slots.items[1]);
    try std.testing.expectEqual(@as(u32, 20_000), plain.options.timeouts.start_ms);
    try std.testing.expectEqual(@as(u32, 5_000), tuned.options.timeouts.start_ms);
    try std.testing.expectEqual(@as(u32, 90_000), tuned.options.timeouts.idle_ms);
    // A reload that changes only the timeouts replaces the server.
    var retimed = servers[1];
    retimed.timeouts = .{ .start_ms = 6_000 };
    try std.testing.expect(same(servers[1], servers[1]));
    try std.testing.expect(!same(servers[1], retimed));
    try std.testing.expect(!same(servers[0], .{ .name = "plain", .transport = servers[0].transport, .timeouts = .{} }));
}

/// Sends a call on a ready slot as `stepFor` does: the gate sends it at once,
/// and the slot keeps it in flight under the server's handle.
fn sendCall(e: *Engine, slot: *Slot, handle: Handle, sent: server_mod.Handle) !void {
    var out: core.Output = .{};
    try slot.gate.step(.{ .asked = .{ .call = handle, .allowed = true } }, &out);
    try std.testing.expectEqualSlices(core.Effect, &.{.{ .send = handle }}, out.effects());
    try slot.calls.append(e.gpa, .{ .handle = handle, .sent = sent, .name = try e.gpa.dupe(u8, "tool"), .arguments = null });
}

test "two calls lost in a row restart an HTTP link, not a stdio one" {
    const argv = [_][]const u8{"/bin/cat"};
    const servers = [_]Config{
        .{ .name = "web", .transport = .{ .http = .{ .url = "https://web.example.invalid/mcp" } } },
        .{ .name = "local", .transport = .{ .stdio = .{ .argv = &argv } } },
    };
    var e: Engine = undefined;
    try e.init(std.testing.io, std.testing.allocator, .{ .context = &TestHost.context, .allow = TestHost.allow, .log = TestHost.log }, .{
        .client = .{ .info = .{ .name = "test", .version = "0" } },
    }, &servers);
    defer e.deinit();
    const web = e.slots.items[0];
    const local = e.slots.items[1];
    for ([_]*Slot{ web, local }) |slot| {
        _ = try e.ensureServer(slot);
        slot.gate.phase = .ready;
    }

    for ([_]Handle{ 1, 2 }) |handle| {
        try sendCall(&e, web, handle, 100 + handle);
        try e.onServer(web, .{ .called = .{ .handle = 100 + handle, .outcome = .lost, .maybe_ran = true, .timed_out = false, .answer = null, .lost_why = .stream_broken, .status = 503 } });
        // Only the second loss restarts the link, and the host hears it on that call.
        try expectLastLost(&e, .stream_broken, 503, handle == 2);
    }
    try std.testing.expectEqual(core.Phase.idle, web.gate.phase);
    try std.testing.expectEqual(@as(u8, 0), web.gate.lost);

    for ([_]Handle{ 1, 2 }) |handle| {
        try sendCall(&e, local, handle, 200 + handle);
        try e.onServer(local, .{ .called = .{ .handle = 200 + handle, .outcome = .lost, .maybe_ran = true, .timed_out = false, .answer = null, .lost_why = .link_down } });
        try expectLastLost(&e, .link_down, 0, false);
    }
    try std.testing.expectEqual(core.Phase.ready, local.gate.phase);
    try std.testing.expectEqual(@as(u8, 0), local.gate.lost);
}

test "oversized replies do not restart an HTTP link" {
    const servers = [_]Config{
        .{ .name = "web", .transport = .{ .http = .{ .url = "https://web.example.invalid/mcp" } } },
    };
    var e: Engine = undefined;
    try e.init(std.testing.io, std.testing.allocator, .{ .context = &TestHost.context, .allow = TestHost.allow, .log = TestHost.log }, .{
        .client = .{ .info = .{ .name = "test", .version = "0" } },
    }, &servers);
    defer e.deinit();
    const web = e.slots.items[0];
    _ = try e.ensureServer(web);
    web.gate.phase = .ready;

    for ([_]Handle{ 1, 2 }) |handle| {
        try sendCall(&e, web, handle, 100 + handle);
        try e.onServer(web, .{ .called = .{ .handle = 100 + handle, .outcome = .lost, .maybe_ran = true, .timed_out = false, .answer = null, .oversized = true, .lost_why = .too_large, .status = 200 } });
        try expectLastLost(&e, .too_large, 200, false);
        try std.testing.expectEqual(core.Phase.ready, web.gate.phase);
        try std.testing.expectEqual(@as(u8, 0), web.gate.lost);
    }
}

/// Checks the host event the engine emitted last: a lost call with its reason, status, and restart flag.
fn expectLastLost(e: *const Engine, why: server_mod.LostWhy, status: u16, restarted: bool) !void {
    const last = e.events[e.event_count - 1];
    try std.testing.expect(last.kind == .called);
    const called = last.kind.called;
    try std.testing.expectEqual(why, called.lost_why.?);
    try std.testing.expectEqual(status, called.status);
    try std.testing.expectEqual(restarted, called.restarted);
}
