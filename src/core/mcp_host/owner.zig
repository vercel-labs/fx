//! The MCP owner process: one per profile and build, running every shared
//! server once for all fx sessions of that build
//! (`tests/tla/mcp_host/SharedServers.tla`). It is started
//! detached as `fx --fx-internal-mcp-owner <fx_home>` (`run`), or on a thread
//! by a test (`serve`).
//!
//! It takes an advisory lock under `<fx_home>/run`, and a second owner that
//! finds the lock taken exits at once. Holding it, it listens on a private
//! socket and runs one `owner_core.zig` route table and one `mcp.engine` with
//! the idle gate, one slot per share key. A reader thread turns each client's
//! frames into events and a writer thread drains a bounded queue per client.
//! When its last client leaves, the route table disconnects the server of
//! every key it alone held, and 500 ms later the owner exits: close the
//! listening socket, delete the socket file, then release the lock. SIGTERM
//! and the `stop` flag end it the same way, and the engine's deinit stops
//! every server it still runs.
const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const collections = @import("../shared/collections.zig");
const text_utils = @import("../shared/text_utils.zig");
const json_decode = @import("../shared/json_decode.zig");
const builtin = @import("builtin");
const build_options = @import("build_options");
const io_mod = @import("../shared/io.zig");
const child_wait = @import("../shared/child_wait.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const tls_roots = @import("../shared/tls_roots.zig");
const net_proxy = @import("../shared/net_proxy.zig");
const mcp = @import("../../mcp/mcp.zig");
const secret = @import("../auth/secret.zig");
const core = @import("owner_core.zig");
const owner_test_controls = @import("owner_test_controls.zig");
const wire = @import("owner_wire.zig");
const idle_control = @import("idle_control.zig");
const dropped_tools = @import("dropped_tools.zig");
const process_door = @import("process_door.zig");

const Allocator = std.mem.Allocator;
const engine = mcp.engine;

/// The internal mode's flag; exactly one argument follows it, fx's home.
pub const mode = "--fx-internal-mcp-owner";
pub const run_dir_name = "run";

/// Set by tests, 1 to 64 bytes: the build the owner's names carry in place of
/// the version and the commit, so one binary can run two builds' owners.
const test_build_env = "FX_TEST_MCP_OWNER_BUILD";
const test_build_max_bytes = 64;
const name_prefix = "mcp-owner-";
/// 40 bits of the hash: one person's builds never meet on a collision.
const build_id_bytes = 5;
const name_bytes = name_prefix.len + 2 * build_id_bytes + ".sock".len;

pub const Names = struct {
    socket: [name_bytes]u8,
    lock: [name_bytes]u8,
};

/// The socket's and the lock's names. They carry a hash of the wire version
/// and this build's version and commit, so a session joins only an owner of
/// its own build and never one that speaks another protocol
/// (`tests/tla/mcp_host/SharedServers.tla` OwnerMatchesBuild).
pub fn names() Names {
    return namesFor(testBuild(io_mod.getenv(test_build_env)) orelse .{ .release = .{
        .version = build_options.app_version,
        .commit = build_options.git_commit,
    } });
}

const BuildId = union(enum) {
    release: struct { version: []const u8, commit: []const u8 },
    test_build: []const u8,
};

/// A test's build, or null when `text` is absent, empty, or over the limit.
fn testBuild(text: ?[]const u8) ?BuildId {
    const build = text orelse return null;
    if (build.len == 0 or build.len > test_build_max_bytes) return null;
    return .{ .test_build = build };
}

fn namesFor(build: BuildId) Names {
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    hashPart(&hash, std.fmt.comptimePrint("{d}", .{wire.version}));
    switch (build) {
        .release => |release| {
            hashPart(&hash, release.version);
            hashPart(&hash, release.commit);
        },
        .test_build => |test_build| hashPart(&hash, test_build),
    }
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    hash.final(&digest);
    const id = std.fmt.bytesToHex(digest[0..build_id_bytes].*, .lower);
    return .{
        .socket = name_prefix.* ++ id ++ ".sock".*,
        .lock = name_prefix.* ++ id ++ ".lock".*,
    };
}

/// Each part goes in after its length, so no two lists of parts hash alike.
fn hashPart(hash: *std.crypto.hash.sha2.Sha256, part: []const u8) void {
    var length: [4]u8 = undefined;
    std.mem.writeInt(u32, &length, @intCast(part.len), .little);
    hash.update(&length);
    hash.update(part);
}

/// How long the owner waits for a client to reconnect after the last one left.
pub const exit_grace_ms: i64 = 500;
/// Polling interval used only by test-only `serve()` to observe its caller's
/// external atomic `stop` flag (`run()` blocks on `poll(..., -1)`).
const poll_ms = 20;
/// Upper bound on an idle `ownerLoop` wait; events, disconnects, and shutdown
/// wake `engine` immediately via `Bell.ring`.
const idle_wait_ms: u32 = 60_000;
/// Retry interval when an event is held waiting for a retired server process
/// to finish stopping (matches `OwnerWake.tla` `HeldStartLooksAgainSoon`).
const held_wait_ms: u32 = 50;

/// The most shell events waiting for the owner loop. A session that sends
/// frames faster than the loop takes them loses its own connection rather
/// than growing this list without a limit.
const max_pending_events: usize = 4096;

pub fn isModeRaw(raw_args: []const [*:0]const u8) bool {
    return raw_args.len == 3 and std.mem.eql(u8, std.mem.sliceTo(raw_args[1], 0), mode);
}

var signal_stop = std.atomic.Value(bool).init(false);
/// Write end of the active `run()` self-pipe, or `-1` outside `run()`.
var signal_wake_fd = std.atomic.Value(std.posix.fd_t).init(-1);

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    // Async-signal-safe only: never call `Bell.ring` or acquire a mutex here.
    const saved_errno = std.c._errno().*;
    defer std.c._errno().* = saved_errno;
    signal_stop.store(true, .seq_cst);
    const fd = signal_wake_fd.load(.seq_cst);
    if (fd >= 0) _ = std.c.write(fd, &ready_byte, 1);
}

fn installSignals() void {
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.TERM, &action, null);
    std.posix.sigaction(std.posix.SIG.INT, &action, null);
}

/// The process entry. It detaches from the session that started it, never
/// pins a repository's directory, and serves until it is stopped.
pub fn run(alloc: Allocator, fx_home: []const u8, client_version: []const u8) !void {
    _ = std.c.setsid();
    // The owner must not hold a repo's directory after its last session ends.
    _ = std.c.chdir("/");
    installSignals();
    var stop = std.atomic.Value(bool).init(false);
    serveInternal(io_mod.getIo(), alloc, fx_home, &stop, client_version, true) catch |err| switch (err) {
        // Another owner is alive, or still exiting and holding the lock.
        error.LockBusy => return,
        else => return err,
    };
}

/// A frame a reader keeps until its event is stepped; strings it carries are
/// owned, because the frame's arena goes before the owner thread reads them.
const ShellEvent = union(enum) {
    core: core.Event,
    /// A registration, with the config it will run: kept until the route
    /// table accepts the key, because a refused key stores nothing.
    register: struct { registered: core.Registered, config: OwnedConfig },
    call: struct { client: core.ClientId, id: u32, key: core.Key, tool: []u8, arguments: ?[]u8 },
    respond: struct { client: core.ClientId, id: u32, values: []u8 },
    answer: struct { client: core.ClientId, key: core.Key, slot: u8, n: u32, action: mcp.elicitation.Action, content: ?[]u8 },

    fn event(e: *const ShellEvent) core.Event {
        return switch (e.*) {
            .core => |only| only,
            .register => |register| .{ .registered = register.registered },
            .call => |call| .{ .call = .{ .client = call.client, .id = call.id, .key = call.key, .tool = call.tool, .arguments = call.arguments } },
            .respond => |respond| .{ .respond = .{ .client = respond.client, .id = respond.id, .values = respond.values } },
            .answer => |answer| .{ .answer = .{ .client = answer.client, .key = answer.key, .slot = answer.slot, .n = answer.n, .action = answer.action, .content = answer.content } },
        };
    }

    /// The config this event carried, when the route table took its key
    /// (`register_slot`): the only case that stores one.
    fn acceptedConfig(e: *ShellEvent, effects: []const core.Effect) ?*OwnedConfig {
        const register = switch (e.*) {
            .register => |*r| r,
            else => return null,
        };
        for (effects) |effect| switch (effect) {
            .register_slot => |slot| {
                if (std.mem.eql(u8, &slot.key, &register.registered.key)) return &register.config;
            },
            else => {},
        };
        return null;
    }

    fn deinit(e: *ShellEvent, gpa: Allocator) void {
        switch (e.*) {
            .core => {},
            .register => |*register| register.config.deinit(gpa),
            .call => |call| {
                gpa.free(call.tool);
                if (call.arguments) |arguments| gpa.free(arguments);
            },
            .respond => |respond| gpa.free(respond.values),
            .answer => |answer| if (answer.content) |content| gpa.free(content),
        }
        e.* = undefined;
    }
};

const Connection = struct {
    owner: *Owner,
    /// Set before the connection is in the table, so a reader that finds it
    /// there sees it whole.
    id: core.ClientId,
    stream: std.Io.net.Stream,
    /// This connection's reader and writer, as tasks of its own group: the
    /// owner cancels and awaits both to end a connection, and a task that
    /// cannot start lets the one that did end the same way.
    tasks: std.Io.Group = .init,
    /// How many of its tasks still run. Atomic, and the only lifetime field
    /// read off `o.mutex`: each task drops it as it ends.
    running: std.atomic.Value(u8) = .init(0),
    /// Guards everything below on this connection: the queue, its byte count,
    /// `closed`, and `gone`. Every thread that touches them holds it.
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    queue: std.ArrayList([]u8) = .empty,
    queued_bytes: usize = 0,
    closed: bool = false,
    /// Set once, so the route table hears about the close once.
    gone: bool = false,
    /// The route table applied this client's leave. Only the owner loop writes
    /// it, and only while it holds `Owner.mutex`, which is also how the reaper
    /// reads it.
    left_applied: bool = false,
    /// The owner loop ended this connection's tasks, once, after it took the
    /// client out of the route table. Written only by the loop, under
    /// `Owner.mutex`, so a second leave ends nothing twice.
    cancelled: bool = false,

    fn endTask(c: *Connection) void {
        const owner = c.owner;
        if (c.running.fetchSub(1, .acq_rel) == 1) owner.wakeEngine();
    }
};

const Owner = struct {
    io: std.Io,
    gpa: Allocator,
    /// `gpa`, wiping each block before it goes back, for the engine entries'
    /// arenas: each holds its server's environment and client secret
    /// (`RULES.md` R4.8). Here, not in an entry, since the entries move as
    /// their list grows.
    wiping: secret.Wiping,
    stop: *std.atomic.Value(bool),
    /// The fx version every server this owner runs is told, the one a session
    /// that runs its own copy sends, so sharing changes nothing a server sees.
    client_version: []const u8,
    /// Test seam: makes the next connection's reader or writer task fail to
    /// start, so the path that hands the connection to the reaper runs. Null
    /// in the owner.
    fail_task_start: ?Task = null,
    /// Active engine while `ownerLoop` is running; guarded by `mutex` and
    /// cleared to `null` before `engine_value.deinit()`.
    engine: ?*engine.Engine = null,
    /// Write end of `serveInternal`'s non-blocking wake pipe, or `-1`.
    wake_fd: std.posix.fd_t = -1,
    mutex: std.Io.Mutex = .init,
    events: std.ArrayList(ShellEvent) = .empty,
    connections: [core.max_clients]?*Connection = @splat(null),
    open: u32 = 0,
    last_open_ms: i64 = 0,
    /// Each registered key's config, owned here until the owner exits.
    /// Readers add one from their own threads, so `configs_mutex` guards
    /// every look and change; the owner loop reads under it too, since a put
    /// may rehash and move the entries.
    configs: collections.StringArrayMap(OwnedConfig) = .empty,
    configs_mutex: std.Io.Mutex = .init,
    /// The engine's configs, in slot order: one entry per key the owner runs,
    /// each with its own arena. A key's entry goes when its last client
    /// leaves, so a long-lived owner holds only the keys in use, and the
    /// engine is reloaded with the shorter list.
    engine_configs: std.ArrayList(EngineEntry) = .empty,

    fn stopping(o: *Owner) bool {
        return o.stop.load(.acquire) or signal_stop.load(.acquire);
    }

    /// Lock order: `o.mutex -> bell.mutex` (`bell.zig` never calls back out).
    fn wakeEngineLocked(o: *Owner) void {
        if (o.engine) |e| e.wake();
    }

    fn wakeEngine(o: *Owner) void {
        o.mutex.lockUncancelable(o.io);
        o.wakeEngineLocked();
        o.mutex.unlock(o.io);
    }

    fn wakeAccept(o: *const Owner) void {
        if (o.wake_fd >= 0) _ = std.c.write(o.wake_fd, &ready_byte, 1);
    }

    fn requestStop(o: *Owner) void {
        o.stop.store(true, .release);
        o.wakeAccept();
        o.wakeEngine();
    }

    fn now(o: *const Owner) i64 {
        _ = o;
        return std.Io.Clock.awake.now(io_mod.getIo()).toMilliseconds();
    }

    fn push(o: *Owner, event: ShellEvent) void {
        var dropped = event;
        // A leave is never dropped for the cap: without it the connection's id
        // is never freed, its calls stay in the route table, and the reaper
        // waits for a leave that never comes. At most one leave per client
        // waits here, so the list holds at most one per connection past its
        // cap and no more.
        const leave = leaveOf(event);
        o.mutex.lockUncancelable(o.io);
        if (leave) |id| {
            for (o.events.items) |pending| if (leaveOf(pending)) |held| if (held == id) {
                // The list already holds this client's leave.
                o.mutex.unlock(o.io);
                dropped.deinit(o.gpa);
                return;
            };
        }
        if (o.events.items.len < max_pending_events or leave != null) {
            o.events.append(o.gpa, event) catch |err| {
                o.mutex.unlock(o.io);
                dropped.deinit(o.gpa);
                debug_trace.logf("mcp-owner", "owner event dropped reason=out of memory client={?d} err={s}", .{ if (clientOf(event)) |id| @backingInt(id) else null, @errorName(err) });
                return;
            };
            o.wakeEngineLocked();
            o.mutex.unlock(o.io);
            return;
        }
        const pending = o.events.items.len;
        o.mutex.unlock(o.io);
        // The list is at its cap: this frame's session is sending faster than
        // the owner loop takes its events, so that one connection goes and its
        // session runs every server itself from now on.
        const client = clientOf(dropped);
        dropped.deinit(o.gpa);
        debug_trace.logf("mcp-owner", "owner event dropped reason=pending events at their cap client={?d} pending={d}", .{ if (client) |id| @backingInt(id) else null, pending });
        if (client) |id| if (o.connectionOf(id)) |conn| o.disconnect(conn);
    }

    /// The client a leave event is for.
    fn leaveOf(event: ShellEvent) ?core.ClientId {
        return switch (event) {
            .core => |e| switch (e) {
                .gone => |id| id,
                else => null,
            },
            else => null,
        };
    }

    /// The client a shell event came from, for a trace line when it is dropped.
    fn clientOf(event: ShellEvent) ?core.ClientId {
        return switch (event) {
            .call => |c| c.client,
            .respond => |r| r.client,
            .answer => |a| a.client,
            .register => |r| r.registered.client,
            .core => |e| switch (e) {
                .hello => |id| id,
                .registered => |r| r.client,
                .unregister => |u| u.client,
                .gone => |id| id,
                .bye => |id| id,
                .need => |n| n.client,
                .peek => |p| p.client,
                .call => |c| c.client,
                .cancel => |c| c.client,
                .respond => |r| r.client,
                .answer => |a| a.client,
                else => null,
            },
        };
    }

    fn takeEvents(o: *Owner, into: *std.ArrayList(ShellEvent)) void {
        o.mutex.lockUncancelable(o.io);
        defer o.mutex.unlock(o.io);
        const taken = o.events;
        o.events = into.*;
        into.* = taken;
    }

    /// The connection `id` names, or null. The caller may keep the pointer
    /// after the lock is released: the owner frees a connection only once its
    /// leave is applied and both its tasks have ended, and a caller still
    /// using it is one of those tasks or the loop that applies the leave.
    fn connectionOf(o: *Owner, id: core.ClientId) ?*Connection {
        const index = @backingInt(id);
        if (index == 0 or index > core.max_clients) return null;
        o.mutex.lockUncancelable(o.io);
        defer o.mutex.unlock(o.io);
        return o.connections[index - 1];
    }

    fn addConnection(o: *Owner, stream: std.Io.net.Stream) !void {
        // Before any lock: an out-of-memory return must not leave one held.
        // The connection owns the stream from here, so every later failure
        // closes it through the connection itself.
        const conn = o.gpa.create(Connection) catch |err| {
            stream.close(o.io);
            return err;
        };
        // This function frees it only until the table holds it. After that the
        // reaper alone frees it, so no failure path can free a connection the
        // table or a task still names.
        var mine = true;
        errdefer if (mine) o.gpa.destroy(conn);
        conn.* = .{ .owner = o, .id = undefined, .stream = stream };

        o.mutex.lockUncancelable(o.io);
        const slot = o.freeSlotLocked() orelse {
            o.mutex.unlock(o.io);
            stream.close(o.io);
            return error.TooManyClients;
        };
        conn.id = @fromBackingInt(@intCast(slot + 1));
        o.connections[slot] = conn;
        o.open += 1;
        o.last_open_ms = o.now();
        o.mutex.unlock(o.io);
        mine = false;

        // A client checks the wire version before it says anything else, so
        // the owner names itself first.
        if (wire.encode(o.gpa, wire.OwnerMessage{ .welcome = .{ .owner = @intCast(std.c.getpid()) } })) |frame| {
            o.enqueue(conn, frame, "welcome");
        } else |_| {}

        o.startTasks(conn);
    }

    const Task = enum { reader, writer };

    /// Both of a connection's tasks go in its own group. If the second cannot
    /// start, the group is cancelled and awaited, which ends the first even
    /// when it is blocked in a read: the socket is never closed under it.
    fn startTasks(o: *Owner, conn: *Connection) void {
        conn.running.store(2, .release);
        if (o.fail_task_start == .reader) {
            o.fail_task_start = null;
            return o.taskStartFailed(conn, .reader, "test");
        }
        conn.tasks.concurrent(o.io, readerTask, .{conn}) catch |err| return o.taskStartFailed(conn, .reader, @errorName(err));
        if (o.fail_task_start == .writer) {
            o.fail_task_start = null;
            return o.taskStartFailed(conn, .writer, "test");
        }
        conn.tasks.concurrent(o.io, writerTask, .{conn}) catch |err| return o.taskStartFailed(conn, .writer, @errorName(err));
    }

    /// A connection whose tasks could not both start: no task owns the one
    /// that did not, so it goes the way a closed connection goes. `running`
    /// drops to the tasks that really started, its leave is told once, and the
    /// reaper cancels the group, closes the stream, and frees it.
    fn taskStartFailed(o: *Owner, conn: *Connection, which: Task, why: []const u8) void {
        debug_trace.logf("mcp-owner", "owner connection task not started client={d} which={s} err={s}", .{ @backingInt(conn.id), @tagName(which), why });
        switch (which) {
            .reader => {
                // Neither task started: disconnect while `running` still pins
                // `conn`, then drop `running` to 0 so the reaper can free it.
                o.disconnect(conn);
                if (conn.running.fetchSub(2, .acq_rel) == 2) o.wakeEngine();
            },
            .writer => {
                // The writer never started, so it is not a task that can end
                // itself: `running` still counts it while the group is
                // cancelled, which keeps the reaper from freeing the
                // connection under the cancel. Marked as the cancel `markLeft`
                // would run, so the leave never cancels the group twice.
                o.mutex.lockUncancelable(o.io);
                const cancel = !conn.cancelled;
                conn.cancelled = true;
                o.mutex.unlock(o.io);
                // The reader is blocked in the socket: cancel ends it there.
                // Disconnect before `endTask()` while `running >= 1` still pins
                // `conn`, so the reaper cannot destroy it under `disconnect`.
                if (cancel) conn.tasks.cancel(o.io);
                o.disconnect(conn);
                conn.endTask();
            },
        }
    }

    /// An id nothing holds any more: its connection's tasks ended and the
    /// route table applied its leave, which took the events it still had
    /// waiting (`stepOrHold`), so no route, call, question, or held event can
    /// still name it.
    fn freeSlotLocked(o: *Owner) ?usize {
        for (o.connections, 0..) |maybe, index| if (maybe == null) return index;
        return null;
    }

    /// Frees every connection whose tasks ended and whose leave the route
    /// table applied, and lets its id be used again. The table and each
    /// connection's lifetime are read, and the slot cleared, under `o.mutex`;
    /// the group's await, the socket close, and the free run after it, where
    /// no thread can find the connection any more.
    fn reapConnections(o: *Owner) void {
        var reaped: [core.max_clients]*Connection = undefined;
        var count: usize = 0;
        o.mutex.lockUncancelable(o.io);
        for (o.connections, 0..) |maybe, index| {
            const conn = maybe orelse continue;
            if (!conn.left_applied or conn.running.load(.acquire) != 0) continue;
            o.connections[index] = null;
            reaped[count] = conn;
            count += 1;
        }
        o.mutex.unlock(o.io);
        for (reaped[0..count]) |conn| {
            // Both tasks ran: the group has nothing left to wait for.
            conn.tasks.await(o.io) catch {};
            for (conn.queue.items) |frame| o.gpa.free(frame);
            conn.queue.deinit(o.gpa);
            conn.stream.close(o.io);
            o.gpa.destroy(conn);
        }
        if (comptime builtin.is_test) {
            if (count > 0) {
                if (owner_test_controls.on_connections_reaped) |hook| hook(o.io, count);
            }
        }
    }

    /// Marks the route table's part of this client's leave as applied, and ends
    /// the connection's tasks. Only the owner loop calls it: the owner is not
    /// one of those tasks, so the loop is the only place that can cancel them
    /// once the client is out of the route table. A reader blocked in the
    /// socket ends there, the reaper frees the connection after the close, and
    /// the session reads EOF.
    fn markLeft(o: *Owner, id: core.ClientId) void {
        var ended: ?*Connection = null;
        o.mutex.lockUncancelable(o.io);
        const index = @backingInt(id);
        if (index != 0 and index <= core.max_clients) if (o.connections[index - 1]) |conn| {
            conn.left_applied = true;
            if (!conn.cancelled and conn.running.load(.acquire) != 0) {
                conn.cancelled = true;
                ended = conn;
            }
        };
        o.mutex.unlock(o.io);
        // Outside the lock: the cancel waits for both tasks, and one of them
        // may need this lock or the connection's to end.
        if (ended) |conn| conn.tasks.cancel(o.io);
    }

    /// Marks the connection closed, tells the route table once, and wakes its
    /// writer so it can end and close the socket.
    fn disconnect(o: *Owner, conn: *Connection) void {
        var tell = false;
        conn.mutex.lockUncancelable(o.io);
        if (!conn.gone) {
            conn.gone = true;
            tell = true;
        }
        conn.closed = true;
        conn.changed.broadcast(o.io);
        conn.mutex.unlock(o.io);
        if (!tell) return;
        // Decrement `open` and record `last_open_ms` before pushing `.gone` so
        // `ownerLoop` never wakes on `.gone`, observes `open == 1`, and sleeps
        // past `exit_grace_ms`.
        o.mutex.lockUncancelable(o.io);
        o.open -|= 1;
        o.last_open_ms = o.now();
        o.wakeEngineLocked();
        o.mutex.unlock(o.io);
        o.push(.{ .core = .{ .gone = conn.id } });
    }

    fn enqueue(o: *Owner, conn: *Connection, frame: []u8, what: []const u8) void {
        var replaced: ?[]u8 = null;
        defer if (replaced) |old| o.gpa.free(old);
        conn.mutex.lockUncancelable(o.io);
        // Coalesce identical queued `tools_stale` frames so a burst never grows
        // the queue past one entry per `(conn, key)` (RULES.md R3.7). Scan
        // backward and move any earlier match to the tail so the invalidation
        // never stays ordered before an intervening `tools` frame (R5.3).
        if (!conn.closed and std.mem.eql(u8, what, "tools_stale")) {
            var i = conn.queue.items.len;
            while (i > 0) {
                i -= 1;
                if (std.mem.eql(u8, conn.queue.items[i], frame)) {
                    if (i + 1 == conn.queue.items.len) {
                        conn.mutex.unlock(o.io);
                        o.gpa.free(frame);
                        return;
                    }
                    const old = conn.queue.orderedRemove(i);
                    conn.queued_bytes -= old.len;
                    replaced = old;
                    break;
                }
            }
        }
        // Two frames of the largest size a server can produce, so a reader
        // that falls behind gets one whole frame rather than a cut one.
        const over = conn.queued_bytes + frame.len > 2 * wire.max_frame_bytes;
        if (conn.closed or over) {
            if (!conn.closed and over) debug_trace.logf("mcp-owner", "owner client disconnected reason=write queue over its cap client={d} frame={s} bytes={d}", .{ @backingInt(conn.id), what, frame.len });
            conn.closed = true;
            conn.changed.broadcast(o.io);
            conn.mutex.unlock(o.io);
            o.gpa.free(frame);
            // A queue over its cap ends this client's connection; `disconnect`
            // reads `gone` under its own lock, so two writers never tell the
            // route table twice.
            if (over) o.disconnect(conn);
            return;
        }
        conn.queue.append(o.gpa, frame) catch |err| {
            conn.mutex.unlock(o.io);
            o.gpa.free(frame);
            // What this frame carried (a call's end, a status, a tool page) is
            // gone with it; the session hears nothing more for it.
            debug_trace.logf("mcp-owner", "owner frame dropped reason=queue append err={s} client={d} frame={s} bytes={d}", .{ @errorName(err), @backingInt(conn.id), what, frame.len });
            return;
        };
        conn.queued_bytes += frame.len;
        conn.changed.signal(o.io);
        conn.mutex.unlock(o.io);
    }

    fn closeAll(o: *Owner) void {
        // The table is read under the same lock that fills it; the work below
        // runs after, where nothing can add a connection any more.
        var conns: [core.max_clients]*Connection = undefined;
        var count: usize = 0;
        o.mutex.lockUncancelable(o.io);
        for (o.connections) |maybe| {
            const conn = maybe orelse continue;
            conns[count] = conn;
            count += 1;
        }
        o.connections = @splat(null);
        o.mutex.unlock(o.io);
        for (conns[0..count]) |conn| {
            // Cancel ends a reader blocked in the socket and a writer waiting
            // for a frame, and waits for both, so the socket is never closed
            // under a read.
            conn.tasks.cancel(o.io);
            for (conn.queue.items) |frame| o.gpa.free(frame);
            conn.queue.deinit(o.gpa);
            conn.stream.close(o.io);
            o.gpa.destroy(conn);
        }
    }

    /// Frees what the owner holds at exit, including the events its loop never
    /// took: each carries strings owned here, and a stop can leave any number
    /// waiting.
    fn deinit(o: *Owner) void {
        const gpa = o.gpa;
        for (o.engine_configs.items) |*entry| entry.deinit();
        o.engine_configs.deinit(gpa);
        for (o.events.items) |*event| event.deinit(gpa);
        o.events.deinit(gpa);
        var iterator = o.configs.iterator();
        while (iterator.next()) |entry| {
            gpa.free(entry.key_ptr.*);
            entry.value_ptr.deinit(gpa);
        }
        o.configs.deinit(gpa);
    }
};

