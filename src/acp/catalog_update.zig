//! Sends a session's config options again once the model catalog that was on
//! its way when the session opened lands, as one ACP v1 `session/update` with
//! `sessionUpdate: "config_option_update"` and the complete `configOptions`.
//!
//! `session/new`, `session/load` and `session/resume` answer at once with
//! what fx holds, and never wait for the catalog (RULES R2.1). Only the
//! reader's thread takes a landed catalog into the server's resolver, as for
//! every reply that lists models, and only while no prompt runs and no
//! subagent works: a prompt's turn reads the server's resolver itself. The
//! reader waits for input and for the load together (`waitForInputOrLoad`),
//! so the update goes out as soon as the load ends, after the reply it
//! changes, and only when it changes what the client last got
//! (`tests/tla/acp_eof/CatalogUpdate.tla`).

const std = @import("std");
const builtin = @import("builtin");
const host_target = @import("../core/hosts/target.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const io_mod = @import("../core/shared/io.zig");
const jsonrpc = @import("jsonrpc.zig");
const server = @import("server.zig");
const gateway_provider = @import("../core/gateway/gateway_provider.zig");
const sessions = @import("sessions.zig");

const Allocator = std.mem.Allocator;
const writeJsonStr = jsonrpc.writeJsonStr;

/// A setup reply whose session waits for the catalog's load.
pub const FollowUp = struct {
    /// Owned by the server's allocator.
    session_id: []u8,
    /// The `configOptions` array the client last got for the session, owned
    /// by the server's allocator.
    sent: []u8,

    fn deinit(self: *FollowUp, alloc: Allocator) void {
        alloc.free(self.session_id);
        alloc.free(self.sent);
    }
};

/// The pipe each catalog load writes to when it ends
/// (`CapabilityResolver.load_ended_fd`), so the reader wakes for it while it
/// waits for input. Closed only when the resolver has joined every load.
pub const Wake = struct {
    fds: [2]std.posix.fd_t = .{ -1, -1 },

    pub fn isOpen(self: *const Wake) bool {
        return self.fds[0] >= 0;
    }

    pub fn close(self: *Wake) void {
        if (comptime host_target.is_wasm) return;
        if (!self.isOpen()) return;
        _ = std.c.close(self.fds[0]);
        _ = std.c.close(self.fds[1]);
        self.fds = .{ -1, -1 };
    }

    /// Reads every byte the loads wrote. The pipe does not block, so this
    /// ends once it is empty.
    fn drain(self: *const Wake) void {
        var bytes: [64]u8 = undefined;
        while (true) {
            const count = std.c.read(self.fds[0], &bytes, bytes.len);
            if (count <= 0) return;
        }
    }
};

/// Opens the wake pipe for a reader that reads a file it can wait on. A
/// reader with no file, such as libfx's callback, gets none: its session
/// loads the catalog right after the reply instead (`afterSetupReply`).
pub fn openWake(state: *server.ServerState, reader: *const jsonrpc.Reader) void {
    if (comptime host_target.is_wasm or builtin.single_threaded) return;
    const input = reader.fd orelse return;
    // macOS does not poll some devices; such an input is read as a callback's.
    var probe = [_]std.posix.pollfd{.{ .fd = input, .events = std.posix.POLL.IN, .revents = 0 }};
    _ = std.posix.poll(&probe, 0) catch |err| {
        debug_trace.logf("acp", "event=catalog_update_wake_unavailable err={s}", .{@errorName(err)});
        return;
    };
    if (probe[0].revents & std.posix.POLL.NVAL != 0) {
        debug_trace.logf("acp", "event=catalog_update_wake_unavailable reason=input_not_pollable", .{});
        return;
    }
    const fds = std.Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true }) catch |err| {
        debug_trace.logf("acp", "event=catalog_update_wake_unavailable err={s}", .{@errorName(err)});
        return;
    };
    state.catalog_wake = .{ .fds = fds };
}

/// The file the subagent host writes to when its tree goes quiet, so an
/// update that waited for the subagents goes out then
/// (`tool_host.Runtime.quiet_wake`). Null for a client that does not apply
/// `config_option_update`, which gets no update.
pub fn subagentsQuietWakeFd(state: *const server.ServerState) ?std.posix.fd_t {
    return loadEndedFd(state, state.client_config_option_updates);
}