/// One key's engine config, with the arena that owns its strings: freed when
/// the key's last client leaves, so the owner never holds a key it stopped
/// running. The engine copies what it keeps, so an entry can go once the
/// reload took it.
const EngineEntry = struct {
    config: engine.Config,
    arena: std.heap.ArenaAllocator,

    fn deinit(entry: *EngineEntry) void {
        entry.arena.deinit();
        entry.* = undefined;
    }
};

/// A registered server's config, owned by the owner process.
const OwnedConfig = struct {
    argv: [][]u8,
    env: [][2][]u8,
    cwd: ?[]u8,
    timeouts: ?wire.ServerConfig.Timeouts,
    auth: struct {
        client_id: ?[]u8 = null,
        client_secret: ?[]u8 = null,
        client_metadata_url: ?[]u8 = null,
        resource: ?[]u8 = null,
        scopes: ?[]u8 = null,
        client_name: []u8,
    },

    /// Frees the config. An env value and the client secret can be
    /// credentials, so each goes back wiped (`RULES.md` R4.8).
    fn deinit(c: *OwnedConfig, gpa: Allocator) void {
        for (c.argv) |arg| gpa.free(arg);
        gpa.free(c.argv);
        for (c.env) |pair| {
            gpa.free(pair[0]);
            secret.zeroAndFree(gpa, pair[1]);
        }
        gpa.free(c.env);
        if (c.cwd) |cwd| gpa.free(cwd);
        if (c.auth.client_secret) |value| secret.zeroAndFree(gpa, value);
        inline for (.{ "client_id", "client_metadata_url", "resource", "scopes" }) |field| {
            if (@field(c.auth, field)) |value| gpa.free(value);
        }
        gpa.free(c.auth.client_name);
        c.* = undefined;
    }

    /// Empties this config and returns what it held, so exactly one owner
    /// frees it: `deinit` on the emptied value frees nothing.
    fn take(c: *OwnedConfig) OwnedConfig {
        const held = c.*;
        c.* = .{ .argv = &.{}, .env = &.{}, .cwd = null, .timeouts = null, .auth = .{ .client_name = &.{} } };
        return held;
    }
};

fn ownConfig(gpa: Allocator, config: wire.ServerConfig) Allocator.Error!OwnedConfig {
    var owned: OwnedConfig = .{
        .argv = &.{},
        .env = &.{},
        .cwd = null,
        .timeouts = config.timeouts,
        .auth = .{ .client_name = &.{} },
    };
    errdefer owned.deinit(gpa);
    owned.argv = try gpa.alloc([]u8, config.argv.len);
    for (config.argv, owned.argv) |arg, *copy| copy.* = try gpa.dupe(u8, arg);
    owned.env = try gpa.alloc([2][]u8, config.env.len);
    for (config.env, owned.env) |entry, *pair| {
        pair.* = .{ try gpa.dupe(u8, entry.name), try gpa.dupe(u8, entry.value) };
    }
    if (config.cwd) |cwd| owned.cwd = try gpa.dupe(u8, cwd);
    inline for (.{ "client_id", "client_secret", "client_metadata_url", "resource", "scopes" }) |field| {
        if (@field(config.auth, field)) |value| @field(owned.auth, field) = try gpa.dupe(u8, value);
    }
    owned.auth.client_name = try gpa.dupe(u8, config.auth.client_name);
    return owned;
}

/// The engine entry for `key`'s `config`. Its arena holds the server's
/// environment and client secret, so it sits on `owner.wiping`.
fn engineEntry(owner: *Owner, key: core.Key, config: *const OwnedConfig) Allocator.Error!EngineEntry {
    var entry: EngineEntry = .{ .config = undefined, .arena = .init(owner.wiping.allocator()) };
    errdefer entry.arena.deinit();
    entry.config = try engineConfig(entry.arena.allocator(), key, config);
    return entry;
}

/// The engine's copy of a key's config, built in `arena`. Every string is
/// copied into the arena, so the config the engine keeps never borrows the
/// `OwnedConfig` the owner frees when the key's last session leaves.
fn engineConfig(arena: Allocator, key: core.Key, config: *const OwnedConfig) Allocator.Error!engine.Config {
    const argv = try arena.alloc([]const u8, config.argv.len);
    for (config.argv, argv) |arg, *copy| copy.* = try arena.dupe(u8, arg);
    const map = try arena.create(std.process.Environ.Map);
    map.* = .init(arena);
    for (config.env) |pair| try map.put(try arena.dupe(u8, pair[0]), try arena.dupe(u8, pair[1]));
    var auth: @FieldType(engine.Config, "auth") = .{ .client_name = try arena.dupe(u8, config.auth.client_name) };
    inline for (.{ "client_id", "client_secret", "client_metadata_url", "resource", "scopes" }) |field| {
        @field(auth, field) = if (@field(config.auth, field)) |value| try arena.dupe(u8, value) else null;
    }
    const timeouts: ?mcp.core.request.Timeouts = if (config.timeouts) |t| .{
        .start_ms = t.start_ms,
        .idle_ms = t.idle_ms,
        .hard_ms = t.hard_ms,
        .reset_idle_on_progress = t.reset_idle_on_progress,
        .refresh_ms = t.refresh_ms,
        .refused_ms = t.refused_ms,
    } else null;
    return .{
        .name = try arena.dupe(u8, &key),
        .transport = .{ .stdio = .{ .argv = argv, .environ_map = map, .cwd = if (config.cwd) |cwd| try arena.dupe(u8, cwd) else null } },
        .auth = auth,
        .timeouts = timeouts,
    };
}

fn allowAll(_: *anyopaque, _: []const u8, _: []const u8, _: ?[]const u8) bool {
    return true;
}

fn logStderr(_: *anyopaque, server: []const u8, line: []const u8) void {
    // The `mcp` scope, as the session's own server log uses: the servers run
    // here now, and a person tracing MCP should see them wherever they run.
    debug_trace.logf("mcp", "MCP server stderr server={s} line={s}", .{ server, line[0..@min(line.len, 512)] });
}

fn keyFromName(name: []const u8) ?core.Key {
    if (name.len != 32) return null;
    var key: core.Key = undefined;
    @memcpy(&key, name);
    return key;
}

fn slotOf(owner: *Owner, key: core.Key) ?usize {
    for (owner.engine_configs.items, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.config.name, &key)) return index;
    }
    return null;
}

/// The engine's index for `key`, when the engine really has it: a reload that
/// failed can leave the list and the engine one step apart, and this refuses
/// to read a slot the engine does not have.
fn liveSlotOf(owner: *Owner, engine_value: *const engine.Engine, key: core.Key) ?usize {
    const index = slotOf(owner, key) orelse return null;
    if (index >= engine_value.len()) return null;
    return index;
}

/// Reloads the engine with the configs the owner holds, in the list's order.
/// Kept slots end up in that order, so an index read from `engine_configs`
/// after this names the same slot the engine has.
fn reloadEngine(owner: *Owner, engine_value: *engine.Engine, a: Allocator) void {
    const configs = a.alloc(engine.Config, owner.engine_configs.items.len) catch {
        debug_trace.logf("mcp-owner", "owner engine not reloaded reason=out of memory configs={d}", .{owner.engine_configs.items.len});
        return;
    };
    for (owner.engine_configs.items, configs) |entry, *config| config.* = entry.config;
    engine_value.reload(configs) catch |err| {
        debug_trace.logf("mcp-owner", "owner engine not reloaded reason={s} configs={d}", .{ @errorName(err), configs.len });
    };
}

/// Drops a key's engine config and reloads, so the engine retires that key's
/// slot and stops its server. False when the key had no entry, or the reload
/// could not take the shorter list: then the entry stays, and the list still
/// names every slot the engine has.
fn removeEngineConfig(owner: *Owner, engine_value: *engine.Engine, a: Allocator, key: core.Key) bool {
    const index = slotOf(owner, key) orelse return false;
    const configs = a.alloc(engine.Config, owner.engine_configs.items.len - 1) catch return false;
    var at: usize = 0;
    for (owner.engine_configs.items, 0..) |entry, i| {
        if (i == index) continue;
        configs[at] = entry.config;
        at += 1;
    }
    engine_value.reload(configs) catch |err| {
        debug_trace.logf("mcp-owner", "owner engine slot not dropped reason={s} key={s}", .{ @errorName(err), key[0..] });
        return false;
    };
    var removed = owner.engine_configs.orderedRemove(index);
    removed.deinit();
    return true;
}

/// Stores a config whose key the route table accepted, taking ownership of its
/// strings. Only `register_slot` reaches this, so a registration the route
/// table refused, or one for a key it already runs, stores nothing: the map
/// cannot grow past the key limits.
fn storeConfig(owner: *Owner, key: core.Key, config: OwnedConfig) void {
    const name = owner.gpa.dupe(u8, &key) catch {
        var copy = config;
        copy.deinit(owner.gpa);
        debug_trace.logf("mcp-owner", "owner config dropped reason=out of memory key={s}", .{key[0..]});
        return;
    };
    owner.configs_mutex.lockUncancelable(owner.io);
    defer owner.configs_mutex.unlock(owner.io);
    if (owner.configs.contains(&key)) {
        owner.gpa.free(name);
        var copy = config;
        copy.deinit(owner.gpa);
        return;
    }
    owner.configs.put(owner.gpa, name, config) catch {
        owner.gpa.free(name);
        var copy = config;
        copy.deinit(owner.gpa);
        debug_trace.logf("mcp-owner", "owner config dropped reason=out of memory key={s}", .{key[0..]});
    };
}
/// Drops a key's config once no session is left on it. A session that
/// registers the key again stores a fresh one before its engine config is
/// looked up.
fn forgetConfig(owner: *Owner, key: core.Key) void {
    owner.configs_mutex.lockUncancelable(owner.io);
    defer owner.configs_mutex.unlock(owner.io);
    // Both are read before the removal: a swap may move the entries.
    const name = owner.configs.getKeyPtr(&key) orelse return;
    const value = owner.configs.getPtr(&key) orelse return;
    const stored_name = name.*;
    var stored = value.*;
    _ = owner.configs.swapRemove(&key);
    owner.gpa.free(stored_name);
    stored.deinit(owner.gpa);
}

const ready_byte = [_]u8{1};

/// Writes one ready byte to `fd` only when `fd` is a FIFO, then points `fd`
/// at `/dev/null` so the client's pipe closes cleanly.
fn signalReadyOnFd(io: std.Io, fd: std.posix.fd_t) void {
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    const stat = file.stat(io) catch |err| {
        debug_trace.logf("mcp-owner", "event=owner_ready_skipped reason=stat err={s}", .{@errorName(err)});
        return;
    };
    if (stat.kind != .named_pipe) return;
    // Ignore SIGPIPE only around this single ready write, before any server
    // thread or child starts, so an abandoned read end yields EPIPE without
    // letting MCP server subprocesses inherit SIG_IGN across exec.
    var saved_pipe: std.posix.Sigaction = undefined;
    const ignore_pipe: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.PIPE, &ignore_pipe, &saved_pipe);
    {
        defer std.posix.sigaction(std.posix.SIG.PIPE, &saved_pipe, null);
        while (true) {
            const rc = std.c.write(fd, &ready_byte, 1);
            if (rc == 1) break;
            const err = std.c.errno(rc);
            if (rc < 0 and err == .INTR) continue;
            if (rc < 0 and err == .PIPE) {
                debug_trace.logf("mcp-owner", "event=owner_ready_dropped reason=reader gone", .{});
            } else {
                debug_trace.logf(
                    "mcp-owner",
                    "event=owner_ready_signal_failed reason=write errno={d}",
                    .{if (rc < 0) @backingInt(err) else 0},
                );
            }
            break;
        }
    }
    const dev_null = std.c.open("/dev/null", .{ .ACCMODE = .WRONLY });
    if (dev_null < 0) {
        debug_trace.logf("mcp-owner", "event=owner_stdout_redirect_failed reason=open errno={d}", .{@backingInt(std.c.errno(dev_null))});
        return;
    }
    defer if (dev_null != fd) {
        _ = std.c.close(dev_null);
    };
    if (dev_null != fd) {
        while (true) {
            const rc = std.c.dup2(dev_null, fd);
            if (rc >= 0) break;
            if (std.c.errno(rc) == .INTR) continue;
            debug_trace.logf("mcp-owner", "event=owner_stdout_redirect_failed reason=dup2 errno={d}", .{@backingInt(std.c.errno(rc))});
            return;
        }
    }
}

/// Serves until the last client has been gone for `exit_grace_ms` or `stop`
/// is set. `error.LockBusy` means another owner holds the lock.
pub fn serve(io: std.Io, gpa: Allocator, fx_home: []const u8, stop: *std.atomic.Value(bool), client_version: []const u8) !void {
    return serveInternal(io, gpa, fx_home, stop, client_version, false);
}

fn serveInternal(
    io: std.Io,
    gpa: Allocator,
    fx_home: []const u8,
    stop: *std.atomic.Value(bool),
    client_version: []const u8,
    signal_stdout: bool,
) !void {
    const run_dir = try std.Io.Dir.path.join(gpa, &.{ fx_home, run_dir_name });
    defer gpa.free(run_dir);
    std.Io.Dir.cwd().createDir(io, run_dir, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    var dir: io_mod.VerifiedDir = .{ .dir = try std.Io.Dir.openDirAbsolute(io, run_dir, .{ .iterate = true }) };
    defer dir.close();
    const build_names = names();
    var held = io_mod.acquireTimedAdvisoryLock(&dir, &build_names.lock, 0) catch |err| switch (err) {
        error.LockBusy => return error.LockBusy,
        else => return err,
    };
    defer held.release();

    const socket_path = try std.Io.Dir.path.join(gpa, &.{ run_dir, &build_names.socket });
    defer gpa.free(socket_path);
    const wake_pipe = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    defer _ = std.c.close(wake_pipe[0]);
    defer _ = std.c.close(wake_pipe[1]);
    if (signal_stdout) {
        signal_wake_fd.store(wake_pipe[1], .seq_cst);
        if (signal_stop.load(.seq_cst)) _ = std.c.write(wake_pipe[1], &ready_byte, 1);
    }
    // LIFO: clear `signal_wake_fd` before closing `wake_pipe` (RULES.md R3.9).
    defer if (signal_stdout) signal_wake_fd.store(-1, .seq_cst);
    // A socket file an owner that was killed left behind; often there is none.
    std.Io.Dir.cwd().deleteFile(io, socket_path) catch {};
    var address = try std.Io.net.UnixAddress.init(socket_path);
    var listener = try address.listen(io, .{});
    var listening = true;
    defer if (listening) listener.deinit(io);
    // Another user must not connect to this socket. A run directory the owner
    // made 0700 still keeps them out when this mode can't be set, so the
    // failure is logged rather than ignored or fatal.
    std.Io.Dir.cwd().setFilePermissions(io, socket_path, .fromMode(0o600), .{ .follow_symlinks = false }) catch |err| {
        debug_trace.logf("mcp-owner", "owner socket not private reason=set mode err={s}", .{@errorName(err)});
    };
    if (comptime builtin.is_test) {
        if (owner_test_controls.on_listening_hook) |hook| hook(io);
    }
    if (signal_stdout) signalReadyOnFd(io, std.posix.STDOUT_FILENO);

    var owner: Owner = .{
        .io = io,
        .gpa = gpa,
        .wiping = .init(gpa),
        .stop = stop,
        .client_version = client_version,
        .wake_fd = wake_pipe[1],
    };
    owner.last_open_ms = owner.now();
    var loop = io.concurrent(ownerLoopTask, .{&owner}) catch |err| {
        listener.deinit(io);
        listening = false;
        // The socket this start just made may exist to remove; nothing depends
        // on the removal, since the lock is released as this returns.
        std.Io.Dir.cwd().deleteFile(io, socket_path) catch {};
        return err;
    };

    // In production (`run()`), every stop source writes to `wake_pipe[1]`, so
    // `poll` sleeps with `-1` and zero spin. Test-only `serve()` keeps its
    // external atomic `stop` pointer and polls it every `poll_ms`.
    const accept_timeout_ms: i32 = if (signal_stdout) -1 else poll_ms;
    while (!owner.stopping()) {
        var fds = [_]std.posix.pollfd{
            .{ .fd = listener.socket.handle, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = wake_pipe[0], .events = std.posix.POLL.IN, .revents = 0 },
        };
        const ready = std.posix.poll(&fds, accept_timeout_ms) catch 0;
        if (ready == 0) continue;
        if (fds[1].revents & (std.posix.POLL.IN | std.posix.POLL.HUP) != 0) {
            var drain_buf: [64]u8 = undefined;
            while (std.c.read(wake_pipe[0], &drain_buf, drain_buf.len) > 0) {}
        }
        if (fds[1].revents & (std.posix.POLL.ERR | std.posix.POLL.NVAL) != 0 or
            (fds[1].revents & std.posix.POLL.HUP != 0 and !owner.stopping()))
        {
            debug_trace.logf("mcp-owner", "owner wake pipe ended revents={d}", .{fds[1].revents});
            break;
        }
        if (fds[0].revents & std.posix.POLL.IN == 0) {
            if (fds[0].revents & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL) != 0) {
                debug_trace.logf("mcp-owner", "owner listener closed revents={d}", .{fds[0].revents});
                break;
            }
            continue;
        }
        const stream = listener.accept(io) catch |err| {
            if (owner.stopping()) break;
            debug_trace.logf("mcp-owner", "owner accept failed err={s}", .{@errorName(err)});
            continue;
        };
        // The connection owns the stream once it is taken, and closes it on
        // any failure of its own.
        owner.addConnection(stream) catch |err| {
            debug_trace.logf("mcp-owner", "owner connection refused err={s}", .{@errorName(err)});
        };
    }

    // The order is fixed: the listening socket closes, the owner loop ends
    // (and with it the engine, which stops every server), each connection's
    // tasks are cancelled and awaited, its socket closes, the socket file
    // goes, and the lock is released as this function returns.
    listener.deinit(io);
    listening = false;
    owner.requestStop();
    loop.await(io) catch {}; // It ends on the stop flag; a cancel of it lands here, with nothing left to do.
    owner.closeAll();
    // The owner is stopping: the socket it served may already be gone, and the
    // next owner deletes any file left here before it listens.
    std.Io.Dir.cwd().deleteFile(io, socket_path) catch {};
    owner.deinit();
}

fn ownerLoopTask(owner: *Owner) std.Io.Cancelable!void {
    ownerLoop(owner);
}

/// The key of a shell event that could start a server, or null: a dropped
/// server whose process still stops must not get a second copy beside it.
fn startKey(event: *const ShellEvent) ?core.Key {
    return switch (event.*) {
        .register => |r| r.registered.key,
        .call => |c| c.key,
        .core => |e| switch (e) {
            .need => |n| n.key,
            else => null,
        },
        else => null,
    };
}

/// Whether `event` may wait for a stopping server: it has no client, or the
/// route table still knows its client. A client whose leave has stepped must
/// not wait under an id the next connection can be given.
fn clientStillKnown(state: *const core.State, event: ShellEvent) bool {
    const client = Owner.clientOf(event) orelse return true;
    return core.hasClient(state, client);
}

/// The kind a trace names for `event`: the route table event's own kind for
/// one that carries it, such as `cancel` or `need`.
fn eventKindName(event: ShellEvent) []const u8 {
    return switch (event) {
        .core => |inner| @tagName(std.meta.activeTag(inner)),
        else => @tagName(std.meta.activeTag(event)),
    };
}

/// Steps one shell event: the route table, the config it may carry, and the
/// effects. False when it must wait — a server this owner dropped under its
/// key is still stopping, and running it now could start a second copy of that
/// name (`runtime.zig` holds the same requests for the same reason).
fn stepShellEvent(owner: *Owner, state: *core.State, engine_value: *engine.Engine, scratch: *std.heap.ArenaAllocator, shell_event: *ShellEvent) bool {
    // Only a client the route table still knows waits: one whose leave has
    // stepped would wait under an id the next connection can be given, so its
    // event steps now and the route table refuses it.
    if (startKey(shell_event)) |key| if (engine_value.stopping(&key)) {
        if (clientStillKnown(state, shell_event.*)) return false;
    };
    const event = shell_event.event();
    // The route table applied this client's leave: its id can be used again
    // once its tasks have ended too.
    if (event == .gone) owner.markLeft(event.gone);
    var output: core.Output = undefined;
    output.reset();
    core.step(state, event, &output);
    // A key the route table took stores its config now, before the engine
    // config is built from it; a refused key stores none.
    if (shell_event.acceptedConfig(output.effects())) |config| storeConfig(owner, shell_event.register.registered.key, config.take());
    _ = scratch.reset(.retain_capacity);
    apply(owner, state, engine_value, scratch, output.effects());
    return true;
}

/// The client a leave or a goodbye ends, or null.
fn endedClient(event: ShellEvent) ?core.ClientId {
    return switch (event) {
        .core => |e| switch (e) {
            .gone, .bye => |id| id,
            else => null,
        },
        else => null,
    };
}

/// Steps one shell event, or keeps it in `held`, taking it from its caller.
/// A client's events step in the order it sent them: while `held` keeps one
/// of its events, its later ones wait behind it, a cancel behind its call
/// too. A client that leaves takes its held events with it, so nothing it
/// asked for starts a server or a call after it left, and nothing of its
/// waits for the next connection given its number.
fn stepOrHold(owner: *Owner, state: *core.State, engine_value: *engine.Engine, scratch: *std.heap.ArenaAllocator, held: *std.ArrayList(ShellEvent), shell_event: *ShellEvent) void {
    if (Owner.clientOf(shell_event.*)) |client| if (holdsClient(held.items, client)) {
        if (endedClient(shell_event.*) == null) return holdEvent(owner, held, shell_event.*);
        dropHeldOf(owner, held, client);
    };
    if (stepShellEvent(owner, state, engine_value, scratch, shell_event)) {
        shell_event.deinit(owner.gpa);
        return;
    }
    holdEvent(owner, held, shell_event.*);
}

fn holdsClient(held: []const ShellEvent, client: core.ClientId) bool {
    for (held) |event| if (Owner.clientOf(event)) |id| if (id == client) return true;
    return false;
}

/// Frees `client`'s held events, which it left before they could step.
fn dropHeldOf(owner: *Owner, held: *std.ArrayList(ShellEvent), client: core.ClientId) void {
    var index: usize = 0;
    while (index < held.items.len) {
        const owned = if (Owner.clientOf(held.items[index])) |id| id == client else false;
        if (!owned) {
            index += 1;
            continue;
        }
        var dropped = held.orderedRemove(index);
        debug_trace.logf("mcp-owner", "owner event dropped reason=client left while it waited client={d} kind={s}", .{ @backingInt(client), eventKindName(dropped) });
        dropped.deinit(owner.gpa);
    }
}

/// Keeps an event for a later pass, taking it from its caller. An event with
/// no room, a full list or out of memory, takes its client's connection
/// (`cutClient`), as the event list does at its cap.
fn holdEvent(owner: *Owner, held: *std.ArrayList(ShellEvent), event: ShellEvent) void {
    if (held.items.len < max_pending_events) {
        held.append(owner.gpa, event) catch return cutClient(owner, held, event, "out of memory");
        return;
    }
    cutClient(owner, held, event, "pending events at their cap");
}

/// Drops `event`, which has no room to wait, and ends its client's
/// connection with the client's other waiting events. Dropping the event
/// alone would break the client's order: a call it cancelled could still
/// start, and a call it made would never be answered. A cancel waits only
/// behind an earlier waiting event of its client, which goes too, so no call
/// starts after its cancel; the client's later events in this pass step or are
/// refused, and its leave cancels what they start. A cut connection's session
/// ends its calls as lost and joins again when it next needs a server
/// (`shared_servers.zig`).
fn cutClient(owner: *Owner, held: *std.ArrayList(ShellEvent), event: ShellEvent, reason: []const u8) void {
    var dropped = event;
    const client = Owner.clientOf(dropped);
    const kind = eventKindName(dropped);
    dropped.deinit(owner.gpa);
    debug_trace.logf("mcp-owner", "owner event dropped reason={s} waiting={d} kind={s} client={d}", .{
        reason,
        held.items.len,
        kind,
        if (client) |id| @backingInt(id) else 0,
    });
    const id = client orelse return;
    dropHeldOf(owner, held, id);
    if (owner.connectionOf(id)) |conn| owner.disconnect(conn);
}

fn ownerLoop(owner: *Owner) void {
    const io = owner.io;
    const gpa = owner.gpa;
    var engine_value: engine.Engine = undefined;
    const proxies = net_proxy.proxies();
    engine_value.init(io, gpa, .{ .context = owner, .prepare_tls = &tls_roots.prepareAnyClient, .allow = allowAll, .log = logStderr, .proxy = .{ .http = proxies.http, .https = proxies.https, .request = net_proxy.open }, .spawner = process_door.spawner }, .{
        .client = .{ .info = .{ .name = "fx", .version = owner.client_version }, .capabilities = "{\"elicitation\":{\"form\":{},\"url\":{}}}" },
        .gate = mcp.core.engine.limitsFor(idle_control.idleMs()),
        .judge = dropped_tools.judge(&owner.gpa),
    }, &.{}) catch |err| {
        debug_trace.logf("mcp-owner", "owner engine did not start err={s}", .{@errorName(err)});
        owner.requestStop();
        return;
    };
    defer engine_value.deinit();
    owner.mutex.lockUncancelable(io);
    owner.engine = &engine_value;
    if (owner.events.items.len > 0 or owner.stopping()) engine_value.wake();
    owner.mutex.unlock(io);
    // LIFO: clear `owner.engine` under `owner.mutex` before `engine_value.deinit()`.
    defer {
        owner.mutex.lockUncancelable(io);
        owner.engine = null;
        owner.mutex.unlock(io);
    }
    const state = gpa.create(core.State) catch |err| {
        debug_trace.logf("mcp-owner", "owner route table did not allocate err={s}", .{@errorName(err)});
        owner.requestStop();
        return;
    };
    defer gpa.destroy(state);
    state.init();
    var taken: std.ArrayList(ShellEvent) = .empty;
    defer taken.deinit(gpa);
    // Events waiting for a server this owner dropped to finish stopping. They
    // are tried again after each pass of the engine, which sweeps what it
    // dropped, and they stay in the order they were sent.
    var held: std.ArrayList(ShellEvent) = .empty;
    defer {
        for (held.items) |*event| event.deinit(gpa);
        held.deinit(gpa);
    }
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    while (!owner.stopping()) {
        if (comptime builtin.is_test) {
            if (owner_test_controls.owner_loop_iterations) |counter| _ = counter.fetchAdd(1, .acq_rel);
        }
        // The held events go first: they were sent before whatever the list
        // has now, and the engine has had a pass to sweep since.
        var retry = held;
        held = .empty;
        for (retry.items) |*shell_event| stepOrHold(owner, state, &engine_value, &scratch, &held, shell_event);
        retry.deinit(gpa);
        // Effects can push events too (`issued`, `issue_failed`); they are
        // stepped before the engine is read, so a call never looks orphaned.
        while (true) {
            taken.clearRetainingCapacity();
            owner.takeEvents(&taken);
            if (taken.items.len == 0) break;
            for (taken.items) |*shell_event| stepOrHold(owner, state, &engine_value, &scratch, &held, shell_event);
        }
        // Reap connections whose leave just applied before entering a long
        // `idle_wait_ms` engine wait when a `.gone` and its task-exit wake
        // coalesced with the wake that resumed this iteration.
        owner.reapConnections();
        // Only shell events mutate `engine_configs` (`.register_slot` and
        // `.disconnect`); publish the count before entering `engine_value.next`
        // so a watcher sees changes without waiting up to `idle_wait_ms`.
        if (comptime builtin.is_test) {
            if (owner_test_controls.held_configs) |watch| watch.store(owner.engine_configs.items.len, .release);
        }
        owner.mutex.lockUncancelable(io);
        const open_before = owner.open;
        const last_before = owner.last_open_ms;
        const has_more = owner.events.items.len > 0;
        owner.mutex.unlock(io);
        if (owner.stopping()) break;
        if (has_more) continue;
        var wait_ms: u32 = idle_wait_ms;
        if (held.items.len > 0) wait_ms = @min(wait_ms, held_wait_ms);
        if (open_before == 0) {
            const remaining = exit_grace_ms - (owner.now() - last_before);
            if (remaining <= 0) {
                owner.requestStop();
                break;
            }
            wait_ms = @min(wait_ms, std.math.cast(u32, remaining) orelse idle_wait_ms);
        }
        if (comptime builtin.is_test) {
            if (owner_test_controls.poll_ms_override) |override| wait_ms = @min(wait_ms, override);
        }
        if (engine_value.next(wait_ms)) |maybe| {
            if (maybe) |event| {
                stepEngineEvent(owner, state, &engine_value, &scratch, event);
            }
        } else |err| {
            debug_trace.logf("mcp-owner", "owner engine step failed err={s}", .{@errorName(err)});
        }
        owner.reapConnections();
        owner.mutex.lockUncancelable(io);
        const open = owner.open;
        const last = owner.last_open_ms;
        owner.mutex.unlock(io);
        if (open == 0 and owner.now() - last >= exit_grace_ms) owner.requestStop();
    }
}

/// What a frame that could not be built was about, for its trace line.
fn frameAbout(a: Allocator, message: wire.OwnerMessage) Allocator.Error![]const u8 {
    return switch (message) {
        .welcome => |m| fmt_rt.allocPrint(a, "owner={d}", .{m.owner}),
        .phase => |m| fmt_rt.allocPrint(a, "key={s}", .{m.key[0..]}),
        .tools => |m| fmt_rt.allocPrint(a, "key={s}", .{m.key[0..]}),
        .question => |m| fmt_rt.allocPrint(a, "key={s} slot={d}", .{ m.key[0..], m.slot }),
        .elicitation_complete => |m| fmt_rt.allocPrint(a, "key={s} slot={d}", .{ m.key[0..], m.slot }),
        .elicit_withdrawn => |m| fmt_rt.allocPrint(a, "key={s} slot={d}", .{ m.key[0..], m.slot }),
        .stopped_idle => |m| fmt_rt.allocPrint(a, "key={s}", .{m.key[0..]}),
        .tools_stale => |m| fmt_rt.allocPrint(a, "key={s}", .{m.key[0..]}),
        .refused => |m| if (m.key) |key| fmt_rt.allocPrint(a, "key={s} reason={s}", .{ key[0..], @tagName(m.reason) }) else a.print("call={?d} reason={s}", .{ m.call, @tagName(m.reason) }),
        .status => |m| fmt_rt.allocPrint(a, "key={s}", .{m.key[0..]}),
        .peeked => |m| fmt_rt.allocPrint(a, "key={s} peek={d}", .{ m.key[0..], m.id }),
        .called => |m| fmt_rt.allocPrint(a, "call={d}", .{m.id}),
        .progress => |m| fmt_rt.allocPrint(a, "call={d}", .{m.id}),
        .input => |m| fmt_rt.allocPrint(a, "call={d}", .{m.id}),
    };
}

/// A frame to send in place of one that can't be built: a call's end as a
/// small failure, so its session ends the call rather than waiting out its
/// deadline. Null when nothing can stand in.
fn frameThatEndsTheCall(message: wire.OwnerMessage) ?wire.OwnerMessage {
    return switch (message) {
        .called => |m| .{
            .called = .{
                .id = m.id,
                .outcome = .malformed,
                // The answer existed, so the call ran unless the owner said it
                // didn't.
                .maybe_ran = m.maybe_ran or m.outcome == .result or m.outcome == .failure,
                .timed_out = false,
            },
        },
        else => null,
    };
}

/// Sends one frame. A frame that can't be built is logged with what it was
/// about, and a call's end is replaced by one the session can read.
fn sendFrame(owner: *Owner, conn: *Connection, message: wire.OwnerMessage, a: Allocator) void {
    const what = @tagName(std.meta.activeTag(message));
    const frame = wire.encode(owner.gpa, message) catch |err| {
        debug_trace.logf("mcp-owner", "owner frame dropped kind={s} {s} err={s}", .{ what, frameAbout(a, message) catch "?", @errorName(err) });
        const end = frameThatEndsTheCall(message) orelse return;
        const small = wire.encode(owner.gpa, end) catch return;
        owner.enqueue(conn, small, "called");
        return;
    };
    owner.enqueue(conn, frame, what);
}