/// Tests only: set just before the reader polls in `waitForInputOrLoad`, so
/// a test ends what the reader waits for only once it waits.
pub var test_poll_entered: ?*std.Io.Event = null;

/// The file catalog loads write to when they end, for a client that applies
/// `config_option_update` (`ServerState.client_config_option_updates`).
pub fn loadEndedFd(state: *const server.ServerState, client_applies_updates: bool) ?std.posix.fd_t {
    if (!client_applies_updates or !state.catalog_wake.isOpen()) return null;
    return state.catalog_wake.fds[1];
}

/// The wake pipe write end for background work that wakes the reader
/// regardless of `client_config_option_updates`, such as the launch credential
/// read or off-thread config hooks (`waitForInputOrLoad`).
pub fn startupReadEndedFd(state: *const server.ServerState) ?std.posix.fd_t {
    if (!state.catalog_wake.isOpen()) return null;
    return state.catalog_wake.fds[1];
}

/// Frees the follow-up, if one waits.
pub fn clear(state: *server.ServerState) void {
    if (state.catalog_follow_up) |*follow_up| follow_up.deinit(state.alloc);
    state.catalog_follow_up = null;
}

/// Before a setup reply: takes a catalog load that already ended, without
/// waiting, so the reply lists what has arrived.
pub fn takeLanded(state: *server.ServerState) void {
    const request = server.sessionCatalogRequest(state, null) orelse return;
    if (!server.mayRefreshCatalog(state)) {
        debug_trace.logf("acp", "event=model_catalog_refresh_skipped session={s} reason=subagents_working", .{request.session_id});
        return;
    }
    _ = state.capability_resolver.adoptEndedLoad(state.alloc, request.provider, request.input.access);
}

/// Before a prompt's turn starts, while a follow-up waits: the turn reads
/// the server's catalog, so the reader takes the load first, with the wait
/// and the EOF and cancel watch `refreshModelCatalogForOptions` has, and
/// sends the update before the turn's first line. EOF or a cancel of the
/// prompt during the wait returns `error.Cancelled`: the turn must not start.
/// The follow-up then waits on for a load that still runs, and a load that
/// ended just after the cancel was taken already, so its update goes out now.
pub fn beforePrompt(state: *server.ServerState, alloc: Allocator) !void {
    if (state.catalog_follow_up == null) return;
    defer sendLanded(state, alloc);
    try server.refreshModelCatalog(state);
}

/// After a setup reply that listed `sent` as the session's `configOptions`.
/// When the catalog needs a load that runs on its own thread, the reader
/// waits for it beside the input and sends the update once it ends
/// (`sendLanded`). A provider that loads only on the caller's thread, or a
/// reader with no file to wait on, loads now, after the reply, with the wait
/// `refreshModelCatalogForOptions` has, then sends the update. Nothing it does
/// fails the request: the reply is out.
pub fn afterSetupReply(state: *server.ServerState, alloc: Allocator, sent: []const u8) void {
    clear(state);
    const request = server.sessionCatalogRequest(state, null) orelse return;
    // The catalog loads with the launch credential, which is still being
    // read: the load starts once the read ends, and the update follows it.
    if (server.startupCredentialPending(state) and state.catalog_wake.isOpen()) {
        remember(state, request.session_id, sent) catch |err| {
            debug_trace.logf("acp", "event=catalog_update outcome=dropped session={s} reason={s}", .{ request.session_id, @errorName(err) });
        };
        return;
    }
    if (!state.capability_resolver.refreshDue(request.provider, request.input.access)) return;
    if (state.catalog_wake.isOpen() and request.provider.reports_connection) {
        state.capability_resolver.startLoad(state.alloc, request.provider, request.input);
        if (loadWaitsForReader(state)) {
            remember(state, request.session_id, sent) catch |err| {
                debug_trace.logf("acp", "event=catalog_update outcome=dropped session={s} reason={s}", .{ request.session_id, @errorName(err) });
            };
            return;
        }
    }
    server.refreshModelCatalogForOptions(state) catch |err| {
        debug_trace.logf("acp", "event=catalog_update outcome=dropped session={s} reason={s}", .{ request.session_id, @errorName(err) });
        return;
    };
    sendIfChanged(state, alloc, sent);
}