fn apply(owner: *Owner, state: *core.State, engine_value: *engine.Engine, scratch: *std.heap.ArenaAllocator, effects: []const core.Effect) void {
    const a = scratch.allocator();
    for (effects) |effect| switch (effect) {
        .send => |send| {
            const conn = owner.connectionOf(send.to) orelse {
                continue;
            };
            sendFrame(owner, conn, send.message, a);
        },
        .broadcast => |broadcast| {
            const clients = core.clientsOf(state, broadcast.key) orelse continue;
            var index: usize = 0;
            while (index < core.max_clients) : (index += 1) {
                if (!clients.isSet(index)) continue;
                const id: core.ClientId = @fromBackingInt(@as(u32, @intCast(index + 1)));
                const conn = owner.connectionOf(id) orelse continue;
                const message = broadcastMessage(owner, engine_value, a, broadcast.key, broadcast.what) orelse continue;
                sendFrame(owner, conn, message, a);
            }
        },
        .register_slot => |slot| {
            // Under the map's lock until the engine config is built: a reader
            // may add another key meanwhile, and a put may move the entries.
            if (slotOf(owner, slot.key) != null) continue;
            owner.configs_mutex.lockUncancelable(owner.io);
            const config = owner.configs.getPtr(&slot.key) orelse {
                owner.configs_mutex.unlock(owner.io);
                continue;
            };
            const entry = engineEntry(owner, slot.key, config) catch {
                owner.configs_mutex.unlock(owner.io);
                debug_trace.logf("mcp-owner", "owner server not registered reason=out of memory key={s}", .{slot.key[0..]});
                continue;
            };
            owner.configs_mutex.unlock(owner.io);
            owner.engine_configs.append(owner.gpa, entry) catch {
                var copy = entry;
                copy.deinit();
                debug_trace.logf("mcp-owner", "owner server not registered reason=out of memory key={s}", .{slot.key[0..]});
                continue;
            };
            reloadEngine(owner, engine_value, a);
        },
        .need => |need| {
            engine_value.needTools(&need.key) catch |err| {
                debug_trace.logf("mcp-owner", "owner tool list not started err={s}", .{@errorName(err)});
                continue;
            };
            // A ready server that lists its first tools again (its first list
            // was refused) makes no engine event, so its clients hear the
            // pending list only from this status. The list's end sends the
            // next one (test "a need that lists a ready server's tools again
            // tells its clients the list is pending, and its end clears it").
            const index = liveSlotOf(owner, engine_value, need.key) orelse continue;
            if (engine_value.status(index).tools_pending) owner.push(.{ .core = .{ .engine_status = .{ .key = need.key } } });
        },
        .peek => |peek| {
            const conn = owner.connectionOf(peek.to) orelse continue;
            sendFrame(owner, conn, peekedMessage(owner, engine_value, peek.id, peek.key, peek.held), a);
        },
        .call => |call| {
            const handle = engine_value.call(&call.key, call.tool, call.arguments) catch |err| {
                debug_trace.logf("mcp-owner", "owner call not issued err={s}", .{@errorName(err)});
                owner.push(.{ .core = .{ .issue_failed = .{ .call = call.call } } });
                continue;
            };
            owner.push(.{ .core = .{ .issued = .{ .call = call.call, .handle = handle } } });
        },
        .cancel => |cancel| {
            // A session asked to end its call: say when the engine didn't take
            // the cancel, since the call then runs on for its deadline.
            engine_value.cancel(cancel.handle) catch |err| {
                debug_trace.logf("mcp-owner", "owner cancel not sent err={s}", .{@errorName(err)});
            };
        },
        .respond => |respond| {
            const values = json_decode.parseFromSliceLeaky([]const []const u8, a, respond.values, .{}) catch |err| {
                // The session's answer to a 2026 input request can't be read:
                // end the call instead of leaving it waiting for input it will
                // never get.
                debug_trace.logf("mcp-owner", "owner respond dropped reason=malformed values handle={d} err={s}", .{ respond.handle, @errorName(err) });
                engine_value.cancel(respond.handle) catch |cancel_err| {
                    debug_trace.logf("mcp-owner", "owner cancel not sent handle={d} err={s}", .{ respond.handle, @errorName(cancel_err) });
                };
                continue;
            };
            // A session's answer to a 2026 input request, dropped when the
            // engine doesn't take it: the call then ends as unsupported input.
            engine_value.respond(respond.handle, values) catch |err| {
                debug_trace.logf("mcp-owner", "owner respond not sent err={s}", .{@errorName(err)});
            };
        },
        .answer => |answer| engine_value.answerElicitation(&answer.key, .{ .slot = answer.slot, .n = answer.n }, .{ .action = answer.action, .content = answer.content }) catch |err| {
            debug_trace.logf("mcp-owner", "owner answer not sent err={s}", .{@errorName(err)});
        },
        .disconnect => |disconnect| {
            // No session is left on the key: its config and its engine slot go
            // with it, so a long-lived owner holds only the keys in use. The
            // reload stops the server and retires the slot; a key the list does
            // not hold is disconnected here instead.
            forgetConfig(owner, disconnect.key);
            if (removeEngineConfig(owner, engine_value, a, disconnect.key)) continue;
            engine_value.disconnect(&disconnect.key) catch |err| {
                debug_trace.logf("mcp-owner", "owner server not disconnected err={s}", .{@errorName(err)});
            };
        },
        .refuse => |refuse| {
            const conn = owner.connectionOf(refuse.to) orelse continue;
            // One refused request, not one lost connection: the session falls
            // back for this server or this call and keeps every other key.
            debug_trace.logf("mcp-owner", "owner request refused reason={s} client={d} key={?s}", .{ @tagName(refuse.reason), @backingInt(refuse.to), if (refuse.key) |key| key[0..] else null });
            sendFrame(owner, conn, .{ .refused = .{
                .reason = refuse.reason,
                .key = refuse.key,
                .call = refuse.call,
            } }, scratch.allocator());
        },
        .log => |log| debug_trace.logf("mcp-owner", "owner dropped user state what={s} client={?d}", .{ @tagName(log.what), if (log.client) |c| @backingInt(c) else null }),
    };
}

/// What the owner runs for one peeked key, read from the engine's status. A
/// key the owner holds no slot for, or whose slot the engine does not have,
/// answers not held.
fn peekedMessage(owner: *Owner, engine_value: *engine.Engine, id: u32, key: core.Key, held: bool) wire.OwnerMessage {
    const not_held: wire.OwnerMessage = .{ .peeked = .{ .id = id, .key = key, .held = false } };
    if (!held) return not_held;
    const index = liveSlotOf(owner, engine_value, key) orelse return not_held;
    const status = engine_value.status(index);
    return .{ .peeked = .{
        .id = id,
        .key = key,
        .held = true,
        .phase = status.phase,
        .tools = std.math.cast(u32, status.tools) orelse std.math.maxInt(u32),
        .tools_known = status.tools_known,
    } };
}

fn broadcastMessage(owner: *Owner, engine_value: *engine.Engine, a: Allocator, key: core.Key, what: core.Broadcast) ?wire.OwnerMessage {
    return switch (what) {
        .phase => |phase| .{ .phase = .{ .key = key, .phase = phase } },
        .tools => |tools| .{
            .tools = .{
                .key = key,
                .ok = tools.ok,
                .fresh = tools.fresh,
                .needs_auth = tools.needs_auth,
                // The engine lends the words until its next refusal; the frame
                // copies them, as it copies the list.
                .list_refusal = refusalMessage(owner, engine_value, a, key),
                .dropped = droppedMessage(owner, engine_value, key),
                .tools = toolsJson(owner, engine_value, a, key),
            },
        },
        .status => statusMessage(owner, engine_value, a, key) orelse return null,
        .stopped_idle => .{ .stopped_idle = .{ .key = key } },
        .tools_stale => .{ .tools_stale = .{ .key = key } },
        .elicitation_complete => |slot| .{ .elicitation_complete = .{ .key = key, .slot = slot } },
        .elicit_withdrawn => |slot| .{ .elicit_withdrawn = .{ .key = key, .slot = slot } },
    };
}

fn statusMessage(owner: *Owner, engine_value: *engine.Engine, a: Allocator, key: core.Key) ?wire.OwnerMessage {
    // A status asked for before the engine has the slot (registration, before
    // the first need) has nothing to say; a made-up idle phase would overwrite
    // the phase the phases before it told the client.
    const index = liveSlotOf(owner, engine_value, key) orelse {
        debug_trace.logf("mcp-owner", "owner status dropped reason=no engine slot yet", .{});
        return null;
    };
    const status = engine_value.status(index);
    var tail_buf: [mcp.stdio.tail_max]u8 = undefined;
    const tail = engine_value.stderrTail(index, &tail_buf);
    return .{ .status = .{
        .key = key,
        .phase = status.phase,
        .version = if (status.version) |v| a.dupe(u8, v) catch null else null,
        .last_error = if (status.last_error) |e| a.dupe(u8, e) catch null else null,
        .stderr_tail = if (tail) |t| a.dupe(u8, t) catch null else null,
        .instructions = if (engine_value.instructions(&key)) |text| a.dupe(u8, text) catch null else null,
        .exit_code = if (status.exit) |e| (switch (e) {
            .code => |c| c,
            .signal => null,
        }) else null,
        .exit_signal = if (status.exit) |e| (switch (e) {
            .signal => |n| n,
            .code => null,
        }) else null,
        .stray_line = if (status.stray_line) |line| a.dupe(u8, line) catch null else null,
        .list_refusal = if (status.list_refusal) |words| a.dupe(u8, words) catch null else null,
        .tools_pending = status.tools_pending,
    } };
}

/// Why the engine refused this server's last tool list, copied for the frame:
/// null while it refused none. A session reads it in its own slot's status.
fn refusalMessage(owner: *Owner, engine_value: *engine.Engine, a: Allocator, key: core.Key) ?[]const u8 {
    const index = liveSlotOf(owner, engine_value, key) orelse return null;
    const words = engine_value.status(index).list_refusal orelse return null;
    return a.dupe(u8, words) catch null;
}

/// How many tools of this server's list its engine left out, by reason, for the frame that carries the list.
fn droppedMessage(owner: *Owner, engine_value: *engine.Engine, key: core.Key) mcp.tools.Dropped {
    const index = liveSlotOf(owner, engine_value, key) orelse return .{};
    return engine_value.status(index).dropped;
}

fn toolsJson(owner: *Owner, engine_value: *engine.Engine, a: Allocator, key: core.Key) []const u8 {
    _ = owner;
    const list = engine_value.toolList(&key) catch return "[]";
    var out: std.ArrayList(u8) = .empty;
    out.append(a, '[') catch return "[]";
    for (0..list.len()) |i| {
        if (i > 0) out.append(a, ',') catch return "[]";
        out.appendSlice(a, list.get(i).raw) catch return "[]";
    }
    out.append(a, ']') catch return "[]";
    return out.items;
}

/// One engine event, stepped and applied in the same iteration so the strings
/// it borrows from the engine stay valid.
fn stepEngineEvent(owner: *Owner, state: *core.State, engine_value: *engine.Engine, scratch: *std.heap.ArenaAllocator, event: engine.Event) void {
    _ = scratch.reset(.retain_capacity);
    const a = scratch.allocator();
    const key = keyFromName(event.server) orelse return;
    // What the clients know about the server goes out first: a phase or a
    // listing frame ends a session's waiting request, and that session builds
    // its failure text from this status, so the status must be there before
    // the frame that reads it.
    var status_output: core.Output = undefined;
    status_output.reset();
    core.step(state, .{ .engine_status = .{ .key = key } }, &status_output);
    apply(owner, state, engine_value, scratch, status_output.effects());
    var core_event: ?core.Event = null;
    switch (event.kind) {
        .phase => |phase| core_event = .{ .engine_phase = .{ .key = key, .phase = phase } },
        .called => |called| {
            var answer: ?[]const u8 = null;
            if (called.answer) |call| {
                // Only out of memory fails here. The call still ends, without
                // its answer's detail, and this line says why none came.
                answer = std.json.Stringify.valueAlloc(a, call, .{}) catch |err| blk: {
                    debug_trace.logf("mcp-owner", "owner call answer dropped reason=out of memory err={s}", .{@errorName(err)});
                    break :blk null;
                };
            }
            core_event = .{
                .engine_called = .{
                    .handle = called.call,
                    .outcome = called.outcome,
                    .maybe_ran = called.maybe_ran,
                    .timed_out = called.timed_out,
                    .oversized = called.oversized,
                    .answer = answer,
                    .refused_bytes = called.refused_bytes,
                    .refused_body = called.refused_body,
                    // Why the call was lost, so the session logs it as its own
                    // engine's loss.
                    .lost_why = called.lost_why,
                },
            };
        },
        .progress => |progress| core_event = .{ .engine_progress = .{
            .handle = progress.call,
            .progress = progress.progress,
            .total = progress.total,
            .message = if (progress.message) |message| a.dupe(u8, message) catch null else null,
        } },
        .input => |input| core_event = .{ .engine_input = .{ .handle = input.call, .requests = requestsJson(a, input.requests) } },
        .server => |server| switch (server) {
            .tools => |tools| core_event = .{ .engine_tools = .{ .key = key, .ok = tools.ok, .fresh = tools.fresh, .needs_auth = tools.needs_auth } },
            .elicit => |elicit| {
                const version = if (liveSlotOf(owner, engine_value, key)) |index| engine_value.status(index).version else null;
                // The question's mode is JSON, read as JSON: a formatted
                // `"mode": "url"` is a URL question, and a form whose text
                // happens to name one is still a form.
                var form: mcp.elicitation.Form = undefined;
                const kind = questionKind(elicit.params, &form) orelse {
                    // No session could show a question fx cannot read: decline
                    // it, so the server does not wait for an answer.
                    debug_trace.logf("mcp-owner", "owner question declined reason=unreadable params key={s} slot={d} n={d}", .{ key[0..], elicit.id.slot, elicit.id.n });
                    engine_value.answerElicitation(&key, .{ .slot = elicit.id.slot, .n = elicit.id.n }, .{ .action = .cancel, .content = null }) catch |err| {
                        debug_trace.logf("mcp-owner", "owner question not declined reason={s} key={s}", .{ @errorName(err), key[0..] });
                    };
                    return;
                };
                core_event = .{ .engine_question = .{
                    .key = key,
                    .slot = elicit.id.slot,
                    .n = elicit.id.n,
                    .kind = kind,
                    .params = a.dupe(u8, elicit.params) catch {
                        debug_trace.logf("mcp-owner", "owner question dropped reason=out of memory key={s} slot={d} n={d}", .{ key[0..], elicit.id.slot, elicit.id.n });
                        return;
                    },
                    .version = if (version) |v| a.dupe(u8, v) catch null else null,
                    .required = elicit.required,
                } };
            },
            .elicitation_complete => |slot| core_event = .{ .engine_elicitation_complete = .{ .key = key, .slot = slot } },
            .elicit_withdrawn => |slot| core_event = .{ .engine_elicitation_withdrawn = .{ .key = key, .slot = slot } },
            .tools_stale => core_event = .{ .engine_tools_stale = .{ .key = key } },
            // The shared owner runs stdio servers without host OAuth or
            // subscriptions, and top-level `ready`/`failed`/`called`/
            // `progress`/`input` are handled above.
            else => {},
        },
        .stopped_idle => core_event = .{ .engine_stopped_idle = .{ .key = key } },
    }
    if (core_event) |e| {
        status_output.reset();
        core.step(state, e, &status_output);
        apply(owner, state, engine_value, scratch, status_output.effects());
    }
}

/// The kind of a 2025 question, read from its params as JSON
/// (`mcp.elicitation.parse`): a formatted `"mode": "url"` is a URL question,
/// and a form whose text names one is still a form. Null for params fx cannot
/// read, which the owner declines rather than showing.
fn questionKind(params: []const u8, form: *mcp.elicitation.Form) ?core.QuestionKind {
    const request = mcp.elicitation.parse(params, form) catch return null;
    return switch (request.mode) {
        .form => .form,
        .url => .url,
    };
}

fn requestsJson(a: Allocator, requests: []const mcp.mrtr.Request) []const u8 {
    // The whole request, so the session reads back what the server wrote: its
    // key, kind, params, and request object.
    var out: std.Io.Writer.Allocating = .init(a);
    text_utils.writeJsonCompact(requests, &out.writer) catch return "[]";
    return out.written();
}

/// One connection's reader, as a task: a read blocked on its socket ends with
/// `error.Canceled` when the owner cancels it, with no need to close the
/// socket under it.
fn readerTask(conn: *Connection) std.Io.Cancelable!void {
    defer conn.endTask();
    readerLoop(conn) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        conn.owner.disconnect(conn);
    };
}

fn readerLoop(conn: *Connection) !void {
    const owner = conn.owner;
    var header: [wire.header_bytes]u8 = undefined;
    while (true) {
        try readExact(conn, &header);
        const length = wire.readLength(&header) catch return error.Malformed;
        // A registration's frame, and what is decoded from it, hold the
        // server's environment and client secret, so both go back wiped.
        const payload = owner.gpa.alloc(u8, length) catch return error.OutOfMemory;
        defer secret.zeroAndFree(owner.gpa, payload);
        try readExact(conn, payload);
        var arena = std.heap.ArenaAllocator.init(owner.wiping.allocator());
        defer arena.deinit();
        const message = wire.decode(arena.allocator(), payload) catch return error.Malformed;
        switch (message) {
            .client => |client| switch (client) {
                .hello => owner.push(.{ .core = .{ .hello = conn.id } }),
                .register => |register| {
                    // The config travels with the event: it is stored only
                    // when the route table takes the key, so a refused or
                    // over-limit registration never grows `configs`.
                    const owned = ownConfig(owner.gpa, register.config) catch {
                        debug_trace.logf("mcp-owner", "owner registration dropped reason=out of memory client={d}", .{@backingInt(conn.id)});
                        return error.OutOfMemory;
                    };
                    owner.push(.{ .register = .{
                        .registered = .{ .client = conn.id, .key = register.key, .ask_form = register.ask_form, .ask_url = register.ask_url },
                        .config = owned,
                    } });
                },
                .need => |need| owner.push(.{ .core = .{ .need = .{ .client = conn.id, .key = need.key } } }),
                .unregister => |left| owner.push(.{ .core = .{ .unregister = .{ .client = conn.id, .key = left.key } } }),
                .call => |call| {
                    const tool = owner.gpa.dupe(u8, call.tool) catch return error.OutOfMemory;
                    const arguments = if (call.arguments) |args| owner.gpa.dupe(u8, args) catch {
                        owner.gpa.free(tool);
                        return error.OutOfMemory;
                    } else null;
                    owner.push(.{ .call = .{ .client = conn.id, .id = call.id, .key = call.key, .tool = tool, .arguments = arguments } });
                },
                .cancel => |cancel| owner.push(.{ .core = .{ .cancel = .{ .client = conn.id, .id = cancel.id } } }),
                .respond => |respond| {
                    const values = owner.gpa.dupe(u8, respond.values) catch return error.OutOfMemory;
                    owner.push(.{ .respond = .{ .client = conn.id, .id = respond.id, .values = values } });
                },
                .answer => |answer| {
                    const content = if (answer.content) |text| owner.gpa.dupe(u8, text) catch return error.OutOfMemory else null;
                    owner.push(.{ .answer = .{ .client = conn.id, .key = answer.key, .slot = answer.slot, .n = answer.n, .action = answer.action, .content = content } });
                },
                .bye => {
                    owner.push(.{ .core = .{ .bye = conn.id } });
                    return error.Left;
                },
                .peek => |peek| for (peek.keys) |key| owner.push(.{ .core = .{ .peek = .{ .client = conn.id, .id = peek.id, .key = key } } }),
            },
            // The owner's messages are not for it.
            .owner => return error.WrongDirection,
        }
    }
}

/// One connection's writer, as a task. It waits for a frame or for the
/// connection to close, and both that wait and a write can be cancelled.
fn writerTask(conn: *Connection) std.Io.Cancelable!void {
    defer conn.endTask();
    const owner = conn.owner;
    const io = owner.io;
    var buffer: [4096]u8 = undefined;
    while (true) {
        conn.mutex.lockUncancelable(io);
        while (conn.queue.items.len == 0 and !conn.closed) {
            conn.changed.wait(io, &conn.mutex) catch |err| {
                conn.mutex.unlock(io);
                return err;
            };
        }
        if (conn.queue.items.len == 0 and conn.closed) {
            conn.mutex.unlock(io);
            return;
        }
        const frame = conn.queue.orderedRemove(0);
        conn.queued_bytes -= frame.len;
        conn.mutex.unlock(io);
        defer owner.gpa.free(frame);
        var writer = conn.stream.writer(io, &buffer);
        writer.interface.writeAll(frame) catch {
            const cause = writer.err orelse error.WriteFailed;
            if (cause == error.Canceled) return error.Canceled;
            debug_trace.logf("mcp-owner", "owner write failed client={d} err={s}", .{ @backingInt(conn.id), @errorName(cause) });
            owner.disconnect(conn);
            return;
        };
        writer.interface.flush() catch {
            const cause = writer.err orelse error.WriteFailed;
            if (cause == error.Canceled) return error.Canceled;
            debug_trace.logf("mcp-owner", "owner write failed client={d} err={s}", .{ @backingInt(conn.id), @errorName(cause) });
            owner.disconnect(conn);
            return;
        };
    }
}