/// Whether the reader must take the resolver's load later: it still runs,
/// or it ended while subagents work, which `refreshModelCatalogForOptions`
/// would leave untaken.
fn loadWaitsForReader(state: *const server.ServerState) bool {
    const resolver = &state.capability_resolver;
    return resolver.loadRunning() or (resolver.loadEnded() and !server.mayRefreshCatalog(state));
}

fn remember(state: *server.ServerState, session_id: []const u8, sent: []const u8) Allocator.Error!void {
    const id_copy = try state.alloc.dupe(u8, session_id);
    errdefer state.alloc.free(id_copy);
    const sent_copy = try state.alloc.dupe(u8, sent);
    state.catalog_follow_up = .{ .session_id = id_copy, .sent = sent_copy };
    debug_trace.logf("acp", "event=catalog_update outcome=waiting session={s}", .{session_id});
}

/// A later reply that listed the session's `configOptions`, such as
/// `session/set_config_option`'s, is what the client last got.
pub fn noteSent(state: *server.ServerState, sent: []const u8) void {
    const follow_up = if (state.catalog_follow_up) |*value| value else return;
    const copy = state.alloc.dupe(u8, sent) catch {
        // The update then compares against the older reply, and may repeat
        // what this one listed; it never drops a change.
        debug_trace.logf("acp", "event=catalog_update baseline_kept reason=OutOfMemory", .{});
        return;
    };
    state.alloc.free(follow_up.sent);
    follow_up.sent = copy;
}

/// Where a launch credential read or a catalog load is: none that the reader
/// has not taken, one that runs, or one that ended and waits for the reader.
pub const Progress = enum { none, running, ended };

/// What the reader does before it reads the next line.
const WaitPlan = enum {
    /// Read the line: nothing else can need the reader.
    read_input,
    /// Go round the loop now: what the reader would wait for has ended, and
    /// its wake byte may already be gone (`tests/tla/acp_eof/CatalogUpdate.tla`
    /// mutant lost-wake).
    take_now,
    /// Wait for the input and the wake pipe together.
    wait_both,
};

/// What `waitPlan` decides on. While no prompt runs, only the reader's thread
/// takes a read or a load, so one that it has not taken stays there until it
/// does, and each writes its wake byte after it ended. So waiting while one
/// is untaken can miss no wake, where waiting only while one runs could: it
/// can end between the loop's take and this check.
const WaitFacts = struct {
    wake_open: bool,
    startup_read: Progress,
    follow_up: bool,
    prompt_runs: bool,
    /// The launch credential is not the server's yet, so no load starts and
    /// `sendLanded` keeps the follow-up until a request settles it.
    startup_credential_pending: bool,
    /// `.none` where `waitPlan` does not read it (`readsLoad`).
    load: Progress,
    /// No subagent works (`server.mayRefreshCatalog`). While one works,
    /// `sendLanded` keeps the follow-up, and the host writes the pipe when
    /// the subagents go quiet (`tool_host.Runtime.quiet_wake`).
    may_refresh_catalog: bool,
    /// Off-thread ACP config/model-switch hook job progress.
    config_hook: Progress = .none,
};

/// Pure: whether the reader waits for more than input. A launch credential
/// read the reader has not taken needs it whether or not a follow-up waits.
/// While a turn runs only its thread changes the resolver, so the reader
/// waits for the turn's end (`wakeReader`); a reply it sends meanwhile reads
/// it under `lockAdoption`. A follow-up whose load ended, or that a turn
/// already took, waits only for the subagents: `sendLanded` ends it once they
/// are quiet, so going round at once cannot spin. An ended config hook always
/// takes immediately (even while a prompt runs), while a running config hook
/// promotes `.read_input` to `.wait_both` only after checking `startup_read`
/// and `load` so an already-ended read or load is never delayed.
fn waitPlan(facts: WaitFacts) WaitPlan {
    if (!facts.wake_open) return .read_input;
    if (facts.config_hook == .ended) return .take_now;
    const hook_running = facts.config_hook == .running;
    const base: WaitPlan = base: {
        switch (facts.startup_read) {
            .running => break :base .wait_both,
            .ended => break :base if (facts.prompt_runs) .wait_both else .take_now,
            .none => {},
        }
        if (!facts.follow_up) break :base .read_input;
        if (facts.prompt_runs) break :base .wait_both;
        if (facts.startup_credential_pending) break :base .read_input;
        break :base switch (facts.load) {
            .running => .wait_both,
            .ended, .none => if (facts.may_refresh_catalog) .take_now else .wait_both,
        };
    };
    return if (hook_running and base == .read_input) .wait_both else base;
}

test "the reader waits for every read or load it has not taken, and loops at once for one that already ended" {
    const base: WaitFacts = .{ .wake_open = true, .startup_read = .none, .follow_up = false, .prompt_runs = false, .startup_credential_pending = false, .load = .none, .may_refresh_catalog = true };
    try std.testing.expectEqual(WaitPlan.read_input, waitPlan(base));
    var read = base;
    read.startup_read = .running;
    try std.testing.expectEqual(WaitPlan.wait_both, waitPlan(read));
    read.startup_read = .ended;
    try std.testing.expectEqual(WaitPlan.take_now, waitPlan(read));
    var follow = base;
    follow.follow_up = true;
    follow.load = .running;
    try std.testing.expectEqual(WaitPlan.wait_both, waitPlan(follow));
    follow.load = .ended;
    try std.testing.expectEqual(WaitPlan.take_now, waitPlan(follow));
    // `sendLanded` would not take it, so a loop at once would spin; the
    // subagents' quiet wakes the reader instead.
    follow.may_refresh_catalog = false;
    try std.testing.expectEqual(WaitPlan.wait_both, waitPlan(follow));
    follow.prompt_runs = true;
    try std.testing.expectEqual(WaitPlan.wait_both, waitPlan(follow));
    // A launch read that ended unreadable: no load starts until a request
    // settles the credential, and only input brings one.
    var unsettled = base;
    unsettled.follow_up = true;
    unsettled.startup_credential_pending = true;
    try std.testing.expectEqual(WaitPlan.read_input, waitPlan(unsettled));
    var closed = read;
    closed.wake_open = false;
    try std.testing.expectEqual(WaitPlan.read_input, waitPlan(closed));
}

test "waitPlan takes ended config hooks immediately and promotes running config hooks without delaying ended reads or loads" {
    const base: WaitFacts = .{ .wake_open = true, .startup_read = .none, .follow_up = false, .prompt_runs = false, .startup_credential_pending = false, .load = .none, .may_refresh_catalog = true };

    var running = base;
    running.config_hook = .running;
    try std.testing.expectEqual(WaitPlan.wait_both, waitPlan(running));

    var ended = base;
    ended.config_hook = .ended;
    try std.testing.expectEqual(WaitPlan.take_now, waitPlan(ended));
    // An ended config hook takes even while a prompt runs or subagents block catalog refresh.
    ended.prompt_runs = true;
    ended.may_refresh_catalog = false;
    try std.testing.expectEqual(WaitPlan.take_now, waitPlan(ended));

    // A running config hook must not demote an already-ended startup read or catalog load from .take_now.
    var read_ended = running;
    read_ended.startup_read = .ended;
    try std.testing.expectEqual(WaitPlan.take_now, waitPlan(read_ended));
    read_ended.prompt_runs = true;
    try std.testing.expectEqual(WaitPlan.wait_both, waitPlan(read_ended));

    var load_ended = running;
    load_ended.follow_up = true;
    load_ended.load = .ended;
    try std.testing.expectEqual(WaitPlan.take_now, waitPlan(load_ended));

    // When wake pipe is closed, always fall back to read_input.
    var closed = ended;
    closed.wake_open = false;
    try std.testing.expectEqual(WaitPlan.read_input, waitPlan(closed));
}

test "the reader waits for the subagents' quiet when a turn already took the load a follow-up waits for" {
    const taken: WaitFacts = .{ .wake_open = true, .startup_read = .none, .follow_up = true, .prompt_runs = false, .startup_credential_pending = false, .load = .none, .may_refresh_catalog = false };
    try std.testing.expectEqual(WaitPlan.wait_both, waitPlan(taken));
    // The subagents went quiet after `sendLanded` looked: it ends the
    // follow-up now, so going round cannot spin.
    var quiet = taken;
    quiet.may_refresh_catalog = true;
    try std.testing.expectEqual(WaitPlan.take_now, waitPlan(quiet));
}