fn readExact(conn: *Connection, buffer: []u8) !void {
    const io = conn.owner.io;
    var read: usize = 0;
    while (read < buffer.len) {
        var data = [_][]u8{buffer[read..]};
        const result = try conn.stream.readWithControl(io, &data, &.{});
        if (result.data_len == 0) return error.Closed;
        read += result.data_len;
    }
}

const testing = std.testing;
const testing_pid = @import("../shared/testing_pid.zig");
const fake_server = @import("fake_server.zig");

const test_key: core.Key = "00112233445566778899aabbccddeeff".*;
/// What a test owner tells every server it runs, in place of the fx version.
pub const test_client_version = "0.0.0-test";

/// The owner's socket path under `home`, for tests. The caller frees it.
pub fn socketPathForTest(alloc: Allocator, home: []const u8) ![]u8 {
    return std.Io.Dir.path.join(alloc, &.{ home, run_dir_name, &names().socket });
}

/// `part` after its length as 4 little-endian bytes, as `hashPart` writes it.
fn lengthPrefixed(comptime part: []const u8) []const u8 {
    return &std.mem.toBytes(std.mem.nativeToLittle(u32, part.len)) ++ part;
}

test "the owner's names hash the wire version, the version, and the commit, each after its length" {
    const input = comptime lengthPrefixed(std.fmt.comptimePrint("{d}", .{wire.version})) ++
        lengthPrefixed("0.0.19") ++ lengthPrefixed("0242551abcde");
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(input, &digest, .{});
    const id = std.fmt.bytesToHex(digest[0..5].*, .lower);

    const built = namesFor(.{ .release = .{ .version = "0.0.19", .commit = "0242551abcde" } });
    try testing.expectEqualStrings("mcp-owner-" ++ id ++ ".sock", &built.socket);
    try testing.expectEqualStrings("mcp-owner-" ++ id ++ ".lock", &built.lock);
    // A new version, a new commit, or the same bytes split another way is another build.
    const other_version = namesFor(.{ .release = .{ .version = "0.0.20", .commit = "0242551abcde" } });
    const other_commit = namesFor(.{ .release = .{ .version = "0.0.19", .commit = "3fb3179abcde" } });
    const split_elsewhere = namesFor(.{ .release = .{ .version = "0.0.190242551abcde", .commit = "" } });
    try testing.expect(!std.mem.eql(u8, &built.socket, &other_version.socket));
    try testing.expect(!std.mem.eql(u8, &built.socket, &other_commit.socket));
    try testing.expect(!std.mem.eql(u8, &built.socket, &split_elsewhere.socket));
}

test "a test build of 1 to 64 bytes takes the place of the version and the commit" {
    try testing.expect(testBuild(null) == null);
    try testing.expect(testBuild("") == null);
    const at_limit: [test_build_max_bytes]u8 = @splat('x');
    const over_limit: [test_build_max_bytes + 1]u8 = @splat('x');
    try testing.expect(testBuild(&at_limit) != null);
    try testing.expect(testBuild(&over_limit) == null);

    const one = namesFor(testBuild("one").?);
    const two = namesFor(testBuild("two").?);
    const release = namesFor(.{ .release = .{ .version = build_options.app_version, .commit = build_options.git_commit } });
    try testing.expect(!std.mem.eql(u8, &one.socket, &two.socket));
    try testing.expect(!std.mem.eql(u8, &one.socket, &release.socket));
    // Without the variable, a session's names are its own build's.
    if (io_mod.getenv(test_build_env) == null) try testing.expectEqualSlices(u8, &release.socket, &names().socket);
}

test "the names fit 25 bytes, so an fx home of up to 73 bytes keeps the socket path within 103" {
    try testing.expectEqual(@as(usize, 25), name_bytes);
    const built = names();
    try testing.expect(std.mem.startsWith(u8, &built.socket, name_prefix));
    try testing.expect(std.mem.endsWith(u8, &built.socket, ".sock"));
    try testing.expect(std.mem.endsWith(u8, &built.lock, ".lock"));
}

fn serveThread(io: std.Io, gpa: Allocator, home: []const u8, stop: *std.atomic.Value(bool)) void {
    serve(io, gpa, home, stop, test_client_version) catch |err| {
        debug_trace.logf("mcp-owner", "test owner ended err={s}", .{@errorName(err)});
    };
}

const TestClient = struct {
    stream: std.Io.net.Stream,
    closed: bool = false,
    next: u32 = 1,

    fn connect(path: []const u8) !TestClient {
        const address = try std.Io.net.UnixAddress.init(path);
        return .{ .stream = try address.connect(testing.io) };
    }

    fn send(c: *TestClient, message: wire.ClientMessage) !void {
        const frame = try wire.encode(testing.allocator, message);
        defer testing.allocator.free(frame);
        try writeAllFd(c.stream.socket.handle, frame);
    }

    /// The next frame, skipping the welcome the owner opens with.
    fn receive(c: *TestClient, arena: Allocator, timeout_ms: i64) !wire.Message {
        const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + timeout_ms;
        while (true) {
            const left = deadline - std.Io.Clock.awake.now(testing.io).toMilliseconds();
            if (left <= 0) return error.Timeout;
            var fds = [_]std.posix.pollfd{.{ .fd = c.stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            const ready = try std.posix.poll(&fds, @intCast(@min(left, 50)));
            if (ready == 0) continue;
            break;
        }
        var header: [wire.header_bytes]u8 = undefined;
        try readExactFd(c.stream.socket.handle, &header);
        const length = try wire.readLength(&header);
        const payload = try arena.alloc(u8, length);
        try readExactFd(c.stream.socket.handle, payload);
        return try wire.decode(arena, payload);
    }

    /// The first `called` for call `id`, skipping other frames.
    fn called(c: *TestClient, arena: Allocator, id: u32, timeout_ms: i64) !wire.OwnerMessage {
        const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + timeout_ms;
        while (true) {
            const left = deadline - std.Io.Clock.awake.now(testing.io).toMilliseconds();
            if (left <= 0) return error.Timeout;
            const message = c.receive(arena, left) catch |err| return err;
            switch (message) {
                .owner => |owner| switch (owner) {
                    .called => |call| if (call.id == id) return owner,
                    .welcome => continue,
                    else => {},
                },
                .client => return error.UnexpectedMessage,
            }
        }
    }

    fn close(c: *TestClient) void {
        if (c.closed) return;
        c.closed = true;
        c.stream.close(testing.io);
    }
};

fn readExactFd(fd: std.posix.socket_t, buffer: []u8) !void {
    var read: usize = 0;
    while (read < buffer.len) {
        const n = std.posix.read(fd, buffer[read..]) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => return err,
        };
        if (n == 0) return error.Closed;
        read += n;
    }
}

fn writeAllFd(fd: std.posix.socket_t, bytes: []const u8) !void {
    var written: usize = 0;
    while (written < bytes.len) {
        const rc = std.c.write(fd, bytes[written..].ptr, bytes.len - written);
        if (rc < 0) {
            const errno = std.posix.errno(rc);
            if (errno == .INTR or errno == .AGAIN) continue;
            return error.WriteFailed;
        }
        if (rc == 0) return error.Closed;
        written += @intCast(rc);
    }
}

var home_count = std.atomic.Value(u32).init(0);

var socket_count = std.atomic.Value(u32).init(0);

/// A connected pair of Unix sockets: the accepted end for a connection the
/// owner may close, and the peer the caller keeps open and closes itself. The
/// listening socket is closed before this returns.
fn testSocketPair(tag: []const u8) !struct { server: std.Io.net.Stream, peer: std.Io.net.Stream } {
    const io = testing.io;
    const n = socket_count.fetchAdd(1, .monotonic);
    var buffer: [129]u8 = undefined;
    const path = try fmt_rt.bufPrint(buffer[0..128], "/tmp/fx-owner-{s}-{d}-{d}.sock", .{ tag, std.c.getpid(), n });
    buffer[path.len] = 0;
    const path_z = buffer[0..path.len :0];
    // A file an earlier run left; there need not be one.
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {}; // Cleanup only: nothing is asserted on it.
    var address = try std.Io.net.UnixAddress.init(path_z);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const peer = try address.connect(io);
    const server = listener.accept(io) catch |err| {
        peer.close(io);
        return err;
    };
    return .{ .server = server, .peer = peer };
}

/// A short fx home, because a Unix socket path is limited to 103 bytes and a
/// test's tmpDir path is longer than that.
fn shortHome(alloc: Allocator) ![]u8 {
    const n = home_count.fetchAdd(1, .monotonic);
    const path = try fmt_rt.allocPrint(alloc, "/tmp/fx-owner-test-{d}-{d}", .{ std.c.getpid(), n });
    // A folder left by an earlier run of this test; there need not be one.
    std.Io.Dir.cwd().deleteTree(testing.io, path) catch {};
    try std.Io.Dir.cwd().createDir(testing.io, path, .fromMode(0o700));
    return path;
}

fn removeHome(alloc: Allocator, path: []u8) void {
    // Cleanup only: a folder that won't go leaves nothing the test asserts on,
    // and /tmp clears it.
    std.Io.Dir.cwd().deleteTree(testing.io, path) catch {};
    alloc.free(path);
}

fn waitForSocket(path: []const u8) !void {
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 5_000;
    while (std.Io.Clock.awake.now(testing.io).toMilliseconds() < deadline) {
        const address = std.Io.net.UnixAddress.init(path) catch |err| return err;
        if (address.connect(testing.io)) |stream| {
            stream.close(testing.io);
            return;
        } else |_| {
            // Polls for the socket the test's owner thread is opening.
            testing.io.sleep(.fromMilliseconds(20), .awake) catch {};
        }
    }
    return error.SocketNeverAppeared;
}

fn pidFromAnswer(answer: []const u8) !std.posix.pid_t {
    const at = std.mem.find(u8, answer, "pid=") orelse return error.NoPid;
    const digits = answer[at + 4 ..];
    const end = std.mem.findNone(u8, digits, "0123456789") orelse digits.len;
    return testing_pid.parse(digits[0..end]);
}

/// Whether process `pid` still runs. A pid that does not name one process
/// fails before the probe: signal 0 to 0 or -1 would probe a whole group.
fn running(pid: std.posix.pid_t) !bool {
    std.posix.kill(try testing_pid.check(pid), @fromBackingInt(@intCast(0))) catch |err| switch (err) {
        error.ProcessNotFound => return false,
        else => return err,
    };
    return true;
}

test "a pid a fake server reports must name one process before a test probes it" {
    try testing.expectEqual(@as(std.posix.pid_t, 4242), try pidFromAnswer("pid=4242 ok"));
    try testing.expectError(error.NotOneProcess, pidFromAnswer("pid=1"));
    try testing.expectError(error.NotOneProcess, pidFromAnswer("pid=0 ok"));
    try testing.expectError(error.NotOneProcess, pidFromAnswer("pid="));
}

test "running refuses a pid that names no one process before it probes" {
    try testing.expectError(error.NotOneProcess, running(1));
    try testing.expectError(error.NotOneProcess, running(0));
    try testing.expectError(error.NotOneProcess, running(-1));
}

fn registerFor(c: *TestClient, server: []const u8) !void {
    try c.send(.{ .hello = .{ .pid = 1 } });
    try c.send(.{ .register = .{
        .key = test_key,
        .config = .{ .argv = &.{server}, .timeouts = .{ .start_ms = 15_000 } },
        .ask_form = true,
        .ask_url = true,
    } });
}

test "cancelling a connection's reader ends it without closing the socket" {
    // The owner relies on this: a reader blocked in a socket read ends when
    // its task is cancelled, so a socket is never closed under the read.
    const io = testing.io;
    const path = "/tmp/fx-owner-cancel-test.sock";
    std.Io.Dir.cwd().deleteFile(io, path) catch {}; // A file an earlier run left; often there is none.
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {}; // Cleanup only: nothing is asserted on it.
    var address = try std.Io.net.UnixAddress.init(path);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const peer = try address.connect(io);
    defer peer.close(io);
    const stream = try listener.accept(io);
    var closed = false;
    defer if (!closed) stream.close(io);

    const Attempt = struct {
        err: ?anyerror = null,
        started: std.Io.Event = .unset,

        fn run(s: std.Io.net.Stream, attempt: *@This()) void {
            var buffer: [64]u8 = undefined;
            var data = [_][]u8{buffer[0..]};
            attempt.started.set(testing.io);
            _ = s.readWithControl(testing.io, &data, &.{}) catch |err| {
                attempt.err = err;
                return;
            };
        }
    };
    var attempt: Attempt = .{};
    var task = try io.concurrent(Attempt.run, .{ stream, &attempt });
    // The task borrows `attempt` and the stream: a test that fails before the
    // cancel below leaves nothing running against them.
    errdefer task.cancel(io);
    attempt.started.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } }) catch return error.ReaderNeverStarted;
    // Kept sleep: no hook announces once the task enters the blocking `readWithControl` syscall.
    try io.sleep(.fromMilliseconds(100), .awake);
    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    task.cancel(io);
    try testing.expect(std.Io.Clock.awake.now(io).toMilliseconds() - started < 2_000);
    try testing.expect(attempt.err != null and attempt.err.? == error.Canceled);
    // The descriptor is still open: the peer's bytes still arrive.
    try testing.expect(std.c.write(peer.socket.handle, "hi".ptr, 2) == 2);
    var buffer: [8]u8 = undefined;
    var data = [_][]u8{buffer[0..]};
    const result = try stream.readWithControl(io, &data, &.{});
    try testing.expectEqualStrings("hi", buffer[0..result.data_len]);
    closed = true;
    stream.close(io);
}

test "an owner takes 300 connections in turn and still serves a new one" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const reap_timeout_ms: i64 = 5_000;
    const ListeningSignal = struct {
        var mutex: std.Io.Mutex = .init;
        var cond: std.Io.Condition = .init;
        var ready: bool = false;

        fn onListening(io: std.Io) void {
            mutex.lockUncancelable(io);
            ready = true;
            cond.broadcast(io);
            mutex.unlock(io);
        }
    };
    const ReapSignal = struct {
        var mutex: std.Io.Mutex = .init;
        var cond: std.Io.Condition = .init;
        var reaped_total: usize = 0;

        fn onReaped(io: std.Io, reaped: usize) void {
            mutex.lockUncancelable(io);
            reaped_total += reaped;
            cond.broadcast(io);
            mutex.unlock(io);
        }
    };
    ListeningSignal.mutex.lockUncancelable(testing.io);
    ListeningSignal.ready = false;
    ListeningSignal.mutex.unlock(testing.io);
    ReapSignal.mutex.lockUncancelable(testing.io);
    ReapSignal.reaped_total = 0;
    ReapSignal.mutex.unlock(testing.io);
    // Register hook cleanup before spawn so a spawn failure still clears the
    // globals, while keeping the thread-join defer after spawn so LIFO joins
    // before clearing hooks on every post-spawn exit.
    owner_test_controls.on_listening_hook = ListeningSignal.onListening;
    owner_test_controls.on_connections_reaped = ReapSignal.onReaped;
    owner_test_controls.poll_ms_override = 1;
    defer {
        owner_test_controls.on_listening_hook = null;
        owner_test_controls.on_connections_reaped = null;
        owner_test_controls.poll_ms_override = null;
    }

    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveThread, .{ testing.io, alloc, home, &stop });
    var joined = false;
    defer if (!joined) {
        stop.store(true, .release);
        thread.join();
    };
    const path = try socketPathForTest(alloc, home);
    defer alloc.free(path);
    const listen_deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + reap_timeout_ms;
    ListeningSignal.mutex.lockUncancelable(testing.io);
    while (!ListeningSignal.ready) {
        const now_ms = std.Io.Clock.awake.now(testing.io).toMilliseconds();
        if (now_ms >= listen_deadline) {
            ListeningSignal.mutex.unlock(testing.io);
            return error.SocketNeverAppeared;
        }
        ListeningSignal.cond.waitTimeout(testing.io, &ListeningSignal.mutex, .{ .duration = .{
            .raw = .fromMilliseconds(listen_deadline - now_ms),
            .clock = .awake,
        } }) catch |err| switch (err) {
            error.Timeout => {
                ListeningSignal.mutex.unlock(testing.io);
                return error.SocketNeverAppeared;
            },
            error.Canceled => {
                ListeningSignal.mutex.unlock(testing.io);
                return err;
            },
        };
    }
    ListeningSignal.mutex.unlock(testing.io);

    ReapSignal.mutex.lockUncancelable(testing.io);
    const reaped_before_loop = ReapSignal.reaped_total;
    ReapSignal.mutex.unlock(testing.io);
    try testing.expectEqual(@as(usize, 0), reaped_before_loop);

    // More connections than the table holds: each one's state is freed and
    // its id used again once both its tasks ended and the leave was applied.
    for (0..300) |i| {
        var client = try TestClient.connect(path);
        defer client.close();
        try registerFor(&client, fixture.server);
        try client.send(.bye);
        // Wait until the owner loop has ended both tasks, applied the leave, and freed the slot.
        const expected = i + 1;
        const reap_deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + reap_timeout_ms;
        ReapSignal.mutex.lockUncancelable(testing.io);
        defer ReapSignal.mutex.unlock(testing.io);
        while (ReapSignal.reaped_total < expected) {
            const now_ms = std.Io.Clock.awake.now(testing.io).toMilliseconds();
            if (now_ms >= reap_deadline) return error.ConnectionNeverReaped;
            ReapSignal.cond.waitTimeout(testing.io, &ReapSignal.mutex, .{ .duration = .{
                .raw = .fromMilliseconds(reap_deadline - now_ms),
                .clock = .awake,
            } }) catch |err| switch (err) {
                error.Timeout => return error.ConnectionNeverReaped,
                error.Canceled => return err,
            };
        }
    }

    ReapSignal.mutex.lockUncancelable(testing.io);
    const reaped_after_loop = ReapSignal.reaped_total;
    ReapSignal.mutex.unlock(testing.io);
    try testing.expectEqual(@as(usize, 300), reaped_after_loop);

    var client = try TestClient.connect(path);
    defer client.close();
    try registerFor(&client, fixture.server);
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    try client.send(.{ .call = .{ .key = test_key, .id = 1, .tool = "echo", .arguments = "{\"text\":\"pid\"}" } });
    const called = try client.called(a, 1, 10_000);
    try testing.expectEqual(engine.Outcome.result, called.called.outcome);

    client.close();
    stop.store(true, .release);
    thread.join();
    joined = true;
}

test "reapConnections with nothing to reap does not invoke on_connections_reaped" {
    const alloc = testing.allocator;
    const Counter = struct {
        var calls: usize = 0;

        fn onReaped(_: std.Io, _: usize) void {
            calls += 1;
        }
    };
    Counter.calls = 0;
    owner_test_controls.on_connections_reaped = Counter.onReaped;
    defer owner_test_controls.on_connections_reaped = null;

    var stop = std.atomic.Value(bool).init(false);
    var owner: Owner = .{ .io = testing.io, .gpa = alloc, .wiping = .init(alloc), .stop = &stop, .client_version = test_client_version };
    defer owner.deinit();
    owner.reapConnections();
    try testing.expectEqual(@as(usize, 0), Counter.calls);
}

test "the event list's cap drops the frame and still takes the connection's leave" {
    const alloc = testing.allocator;
    var stop = std.atomic.Value(bool).init(false);
    var owner: Owner = .{ .io = testing.io, .gpa = alloc, .wiping = .init(alloc), .stop = &stop, .client_version = test_client_version };
    defer owner.deinit();
    const pair = try testSocketPair("cap");
    defer pair.peer.close(testing.io);
    const conn = try alloc.create(Connection);
    conn.* = .{ .owner = &owner, .id = @fromBackingInt(1), .stream = pair.server };
    owner.connections[0] = conn;

    for (0..max_pending_events) |_| owner.push(.{ .core = .{ .hello = conn.id } });
    try testing.expectEqual(max_pending_events, owner.events.items.len);
    try testing.expect(!conn.gone);
    // One more from this client: the frame is dropped and the connection that
    // overran the cap goes, so its session runs every server itself.
    owner.push(.{ .core = .{ .hello = conn.id } });
    try testing.expect(conn.gone and conn.closed);
    // Its leave is the one event the cap never drops: without it the id would
    // never be freed and the connection never reaped.
    try testing.expectEqual(max_pending_events + 1, owner.events.items.len);
    try testing.expectEqual(conn.id, switch (owner.events.items[max_pending_events]) {
        .core => |e| switch (e) {
            .gone => |id| id,
            else => return error.NotALeave,
        },
        else => return error.NotALeave,
    });
    owner.push(.{ .core = .{ .gone = conn.id } });
    try testing.expectEqual(max_pending_events + 1, owner.events.items.len);

    // The loop stepped the leave and both tasks are gone: the reaper frees it
    // and lets its id be used again.
    owner.markLeft(conn.id);
    conn.running.store(0, .release);
    owner.reapConnections();
    try testing.expect(owner.connections[0] == null);
}