/// Pure: whether `waitPlan` reads the load. Without a follow-up, or while a
/// prompt runs, it decides before it reads the load.
fn readsLoad(follow_up: bool, prompt_runs: bool) bool {
    return follow_up and !prompt_runs;
}

test "the reader's wait is the same with the load left out wherever it does not read the load" {
    const progress = [_]Progress{ .none, .running, .ended };
    const bools = [_]bool{ false, true };
    var checked: usize = 0;
    for (bools) |wake_open| for (progress) |startup_read| for (bools) |follow_up| for (bools) |prompt_runs| for (bools) |startup_credential_pending| for (progress) |load| for (bools) |may_refresh_catalog| {
        if (readsLoad(follow_up, prompt_runs)) continue;
        const facts: WaitFacts = .{ .wake_open = wake_open, .startup_read = startup_read, .follow_up = follow_up, .prompt_runs = prompt_runs, .startup_credential_pending = startup_credential_pending, .load = load, .may_refresh_catalog = may_refresh_catalog };
        var unread = facts;
        unread.load = .none;
        try std.testing.expectEqual(waitPlan(facts), waitPlan(unread));
        checked += 1;
    };
    // 2 * 3 * 2 * 2 * 2 * 3 * 2 = 288 cases, of which 2 * 3 * 2 * 3 * 2 = 72 read the load.
    try std.testing.expectEqual(@as(usize, 216), checked);
}

/// Tests only: how many times the reader read the resolver's load.
pub var test_load_reads: std.atomic.Value(usize) = .init(0);

fn loadProgress(resolver: *const gateway_provider.CapabilityResolver) Progress {
    if (comptime builtin.is_test) _ = test_load_reads.fetchAdd(1, .seq_cst);
    // Running first: a load the reader has not taken stays, so one that ends
    // between the two checks reads as ended.
    if (resolver.loadRunning()) return .running;
    if (resolver.loadEnded()) return .ended;
    return .none;
}

fn waitFacts(state: *const server.ServerState) WaitFacts {
    const follow_up = state.catalog_follow_up != null;
    // A prompt's thread can take the load and free it (`loadWithin` in
    // gateway_provider.zig), so the reader reads the load only when it sees
    // no prompt. Only the reader's thread sets `active_prompt`, after the
    // prompt's thread starts, and clears it once it joined that thread
    // (`reapActivePrompt`), so then no prompt touches the resolver until the
    // reader dispatches the next request.
    const prompt_runs = state.active_prompt != null;
    return .{
        .wake_open = state.catalog_wake.isOpen(),
        .startup_read = server.startupReadProgress(state),
        .follow_up = follow_up,
        .prompt_runs = prompt_runs,
        .startup_credential_pending = server.startupCredentialPending(state),
        .load = if (readsLoad(follow_up, prompt_runs)) loadProgress(&state.capability_resolver) else .none,
        .may_refresh_catalog = server.mayRefreshCatalog(state),
        .config_hook = server.configHookProgress(state),
    };
}

/// From a prompt's thread once its turn is answered: wakes a reader that
/// waits for the turn to end, so a follow-up the turn held goes out with no
/// more input. The reader opens the pipe before any prompt and closes it
/// after it joined the last one.
pub fn wakeReader(state: *const server.ServerState) void {
    if (comptime host_target.is_wasm) return;
    // Set at `initialize`, before any prompt's thread starts.
    if (!state.client_config_option_updates or !state.catalog_wake.isOpen()) return;
    // A write that fails finds the pipe full, which already holds a wake.
    _ = std.c.write(state.catalog_wake.fds[1], &[1]u8{0}, 1);
}