test "only an event of a client the route table knows waits for a stopping server" {
    var state: core.State = undefined;
    state.init();
    var output: core.Output = undefined;
    const client: core.ClientId = @fromBackingInt(1);
    const call: ShellEvent = .{ .core = .{ .hello = client } };
    // Before its hello, and after its leave, its id could be another connection's.
    try testing.expect(!clientStillKnown(&state, call));
    output.reset();
    core.step(&state, .{ .hello = client }, &output);
    try testing.expect(clientStillKnown(&state, call));
    output.reset();
    core.step(&state, .{ .gone = client }, &output);
    try testing.expect(!clientStillKnown(&state, call));
    output.reset();
    core.step(&state, .{ .hello = client }, &output);
    output.reset();
    core.step(&state, .{ .bye = client }, &output);
    try testing.expect(!clientStillKnown(&state, call));
}

test "an event with no room to wait takes its client's connection and the client's other waiting events" {
    const alloc = testing.allocator;
    var stop = std.atomic.Value(bool).init(false);
    var owner: Owner = .{ .io = testing.io, .gpa = alloc, .wiping = .init(alloc), .stop = &stop, .client_version = test_client_version };
    defer owner.deinit();
    const pair_a = try testSocketPair("held-a");
    defer pair_a.peer.close(testing.io);
    const pair_b = try testSocketPair("held-b");
    defer pair_b.peer.close(testing.io);
    const a = try alloc.create(Connection);
    a.* = .{ .owner = &owner, .id = @fromBackingInt(1), .stream = pair_a.server };
    owner.connections[0] = a;
    const b = try alloc.create(Connection);
    b.* = .{ .owner = &owner, .id = @fromBackingInt(2), .stream = pair_b.server };
    owner.connections[1] = b;

    var held: std.ArrayList(ShellEvent) = .empty;
    defer {
        for (held.items) |*event| event.deinit(alloc);
        held.deinit(alloc);
    }
    // A waits behind a stopping server, such as for a call it then cancels; B fills the rest of the room.
    try held.append(alloc, .{ .core = .{ .hello = a.id } });
    while (held.items.len < max_pending_events) try held.append(alloc, .{ .core = .{ .hello = b.id } });

    // A's next event, such as that cancel, has no room. Dropping it alone would leave A's earlier event to step
    // later, and A's session waiting for an answer that never comes: A's connection goes instead, so its session
    // ends its calls, and A's other waiting events go with it.
    holdEvent(&owner, &held, .{ .core = .{ .hello = a.id } });
    try testing.expect(a.gone and a.closed);
    try testing.expect(!holdsClient(held.items, a.id));
    try testing.expectEqual(max_pending_events - 1, held.items.len);
    try testing.expect(!b.gone);

    for ([_]*Connection{ a, b }) |conn| {
        owner.disconnect(conn);
        owner.markLeft(conn.id);
        conn.running.store(0, .release);
    }
    owner.reapConnections();
    try testing.expect(owner.connections[0] == null and owner.connections[1] == null);
}

test "a connection whose reader cannot start is reaped, not freed under the table" {
    const alloc = testing.allocator;
    var stop = std.atomic.Value(bool).init(false);
    var owner: Owner = .{ .io = testing.io, .gpa = alloc, .wiping = .init(alloc), .stop = &stop, .client_version = test_client_version };
    owner.fail_task_start = .reader;
    defer owner.deinit();
    const pair = try testSocketPair("no-reader");
    defer pair.peer.close(testing.io);

    try owner.addConnection(pair.server);
    // It is still in the table, alive, with no task running and its leave
    // waiting: the reaper owns it from here.
    const conn = owner.connections[0] orelse return error.ConnectionGone;
    try testing.expect(conn.gone and conn.closed);
    try testing.expectEqual(@as(u8, 0), conn.running.load(.acquire));
    owner.markLeft(conn.id);
    owner.reapConnections();
    try testing.expect(owner.connections[0] == null);
}

test "a connection whose writer cannot start ends its reader and is reaped" {
    const alloc = testing.allocator;
    var stop = std.atomic.Value(bool).init(false);
    var owner: Owner = .{ .io = testing.io, .gpa = alloc, .wiping = .init(alloc), .stop = &stop, .client_version = test_client_version };
    owner.fail_task_start = .writer;
    defer owner.deinit();
    const pair = try testSocketPair("no-writer");
    defer pair.peer.close(testing.io);

    try owner.addConnection(pair.server);
    const conn = owner.connections[0] orelse return error.ConnectionGone;
    try testing.expect(conn.gone and conn.closed);
    // The writer failure cancelled the group itself, and marked that cancel,
    // so the leave below never cancels it a second time.
    try testing.expect(conn.cancelled);
    // The reader task ended by the group's cancel: no task runs, and the
    // reader never read from the stream after it was freed.
    try testing.expectEqual(@as(u8, 0), conn.running.load(.acquire));
    owner.markLeft(conn.id);
    owner.reapConnections();
    try testing.expect(owner.connections[0] == null);
}

test "a client the owner disconnects is ended, reaped, and its id used again" {
    const alloc = testing.allocator;
    var stop = std.atomic.Value(bool).init(false);
    var owner: Owner = .{ .io = testing.io, .gpa = alloc, .wiping = .init(alloc), .stop = &stop, .client_version = test_client_version };
    defer owner.deinit();
    const first = try testSocketPair("owner-drop-1");
    defer first.peer.close(testing.io);
    try owner.addConnection(first.server);
    const conn = owner.connections[0] orelse return error.ConnectionGone;

    // The owner's own limit, not the session's: a client that overruns the
    // event list is dropped by the owner itself.
    for (0..max_pending_events) |_| owner.push(.{ .core = .{ .hello = conn.id } });
    owner.push(.{ .core = .{ .hello = conn.id } });
    try testing.expect(conn.gone and conn.closed);

    // The loop steps the leave and ends both tasks, so the reader stops even
    // though it is blocked in the socket.
    owner.markLeft(conn.id);
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 5_000;
    while (conn.running.load(.acquire) != 0) {
        if (std.Io.Clock.awake.now(testing.io).toMilliseconds() > deadline) return error.TasksNeverEnded;
        // Polls for the cancel to end the reader in its socket read.
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    owner.reapConnections();
    try testing.expect(owner.connections[0] == null);
    // The session's end sees the close, so it learns the connection is gone:
    // it reads what the owner sent first (the welcome), then end of file.
    var buffer: [64]u8 = undefined;
    const eof_deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 5_000;
    while (true) {
        var data = [_][]u8{buffer[0..]};
        const read = try first.peer.readWithControl(testing.io, &data, &.{});
        if (read.data_len == 0) break;
        if (std.Io.Clock.awake.now(testing.io).toMilliseconds() > eof_deadline) return error.NoEof;
    }

    // Its id is free again: the next client gets the one the first had.
    const second = try testSocketPair("owner-drop-2");
    defer second.peer.close(testing.io);
    try owner.addConnection(second.server);
    const next = owner.connections[0] orelse return error.ConnectionGone;
    try testing.expectEqual(@as(usize, 1), @backingInt(next.id));
    owner.markLeft(next.id);
    owner.reapConnections();
    try testing.expect(owner.connections[0] == null);
}

test "a registration the route table refuses stores no config, so the map stays at the key limit" {
    const alloc = testing.allocator;
    var stop = std.atomic.Value(bool).init(false);
    var owner: Owner = .{ .io = testing.io, .gpa = alloc, .wiping = .init(alloc), .stop = &stop, .client_version = test_client_version };
    defer owner.deinit();
    const id: core.ClientId = @fromBackingInt(1);
    var state: core.State = .{};
    var hello: core.Output = .{};
    core.step(&state, .{ .hello = id }, &hello);
    // Two keys past the limit: the route table refuses those, and a refused
    // registration must store nothing, or one client could grow `configs`
    // without a cap.
    for (0..core.max_keys_per_client + 2) |n| {
        var key: core.Key = undefined;
        @memcpy(&key, &test_key);
        std.mem.writeInt(u32, key[28..32], @intCast(n), .big);
        var event: ShellEvent = .{ .register = .{
            .registered = .{ .client = id, .key = key, .ask_form = true, .ask_url = true },
            .config = try ownConfig(alloc, .{ .argv = &.{"server"} }),
        } };
        var output: core.Output = .{};
        core.step(&state, event.event(), &output);
        if (event.acceptedConfig(output.effects())) |config| storeConfig(&owner, key, config.take());
        event.deinit(alloc);
    }
    try testing.expectEqual(@as(usize, core.max_keys_per_client), owner.configs.count());
}

test "an event still queued when the owner stops is freed with its strings" {
    const alloc = testing.allocator;
    var stop = std.atomic.Value(bool).init(false);
    var owner: Owner = .{ .io = testing.io, .gpa = alloc, .wiping = .init(alloc), .stop = &stop, .client_version = test_client_version };
    const tool = try alloc.dupe(u8, "echo");
    const arguments = try alloc.dupe(u8, "{}");
    owner.push(.{ .call = .{ .client = @fromBackingInt(1), .id = 1, .key = test_key, .tool = tool, .arguments = arguments } });
    // A stop can land with events the loop never takes: their strings are this
    // allocator's, so one left behind fails this test as a leak.
    owner.deinit();
}

test "a question's kind comes from its JSON mode, not from its text" {
    var form: mcp.elicitation.Form = undefined;
    const schema = "\"requestedSchema\":{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\"}}}";
    // Both spellings of the same JSON are URL questions: RFC 8259 makes the
    // spacing insignificant.
    try testing.expectEqual(core.QuestionKind.url, questionKind("{\"mode\":\"url\",\"message\":\"m\",\"url\":\"https://x.example/\"}", &form).?);
    try testing.expectEqual(core.QuestionKind.url, questionKind("{\"mode\": \"url\", \"message\": \"m\", \"url\": \"https://x.example/\"}", &form).?);
    // A form whose message names a URL question is still a form.
    try testing.expectEqual(core.QuestionKind.form, questionKind("{\"mode\":\"form\",\"message\":\"Type \\\"mode\\\":\\\"url\\\" to continue\"," ++ schema ++ "}", &form).?);
    try testing.expectEqual(core.QuestionKind.form, questionKind("{\"message\":\"m\"," ++ schema ++ "}", &form).?);
    // Params fx cannot read have no kind: the owner declines that question.
    try testing.expectEqual(@as(?core.QuestionKind, null), questionKind("not json", &form));
    try testing.expectEqual(@as(?core.QuestionKind, null), questionKind("{\"mode\":\"popup\",\"message\":\"m\"}", &form));
}

/// A test key from its number: the wire carries keys as 32 hex digits, so a
/// key filled with raw bytes would not decode.
fn testKey(n: usize) core.Key {
    var key = test_key;
    const digits = "0123456789abcdef";
    for (0..8) |i| key[24 + i] = digits[(n >> @intCast((7 - i) * 4)) & 0xf];
    return key;
}

/// Polls the owner loop's atomic `held_configs` counter until it equals `want`.
/// Kept sleep: `owner_test_controls.held_configs` has no wake event.
fn waitForHeld(held: *const std.atomic.Value(usize), want: usize, err: anyerror) !void {
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 10_000;
    while (held.load(.acquire) != want) {
        if (std.Io.Clock.awake.now(testing.io).toMilliseconds() > deadline) return err;
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
}

/// Waits until the fake server process records at least `want` "slow" calls.
/// Kept sleep: the fake server is a separate `sh` process that appends to a file.
fn waitForSlowCalls(fixture: *const fake_server.Fixture, want: usize) !void {
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 10_000;
    while (fixture.slowCalls() < want) {
        if (std.Io.Clock.awake.now(testing.io).toMilliseconds() > deadline) return error.CallNeverReachedServer;
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
}

test "every key a session leaves is free for the next one, past the slot limit" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var stop = std.atomic.Value(bool).init(false);
    // The owner loop reports how many engine configs it holds, so the test can
    // see each key's entry leave when the session leaves that key.
    var held = std.atomic.Value(usize).init(std.math.maxInt(usize));
    owner_test_controls.held_configs = &held;
    defer owner_test_controls.held_configs = null;
    const thread = try std.Thread.spawn(.{}, serveThread, .{ testing.io, alloc, home, &stop });
    defer {
        stop.store(true, .release);
        thread.join();
    }
    const path = try socketPathForTest(alloc, home);
    defer alloc.free(path);
    try waitForSocket(path);

    var client = try TestClient.connect(path);
    defer client.close();
    try client.send(.{ .hello = .{ .pid = 1 } });
    // Past every slot the owner has (300 > 256): each is registered and then left,
    // so none is still held when the next arrives.
    const count = core.max_keys + 44;
    for (0..count - 1) |n| {
        const key = testKey(n);
        const argv = [_][]const u8{"true"};
        try client.send(.{ .register = .{ .key = key, .config = .{ .argv = &argv }, .ask_form = true, .ask_url = true } });
        try client.send(.{ .unregister = .{ .key = key } });
    }
    // Every key this session left took its engine config with it, so the
    // owner's list holds nothing for them.
    try waitForHeld(&held, 0, error.ConfigsNeverLeft);
    // The last key registers: asking for its server reaches the engine, which
    // starts it, so a phase frame about that key arrives. A refused
    // registration would answer `refused` for it instead.
    const last = testKey(count - 1);
    const argv = [_][]const u8{"true"};
    try client.send(.{ .register = .{ .key = last, .config = .{ .argv = &argv }, .ask_form = true, .ask_url = true } });
    try client.send(.{ .need = .{ .key = last } });
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var seen = false;
    for (0..200) |_| {
        const message = client.receive(a, 100) catch continue;
        const said = switch (message) {
            .owner => |owner_message| owner_message,
            .client => continue,
        };
        const key = switch (said) {
            .phase => |m| m.key,
            .status => |m| m.key,
            .refused => |m| m.key orelse continue,
            else => continue,
        };
        if (!std.mem.eql(u8, &key, &last)) continue;
        // A phase or a status for the key means the route table took it and
        // the engine has its server; a refused registration says so instead.
        try testing.expect(said != .refused);
        seen = true;
        break;
    }
    try testing.expect(seen);
    // The list holds the one key in use, and nothing of the earlier ones.
    try waitForHeld(&held, 1, error.NewConfigNotHeld);
}

test "a key's config goes when its last client leaves, and its engine slot stays" {
    const alloc = testing.allocator;
    var stop = std.atomic.Value(bool).init(false);
    var owner: Owner = .{ .io = testing.io, .gpa = alloc, .wiping = .init(alloc), .stop = &stop, .client_version = test_client_version };
    defer owner.deinit();
    storeConfig(&owner, test_key, try ownConfig(alloc, .{ .argv = &.{"server"} }));
    try testing.expectEqual(@as(usize, 1), owner.configs.count());
    forgetConfig(&owner, test_key);
    try testing.expectEqual(@as(usize, 0), owner.configs.count());
    // A key the owner never held is nothing to drop.
    forgetConfig(&owner, test_key);
    try testing.expectEqual(@as(usize, 0), owner.configs.count());
}

/// A registered config whose env value and client secret are credentials,
/// each with a quote, so a decode of them on the wire makes a copy of its own.
const secret_config: wire.ServerConfig = .{
    .argv = &.{"server"},
    .env = &.{.{ .name = "API_KEY", .value = "SECRET_MARK-env\"q" }},
    .auth = .{ .client_id = "c1", .client_secret = "SECRET_MARK-secret\"q" },
};

test "a key's config and its engine entry give back wiped every block that held its environment or client secret" {
    // Safe build modes overwrite every block `free` gives back, so this test
    // tells a wipe from that overwrite only in ReleaseFast and ReleaseSmall builds.
    var scan: mcp.http.ReleaseScan = .{ .needle = "SECRET_MARK" };
    {
        const alloc = scan.allocator();
        var stop = std.atomic.Value(bool).init(false);
        var owner: Owner = .{ .io = testing.io, .gpa = alloc, .wiping = .init(alloc), .stop = &stop, .client_version = test_client_version };
        defer owner.deinit();
        storeConfig(&owner, test_key, try ownConfig(alloc, secret_config));
        var entry = try engineEntry(&owner, test_key, owner.configs.getPtr(&test_key).?);
        try testing.expectEqualStrings("SECRET_MARK-env\"q", entry.config.transport.stdio.environ_map.?.get("API_KEY").?);
        entry.deinit();
        forgetConfig(&owner, test_key);
    }
    try scan.expectWiped();
}

test "an owner gives back wiped every block that held a registration's environment or client secret" {
    // Safe build modes overwrite every block `free` gives back, so this test
    // tells a wipe from that overwrite only in ReleaseFast and ReleaseSmall builds.
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    var scan: mcp.http.ReleaseScan = .{ .needle = "SECRET_MARK" };
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveThread, .{ testing.io, scan.allocator(), home, &stop });
    var joined = false;
    defer if (!joined) {
        stop.store(true, .release);
        thread.join();
    };
    const path = try socketPathForTest(alloc, home);
    defer alloc.free(path);
    try waitForSocket(path);

    var client = try TestClient.connect(path);
    defer client.close();
    try client.send(.{ .hello = .{ .pid = 1 } });
    try client.send(.{ .register = .{ .key = test_key, .config = secret_config, .ask_form = true, .ask_url = true } });
    // The owner answers a peek after it took the registration before it.
    try client.send(.{ .peek = .{ .id = 7, .keys = &.{test_key} } });
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const held = for (0..100) |_| {
        const message = client.receive(arena.allocator(), 100) catch continue;
        switch (message) {
            .owner => |said| switch (said) {
                .peeked => |p| if (p.id == 7) break p.held,
                else => {},
            },
            .client => {},
        }
    } else return error.NoPeekAnswer;
    try testing.expect(held);

    client.close();
    stop.store(true, .release);
    thread.join();
    joined = true;
    try scan.expectWiped();
}

test "two clients registered for one key share one server process" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveThread, .{ testing.io, alloc, home, &stop });
    var joined = false;
    defer if (!joined) {
        stop.store(true, .release);
        thread.join();
    };
    const path = try socketPathForTest(alloc, home);
    defer alloc.free(path);
    try waitForSocket(path);

    var first = try TestClient.connect(path);
    defer first.close();
    var second = try TestClient.connect(path);
    defer second.close();
    try registerFor(&first, fixture.server);
    try registerFor(&second, fixture.server);
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    // Let both registrations arrive before the calls, so they share the slot.
    // A registration has no answer to wait for, so a fixed window is the only
    // way to know the owner has both.
    testing.io.sleep(.fromMilliseconds(100), .awake) catch {};
    try first.send(.{ .call = .{ .key = test_key, .id = first.next, .tool = "echo", .arguments = "{\"text\":\"pid\"}" } });
    const one = try first.called(a, first.next, 10_000);
    try second.send(.{ .call = .{ .key = test_key, .id = 1, .tool = "echo", .arguments = "{\"text\":\"pid\"}" } });
    const two = try second.called(a, 1, 10_000);
    const first_pid = try pidFromAnswer(one.called.answer.?);
    const second_pid = try pidFromAnswer(two.called.answer.?);
    try testing.expectEqual(first_pid, second_pid);

    // Leaving: close both, stop the owner.
    first.close();
    second.close();
    stop.store(true, .release);
    thread.join();
    joined = true;
}

test "a client's 33rd key is refused for that key, and the connection keeps the rest" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveThread, .{ testing.io, alloc, home, &stop });
    defer {
        stop.store(true, .release);
        thread.join();
    }
    const path = try socketPathForTest(alloc, home);
    defer alloc.free(path);
    try waitForSocket(path);

    var client = try TestClient.connect(path);
    defer client.close();
    try client.send(.{ .hello = .{ .pid = 1 } });

    // Each key is its own launch config, so the owner gives each its own slot.
    const hex = "0123456789abcdef";
    var keys: [core.max_keys_per_client]core.Key = undefined;
    var buffer: [40]u8 = undefined;
    for (&keys, 0..) |*key, i| {
        key.* = "00000000000000000000000000000000".*;
        key.*[30] = hex[i / 16];
        key.*[31] = hex[i % 16];
        // The first key's server exists, so its need is answered at once; the
        // others never start, because a registration alone starts nothing.
        const server = if (i == 0) fixture.server else try std.mem.print(&buffer, "/nonexistent/server-{d}", .{i});
        try client.send(.{ .register = .{
            .key = key.*,
            .config = .{ .argv = &.{server}, .timeouts = .{ .start_ms = 15_000 } },
            .ask_form = false,
            .ask_url = false,
        } });
    }
    // One more than a client may hold: the owner refuses that key and says
    // which, instead of dropping the connection.
    const extra: core.Key = "ffffffffffffffffffffffffffffffff".*;
    try client.send(.{ .register = .{
        .key = extra,
        .config = .{ .argv = &.{"/nonexistent/server-extra"}, .timeouts = .{ .start_ms = 15_000 } },
        .ask_form = false,
        .ask_url = false,
    } });

    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var refused = false;
    const refusal_deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 15_000;
    refusal: while (std.Io.Clock.awake.now(testing.io).toMilliseconds() < refusal_deadline) {
        const message = client.receive(a, 1_000) catch |err| switch (err) {
            error.Timeout => continue,
            else => return err,
        };
        switch (message) {
            .owner => |owner| switch (owner) {
                .refused => |said| {
                    try testing.expectEqual(wire.Refused.too_many_keys, said.reason);
                    try testing.expectEqual(extra, said.key.?);
                    refused = true;
                    break :refusal;
                },
                else => {},
            },
            .client => return error.UnexpectedMessage,
        }
    }
    try testing.expect(refused);

    // The connection still works: its first key's need reaches the owner, and
    // its answer comes back on the same socket.
    try client.send(.{ .need = .{ .key = keys[0] } });
    var answered = false;
    const served_deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 20_000;
    served: while (std.Io.Clock.awake.now(testing.io).toMilliseconds() < served_deadline) {
        const message = client.receive(a, 1_000) catch |err| switch (err) {
            error.Timeout => continue,
            else => return err,
        };
        switch (message) {
            .owner => |owner| switch (owner) {
                .tools => |page| if (std.mem.eql(u8, &page.key, &keys[0])) {
                    // The owner answered this key on the same connection, so
                    // the refusal cost it nothing.
                    try testing.expect(page.ok);
                    answered = true;
                    break :served;
                },
                else => {},
            },
            .client => return error.UnexpectedMessage,
        }
    }
    try testing.expect(answered);
}

test "a client that leaves during a slow call does not end the other client's call" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveThread, .{ testing.io, alloc, home, &stop });
    var joined = false;
    defer if (!joined) {
        stop.store(true, .release);
        thread.join();
    };
    const path = try socketPathForTest(alloc, home);
    defer alloc.free(path);
    try waitForSocket(path);

    var caller = try TestClient.connect(path);
    defer caller.close();
    var leaving = try TestClient.connect(path);
    var leaving_closed = false;
    defer if (!leaving_closed) leaving.close();
    try registerFor(&caller, fixture.server);
    try registerFor(&leaving, fixture.server);
    // Both registrations must reach the owner before a call goes out; a
    // registration has no answer to wait for.
    testing.io.sleep(.fromMilliseconds(100), .awake) catch {};
    // The fake never answers a call that mentions "slow".
    try caller.send(.{ .call = .{ .key = test_key, .id = 1, .tool = "echo", .arguments = "{\"text\":\"slow\"}" } });
    // Wait until the call reaches the fake server before the other client leaves.
    try waitForSlowCalls(&fixture, 1);
    leaving.close();
    leaving_closed = true;
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    // Nothing ended the caller's call.
    try testing.expectError(error.Timeout, caller.called(arena.allocator(), 1, 400));
    // It ends when its own caller cancels it.
    try caller.send(.{ .cancel = .{ .id = 1 } });
    const ended = try caller.called(arena.allocator(), 1, 5_000);
    try testing.expectEqual(engine.Outcome.cancelled, ended.called.outcome);

    caller.close();
    stop.store(true, .release);
    thread.join();
    joined = true;
}

/// Registers for `test_key` with a server that exits a second after its stdin
/// ends, so the key's old process is still stopping when the client comes back.
fn registerLingering(c: *TestClient, server: []const u8) !void {
    try c.send(.{ .register = .{
        .key = test_key,
        .config = .{ .argv = &.{ server, "linger" }, .timeouts = .{ .start_ms = 15_000 } },
        .ask_form = true,
        .ask_url = true,
    } });
}

/// Starts the key's server for `c` and leaves it, so the server is stopping.
fn startThenLeaveLingering(c: *TestClient, arena: Allocator, server: []const u8) !void {
    try c.send(.{ .hello = .{ .pid = 1 } });
    try registerLingering(c, server);
    try c.send(.{ .call = .{ .key = test_key, .id = 1, .tool = "echo", .arguments = "{\"text\":\"pid\"}" } });
    _ = try c.called(arena, 1, 10_000);
    try c.send(.{ .unregister = .{ .key = test_key } });
}

test "a cancel sent after its call while the key's server still stops ends that call" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveThread, .{ testing.io, alloc, home, &stop });
    defer {
        stop.store(true, .release);
        thread.join();
    }
    const path = try socketPathForTest(alloc, home);
    defer alloc.free(path);
    try waitForSocket(path);

    var client = try TestClient.connect(path);
    defer client.close();
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    try startThenLeaveLingering(&client, arena.allocator(), fixture.server);
    // Back on the key while its old server stops: the registration and the
    // call wait for it, and the cancel comes after them, as the session sent it.
    try registerLingering(&client, fixture.server);
    try client.send(.{ .call = .{ .key = test_key, .id = 2, .tool = "echo", .arguments = "{\"text\":\"slow\"}" } });
    try client.send(.{ .cancel = .{ .id = 2 } });
    // The fake never answers a slow call, so only the cancel can end it.
    const ended = try client.called(arena.allocator(), 2, 10_000);
    try testing.expectEqual(engine.Outcome.cancelled, ended.called.outcome);
}

test "a client that leaves while its requests wait for a stopping server leaves none of them to the next client" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const ReapSignal = struct {
        var mutex: std.Io.Mutex = .init;
        var cond: std.Io.Condition = .init;
        var reaped_total: usize = 0;

        fn onReaped(io: std.Io, reaped: usize) void {
            mutex.lockUncancelable(io);
            reaped_total += reaped;
            cond.broadcast(io);
            mutex.unlock(io);
        }

        /// Waits until `total` connections were reaped, so the next one takes the lowest number again.
        fn awaitTotal(total: usize) !void {
            const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 5_000;
            mutex.lockUncancelable(testing.io);
            defer mutex.unlock(testing.io);
            while (reaped_total < total) {
                const now_ms = std.Io.Clock.awake.now(testing.io).toMilliseconds();
                if (now_ms >= deadline) return error.ConnectionNeverReaped;
                cond.waitTimeout(testing.io, &mutex, .{ .duration = .{
                    .raw = .fromMilliseconds(deadline - now_ms),
                    .clock = .awake,
                } }) catch {}; // A timeout only loops back to the deadline check.
            }
        }
    };
    ReapSignal.mutex.lockUncancelable(testing.io);
    ReapSignal.reaped_total = 0;
    ReapSignal.mutex.unlock(testing.io);
    owner_test_controls.on_connections_reaped = ReapSignal.onReaped;
    owner_test_controls.poll_ms_override = 1;
    defer {
        owner_test_controls.on_connections_reaped = null;
        owner_test_controls.poll_ms_override = null;
    }
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveThread, .{ testing.io, alloc, home, &stop });
    defer {
        stop.store(true, .release);
        thread.join();
    }
    const path = try socketPathForTest(alloc, home);
    defer alloc.free(path);
    try waitForSocket(path);
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();

    // The probe that found the socket is reaped first, so the first client
    // takes the lowest number.
    try ReapSignal.awaitTotal(1);
    // The first client comes back to the key while its old server stops,
    // asks for a call, and leaves before the server is down.
    var leaving = try TestClient.connect(path);
    try startThenLeaveLingering(&leaving, arena.allocator(), fixture.server);
    try registerLingering(&leaving, fixture.server);
    try leaving.send(.{ .call = .{ .key = test_key, .id = 2, .tool = "echo", .arguments = "{\"text\":\"slow\"}" } });
    leaving.close();
    try ReapSignal.awaitTotal(2);

    // The next client takes the free number and the same key, and its own
    // call is answered. The server reads calls in the order they were issued,
    // so by then any call of the first client's would have reached it.
    var next = try TestClient.connect(path);
    defer next.close();
    try next.send(.{ .hello = .{ .pid = 2 } });
    try registerLingering(&next, fixture.server);
    try next.send(.{ .call = .{ .key = test_key, .id = 1, .tool = "echo", .arguments = "{}" } });
    const answered = try next.called(arena.allocator(), 1, 10_000);
    try testing.expectEqual(engine.Outcome.result, answered.called.outcome);
    try testing.expectEqual(@as(usize, 0), fixture.slowCalls());
}

test "a server stops when its last client leaves, and the owner returns" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveThread, .{ testing.io, alloc, home, &stop });
    const path = try socketPathForTest(alloc, home);
    defer alloc.free(path);
    try waitForSocket(path);

    var client = try TestClient.connect(path);
    try registerFor(&client, fixture.server);
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    try client.send(.{ .call = .{ .key = test_key, .id = 1, .tool = "echo", .arguments = "{\"text\":\"pid\"}" } });
    const called = try client.called(arena.allocator(), 1, 10_000);
    const pid = try pidFromAnswer(called.called.answer.?);

    // The session says goodbye; the owner disconnects the key and stops the server.
    try client.send(.bye);
    client.close();
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 5_000;
    while (try running(pid)) {
        if (std.Io.Clock.awake.now(testing.io).toMilliseconds() > deadline) return error.ServerStillRunning;
        // Polls the server process's exit, bounded by the deadline above.
        testing.io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    const before = std.Io.Clock.awake.now(testing.io).toMilliseconds();
    thread.join();
    try testing.expect(std.Io.Clock.awake.now(testing.io).toMilliseconds() - before <= 2_000);
}

test "a second owner on one fx home returns at once with the lock busy" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveThread, .{ testing.io, alloc, home, &stop });
    var joined = false;
    defer if (!joined) {
        stop.store(true, .release);
        thread.join();
    };
    const path = try socketPathForTest(alloc, home);
    defer alloc.free(path);
    try waitForSocket(path);

    var second = std.atomic.Value(bool).init(false);
    const started = std.Io.Clock.awake.now(testing.io).toMilliseconds();
    try testing.expectError(error.LockBusy, serve(testing.io, alloc, home, &second, test_client_version));
    try testing.expect(std.Io.Clock.awake.now(testing.io).toMilliseconds() - started < 1_000);

    stop.store(true, .release);
    thread.join();
    joined = true;
}

test "stopping the owner with a connected client returns within 2 s, and the client sees the connection end" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveThread, .{ testing.io, alloc, home, &stop });
    const path = try socketPathForTest(alloc, home);
    defer alloc.free(path);
    try waitForSocket(path);
    var client = try TestClient.connect(path);
    // The owner closes its side of this socket below, so close the raw
    // descriptor rather than asking the io to close an already ended stream.
    defer _ = std.c.close(client.stream.socket.handle);
    try client.send(.{ .hello = .{ .pid = 1 } });
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    // The welcome, so the owner has taken this connection.
    _ = try client.receive(arena.allocator(), 5_000);

    const started = std.Io.Clock.awake.now(testing.io).toMilliseconds();
    stop.store(true, .release);
    thread.join();
    try testing.expect(std.Io.Clock.awake.now(testing.io).toMilliseconds() - started <= 2_000);
    // The client's side ended: its next read returns zero.
    var byte: [1]u8 = undefined;
    try testing.expectEqual(0, try std.posix.read(client.stream.socket.handle, &byte));
}

test "a registered client hears connecting and ready before the tool list" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveThread, .{ testing.io, alloc, home, &stop });
    var joined = false;
    defer if (!joined) {
        stop.store(true, .release);
        thread.join();
    };
    const path = try socketPathForTest(alloc, home);
    defer alloc.free(path);
    try waitForSocket(path);

    var client = try TestClient.connect(path);
    defer client.close();
    try registerFor(&client, fixture.server);
    try client.send(.{ .need = .{ .key = test_key } });
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    var saw_connecting = false;
    var saw_ready = false;
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 10_000;
    while (std.Io.Clock.awake.now(testing.io).toMilliseconds() < deadline) {
        const message = client.receive(arena.allocator(), 200) catch |err| switch (err) {
            error.Timeout => continue,
            else => return err,
        };
        switch (message) {
            .owner => |owner| switch (owner) {
                .phase => |phase| {
                    if (phase.phase == .connecting) saw_connecting = true;
                    if (phase.phase == .ready) saw_ready = true;
                },
                .tools => {
                    try testing.expect(saw_connecting);
                    try testing.expect(saw_ready);
                    client.close();
                    stop.store(true, .release);
                    thread.join();
                    joined = true;
                    return;
                },
                else => {},
            },
            .client => {},
        }
    }
    return error.NoToolsFrame;
}

/// A 2025 server in sh that refuses its first tool list and answers the next
/// one only once the file `<script>.go` exists.
const refuse_then_gate_script =
    \\#!/bin/sh
    \\lists=0
    \\while IFS= read -r line; do
    \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
    \\  case "$line" in
    \\    *'"method":"server/discover"'*) printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32601,"message":"Method not found"}}\n' "$id" ;;
    \\    *'"method":"initialize"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{}},"serverInfo":{"name":"refuser","version":"1"}}}\n' "$id" ;;
    \\    *'"method":"tools/list"'*)
    \\      lists=$((lists + 1))
    \\      if [ "$lists" = 1 ]; then
    \\        printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32601,"message":"no list yet"}}\n' "$id"
    \\      else
    \\        while [ ! -e "$0.go" ]; do sleep 0.02; done
    \\        printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"echo","description":"Echoes","inputSchema":{"type":"object"}}]}}\n' "$id"
    \\      fi ;;
    \\  esac
    \\done
    \\
;

test "a need that lists a ready server's tools again tells its clients the list is pending, and its end clears it" {
    // A server whose first list was refused stays ready while a later need
    // lists again, so no engine event says so: the owner sends the status
    // itself, or a session shows no loading marker for that list.
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "server", .data = refuse_then_gate_script, .flags = .{ .permissions = .executable_file } });
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const server = try std.Io.Dir.path.join(alloc, &.{ dir, "server" });
    defer alloc.free(server);

    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveThread, .{ testing.io, alloc, home, &stop });
    var joined = false;
    defer if (!joined) {
        stop.store(true, .release);
        thread.join();
    };
    const path = try socketPathForTest(alloc, home);
    defer alloc.free(path);
    try waitForSocket(path);
    var client = try TestClient.connect(path);
    defer client.close();
    try registerFor(&client, server);
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();

    // The first list is refused.
    try client.send(.{ .need = .{ .key = test_key } });
    const refused = try nextOwnerFrame(&client, arena.allocator(), .tools);
    try testing.expect(!refused.tools.ok);

    // A second need lists again: a status says the list is on its way.
    try client.send(.{ .need = .{ .key = test_key } });
    while (true) {
        switch (try nextOwnerFrame(&client, arena.allocator(), null)) {
            .status => |status| if (status.tools_pending) break,
            .tools => return error.ListEndedBeforePendingStatus,
            else => {},
        }
    }

    // The list comes: a status that says nothing waits arrives before it.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "server.go", .data = "" });
    var cleared = false;
    while (true) {
        switch (try nextOwnerFrame(&client, arena.allocator(), null)) {
            .status => |status| cleared = !status.tools_pending,
            .tools => |tools| {
                try testing.expect(tools.ok);
                try testing.expect(cleared);
                break;
            },
            else => {},
        }
    }
    client.close();
    stop.store(true, .release);
    thread.join();
    joined = true;
}

/// The next frame the owner sends, of `kind` when one is given, within 10 s.
fn nextOwnerFrame(client: *TestClient, a: Allocator, kind: ?std.meta.Tag(wire.OwnerMessage)) !wire.OwnerMessage {
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 10_000;
    while (std.Io.Clock.awake.now(testing.io).toMilliseconds() < deadline) {
        const message = client.receive(a, 200) catch |err| switch (err) {
            error.Timeout => continue,
            else => return err,
        };
        const owner = switch (message) {
            .owner => |owner| owner,
            .client => continue,
        };
        if (kind == null or std.meta.activeTag(owner) == kind.?) return owner;
    }
    return error.NoOwnerFrame;
}

test "the owner's list holds the first tool that passes both checks, and its count has the tool the reading refused" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    // The server lists a tool named `echo` that the host's reading refuses, then a good `echo`.
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "server", .data = fake_server.meaningless_first_script, .flags = .{ .permissions = .executable_file } });
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveThread, .{ testing.io, alloc, home, &stop });
    defer {
        stop.store(true, .release);
        thread.join();
    }
    const path = try socketPathForTest(alloc, home);
    defer alloc.free(path);
    try waitForSocket(path);

    var client = try TestClient.connect(path);
    defer client.close();
    try registerFor(&client, fixture.server);
    try client.send(.{ .need = .{ .key = test_key } });
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 10_000;
    while (std.Io.Clock.awake.now(testing.io).toMilliseconds() < deadline) {
        const message = client.receive(arena.allocator(), 200) catch |err| switch (err) {
            error.Timeout => continue,
            else => return err,
        };
        switch (message) {
            .owner => |owner| switch (owner) {
                .tools => |page| {
                    // The frame has the one tool the session lists, and the other is counted by its own reason, so a
                    // session of an older build that reads this frame lists and counts the same.
                    try testing.expect(page.ok);
                    try testing.expect(std.mem.find(u8, page.tools, "Echoes") != null);
                    try testing.expect(std.mem.find(u8, page.tools, "meaningless") == null);
                    try testing.expectEqual(@as(u32, 1), page.dropped.total());
                    try testing.expectEqual(@as(u32, 1), page.dropped.counts[@backingInt(mcp.tools.Drop.unusable)]);
                    return;
                },
                else => {},
            },
            .client => {},
        }
    }
    return error.NoToolsFrame;
}

test "a call's end that cannot be built is replaced by one that ends the call" {
    // The answer did not fit a frame, so the session gets a small end instead
    // of waiting out the call's deadline.
    const end = frameThatEndsTheCall(.{ .called = .{ .id = 9, .outcome = .result, .maybe_ran = false, .timed_out = false, .answer = "{}" } }).?;
    try testing.expectEqual(@as(u32, 9), end.called.id);
    try testing.expectEqual(engine.Outcome.malformed, end.called.outcome);
    try testing.expect(end.called.maybe_ran);
    try testing.expect(end.called.answer == null);
    const frame = try wire.encode(testing.allocator, end);
    defer testing.allocator.free(frame);
    try testing.expect(frame.len < 1024);
    // A message that names no call has nothing to stand in.
    try testing.expect(frameThatEndsTheCall(.{ .progress = .{ .id = 9, .progress = 0.5 } }) == null);
}

test "a failing server's status reaches a client before the phase frame that ends its wait" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveThread, .{ testing.io, alloc, home, &stop });
    var joined = false;
    defer if (!joined) {
        stop.store(true, .release);
        thread.join();
    };
    const path = try socketPathForTest(alloc, home);
    defer alloc.free(path);
    try waitForSocket(path);

    var client = try TestClient.connect(path);
    defer client.close();
    try client.send(.{ .hello = .{ .pid = 1 } });
    try client.send(.{
        .register = .{
            .key = test_key,
            // A server that exits at once: the session waiting on it ends its
            // request on the phase frame, with the failure text it was told.
            .config = .{ .argv = &.{ "sh", "-c", "exit 7" }, .timeouts = .{ .start_ms = 15_000 } },
            .ask_form = false,
            .ask_url = false,
        },
    });
    try client.send(.{ .need = .{ .key = test_key } });
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    var status_seen = false;
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 20_000;
    while (std.Io.Clock.awake.now(testing.io).toMilliseconds() < deadline) {
        const message = client.receive(arena.allocator(), 500) catch |err| switch (err) {
            error.Timeout => continue,
            else => return err,
        };
        switch (message) {
            .owner => |owner| switch (owner) {
                .status => |status| {
                    if (std.mem.eql(u8, &status.key, &test_key) and status.last_error != null and status.exit_code != null) status_seen = true;
                },
                .phase => |phase| {
                    if (phase.phase != .backoff and phase.phase != .failed) continue;
                    try testing.expect(status_seen);
                    client.close();
                    stop.store(true, .release);
                    thread.join();
                    joined = true;
                    return;
                },
                else => {},
            },
            .client => {},
        }
    }
    return error.NoFailedPhaseFrame;
}