/// Waits until the client's input can be read, or the launch credential
/// read, the load a follow-up waits for, or the turn that holds it ends
/// (`waitPlan`). Returns true when the pipe woke it, or when what it would
/// wait for has already ended, so the reader takes it before it reads on.
/// It returns false at once when nothing waits or a whole line is already
/// buffered.
pub fn waitForInputOrLoad(state: *server.ServerState, reader: *const jsonrpc.Reader) bool {
    if (comptime host_target.is_wasm or builtin.single_threaded) return false;
    switch (waitPlan(waitFacts(state))) {
        .read_input => return false,
        .take_now => {
            // A wake byte that comes after this drain wakes one later wait,
            // which finds nothing new and waits again.
            state.catalog_wake.drain();
            return true;
        },
        .wait_both => {},
    }
    const fd = reader.fd orelse return false;
    if (reader.ended or std.mem.findScalar(u8, reader.unread(), '\n') != null) return false;
    var fds = [_]std.posix.pollfd{
        .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 },
        .{ .fd = state.catalog_wake.fds[0], .events = std.posix.POLL.IN, .revents = 0 },
    };
    if (comptime builtin.is_test) {
        if (test_poll_entered) |entered| entered.set(io_mod.getIo());
    }
    _ = std.posix.poll(&fds, -1) catch |err| {
        // The read that follows blocks as before; the update goes out at the
        // next line instead.
        debug_trace.logf("acp", "event=catalog_update poll_failed err={s}", .{@errorName(err)});
        return false;
    };
    if (fds[1].revents == 0) return false;
    state.catalog_wake.drain();
    return true;
}

/// Tests only: empties the wake pipe, as a wait that read the wake does.
pub fn drainWakeForTest(state: *const server.ServerState) void {
    comptime std.debug.assert(builtin.is_test);
    state.catalog_wake.drain();
}

/// Sends the update once the load a follow-up waits for has ended, if no
/// prompt runs and no subagent works; otherwise the follow-up keeps waiting.
pub fn sendLanded(state: *server.ServerState, alloc: Allocator) void {
    const follow_up = state.catalog_follow_up orelse return;
    if (state.active_prompt != null or !server.mayRefreshCatalog(state)) return;
    // The load starts once the launch credential is the server's.
    if (server.startupCredentialPending(state)) return;
    if (state.capability_resolver.loadRunning()) return;
    defer clear(state);
    const request = server.sessionCatalogRequest(state, null) orelse return;
    // A later setup reply replaces the follow-up; any other change of the
    // active session ends it.
    if (!std.mem.eql(u8, request.session_id, follow_up.session_id)) return;
    _ = state.capability_resolver.adoptEndedLoad(state.alloc, request.provider, request.input.access);
    sendIfChanged(state, alloc, follow_up.sent);
}

/// Sends the active session's `configOptions` when the catalog is the
/// session's and they differ from `sent`. A catalog that failed sends
/// nothing: the options stay as the client got them.
fn sendIfChanged(state: *server.ServerState, alloc: Allocator, sent: []const u8) void {
    const active = if (state.active_session) |*session| session else return;
    if (state.capability_resolver.catalogEntriesFor(active.provider) == null) {
        debug_trace.logf("acp", "event=catalog_update outcome=no_catalog session={s}", .{active.session_id});
        return;
    }
    send(state, alloc, sent) catch |err| {
        debug_trace.logf("acp", "event=catalog_update outcome=dropped session={s} reason={s}", .{ active.session_id, @errorName(err) });
    };
}

fn send(state: *server.ServerState, alloc: Allocator, sent: []const u8) !void {
    const active = &state.active_session.?;
    var options: std.Io.Writer.Allocating = .init(alloc);
    defer options.deinit();
    try sessions.writeConfigOptions(&options.writer, state, sessions.activeConfigChoice(state));
    if (std.mem.eql(u8, options.writer.buffered(), sent)) {
        debug_trace.logf("acp", "event=catalog_update outcome=unchanged session={s}", .{active.session_id});
        return;
    }
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(active.session_id, &out.writer);
    try out.writer.writeAll(",\"update\":{\"sessionUpdate\":\"config_option_update\",\"configOptions\":");
    try out.writer.writeAll(options.writer.buffered());
    try out.writer.writeAll("}}");
    try state.writer.writeNotification(alloc, "session/update", out.writer.buffered());
    debug_trace.logf("acp", "event=catalog_update outcome=sent session={s}", .{active.session_id});
}