test "a spawned owner writes the ready byte when stdout is a FIFO, then points stdout at /dev/null" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    const exe = try @import("../shared/self_exe.zig").pathForPeerReexec(alloc);
    defer alloc.free(exe);

    var argv = [_][]const u8{ exe, mode, home };
    const child = try std.process.spawn(testing.io, .{
        .argv = &argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        .pgid = 0,
    });
    defer {
        if (child.id) |pid| {
            _ = std.c.kill(@intCast(pid), std.posix.SIG.TERM);
            child_wait.reapBlocking(@intCast(pid));
        }
    }
    const out = child.stdout orelse return error.MissingStdoutPipe;
    defer out.close(testing.io);

    // The owner writes 1 ready byte while still serving, then redirects stdout
    // to /dev/null so the pipe sees EOF immediately after that byte.
    var fds = [_]std.posix.pollfd{.{ .fd = out.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    const ready = try std.posix.poll(&fds, 1_500);
    try testing.expect(ready > 0);
    var byte: [1]u8 = undefined;
    try testing.expectEqual(@as(isize, 1), std.c.read(out.handle, &byte, 1));
    var eof_fds = [_]std.posix.pollfd{.{ .fd = out.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    try testing.expect((try std.posix.poll(&eof_fds, 500)) > 0);
    try testing.expectEqual(@as(isize, 0), std.c.read(out.handle, &byte, 1));
}

test "signalReadyOnFd skips a regular file and redirects a FIFO to /dev/null" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const regular = try tmp.dir.createFile(testing.io, "regular.txt", .{ .read = true });
    defer regular.close(testing.io);
    signalReadyOnFd(testing.io, regular.handle);
    const written = try tmp.dir.readFileAlloc(testing.io, "regular.txt", alloc, .limited(64));
    defer alloc.free(written);
    try testing.expectEqual(@as(usize, 0), written.len);

    var fds: [2]std.c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    signalReadyOnFd(testing.io, fds[1]);

    var byte: [1]u8 = undefined;
    try testing.expectEqual(@as(isize, 1), std.c.read(fds[0], &byte, 1));
    try testing.expectEqual(@as(isize, 0), std.c.read(fds[0], &byte, 1));
    const redirected: std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    const stat = try redirected.stat(testing.io);
    try testing.expect(stat.kind != .named_pipe);
}

test "signalReadyOnFd restores SIGPIPE disposition and returns cleanly when the pipe reader already closed" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(tmp_path);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ tmp_path, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "mcp-owner");
    defer debug_trace.resetForTest();

    var before: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.PIPE, null, &before);

    var fds: [2]std.c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    signalReadyOnFd(testing.io, fds[1]);

    var after: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.PIPE, null, &after);
    try testing.expectEqual(before.handler.handler, after.handler.handler);

    const redirected: std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    const stat = try redirected.stat(testing.io);
    try testing.expect(stat.kind != .named_pipe);

    var trace_file = try std.Io.Dir.openFileAbsolute(testing.io, trace_path, .{});
    defer trace_file.close(testing.io);
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 16 * 1024);
    defer alloc.free(trace);
    try testing.expect(std.mem.find(u8, trace, "event=owner_ready_dropped reason=reader gone") != null);
}

test "a server process spawned by the owner starts with the default SIGPIPE disposition" {
    if (comptime @import("builtin").target.os.tag != .linux) return;
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    const sig_path = try std.Io.Dir.path.join(alloc, &.{ home, "sigign.txt" });
    defer alloc.free(sig_path);

    const exe = try @import("../shared/self_exe.zig").pathForPeerReexec(alloc);
    defer alloc.free(exe);
    var argv = [_][]const u8{ exe, mode, home };
    const child = try std.process.spawn(testing.io, .{
        .argv = &argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        .pgid = 0,
    });
    defer {
        if (child.id) |pid| {
            _ = std.c.kill(@intCast(pid), std.posix.SIG.TERM);
            child_wait.reapBlocking(@intCast(pid));
        }
    }
    const out = child.stdout orelse return error.MissingStdoutPipe;
    defer out.close(testing.io);

    var fds = [_]std.posix.pollfd{.{ .fd = out.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    try testing.expect((try std.posix.poll(&fds, 2_000)) > 0);
    var byte: [1]u8 = undefined;
    try testing.expectEqual(@as(isize, 1), std.c.read(out.handle, &byte, 1));

    const path = try socketPathForTest(alloc, home);
    defer alloc.free(path);
    var client = try TestClient.connect(path);
    defer client.close();
    try client.send(.{ .hello = .{ .pid = 1 } });
    try client.send(.{
        .register = .{
            .key = test_key,
            .config = .{
                .argv = &.{ "sh", "-c", "grep '^SigIgn:' /proc/self/status > \"$1\"; exit 7", "sh", sig_path },
                .timeouts = .{ .start_ms = 15_000 },
            },
            .ask_form = false,
            .ask_url = false,
        },
    });
    try client.send(.{ .need = .{ .key = test_key } });

    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 10_000;
    while (std.Io.Clock.awake.now(testing.io).toMilliseconds() < deadline) {
        const message = client.receive(arena.allocator(), 500) catch |err| switch (err) {
            error.Timeout => continue,
            else => return err,
        };
        switch (message) {
            .owner => |owner_msg| switch (owner_msg) {
                .phase => |phase| {
                    if (phase.phase == .backoff or phase.phase == .failed) break;
                },
                else => {},
            },
            .client => {},
        }
    }

    var sig_file = try std.Io.Dir.openFileAbsolute(testing.io, sig_path, .{});
    defer sig_file.close(testing.io);
    const sig_text = try io_mod.readFileToEnd(alloc, &sig_file, 1024);
    defer alloc.free(sig_text);
    const trimmed = std.mem.trim(u8, sig_text, " \t\r\n");
    const colon = std.mem.findScalar(u8, trimmed, ':') orelse return error.MissingSigIgnField;
    const hex = std.mem.trim(u8, trimmed[colon + 1 ..], " \t");
    const mask = try std.fmt.parseInt(u64, hex, 16);
    // SIGPIPE is signal 13 (bit 12 in Linux /proc/<pid>/status SigIgn).
    try testing.expectEqual(@as(u64, 0), mask & (@as(u64, 1) << (13 - 1)));
}

const tools_stale_server_script =
    \\#!/bin/sh
    \\while IFS= read -r line; do
    \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
    \\  case "$line" in
    \\    *'"method":"server/discover"'*) printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32601,"message":"Method not found"}}\n' "$id" ;;
    \\    *'"method":"initialize"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{"listChanged":true}},"serverInfo":{"name":"stale","version":"1"}}}\n' "$id" ;;
    \\    *'"method":"tools/list"'*)
    \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"echo","description":"Echoes","inputSchema":{"type":"object"}}]}}\n' "$id"
    \\      printf '{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}\n' ;;
    \\  esac
    \\done
    \\
;

test "onSignal writes one byte to signal_wake_fd without touching a bell" {
    const pipe = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    defer _ = std.c.close(pipe[0]);
    defer _ = std.c.close(pipe[1]);
    signal_stop.store(false, .seq_cst);
    signal_wake_fd.store(pipe[1], .seq_cst);
    defer {
        signal_wake_fd.store(-1, .seq_cst);
        signal_stop.store(false, .seq_cst);
    }
    std.c._errno().* = 42;
    onSignal(std.posix.SIG.TERM);
    try testing.expectEqual(@as(c_int, 42), std.c._errno().*);
    try testing.expect(signal_stop.load(.seq_cst));
    var byte: [1]u8 = undefined;
    try testing.expectEqual(@as(isize, 1), std.c.read(pipe[0], &byte, 1));
    try testing.expectEqual(ready_byte[0], byte[0]);
}

test "Owner.enqueue coalesces identical queued tools_stale frames per key" {
    const alloc = testing.allocator;
    var stop = std.atomic.Value(bool).init(false);
    var owner: Owner = .{
        .io = testing.io,
        .gpa = alloc,
        .wiping = .init(alloc),
        .stop = &stop,
        .client_version = test_client_version,
    };
    defer owner.deinit();
    var conn: Connection = .{ .owner = &owner, .id = @fromBackingInt(1), .stream = undefined };
    defer {
        for (conn.queue.items) |frame| alloc.free(frame);
        conn.queue.deinit(alloc);
    }
    const key_a: core.Key = "00112233445566778899aabbccddeeff".*;
    const key_b: core.Key = "ffeeddccbbaa99887766554433221100".*;
    for (0..10_000) |_| {
        const frame = try wire.encode(alloc, wire.OwnerMessage{ .tools_stale = .{ .key = key_a } });
        owner.enqueue(&conn, frame, "tools_stale");
    }
    for (0..5) |_| {
        const frame = try wire.encode(alloc, wire.OwnerMessage{ .tools_stale = .{ .key = key_b } });
        owner.enqueue(&conn, frame, "tools_stale");
    }
    try testing.expect(!conn.closed);
    try testing.expectEqual(@as(usize, 2), conn.queue.items.len);
    const sample_a = try wire.encode(alloc, wire.OwnerMessage{ .tools_stale = .{ .key = key_a } });
    defer alloc.free(sample_a);
    const sample_b = try wire.encode(alloc, wire.OwnerMessage{ .tools_stale = .{ .key = key_b } });
    defer alloc.free(sample_b);
    try testing.expectEqual(sample_a.len + sample_b.len, conn.queued_bytes);

    // Ordering (M-01 / IN-01): `[tools_stale(K), tools(K, v1)] + tools_stale(K)`
    // must move `tools_stale(K)` to the tail after `tools(K, v1)`.
    for (conn.queue.items) |frame| alloc.free(frame);
    conn.queue.clearRetainingCapacity();
    conn.queued_bytes = 0;
    const tools_v1_sample = try wire.encode(alloc, wire.OwnerMessage{ .tools = .{ .key = key_a, .ok = true, .fresh = true, .needs_auth = false, .tools = "[{\"name\":\"echo\"}]" } });
    defer alloc.free(tools_v1_sample);
    owner.enqueue(&conn, try wire.encode(alloc, wire.OwnerMessage{ .tools_stale = .{ .key = key_a } }), "tools_stale");
    owner.enqueue(&conn, try alloc.dupe(u8, tools_v1_sample), "tools");
    owner.enqueue(&conn, try wire.encode(alloc, wire.OwnerMessage{ .tools_stale = .{ .key = key_a } }), "tools_stale");
    try testing.expectEqual(@as(usize, 2), conn.queue.items.len);
    try testing.expectEqualStrings(tools_v1_sample, conn.queue.items[0]);
    try testing.expectEqualStrings(sample_a, conn.queue.items[1]);
    try testing.expectEqual(tools_v1_sample.len + sample_a.len, conn.queued_bytes);
}

test "owner wakes immediately without poll_ms_override, sleeps while idle, and exits on grace after disconnect" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    const Listening = struct {
        var ready: std.Io.Event = .unset;
        fn onListening(io: std.Io) void {
            ready.set(io);
        }
    };
    Listening.ready = .unset;
    var iterations: std.atomic.Value(usize) = .init(0);
    owner_test_controls.on_listening_hook = Listening.onListening;
    owner_test_controls.owner_loop_iterations = &iterations;
    defer {
        owner_test_controls.on_listening_hook = null;
        owner_test_controls.owner_loop_iterations = null;
    }
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveThread, .{ testing.io, alloc, home, &stop });
    var joined = false;
    defer if (!joined) {
        stop.store(true, .release);
        thread.join();
    };
    try Listening.ready.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromMilliseconds(5_000), .clock = .awake } });
    const path = try socketPathForTest(alloc, home);
    defer alloc.free(path);

    var client = try TestClient.connect(path);
    defer client.close();
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    // Drain welcome, then send hello + peek with `poll_ms_override` unset:
    // without immediate engine wake this would wait out `idle_wait_ms` (60 s).
    try client.send(.{ .hello = .{ .pid = 1 } });
    try client.send(.{ .peek = .{ .id = 1, .keys = &.{test_key} } });
    const peek_deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 5_000;
    while (true) {
        const left = peek_deadline - std.Io.Clock.awake.now(testing.io).toMilliseconds();
        if (left <= 0) return error.Timeout;
        const msg = try client.receive(arena.allocator(), left);
        if (msg == .owner and msg.owner == .peeked) break;
    }

    // While one client sits idle, `ownerLoop` must not spin on a 20 ms tick.
    const before_idle = iterations.load(.acquire);
    try testing.expectError(error.Timeout, client.receive(arena.allocator(), 400));
    try testing.expect(iterations.load(.acquire) - before_idle <= 2);

    // Closing the last client decrements `open` before waking `ownerLoop`, so
    // the owner exits after `exit_grace_ms` (500 ms), not `idle_wait_ms`.
    const before_exit = std.Io.Clock.awake.now(testing.io).toMilliseconds();
    client.close();
    thread.join();
    joined = true;
    try testing.expect(std.Io.Clock.awake.now(testing.io).toMilliseconds() - before_exit < 3_000);
}

test "owner forwards tools_stale from a shared stdio server to registered clients" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "server", .data = tools_stale_server_script, .flags = .{ .permissions = .executable_file } });
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const server = try std.Io.Dir.path.join(alloc, &.{ dir, "server" });
    defer alloc.free(server);

    const Listening = struct {
        var ready: std.Io.Event = .unset;
        fn onListening(io: std.Io) void {
            ready.set(io);
        }
    };
    Listening.ready = .unset;
    owner_test_controls.on_listening_hook = Listening.onListening;
    defer owner_test_controls.on_listening_hook = null;
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveThread, .{ testing.io, alloc, home, &stop });
    defer {
        stop.store(true, .release);
        thread.join();
    }
    try Listening.ready.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromMilliseconds(5_000), .clock = .awake } });
    const path = try socketPathForTest(alloc, home);
    defer alloc.free(path);

    var client = try TestClient.connect(path);
    defer client.close();
    try registerFor(&client, server);
    try client.send(.{ .need = .{ .key = test_key } });
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 10_000;
    while (true) {
        const left = deadline - std.Io.Clock.awake.now(testing.io).toMilliseconds();
        if (left <= 0) return error.Timeout;
        const msg = try client.receive(arena.allocator(), left);
        if (msg == .owner and msg.owner == .tools_stale) {
            try testing.expectEqual(test_key, msg.owner.tools_stale.key);
            break;
        }
    }
}

test "ownerLoop reaps a gone connection with exited tasks without waiting on idle_wait_ms" {
    const alloc = testing.allocator;
    const io = testing.io;
    const ReapSignal = struct {
        var reaped: std.atomic.Value(usize) = .init(0);
        var event: std.Io.Event = .unset;

        fn onReaped(hook_io: std.Io, count: usize) void {
            _ = reaped.fetchAdd(count, .acq_rel);
            event.set(hook_io);
        }
    };
    ReapSignal.reaped.store(0, .release);
    ReapSignal.event = .unset;
    var iterations: std.atomic.Value(usize) = .init(0);
    owner_test_controls.on_connections_reaped = ReapSignal.onReaped;
    owner_test_controls.owner_loop_iterations = &iterations;
    defer {
        owner_test_controls.on_connections_reaped = null;
        owner_test_controls.owner_loop_iterations = null;
    }

    var stop = std.atomic.Value(bool).init(false);
    var owner: Owner = .{
        .io = io,
        .gpa = alloc,
        .wiping = .init(alloc),
        .stop = &stop,
        .client_version = test_client_version,
        // Keep `open` nonzero so `ownerLoop` waits `idle_wait_ms` (60 s) rather
        // than `exit_grace_ms`.
        .open = 1,
    };
    defer {
        owner.closeAll();
        owner.deinit();
    }
    const pair = try testSocketPair("reap-idle");
    defer pair.peer.close(io);
    const conn_id: core.ClientId = @fromBackingInt(1);
    const conn = try alloc.create(Connection);
    conn.* = .{ .owner = &owner, .id = conn_id, .stream = pair.server, .gone = true, .closed = true };
    conn.running.store(0, .release);
    owner.connections[0] = conn;

    const thread = try std.Thread.spawn(.{}, ownerLoop, .{&owner});
    defer {
        owner.requestStop();
        thread.join();
    }
    const start_deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 5_000;
    while (iterations.load(.acquire) == 0) {
        if (std.Io.Clock.awake.now(io).toMilliseconds() >= start_deadline) return error.Timeout;
        std.Thread.yield() catch {};
    }
    // Wait briefly so `ownerLoop` is parked in `engine_value.next(idle_wait_ms)`
    // before `.gone` wakes it and consumes the single bell ring.
    const pause_pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    defer _ = std.c.close(pause_pipe[0]);
    defer _ = std.c.close(pause_pipe[1]);
    var pause_fds = [_]std.posix.pollfd{.{ .fd = pause_pipe[0], .events = std.posix.POLL.IN, .revents = 0 }};
    _ = std.posix.poll(&pause_fds, 20) catch 0;

    // `poll_ms_override` is intentionally unset: with `running == 0`, `markLeft`
    // does not ring the bell again, so reaping must happen before `next()`.
    owner.push(.{ .core = .{ .gone = conn_id } });
    try ReapSignal.event.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(5_000), .clock = .awake } });
    try testing.expectEqual(@as(usize, 1), ReapSignal.reaped.load(.acquire));

    owner.mutex.lockUncancelable(io);
    const slot_cleared = owner.connections[0] == null;
    owner.mutex.unlock(io);
    try testing.expect(slot_cleared);

    var peer_fds = [_]std.posix.pollfd{.{ .fd = pair.peer.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    try testing.expect((try std.posix.poll(&peer_fds, 5_000)) > 0);
    var buffer: [16]u8 = undefined;
    var data = [_][]u8{buffer[0..]};
    const read = try pair.peer.readWithControl(io, &data, &.{});
    try testing.expectEqual(@as(usize, 0), read.data_len);
}

test "ownerLoop publishes held_configs before sleeping on idle_wait_ms" {
    const alloc = testing.allocator;
    const io = testing.io;
    const Waiter = struct {
        fn until(watch: *const std.atomic.Value(usize), want: usize, clock_io: std.Io) !void {
            const deadline = std.Io.Clock.awake.now(clock_io).toMilliseconds() + 5_000;
            while (watch.load(.acquire) != want) {
                if (std.Io.Clock.awake.now(clock_io).toMilliseconds() >= deadline) return error.Timeout;
                std.Thread.yield() catch {};
            }
        }
    };
    var held = std.atomic.Value(usize).init(std.math.maxInt(usize));
    owner_test_controls.held_configs = &held;
    defer owner_test_controls.held_configs = null;

    var stop = std.atomic.Value(bool).init(false);
    var owner: Owner = .{
        .io = io,
        .gpa = alloc,
        .wiping = .init(alloc),
        .stop = &stop,
        .client_version = test_client_version,
        // Keep `open` nonzero so `ownerLoop` waits `idle_wait_ms` (60 s) rather
        // than `exit_grace_ms`.
        .open = 1,
    };
    defer owner.deinit();

    const thread = try std.Thread.spawn(.{}, ownerLoop, .{&owner});
    defer {
        owner.requestStop();
        thread.join();
    }

    // `poll_ms_override` is intentionally unset: with no events pushed yet,
    // `held_configs` must be published before `engine_value.next(idle_wait_ms)`.
    try Waiter.until(&held, 0, io);

    const client: core.ClientId = @fromBackingInt(1);
    const config = try ownConfig(alloc, .{ .argv = &.{"true"} });
    owner.push(.{ .core = .{ .hello = client } });
    owner.push(.{ .register = .{
        .registered = .{ .client = client, .key = test_key, .ask_form = true, .ask_url = true },
        .config = config,
    } });
    try Waiter.until(&held, 1, io);

    owner.push(.{ .core = .{ .unregister = .{ .client = client, .key = test_key } } });
    try Waiter.until(&held, 0, io);
}
