//! The session's side of the MCP owner (`tests/tla/mcp_host/SharedServers.tla`).
//!
//! One client connects lazily, at the first need or call for a shared server.
//! If no owner answers, it starts one, detached, as `fx --fx-internal-mcp-owner
//! <fx_home>` with stdout piped (`CLOEXEC`). The owner writes one ready byte to
//! stdout once its socket is listening and 0600, or exits (giving EOF) if
//! another owner holds the lock. The client polls that pipe until the ready
//! byte, EOF, or the deadline, closes it, and connects at once; rounds without
//! a fresh spawn wait with short growing pauses (5 ms doubling up to 100 ms)
//! until the server's startup timeout. A reader thread hands whole frames to
//! the runtime, which decodes them on its owner thread and wakes the engine.
//! When the owner cannot be reached at all, `SharingUnavailable` lets the
//! runtime run that server in its own engine.
const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const cond_wait = @import("../shared/cond_wait.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const process_group = @import("../shared/process_group.zig");
const close_latch = @import("../shared/close_latch.zig");
const net_connect = @import("../shared/net_connect.zig");
const poll_once = @import("../shared/poll_once.zig");
const self_exe = @import("../shared/self_exe.zig");
const signal_storm = @import("../shared/testing_signal_storm.zig");
const owner = @import("owner.zig");
const secret = @import("../auth/secret.zig");
const owner_test_controls = @import("owner_test_controls.zig");
const wire = @import("owner_wire.zig");
const share_key = @import("share_key.zig");

const Allocator = std.mem.Allocator;

/// The longest socket path a Unix address takes on macOS. With the owner's
/// 25-byte names under `run/`, an fx home of up to 73 bytes can share.
const max_socket_path = 103;
/// Initial pause between reconnect probes without a fresh owner ready pipe.
const initial_retry_ms: u64 = 5;
/// Maximum pause between reconnect probes without a fresh owner ready pipe.
const max_retry_ms: u64 = 100;
/// An owner is started at most this often while a session waits for one.
const spawn_retry_ms = 1000;
/// The longest a wait for an owner's ready byte goes without looking for a
/// cancel of the connect task.
const cancel_check_ms: i64 = 100;

pub const Error = Allocator.Error || std.Io.net.UnixAddress.InitError || error{
    /// No owner answered within the server's startup timeout, the socket path
    /// is too long, or another owner holds the lock and does not serve.
    SharingUnavailable,
    /// The connection closed; the next need or call connects again.
    Closed,
};

/// How the client wakes the runtime's owner thread.
pub const Wake = struct {
    context: *anyopaque,
    wake: *const fn (context: *anyopaque) void,
};

pub const Client = struct {
    io: std.Io,
    gpa: Allocator,
    fx_home: []const u8,
    spawn_owner: bool,
    socket_path: []u8,
    wake: Wake,
    mutex: std.Io.Mutex = .init,
    write_mutex: std.Io.Mutex = .init,
    /// Whole frames, owned here until the runtime takes them.
    queue: std.ArrayList([]u8) = .empty,
    /// The bytes those frames take, for the cap below.
    queued_bytes: usize = 0,
    stream: ?std.Io.net.Stream = null,
    /// The task that reads this connection. Closing cancels it and waits:
    /// a read blocked on the socket ends with `error.Canceled`, so the
    /// descriptor is never closed under it.
    reader: ?std.Io.Future(std.Io.Cancelable!void) = null,
    closed: bool = false,
    last_spawn_ms: i64 = 0,
    /// The task that finds or starts an owner and connects, while one runs
    /// (`startConnect`). Only the runtime's thread starts, takes, or cancels
    /// it; it sets `connect_done` and wakes that thread as it ends.
    connecting: ?std.Io.Future(ConnectOutcome) = null,
    connect_done: std.atomic.Value(bool) = .init(false),
    /// The outcome of a connect that ran on the caller's thread, because no
    /// task could start, until the runtime takes it.
    inline_outcome: ?ConnectOutcome = null,
    /// The connection's entry in the process door's list, from the reader's
    /// start until `close`. A close's pass shuts the connection down, as
    /// fx's end would, so the owner drops this process's calls and stops
    /// each server only it held; a server another session holds runs on
    /// (`process_group.stopEvery`).
    connection_slot: ?process_group.Slot = null,

    pub fn init(io: std.Io, gpa: Allocator, fx_home: []const u8, spawn_owner: bool, wake: Wake) Error!Client {
        const socket_path = try std.Io.Dir.path.join(gpa, &.{ fx_home, owner.run_dir_name, &owner.names().socket });
        errdefer gpa.free(socket_path);
        // A Unix address holds this many bytes; a longer path means sharing
        // cannot work here, and the session runs every server itself.
        if (socket_path.len > max_socket_path) {
            debug_trace.logf("mcp-owner", "sharing unavailable reason=socket path over its limit bytes={d} limit={d}", .{ socket_path.len, max_socket_path });
            return error.SharingUnavailable;
        }
        return .{ .io = io, .gpa = gpa, .fx_home = fx_home, .spawn_owner = spawn_owner, .socket_path = socket_path, .wake = wake };
    }

    pub fn deinit(c: *Client) void {
        c.close();
        // An owner this session started may have exited since the last check.
        process_group.reapOutliving();
        c.gpa.free(c.socket_path);
        if (c.queue.items.len != 0) {
            // The session ended with frames it had not read: a call's end or a
            // tool page is gone with them, and the next call is the one that
            // asks again.
            debug_trace.logf("mcp-owner", "owner frames dropped reason=client ended frames={d} bytes={d}", .{ c.queue.items.len, c.queued_bytes });
        }
        for (c.queue.items) |frame| c.gpa.free(frame);
        c.queue.deinit(c.gpa);
        c.queued_bytes = 0;
    }

    fn now(c: *const Client) i64 {
        return nowMs(c.io);
    }

    fn sleepBackoff(c: *Client, pause_ms: u64) std.Io.Cancelable!void {
        if (comptime builtin.is_test) {
            if (owner_test_controls.sleep_ms_hook) |hook| {
                hook(pause_ms);
                return;
            }
        }
        try c.io.sleep(.fromMilliseconds(@intCast(pause_ms)), .awake);
    }

    /// Connected, or `SharingUnavailable`: connects, else starts an owner and
    /// waits on its ready pipe (or backs off from 5 ms to 100 ms when no fresh
    /// spawn ran) until the startup timeout.
    pub fn ensureReady(c: *Client, startup_timeout_ms: u32) Error!void {
        if (c.connecting != null or c.inline_outcome != null) {
            return switch (c.awaitConnect().?) {
                .connected => {},
                .unavailable => error.SharingUnavailable,
            };
        }
        if (c.isConnected()) return;
        return c.findOrStart(startup_timeout_ms);
    }

    /// Whether a connection is open, after it closes one that ended. An
    /// owner started before this point may have exited: its process is
    /// reaped here, so a session that outlives many owners leaves no zombies
    /// behind it.
    fn isConnected(c: *Client) bool {
        process_group.reapOutliving();
        if (c.stream == null) return false;
        if (!c.isClosed()) return true;
        // The owner went away: this connection closes, and the next attempt
        // finds or starts the next owner.
        c.close();
        return false;
    }

    /// Starts the task that finds or starts an owner and connects, unless one
    /// runs or a connection is open. It never waits: the task wakes the
    /// runtime's thread as it ends, which takes its outcome with
    /// `takeConnect`. A process that can start no task connects here, on the
    /// caller's thread, as before.
    pub fn startConnect(c: *Client, startup_timeout_ms: u32) void {
        if (c.connecting != null or c.inline_outcome != null) return;
        if (c.isConnected()) return;
        c.connect_done.store(false, .release);
        c.connecting = c.io.concurrent(connectTask, .{ c, startup_timeout_ms }) catch |err| {
            debug_trace.logf("mcp-owner", "owner connect task not started err={s}", .{@errorName(err)});
            c.inline_outcome = if (c.findOrStart(startup_timeout_ms)) .connected else |_| .unavailable;
            return;
        };
    }

    /// The outcome of the connect task once it ended, or null while it runs
    /// or none was started. Taking it ends the task.
    pub fn takeConnect(c: *Client) ?ConnectOutcome {
        if (c.inline_outcome == null and !c.connect_done.load(.acquire)) return null;
        return c.awaitConnect();
    }

    /// Waits for the connect task, which keeps the startup deadline it was
    /// started with, and takes its outcome; null when none was started.
    fn awaitConnect(c: *Client) ?ConnectOutcome {
        if (c.inline_outcome) |outcome| {
            c.inline_outcome = null;
            return outcome;
        }
        var task = c.connecting orelse return null;
        c.connecting = null;
        return task.await(c.io);
    }

    pub fn isConnecting(c: *const Client) bool {
        return c.connecting != null or c.inline_outcome != null;
    }

    /// Finds or starts an owner and connects, until the startup deadline.
    fn findOrStart(c: *Client, startup_timeout_ms: u32) Error!void {
        const deadline = c.now() + startup_timeout_ms;
        var backoff_ms: u64 = initial_retry_ms;
        while (true) {
            // A refused or missing socket is expected here: the loop below
            // starts an owner when it may, and tries again until the deadline.
            // A cancel of the connect task ends the loop: the session is closing.
            c.connect(deadline) catch |err| if (err == error.Canceled) return error.SharingUnavailable;
            if (comptime builtin.is_test) {
                if (owner_test_controls.on_connect_attempt) |hook| hook(c.stream != null);
            }
            if (c.stream != null) return;
            var ready_pipe: ?std.Io.File = null;
            defer if (ready_pipe) |pipe| pipe.close(c.io);
            if (c.spawn_owner and c.now() - c.last_spawn_ms >= spawn_retry_ms) {
                c.last_spawn_ms = c.now();
                ready_pipe = c.spawn();
            }
            if (ready_pipe) |pipe| {
                ready_pipe = null;
                const outcome = c.waitReadyPipe(pipe, deadline);
                if (comptime builtin.is_test) {
                    if (owner_test_controls.on_ready_outcome) |hook| hook(outcome);
                }
                switch (outcome) {
                    .ready => {
                        backoff_ms = initial_retry_ms;
                        continue;
                    },
                    .eof, .timeout => {},
                }
            }
            const left = deadline - c.now();
            if (left <= 0) {
                debug_trace.logf("mcp-owner", "sharing unavailable reason=no owner within {d} ms", .{startup_timeout_ms});
                return error.SharingUnavailable;
            }
            const pause_ms: u64 = @min(backoff_ms, @as(u64, @intCast(left)));
            // Another owner may be starting or exiting under the lock without a
            // ready pipe to this session, so back off briefly before probing
            // again. A cancel ends the wait: the session is closing.
            c.sleepBackoff(pause_ms) catch return error.SharingUnavailable;
            backoff_ms = nextRetryMs(backoff_ms);
        }
    }

    const ReadyOutcome = owner_test_controls.ReadyOutcome;

    fn nextRetryMs(current_ms: u64) u64 {
        if (current_ms == 0) return initial_retry_ms;
        return @min(current_ms *| 2, max_retry_ms);
    }

    fn waitReadyPipe(c: *Client, pipe: std.Io.File, deadline: i64) ReadyOutcome {
        var close_pipe = true;
        defer if (close_pipe) pipe.close(c.io);
        while (true) {
            const left = deadline - c.now();
            if (left <= 0) {
                debug_trace.logf("mcp-owner", "event=owner_ready_dropped reason=timeout", .{});
                return .timeout;
            }
            var fds = [_]std.posix.pollfd{.{
                .fd = pipe.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            // In slices, so a cancel of the connect task is seen between them.
            const slice = @min(left, cancel_check_ms);
            const outcome = poll_once.pollOnce(&fds, slice) catch |err| {
                debug_trace.logf("mcp-owner", "event=owner_ready_dropped reason=poll err={s}", .{@errorName(err)});
                return .eof;
            };
            switch (outcome) {
                .interrupted => {
                    // A cancel of the connect task ends the wait: the session is closing.
                    c.io.checkCancel() catch return .timeout;
                    continue;
                },
                .timed_out => {
                    if (slice < left) {
                        c.io.checkCancel() catch return .timeout;
                        continue;
                    }
                    debug_trace.logf("mcp-owner", "event=owner_ready_dropped reason=timeout", .{});
                    return .timeout;
                },
                .ready => {},
            }
            if (fds[0].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL) != 0) {
                if (fds[0].revents & std.posix.POLL.NVAL != 0) {
                    close_pipe = false;
                    debug_trace.logf("mcp-owner", "event=owner_ready_eof reason=nval", .{});
                    return .eof;
                }
                var byte: [1]u8 = undefined;
                const rc = std.c.read(pipe.handle, &byte, 1);
                if (rc == 1) {
                    debug_trace.logf("mcp-owner", "event=owner_ready byte={d}", .{byte[0]});
                    return .ready;
                }
                if (rc < 0 and std.c.errno(rc) == .INTR) continue;
                if (rc == 0) {
                    debug_trace.logf("mcp-owner", "event=owner_ready_eof", .{});
                    return .eof;
                }
                debug_trace.logf("mcp-owner", "event=owner_ready_dropped reason=read errno={d}", .{@backingInt(std.c.errno(rc))});
                return .eof;
            }
        }
    }

    /// Starts an owner, detached, with its stdout piped for the ready signal
    /// and nothing on this session's terminal. Returns the CLOEXEC read end.
    fn spawn(c: *Client) ?std.Io.File {
        if (comptime builtin.is_test) {
            if (owner_test_controls.spawn_hook) |hook| {
                var fds: [2]std.c.fd_t = undefined;
                if (std.c.pipe(&fds) != 0) return null;
                // Best effort: the ready pipe is closed right after `waitReadyPipe` returns.
                net_connect.setCloexec(fds[0]) catch {};
                // Best effort: the test owner closes its write end once done.
                net_connect.setCloexec(fds[1]) catch {};
                hook(c.io, c.fx_home, fds[1]);
                return .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
            }
        }
        const exe = self_exe.pathForPeerReexec(c.gpa) catch |err| {
            debug_trace.logf("mcp-owner", "owner not started reason=self path err={s}", .{@errorName(err)});
            return null;
        };
        defer c.gpa.free(exe);
        var argv = [_][]const u8{ exe, owner.mode, c.fx_home };
        // The owner serves every session on the profile, so it outlives this
        // one; it still starts through the process door, which holds from a
        // close's save.
        const child = process_group.spawnOutliving(c.io, .{
            .argv = &argv,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
            .pgid = 0,
        }, .mcp_owner) catch |err| {
            debug_trace.logf("mcp-owner", "owner not started err={s}", .{@errorName(err)});
            return null;
        };
        const pid = child.id orelse {
            debug_trace.logf("mcp-owner", "owner started without a pid", .{});
            if (child.stdout) |out| out.close(c.io);
            return null;
        };
        debug_trace.logf("mcp-owner", "owner started pid={d}", .{pid});
        if (child.stdout) |out| {
            // Best effort: the ready pipe is closed right after `waitReadyPipe` returns.
            net_connect.setCloexec(out.handle) catch {};
            return out;
        }
        return null;
    }

    /// Connects, sends hello, and checks the owner's welcome version. The
    /// welcome is read as every owner frame is (`readOwnerFrame`): a peer
    /// that accepts the connection and never answers ends as
    /// `SharingUnavailable` at `deadline`, or as `Canceled` once the connect
    /// task is cancelled, instead of holding the session.
    fn connect(c: *Client, deadline: i64) !void {
        const address = std.Io.net.UnixAddress.init(c.socket_path) catch return error.SharingUnavailable;
        // The door holds a connect from a close's save, as it holds a child's
        // start, and refuses it once fx's end began; a connection it lists
        // after the save is shut down at once
        // (`tests/tla/recovery/HeadlessClose.tla` NoStepAfterClose).
        process_group.beginConnection() catch return error.SharingUnavailable;
        const stream = address.connect(c.io) catch |err| {
            process_group.abandonConnection();
            // A cancel is the connect task's, and must end its loop.
            return if (err == error.Canceled) error.Canceled else error.SharingUnavailable;
        };
        const slot = process_group.listConnection(stream.socket.handle) orelse {
            stream.close(c.io);
            return error.SharingUnavailable;
        };
        errdefer {
            process_group.releaseConnection(slot);
            stream.close(c.io);
        }
        var client = c;
        c.write_mutex.lockUncancelable(c.io);
        const sent = client.sendOn(stream, .{ .hello = .{ .pid = @intCast(std.c.getpid()) } });
        c.write_mutex.unlock(c.io);
        try sent;
        // The welcome names the owner, and its version must match ours.
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        switch (try readOwnerFrame(c.io, arena.allocator(), stream, deadline)) {
            .welcome => {},
            else => return error.SharingUnavailable,
        }
        // Under the lock: the runtime's thread reads `closed` while the
        // connect task runs.
        c.mutex.lockUncancelable(c.io);
        c.stream = stream;
        c.closed = false;
        c.mutex.unlock(c.io);
        c.reader = c.io.concurrent(readerTask, .{ c, stream }) catch |err| {
            // A connection with no reader could only wait for frames that
            // never come: say so, and let the session run every server itself.
            debug_trace.logf("mcp-owner", "owner reader not started socket={s} err={s}", .{ c.socket_path, @errorName(err) });
            c.mutex.lockUncancelable(c.io);
            c.stream = null;
            c.closed = true;
            c.mutex.unlock(c.io);
            return error.SharingUnavailable;
        };
        c.mutex.lockUncancelable(c.io);
        c.connection_slot = slot;
        c.mutex.unlock(c.io);
        debug_trace.logf("mcp-owner", "owner connected socket={s}", .{c.socket_path});
    }

    /// Writes one message. The caller has called `ensureReady`.
    pub fn send(c: *Client, message: wire.ClientMessage) Error!void {
        c.write_mutex.lockUncancelable(c.io);
        defer c.write_mutex.unlock(c.io);
        // While the connect task runs, the connection is the task's: nothing
        // here reads it. A connection the reader saw end carries nothing
        // more: saying so here lets the session take the close in now, not
        // after a write that never lands.
        if (c.isConnecting() or c.isClosed()) return error.Closed;
        const stream = c.stream orelse return error.Closed;
        return c.sendOn(stream, message) catch |err| switch (err) {
            // The runtime's thread sends, and no task of it is cancelled; a
            // cancel here could only mean the connection is going.
            error.Canceled => error.Closed,
            else => |e| e,
        };
    }

    /// Writes one message on `stream`. A cancel of the connect task that
    /// lands in the write, its hello, stays a cancel, so the task ends at
    /// once; a write that failed otherwise closes the connection.
    fn sendOn(c: *Client, stream: std.Io.net.Stream, message: wire.ClientMessage) (Error || std.Io.Cancelable)!void {
        // A registration's frame holds the server's environment and client
        // secret: each block its encoding grows through, and the frame once
        // written, goes back wiped (`RULES.md` R4.8).
        var wiping: secret.Wiping = .init(c.gpa);
        const frame = wire.encode(wiping.allocator(), message) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooLarge => return error.SharingUnavailable,
        };
        defer secret.zeroAndFree(c.gpa, frame);
        writeFrame(c.io, stream, frame) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Closed => {
                c.markClosed();
                return error.Closed;
            },
        };
    }

    /// The frames that arrived since the last call, owned by `out`.
    pub fn takeFrames(c: *Client, out: *std.ArrayList([]u8)) void {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        const taken = c.queue;
        c.queue = out.*;
        out.* = taken;
        c.queued_bytes = 0;
    }

    pub fn isClosed(c: *Client) bool {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        return c.closed;
    }

    fn markClosed(c: *Client) void {
        c.mutex.lockUncancelable(c.io);
        c.closed = true;
        c.mutex.unlock(c.io);
        // The runtime's owner thread may be waiting on its engine: a close ends
        // the calls the owner held, so it hears now rather than at its next
        // timer.
        c.wake.wake(c.wake.context);
    }

    /// Closes the connection; the next need or call connects again.
    pub fn close(c: *Client) void {
        // A connect that runs is cancelled and waited for first, so nothing
        // writes the connection while it closes.
        if (c.connecting) |*task| {
            _ = task.cancel(c.io);
            c.connecting = null;
        }
        c.inline_outcome = null;
        c.mutex.lockUncancelable(c.io);
        const stream = c.stream;
        c.stream = null;
        c.closed = true;
        const slot = c.connection_slot;
        c.connection_slot = null;
        c.mutex.unlock(c.io);
        if (c.reader) |*reader| {
            // Cancel ends a read blocked on this socket and waits for the
            // task, so the descriptor is never closed under the read.
            reader.cancel(c.io) catch {};
            c.reader = null;
        }
        // Unlisted before the descriptor closes, so no close's pass shuts
        // down a descriptor that another file took since.
        if (slot) |listed| process_group.releaseConnection(listed);
        if (stream) |open| open.close(c.io);
    }
};

pub const ConnectOutcome = enum { connected, unavailable };

/// The connect task: finds or starts an owner and connects, then wakes the
/// runtime's thread to take the outcome.
fn connectTask(c: *Client, startup_timeout_ms: u32) ConnectOutcome {
    defer {
        c.connect_done.store(true, .release);
        c.wake.wake(c.wake.context);
    }
    c.findOrStart(startup_timeout_ms) catch return .unavailable;
    return .connected;
}

/// The connection's reader, as a task, with its own copy of the stream: a read
/// blocked on the socket ends with `error.Canceled` when the client closes,
/// with no need to shut it down, and the task never reads `Client.stream`,
/// which `close` clears under the client's lock.
fn readerTask(c: *Client, stream: std.Io.net.Stream) std.Io.Cancelable!void {
    var header: [wire.header_bytes]u8 = undefined;
    while (true) {
        readExact(c.io, stream, &header) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return c.markClosed(),
        };
        const length = wire.readLength(&header) catch return c.markClosed();
        const payload = c.gpa.alloc(u8, length) catch return c.markClosed();
        readExact(c.io, stream, payload) catch |err| {
            c.gpa.free(payload);
            if (err == error.Canceled) return error.Canceled;
            return c.markClosed();
        };
        c.mutex.lockUncancelable(c.io);
        // Past the cap the session is not taking what the owner sends, so it
        // stops sharing: closing ends its calls the way an owner that went
        // away does, and the next need starts an owner or runs the server here.
        if (c.queued_bytes + payload.len > max_queue_bytes) {
            const queued = c.queued_bytes;
            c.mutex.unlock(c.io);
            c.gpa.free(payload);
            debug_trace.logf("mcp-owner", "owner frame dropped reason=queue over its cap bytes={d} queued={d}", .{ length, queued });
            return c.markClosed();
        }
        c.queue.append(c.gpa, payload) catch |err| {
            c.mutex.unlock(c.io);
            c.gpa.free(payload);
            // What this frame carried (a call's end, a tool page) is gone with
            // it, and the session hears nothing more for it.
            debug_trace.logf("mcp-owner", "owner frame dropped reason=queue append bytes={d} err={s}", .{ length, @errorName(err) });
            return c.markClosed();
        };
        c.queued_bytes += payload.len;
        c.mutex.unlock(c.io);
        c.wake.wake(c.wake.context);
    }
}

pub const Peeked = @FieldType(wire.OwnerMessage, "peeked");

/// The most bytes an owner frame that `readOwnerFrame` reads takes: a
/// welcome, a refusal, or one key's answer to a peek.
const max_reply_frame_bytes = 4096;

/// What the owner of this build runs for `keys`, asked on a connection of its
/// own (`fx mcp list`): it starts no owner, registers nothing, starts no
/// task, and gives up at `timeout_ms`. One answer per key, in any order; past
/// `wire.max_peek_keys` the keys are not asked. The answers live in `arena`.
pub fn peek(io: std.Io, arena: Allocator, fx_home: []const u8, keys: []const share_key.Key, timeout_ms: u32) (Error || std.Io.Cancelable)![]Peeked {
    const asked = keys[0..@min(keys.len, wire.max_peek_keys)];
    if (asked.len == 0) return &.{};
    const socket_path = try std.Io.Dir.path.join(arena, &.{ fx_home, owner.run_dir_name, &owner.names().socket });
    if (socket_path.len > max_socket_path) return error.SharingUnavailable;
    const address = std.Io.net.UnixAddress.init(socket_path) catch return error.SharingUnavailable;
    const deadline = nowMs(io) + timeout_ms;
    // Through the door, as every connection to the owner: none opens once
    // fx's end began, and a close's pass shuts this one down too.
    process_group.beginConnection() catch return error.SharingUnavailable;
    const stream = address.connect(io) catch {
        process_group.abandonConnection();
        return error.SharingUnavailable;
    };
    const slot = process_group.listConnection(stream.socket.handle) orelse {
        stream.close(io);
        return error.SharingUnavailable;
    };
    defer {
        process_group.releaseConnection(slot);
        stream.close(io);
    }
    try sendMessage(io, arena, stream, .{ .hello = .{ .pid = @intCast(std.c.getpid()) } });
    switch (try readOwnerFrame(io, arena, stream, deadline)) {
        .welcome => {},
        else => return error.SharingUnavailable,
    }
    try sendMessage(io, arena, stream, .{ .peek = .{ .id = 1, .keys = asked } });
    const answers = try arena.alloc(Peeked, asked.len);
    for (answers) |*answer| {
        answer.* = switch (try readOwnerFrame(io, arena, stream, deadline)) {
            .peeked => |peeked| peeked,
            else => return error.SharingUnavailable,
        };
    }
    // Best effort: the owner hears the close either way.
    sendMessage(io, arena, stream, .bye) catch {};
    return answers;
}

fn sendMessage(io: std.Io, arena: Allocator, stream: std.Io.net.Stream, message: wire.ClientMessage) (Error || std.Io.Cancelable)!void {
    const frame = wire.encode(arena, message) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooLarge => return error.SharingUnavailable,
    };
    writeFrame(io, stream, frame) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.Closed => return error.SharingUnavailable,
    };
}

/// Writes one encoded frame, the one way this file writes to the owner. A
/// cancel stays a cancel; any other failed write means the connection is
/// gone. The writer keeps the cause of a failed write in `err`.
fn writeFrame(io: std.Io, stream: std.Io.net.Stream, frame: []const u8) (error{Closed} || std.Io.Cancelable)!void {
    var buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    writer.interface.writeAll(frame) catch return writeFailure(&writer);
    writer.interface.flush() catch return writeFailure(&writer);
}

fn writeFailure(writer: *const std.Io.net.Stream.Writer) (error{Closed} || std.Io.Cancelable) {
    const cause = writer.err orelse return error.Closed;
    return switch (cause) {
        error.Canceled => error.Canceled,
        else => error.Closed,
    };
}

/// One small owner frame, the only way this file reads one before a reader
/// task runs: the welcome a connect waits for and each answer to a peek.
/// Each read waits as `waitReadable` does. The message lives in `arena`.
fn readOwnerFrame(io: std.Io, arena: Allocator, stream: std.Io.net.Stream, deadline: i64) (Error || std.Io.Cancelable)!wire.OwnerMessage {
    var header: [wire.header_bytes]u8 = undefined;
    try readReply(io, stream, &header, deadline);
    const length = wire.readLength(&header) catch return error.SharingUnavailable;
    if (length > max_reply_frame_bytes) return error.SharingUnavailable;
    const payload = try arena.alloc(u8, length);
    try readReply(io, stream, payload, deadline);
    const message = wire.decode(arena, payload) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.SharingUnavailable,
    };
    return switch (message) {
        .owner => |said| said,
        .client => error.SharingUnavailable,
    };
}

/// Fills `buffer` from an owner's reply. Each chunk waits first, as
/// `waitReadable` does, so a peer that sends part of a frame and stalls ends
/// at `deadline` like one that sends nothing (`RULES.md` R2.3). A cancel
/// stays a cancel, and any other end of the read means the peer is no owner
/// to talk to.
fn readReply(io: std.Io, stream: std.Io.net.Stream, buffer: []u8, deadline: i64) (Error || std.Io.Cancelable)!void {
    var read: usize = 0;
    while (read < buffer.len) {
        try waitReadable(io, stream, deadline);
        var data = [_][]u8{buffer[read..]};
        const result = stream.readWithControl(io, &data, &.{}) catch |err| return if (err == error.Canceled) error.Canceled else error.SharingUnavailable;
        if (result.data_len == 0) return error.SharingUnavailable;
        read += result.data_len;
    }
}

/// Waits until `stream` has bytes to read or `deadline` passes, the one wait
/// for an owner's reply. It polls in slices of `cancel_check_ms` and looks
/// for a cancel before each, so a cancel of the connect task ends it within
/// one slice, and a signal that cuts a slice short never stretches the wait
/// past its deadline. With no task to cancel, as in `peek`, only the
/// deadline ends it.
fn waitReadable(io: std.Io, stream: std.Io.net.Stream, deadline: i64) (Error || std.Io.Cancelable)!void {
    while (true) {
        try io.checkCancel();
        const left = deadline - nowMs(io);
        if (left <= 0) return error.SharingUnavailable;
        var fds = [_]std.posix.pollfd{.{ .fd = stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        const outcome = poll_once.pollOnce(&fds, @min(left, cancel_check_ms)) catch return error.SharingUnavailable;
        if (outcome == .ready) return;
    }
}

/// The awake clock in milliseconds, which a test may set
/// (`owner_test_controls.now_ms_hook`).
fn nowMs(io: std.Io) i64 {
    if (comptime builtin.is_test) {
        if (owner_test_controls.now_ms_hook) |hook| return hook();
    }
    return std.Io.Clock.awake.now(io).toMilliseconds();
}

fn readExact(io: std.Io, stream: std.Io.net.Stream, buffer: []u8) !void {
    var read: usize = 0;
    while (read < buffer.len) {
        var data = [_][]u8{buffer[read..]};
        const result = try stream.readWithControl(io, &data, &.{});
        if (result.data_len == 0) return error.Closed;
        read += result.data_len;
    }
}

const testing = std.testing;

/// The most a session queues from the owner: two frames of the largest size
/// the owner can send, as the owner's own per-connection queue holds. Past it
/// the session stops sharing and runs every server itself, so one that stops
/// taking frames (in a permission question, say) is not grown without end.
const max_queue_bytes = 2 * wire.max_frame_bytes;

/// Removes a test's folder. Cleanup only: a folder that won't go leaves
/// nothing the test asserts on, and the system clears /tmp.
fn removeTestDir(path: []const u8) void {
    std.Io.Dir.cwd().deleteTree(testing.io, path) catch {}; // Cleanup only: nothing the test asserts on depends on the folder.
}

/// A short fx home under `/tmp`: a Unix socket path stops at 103 bytes and a
/// test's tmpDir real path is longer than that.
fn shortHome(alloc: Allocator, tag: []const u8) ![]u8 {
    const path = try fmt_rt.allocPrint(alloc, "/tmp/fx-owner-{s}-{d}", .{ tag, std.c.getpid() });
    removeTestDir(path);
    try std.Io.Dir.cwd().createDir(testing.io, path, .fromMode(0o700));
    return path;
}

fn serveOnThread(io: std.Io, gpa: Allocator, home: []const u8, stop: *std.atomic.Value(bool)) void {
    // An owner that ends with an error is what a test's stop asks for; the
    // test fails on the state it checks, not on this thread.
    owner.serve(io, gpa, home, stop, owner.test_client_version) catch {};
}

fn waitForSocket(path: []const u8) !void {
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 5_000;
    while (std.Io.Clock.awake.now(testing.io).toMilliseconds() < deadline) {
        const address = std.Io.net.UnixAddress.init(path) catch return error.NameTooLong;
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

fn writeRaw(io: std.Io, fd: std.posix.socket_t, bytes: []const u8) void {
    _ = io;
    var written: usize = 0;
    while (written < bytes.len) {
        const rc = std.c.write(fd, bytes[written..].ptr, bytes.len - written);
        if (rc < 0) return;
        if (rc == 0) return;
        written += @intCast(rc);
    }
}

/// Welcomes the client, then sends two frames of `size` bytes each.
fn floodFrames(io: std.Io, path: []const u8, size: usize) void {
    const address = std.Io.net.UnixAddress.init(path) catch return;
    var server = address.listen(io, .{}) catch return;
    defer server.deinit(io);
    const probe = server.accept(io) catch return;
    probe.close(io);
    const stream = server.accept(io) catch return;
    defer stream.close(io);
    const welcome = "{\"t\":\"welcome\",\"v\":2,\"owner\":1}";
    var buf: [4 + 32]u8 = undefined;
    std.mem.writeInt(u32, buf[0..4], @intCast(welcome.len), .big);
    @memcpy(buf[4 .. 4 + welcome.len], welcome);
    writeRaw(io, stream.socket.handle, buf[0 .. 4 + welcome.len]);
    var header: [4]u8 = undefined;
    std.mem.writeInt(u32, &header, @intCast(size), .big);
    writeRaw(io, stream.socket.handle, &header);
    // A reader takes the bytes and queues them: it reads no JSON.
    var chunk: [4096]u8 = @splat(0);
    var left = size;
    while (left > 0) {
        const n = @min(left, chunk.len);
        writeRaw(io, stream.socket.handle, chunk[0..n]);
        left -= n;
    }
    std.mem.writeInt(u32, &header, @intCast(size), .big);
    writeRaw(io, stream.socket.handle, &header);
    left = size;
    while (left > 0) {
        const n = @min(left, chunk.len);
        writeRaw(io, stream.socket.handle, chunk[0..n]);
        left -= n;
    }
}

/// Answers one connection with a welcome from another wire version, then holds
/// it open until `stop` is set (or the fallback cap elapses).
fn staleWelcome(io: std.Io, path: []const u8, stop: *std.Io.Event) void {
    const address = std.Io.net.UnixAddress.init(path) catch return;
    var server = address.listen(io, .{}) catch return;
    defer server.deinit(io);
    // The first connection is `waitForSocket`'s probe for the socket: it sends
    // nothing and is closed here, so the next one is the client's.
    const probe = server.accept(io) catch return;
    probe.close(io);
    const stream = server.accept(io) catch return;
    defer stream.close(io);
    // Version 1 is another wire version, so a client of this build refuses the
    // owner that answers it.
    const json = "{\"t\":\"welcome\",\"v\":1,\"owner\":1}";
    var framed: [4 + 32]u8 = undefined;
    std.mem.writeInt(u32, framed[0..4], @intCast(json.len), .big);
    @memcpy(framed[4 .. 4 + json.len], json);
    writeRaw(io, stream.socket.handle, framed[0 .. 4 + json.len]);
    // Keeps this connection open while the client reads the welcome; closing
    // under it would make the read a close instead of a version answer.
    stop.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } }) catch {};
}

/// A peer that accepts a client and never writes the welcome it waits for.
/// Holds the connection open until `stop` is set (or the fallback cap elapses).
fn silentPeer(io: std.Io, path: []const u8, stop: *std.Io.Event) void {
    const address = std.Io.net.UnixAddress.init(path) catch return;
    var server = address.listen(io, .{}) catch return;
    defer server.deinit(io);
    // The first connection is `waitForSocket`'s probe for the socket: it sends
    // nothing and is closed here, so the next one is the client's.
    const probe = server.accept(io) catch return;
    probe.close(io);
    const stream = server.accept(io) catch return;
    defer stream.close(io);
    stop.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } }) catch {};
}

fn wakeNothing(_: *anyopaque) void {}

fn wakeEvent(context: *anyopaque) void {
    const event: *std.Io.Event = @ptrCast(@alignCast(context));
    event.set(testing.io);
}

/// Waits for `client.isClosed()` using its `Wake` event. `markClosed` sets
/// `closed` under `client.mutex` before calling `wake`, and we reset `woken`
/// before calling `isClosed`, so a wake can never be lost (RULES.md R7.3).
fn waitClosed(client: *Client, woken: *std.Io.Event, limit_ms: i64, err: anyerror) !void {
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + limit_ms;
    while (true) {
        woken.reset();
        if (client.isClosed()) return;
        const left = deadline - std.Io.Clock.awake.now(testing.io).toMilliseconds();
        if (left <= 0) return err;
        woken.waitTimeout(testing.io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(left) } }) catch {};
    }
}

test "closing a client whose reader waits for a frame returns at once" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "close");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveOnThread, .{ testing.io, alloc, home, &stop });
    var joined = false;
    defer if (!joined) {
        stop.store(true, .release);
        thread.join();
    };
    const path = try owner.socketPathForTest(alloc, home);
    defer alloc.free(path);
    try waitForSocket(path);

    var woken: u8 = 0;
    const wake: Wake = .{ .context = &woken, .wake = wakeNothing };
    var client = try Client.init(testing.io, alloc, home, false, wake);
    try client.ensureReady(5_000);
    // The reader blocks in its read; close has to end it without that frame.
    // A fixed wait is what puts the reader in that read, and no signal says
    // it is there.
    testing.io.sleep(.fromMilliseconds(100), .awake) catch {};
    const started = std.Io.Clock.awake.now(testing.io).toMilliseconds();
    client.close();
    try testing.expect(std.Io.Clock.awake.now(testing.io).toMilliseconds() - started < 1_000);
    client.deinit();

    stop.store(true, .release);
    thread.join();
    joined = true;
}

test "a close's pass ends every connection to the owner, and each client still closes" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "end");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveOnThread, .{ testing.io, alloc, home, &stop });
    var joined = false;
    defer if (!joined) {
        stop.store(true, .release);
        thread.join();
    };
    const path = try owner.socketPathForTest(alloc, home);
    defer alloc.free(path);
    try waitForSocket(path);

    var woken: std.Io.Event = .unset;
    const wake: Wake = .{ .context = &woken, .wake = wakeEvent };
    var client = try Client.init(testing.io, alloc, home, false, wake);
    try client.ensureReady(5_000);
    try testing.expect(!client.isClosed());
    // The pass closes the door too; later tests start children again.
    defer process_group.resetStopForTest();
    _ = process_group.stopEvery(0);
    try waitClosed(&client, &woken, 10_000, error.TestUnexpectedResult);
    client.deinit();
    // A closed client is off the list, so a second pass touches nothing.
    _ = process_group.stopEvery(0);

    stop.store(true, .release);
    thread.join();
    joined = true;
}

test "a connect after a close's save holds, and opens no connection to the owner" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "held");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveOnThread, .{ testing.io, alloc, home, &stop });
    var joined = false;
    defer if (!joined) {
        stop.store(true, .release);
        thread.join();
    };
    const path = try owner.socketPathForTest(alloc, home);
    defer alloc.free(path);
    try waitForSocket(path);

    close_latch.resetForTest();
    defer close_latch.resetForTest();
    close_latch.close();
    var woken: u8 = 0;
    const wake: Wake = .{ .context = &woken, .wake = wakeNothing };
    var client = try Client.init(testing.io, alloc, home, false, wake);
    defer client.deinit();
    const Connect = struct {
        fn run(c: *Client, done: *std.atomic.Value(bool)) void {
            // The test asks only whether it connected while the close held.
            c.ensureReady(5_000) catch {};
            done.store(true, .seq_cst);
        }
    };
    var done = std.atomic.Value(bool).init(false);
    const connecting = try std.Thread.spawn(.{}, Connect.run, .{ &client, &done });
    // A failed yield only makes this wait look again sooner.
    while (close_latch.heldForTest() == 0) std.Thread.yield() catch {};
    client.mutex.lockUncancelable(testing.io);
    const connected_while_closing = client.stream != null or client.connection_slot != null;
    client.mutex.unlock(testing.io);
    const returned_while_closing = done.load(.seq_cst);
    close_latch.resetForTest();
    connecting.join();
    try testing.expect(!connected_while_closing);
    try testing.expect(!returned_while_closing);

    stop.store(true, .release);
    thread.join();
    joined = true;
}

test "a welcome from another wire version is sharing unavailable" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "version");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    const run = try std.Io.Dir.path.join(alloc, &.{ home, owner.run_dir_name });
    defer alloc.free(run);
    try std.Io.Dir.cwd().createDir(testing.io, run, .fromMode(0o700));
    const path = try owner.socketPathForTest(alloc, home);
    defer alloc.free(path);
    var stop_peer: std.Io.Event = .unset;
    const thread = try std.Thread.spawn(.{}, staleWelcome, .{ testing.io, path, &stop_peer });
    defer thread.join();
    defer stop_peer.set(testing.io);
    try waitForSocket(path);

    var woken: u8 = 0;
    const wake: Wake = .{ .context = &woken, .wake = wakeNothing };
    var client = try Client.init(testing.io, alloc, home, false, wake);
    defer client.deinit();
    try testing.expectError(error.SharingUnavailable, client.ensureReady(1_000));
}

test "a session that stops taking frames caps its queue and stops sharing" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "cap");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    const run = try std.Io.Dir.path.join(alloc, &.{ home, owner.run_dir_name });
    defer alloc.free(run);
    try std.Io.Dir.cwd().createDir(testing.io, run, .fromMode(0o700));
    const path = try owner.socketPathForTest(alloc, home);
    defer alloc.free(path);
    // Two frames, each over half the cap: the second one trips it.
    const thread = try std.Thread.spawn(.{}, floodFrames, .{ testing.io, path, max_queue_bytes / 2 + 1 });
    defer thread.join();
    try waitForSocket(path);

    var woken: std.Io.Event = .unset;
    const wake: Wake = .{ .context = &woken, .wake = wakeEvent };
    var client = try Client.init(testing.io, alloc, home, false, wake);
    defer client.deinit();
    try client.ensureReady(1_000);
    try waitClosed(&client, &woken, 10_000, error.ClientNeverClosed);
    // What it did take is under the cap, and the rest was dropped: a session
    // that cannot keep up runs every server itself instead.
    var frames: std.ArrayList([]u8) = .empty;
    defer {
        for (frames.items) |frame| alloc.free(frame);
        frames.deinit(alloc);
    }
    client.takeFrames(&frames);
    var bytes: usize = 0;
    for (frames.items) |frame| bytes += frame.len;
    try testing.expect(bytes <= max_queue_bytes);
}

test "a peer that never welcomes the client makes it give up by its deadline" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "silent");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    const run = try std.Io.Dir.path.join(alloc, &.{ home, owner.run_dir_name });
    defer alloc.free(run);
    try std.Io.Dir.cwd().createDir(testing.io, run, .fromMode(0o700));
    const path = try owner.socketPathForTest(alloc, home);
    defer alloc.free(path);
    var stop_peer: std.Io.Event = .unset;
    const peer = try std.Thread.spawn(.{}, silentPeer, .{ testing.io, path, &stop_peer });
    defer peer.join();
    defer stop_peer.set(testing.io);
    try waitForSocket(path);

    var woken: u8 = 0;
    const wake: Wake = .{ .context = &woken, .wake = wakeNothing };
    var client = try Client.init(testing.io, alloc, home, false, wake);
    defer client.deinit();

    // The deadline is the only thing that ends the wait for a welcome that
    // never comes: the attempt runs on its own thread so a client that ignores
    // the deadline fails this test instead of hanging it.
    const Attempt = struct {
        client: *Client,
        ready: *std.Io.Event,
        fn attempt(a: @This()) void {
            a.client.ensureReady(300) catch {};
            a.ready.set(testing.io);
        }
    };
    var ready: std.Io.Event = .unset;
    const attempt = try std.Thread.spawn(.{}, Attempt.attempt, .{Attempt{ .client = &client, .ready = &ready }});
    defer attempt.join();
    // On timeout, release the silent peer first so `attempt.join()` cannot block.
    errdefer stop_peer.set(testing.io);
    ready.waitTimeout(testing.io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(1_000) } }) catch return error.WelcomeWaitNeverEnded;
    // It gave up rather than talking to a peer that said nothing.
    try testing.expect(client.stream == null);
}

test "an owner the session starts is reaped once it exits, so none stays a zombie" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "reap");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    const run = try std.Io.Dir.path.join(alloc, &.{ home, owner.run_dir_name });
    defer alloc.free(run);
    try std.Io.Dir.cwd().createDir(testing.io, run, .fromMode(0o700));

    var woken: u8 = 0;
    const wake: Wake = .{ .context = &woken, .wake = wakeNothing };
    var client = try Client.init(testing.io, alloc, home, true, wake);
    defer client.deinit();
    var kept_before: [process_group.max_outliving]std.posix.pid_t = undefined;
    const before = process_group.outlivingForTest(&kept_before);
    if (client.spawn()) |pipe| pipe.close(testing.io);
    // The owner starts on the same fx home and exits on its own: it has no
    // client, so it goes after its grace period.
    var kept_after: [process_group.max_outliving]std.posix.pid_t = undefined;
    const after = process_group.outlivingForTest(&kept_after);
    if (after.len != before.len + 1) return error.OwnerNotKept;
    const pid = for (after) |kept| {
        if (std.mem.findScalar(std.posix.pid_t, before, kept) == null) break kept;
    } else return error.OwnerNotKept;

    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 20_000;
    var kept_now: [process_group.max_outliving]std.posix.pid_t = undefined;
    while (std.mem.findScalar(std.posix.pid_t, process_group.outlivingForTest(&kept_now), pid) != null) {
        if (std.Io.Clock.awake.now(testing.io).toMilliseconds() > deadline) return error.OwnerNeverReaped;
        // Polls for the owner to exit and be reaped, a bounded wait.
        testing.io.sleep(.fromMilliseconds(20), .awake) catch {};
        process_group.reapOutliving();
    }
    // Nothing waits for that process any more: a second wait finds no child,
    // which a zombie would still be.
    const again = std.c.waitpid(@intCast(pid), null, std.c.W.NOHANG);
    try testing.expectEqual(@as(std.c.pid_t, -1), again);
    try testing.expectEqual(std.c.E.CHILD, std.c.errno(again));
}

test "an fx home whose socket path is too long cannot share" {
    const long = "/tmp/xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx/home";
    const alloc = testing.allocator;
    var woken: u8 = 0;
    const wake: Wake = .{ .context = &woken, .wake = wakeNothing };
    try testing.expectError(error.SharingUnavailable, Client.init(testing.io, alloc, long, false, wake));
}

fn countWake(context: *anyopaque) void {
    const woken: *std.atomic.Value(u32) = @ptrCast(@alignCast(context));
    _ = woken.fetchAdd(1, .acq_rel);
}

test "a connect task that finds no owner ends unavailable and wakes the runtime" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "task");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    var woken = std.atomic.Value(u32).init(0);
    var client = try Client.init(testing.io, alloc, home, false, .{ .context = &woken, .wake = countWake });
    defer client.deinit();
    client.startConnect(60);
    try testing.expect(client.isConnecting());
    // A second start while one runs starts nothing.
    client.startConnect(60);
    try testing.expectEqual(@as(?ConnectOutcome, .unavailable), client.awaitConnect());
    try testing.expect(!client.isConnecting());
    try testing.expectEqual(@as(u32, 1), woken.load(.acquire));
    try testing.expectEqual(@as(?ConnectOutcome, null), client.takeConnect());
}

test "closing a client whose connect task waits for an owner returns at once" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "cancel");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    var woken = std.atomic.Value(u32).init(0);
    var client = try Client.init(testing.io, alloc, home, false, .{ .context = &woken, .wake = countWake });
    defer client.deinit();
    client.startConnect(30_000);
    const started = std.Io.Clock.awake.now(testing.io).toMilliseconds();
    client.close();
    try testing.expect(std.Io.Clock.awake.now(testing.io).toMilliseconds() - started < 1_000);
    try testing.expect(!client.isConnecting());
}

/// A peer that takes the client's hello and then says nothing, so the client
/// waits for a welcome that never comes. It sets `listening` once its socket
/// is open and `heard` once the hello came, and holds the connection until
/// the client closes its end. `hello` says the hello really came: on a
/// failure the events are set too, so the test never hangs on them.
const MutePeer = struct {
    listening: std.Io.Event = .unset,
    heard: std.Io.Event = .unset,
    hello: std.atomic.Value(bool) = .init(false),

    fn run(p: *MutePeer, io: std.Io, path: []const u8) void {
        defer {
            p.listening.set(io);
            p.heard.set(io);
        }
        const address = std.Io.net.UnixAddress.init(path) catch return;
        var server = address.listen(io, .{}) catch return;
        defer server.deinit(io);
        p.listening.set(io);
        const stream = server.accept(io) catch return;
        defer stream.close(io);
        var header: [wire.header_bytes]u8 = undefined;
        readExact(io, stream, &header) catch return;
        p.hello.store(true, .release);
        p.heard.set(io);
        var rest: [256]u8 = undefined;
        while (true) {
            var data = [_][]u8{&rest};
            const result = stream.readWithControl(io, &data, &.{}) catch return;
            if (result.data_len == 0) return;
        }
    }
};

/// The longest a close may take while its connect task waits on a peer. The
/// wait looks for a cancel every `cancel_check_ms`, so a close takes about one
/// slice; the bound leaves room for a loaded runner and stays far below the
/// startup deadline that a wait with no cancel check would hold the close for.
const close_budget_ms = 1_000;

test "closing a client whose connect task waits for a welcome that never comes returns within a cancel check" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "mute");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    const run = try std.Io.Dir.path.join(alloc, &.{ home, owner.run_dir_name });
    defer alloc.free(run);
    try std.Io.Dir.cwd().createDir(testing.io, run, .fromMode(0o700));
    const path = try owner.socketPathForTest(alloc, home);
    defer alloc.free(path);
    var peer: MutePeer = .{};
    const peer_thread = try std.Thread.spawn(.{}, MutePeer.run, .{ &peer, testing.io, path });
    defer peer_thread.join();
    peer.listening.waitUncancelable(testing.io);

    var woken = std.atomic.Value(u32).init(0);
    var client = try Client.init(testing.io, alloc, home, false, .{ .context = &woken, .wake = countWake });
    defer client.deinit();
    // The startup wait a session gives an owner, so a close that waits it
    // out shows here as a close of seconds.
    client.startConnect(3_000);
    peer.heard.waitUncancelable(testing.io);
    try testing.expect(peer.hello.load(.acquire));
    const started_ms = io_mod.milliTimestamp();
    client.close();
    const elapsed_ms = io_mod.milliTimestamp() - started_ms;
    testing.expect(elapsed_ms < close_budget_ms) catch |err| {
        std.debug.print("the close took {d} ms against its {d} ms budget\n", .{ elapsed_ms, close_budget_ms });
        return err;
    };
    try testing.expect(!client.isConnecting());
    try testing.expect(client.stream == null);
}

/// How long a stalling peer holds its connection: far past each deadline
/// below, so a read that waits for the peer, not its deadline, shows as one
/// of seconds and still ends.
const stall_hold_ms = 5_000;

/// How far past its deadline a read may end on a loaded runner.
const past_deadline_ms = 1_000;

/// A peer that takes the client's hello, sends the first part of a welcome
/// frame and stalls: one byte of its header, or the header and half its
/// payload. It sets `listening` once its socket is open and `stalled` once it
/// sent its part (or failed, with `sent` false), then holds the connection
/// until the client closes it or `stall_hold_ms` pass.
const StallingPeer = struct {
    part: Part,
    listening: std.Io.Event = .unset,
    stalled: std.Io.Event = .unset,
    sent: std.atomic.Value(bool) = .init(false),

    const Part = enum { header_byte, half_payload };

    fn run(p: *StallingPeer, io: std.Io, path: []const u8) void {
        defer {
            p.listening.set(io);
            p.stalled.set(io);
        }
        const address = std.Io.net.UnixAddress.init(path) catch return;
        var server = address.listen(io, .{}) catch return;
        defer server.deinit(io);
        p.listening.set(io);
        const stream = server.accept(io) catch return;
        defer stream.close(io);
        // The client's hello first: from then on the client reads, so a
        // stall below is one in its read of the welcome.
        var hello: [wire.header_bytes]u8 = undefined;
        readExact(io, stream, &hello) catch return;
        var storage: [256]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&storage);
        const frame = wire.encode(fixed.allocator(), @as(wire.OwnerMessage, .{ .welcome = .{ .owner = 1 } })) catch return;
        const bytes = switch (p.part) {
            .header_byte => 1,
            .half_payload => wire.header_bytes + (frame.len - wire.header_bytes) / 2,
        };
        writeRaw(io, stream.socket.handle, frame[0..bytes]);
        p.sent.store(true, .release);
        p.stalled.set(io);
        // Holds the connection until the client closes it, taking in what
        // the client sends meanwhile, such as its hello.
        const until_ms = io_mod.milliTimestamp() + stall_hold_ms;
        var sink: [256]u8 = undefined;
        while (true) {
            const left_ms = until_ms - io_mod.milliTimestamp();
            if (left_ms <= 0) return;
            var fds = [_]std.posix.pollfd{.{ .fd = stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            const outcome = poll_once.pollOnce(&fds, left_ms) catch return;
            if (outcome != .ready) continue;
            if (std.c.read(stream.socket.handle, &sink, sink.len) <= 0) return;
        }
    }
};

/// A short fx home with its run folder, for a peer at the owner's socket.
fn homeWithRunDir(alloc: Allocator, tag: []const u8) ![]u8 {
    const home = try shortHome(alloc, tag);
    errdefer {
        removeTestDir(home);
        alloc.free(home);
    }
    const run = try std.Io.Dir.path.join(alloc, &.{ home, owner.run_dir_name });
    defer alloc.free(run);
    try std.Io.Dir.cwd().createDir(testing.io, run, .fromMode(0o700));
    return home;
}

fn expectEndedBy(started_ms: i64, deadline_ms: i64, what: []const u8) !void {
    const elapsed_ms = io_mod.milliTimestamp() - started_ms;
    testing.expect(elapsed_ms < deadline_ms + past_deadline_ms) catch |err| {
        std.debug.print("the {s} read took {d} ms against its {d} ms deadline\n", .{ what, elapsed_ms, deadline_ms });
        return err;
    };
}

test "a peek whose owner sends part of a frame and stalls gives up at its deadline" {
    const alloc = testing.allocator;
    for ([_]StallingPeer.Part{ .header_byte, .half_payload }) |part| {
        const home = try homeWithRunDir(alloc, "peek-stall");
        defer {
            removeTestDir(home);
            alloc.free(home);
        }
        const path = try owner.socketPathForTest(alloc, home);
        defer alloc.free(path);
        var peer: StallingPeer = .{ .part = part };
        const peer_thread = try std.Thread.spawn(.{}, StallingPeer.run, .{ &peer, testing.io, path });
        defer peer_thread.join();
        peer.listening.waitUncancelable(testing.io);

        var arena: std.heap.ArenaAllocator = .init(alloc);
        defer arena.deinit();
        const key: share_key.Key = "00112233445566778899aabbccddeeff".*;
        const started_ms = io_mod.milliTimestamp();
        try testing.expectError(error.SharingUnavailable, peek(testing.io, arena.allocator(), home, &.{key}, 500));
        try expectEndedBy(started_ms, 500, @tagName(part));
        try testing.expect(peer.sent.load(.acquire));
    }
}

test "a connect whose owner sends part of its welcome and stalls ends at the startup deadline" {
    const alloc = testing.allocator;
    for ([_]StallingPeer.Part{ .header_byte, .half_payload }) |part| {
        const home = try homeWithRunDir(alloc, "connect-stall");
        defer {
            removeTestDir(home);
            alloc.free(home);
        }
        const path = try owner.socketPathForTest(alloc, home);
        defer alloc.free(path);
        var peer: StallingPeer = .{ .part = part };
        const peer_thread = try std.Thread.spawn(.{}, StallingPeer.run, .{ &peer, testing.io, path });
        defer peer_thread.join();
        peer.listening.waitUncancelable(testing.io);

        var woken = std.atomic.Value(u32).init(0);
        var client = try Client.init(testing.io, alloc, home, false, .{ .context = &woken, .wake = countWake });
        defer client.deinit();
        const started_ms = io_mod.milliTimestamp();
        try testing.expectError(error.SharingUnavailable, client.ensureReady(300));
        try expectEndedBy(started_ms, 300, @tagName(part));
        try testing.expect(peer.sent.load(.acquire));
        try testing.expect(client.stream == null);
    }
}

test "closing a client whose connect task reads a stalled partial welcome returns within a cancel check" {
    const alloc = testing.allocator;
    for ([_]StallingPeer.Part{ .header_byte, .half_payload }) |part| {
        const home = try homeWithRunDir(alloc, "close-stall");
        defer {
            removeTestDir(home);
            alloc.free(home);
        }
        const path = try owner.socketPathForTest(alloc, home);
        defer alloc.free(path);
        var peer: StallingPeer = .{ .part = part };
        const peer_thread = try std.Thread.spawn(.{}, StallingPeer.run, .{ &peer, testing.io, path });
        defer peer_thread.join();
        peer.listening.waitUncancelable(testing.io);

        var woken = std.atomic.Value(u32).init(0);
        var client = try Client.init(testing.io, alloc, home, false, .{ .context = &woken, .wake = countWake });
        defer client.deinit();
        client.startConnect(3_000);
        peer.stalled.waitUncancelable(testing.io);
        try testing.expect(peer.sent.load(.acquire));
        const started_ms = io_mod.milliTimestamp();
        client.close();
        const elapsed_ms = io_mod.milliTimestamp() - started_ms;
        testing.expect(elapsed_ms < close_budget_ms) catch |err| {
            std.debug.print("the close ({s}) took {d} ms against its {d} ms budget\n", .{ @tagName(part), elapsed_ms, close_budget_ms });
            return err;
        };
        try testing.expect(!client.isConnecting());
    }
}

/// A peer that accepts one connection and never reads it, so a large write
/// to it blocks once the socket's buffers are full. It sets `listening` once
/// its socket is open and holds the connection until the client closes it or
/// `stall_hold_ms` pass.
fn deafPeer(io: std.Io, path: []const u8, listening: *std.Io.Event) void {
    defer listening.set(io);
    const address = std.Io.net.UnixAddress.init(path) catch return;
    var server = address.listen(io, .{}) catch return;
    defer server.deinit(io);
    listening.set(io);
    const stream = server.accept(io) catch return;
    defer stream.close(io);
    // No events asked: poll wakes only when the client hangs up.
    const until_ms = io_mod.milliTimestamp() + stall_hold_ms;
    while (true) {
        const left_ms = until_ms - io_mod.milliTimestamp();
        if (left_ms <= 0) return;
        var fds = [_]std.posix.pollfd{.{ .fd = stream.socket.handle, .events = 0, .revents = 0 }};
        const outcome = poll_once.pollOnce(&fds, left_ms) catch return;
        if (outcome == .ready) return;
    }
}

test "a cancel that lands in a write to the owner stays a cancel, so the connect task that writes ends at once" {
    const alloc = testing.allocator;
    const home = try homeWithRunDir(alloc, "deaf");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    const path = try owner.socketPathForTest(alloc, home);
    defer alloc.free(path);
    var listening: std.Io.Event = .unset;
    const peer = try std.Thread.spawn(.{}, deafPeer, .{ testing.io, path, &listening });
    defer peer.join();
    listening.waitUncancelable(testing.io);

    var woken = std.atomic.Value(u32).init(0);
    var client = try Client.init(testing.io, alloc, home, false, .{ .context = &woken, .wake = countWake });
    defer client.deinit();
    const address = try std.Io.net.UnixAddress.init(path);
    const stream = try address.connect(testing.io);
    defer stream.close(testing.io);
    // A hello is a few bytes, which no test can make a socket hold back. A
    // frame of 4 MiB, far past a local socket's buffers on Linux and macOS,
    // blocks the same write until the cancel ends it.
    const arguments = try alloc.alloc(u8, 4 * 1024 * 1024);
    defer alloc.free(arguments);
    @memset(arguments, 'x');
    const Write = struct {
        fn run(c: *Client, s: std.Io.net.Stream, args: []const u8) (Error || std.Io.Cancelable)!void {
            return c.sendOn(s, .{ .call = .{ .key = "00112233445566778899aabbccddeeff".*, .id = 1, .tool = "echo", .arguments = args } });
        }
    };
    var write = try testing.io.concurrent(Write.run, .{ &client, stream, arguments });
    const started_ms = io_mod.milliTimestamp();
    try testing.expectError(error.Canceled, write.cancel(testing.io));
    const elapsed_ms = io_mod.milliTimestamp() - started_ms;
    testing.expect(elapsed_ms < close_budget_ms) catch |err| {
        std.debug.print("the cancelled write took {d} ms against its {d} ms budget\n", .{ elapsed_ms, close_budget_ms });
        return err;
    };
    // A cancel is the task's end, not the connection's.
    try testing.expect(!client.isClosed());
}

test "a registration's frame gives back wiped every block that held the server's environment or client secret" {
    // Safe build modes overwrite every block `free` gives back, so this test
    // tells a wipe from that overwrite only in ReleaseFast and ReleaseSmall builds.
    const ReleaseScan = @import("../shared/testing_allocator.zig").ReleaseScan;
    const alloc = testing.allocator;
    const home = try homeWithRunDir(alloc, "wipe");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    const path = try owner.socketPathForTest(alloc, home);
    defer alloc.free(path);
    var listening: std.Io.Event = .unset;
    const peer = try std.Thread.spawn(.{}, deafPeer, .{ testing.io, path, &listening });
    defer peer.join();
    listening.waitUncancelable(testing.io);
    var scan: ReleaseScan = .{ .needle = "SECRET_MARK" };
    {
        var woken = std.atomic.Value(u32).init(0);
        var client = try Client.init(testing.io, scan.allocator(), home, false, .{ .context = &woken, .wake = countWake });
        defer client.deinit();
        const address = try std.Io.net.UnixAddress.init(path);
        const stream = try address.connect(testing.io);
        defer stream.close(testing.io);
        try client.sendOn(stream, .{ .register = .{
            .key = "00112233445566778899aabbccddeeff".*,
            .config = .{
                .argv = &.{"server"},
                .env = &.{.{ .name = "API_KEY", .value = "SECRET_MARK-env" }},
                .auth = .{ .client_id = "c1", .client_secret = "SECRET_MARK-secret" },
            },
            .ask_form = true,
            .ask_url = true,
        } });
    }
    try scan.expectWiped();
}

/// Welcomes the first client and holds its connection until the client
/// closes it; sets `listening` once its socket is open.
fn welcomeOnce(io: std.Io, path: []const u8, listening: *std.Io.Event) void {
    defer listening.set(io);
    const address = std.Io.net.UnixAddress.init(path) catch return;
    var server = address.listen(io, .{}) catch return;
    defer server.deinit(io);
    listening.set(io);
    const stream = server.accept(io) catch return;
    defer stream.close(io);
    var storage: [256]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&storage);
    const frame = wire.encode(fixed.allocator(), @as(wire.OwnerMessage, .{ .welcome = .{ .owner = 1 } })) catch return;
    writeRaw(io, stream.socket.handle, frame);
    var rest: [256]u8 = undefined;
    while (true) {
        var data = [_][]u8{&rest};
        const result = stream.readWithControl(io, &data, &.{}) catch return;
        if (result.data_len == 0) return;
    }
}

test "a connection whose reader cannot start closes under the lock, and a send on it is refused" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "noreader");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    const run = try std.Io.Dir.path.join(alloc, &.{ home, owner.run_dir_name });
    defer alloc.free(run);
    try std.Io.Dir.cwd().createDir(testing.io, run, .fromMode(0o700));
    const path = try owner.socketPathForTest(alloc, home);
    defer alloc.free(path);
    var listening: std.Io.Event = .unset;
    const peer = try std.Thread.spawn(.{}, welcomeOnce, .{ testing.io, path, &listening });
    defer peer.join();
    listening.waitUncancelable(testing.io);

    // One task at a time: the connect task takes it, so the reader that the
    // welcome starts cannot.
    var threaded: std.Io.Threaded = .init(alloc, .{ .concurrent_limit = .limited(1) });
    defer threaded.deinit();
    const io = threaded.io();
    var woken = std.atomic.Value(u32).init(0);
    var client = try Client.init(io, alloc, home, false, .{ .context = &woken, .wake = countWake });
    defer client.deinit();
    client.startConnect(300);
    try testing.expect(client.isConnecting());
    // The runtime's thread sends while the task connects, as a call does:
    // it never touches the connection the task sets up.
    while (client.takeConnect() == null) {
        try testing.expectError(error.Closed, client.send(.bye));
    }
    try testing.expect(client.stream == null);
    try testing.expect(client.isClosed());
    try testing.expectError(error.Closed, client.send(.bye));
}

test "a peek with no owner is sharing unavailable, and an owner that holds no slot for a key answers not held" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "peek");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const key: share_key.Key = "00112233445566778899aabbccddeeff".*;
    try testing.expectError(error.SharingUnavailable, peek(testing.io, arena.allocator(), home, &.{key}, 500));

    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveOnThread, .{ testing.io, alloc, home, &stop });
    defer {
        stop.store(true, .release);
        thread.join();
    }
    const path = try owner.socketPathForTest(alloc, home);
    defer alloc.free(path);
    try waitForSocket(path);
    const answers = try peek(testing.io, arena.allocator(), home, &.{key}, 5_000);
    try testing.expectEqual(@as(usize, 1), answers.len);
    try testing.expectEqual(key, answers[0].key);
    try testing.expect(!answers[0].held);
}

test "an fx home of 73 bytes can share and one of 74 cannot" {
    const alloc = testing.allocator;
    var woken: u8 = 0;
    const wake: Wake = .{ .context = &woken, .wake = wakeNothing };
    const longest_home: [73]u8 = "/".* ++ @as([72]u8, @splat('h'));
    var client = try Client.init(testing.io, alloc, &longest_home, false, wake);
    try testing.expectEqual(@as(usize, max_socket_path), client.socket_path.len);
    client.deinit();
    const too_long_home: [74]u8 = "/".* ++ @as([73]u8, @splat('h'));
    try testing.expectError(error.SharingUnavailable, Client.init(testing.io, alloc, &too_long_home, false, wake));
}

test "a spawned owner connects right after signaling ready with no retry sleep" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "ready");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    const run_dir = try std.Io.Dir.path.join(alloc, &.{ home, owner.run_dir_name });
    defer alloc.free(run_dir);
    try std.Io.Dir.cwd().createDir(testing.io, run_dir, .fromMode(0o700));
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ home, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "mcp-owner");

    const Harness = struct {
        var mu: std.Io.Mutex = .init;
        var active_gpa: Allocator = undefined;
        var active_home: []const u8 = "";
        var stop_owner = std.atomic.Value(bool).init(false);
        var owner_thread: ?std.Thread = null;
        var ready_write_fd: ?std.posix.fd_t = null;
        var connect_attempts: usize = 0;
        var sleep_count: usize = 0;
        var ready_outcomes: usize = 0;
        var last_outcome: ?Client.ReadyOutcome = null;

        fn spawn(io: std.Io, _: []const u8, write_fd: std.posix.fd_t) void {
            mu.lockUncancelable(io);
            ready_write_fd = write_fd;
            mu.unlock(io);
            stop_owner.store(false, .release);
            owner_thread = std.Thread.spawn(.{}, serveOnThread, .{ io, active_gpa, active_home, &stop_owner }) catch {
                closeReadyFd(io);
                return;
            };
        }

        fn onListening(io: std.Io) void {
            mu.lockUncancelable(io);
            const fd = ready_write_fd;
            ready_write_fd = null;
            mu.unlock(io);
            if (fd) |write_fd| {
                defer _ = std.c.close(write_fd);
                const byte = [_]u8{1};
                _ = std.c.write(write_fd, &byte, 1);
            }
        }

        fn closeReadyFd(io: std.Io) void {
            mu.lockUncancelable(io);
            const fd = ready_write_fd;
            ready_write_fd = null;
            mu.unlock(io);
            if (fd) |write_fd| _ = std.c.close(write_fd);
        }

        fn onConnectAttempt(_: bool) void {
            connect_attempts += 1;
        }

        fn onReadyOutcome(outcome: Client.ReadyOutcome) void {
            ready_outcomes += 1;
            last_outcome = outcome;
        }

        fn onSleep(_: u64) void {
            sleep_count += 1;
        }

        fn cleanup(io: std.Io) void {
            stop_owner.store(true, .release);
            if (owner_thread) |t| t.join();
            owner_thread = null;
            closeReadyFd(io);
        }
    };

    Harness.active_gpa = alloc;
    Harness.active_home = home;
    Harness.ready_write_fd = null;
    Harness.connect_attempts = 0;
    Harness.sleep_count = 0;
    Harness.ready_outcomes = 0;
    Harness.last_outcome = null;
    owner_test_controls.spawn_hook = Harness.spawn;
    owner_test_controls.on_listening_hook = Harness.onListening;
    owner_test_controls.on_connect_attempt = Harness.onConnectAttempt;
    owner_test_controls.on_ready_outcome = Harness.onReadyOutcome;
    owner_test_controls.sleep_ms_hook = Harness.onSleep;
    defer {
        // Join the owner thread before clearing the hooks it reads.
        Harness.cleanup(testing.io);
        owner_test_controls.spawn_hook = null;
        owner_test_controls.on_listening_hook = null;
        owner_test_controls.on_connect_attempt = null;
        owner_test_controls.on_ready_outcome = null;
        owner_test_controls.sleep_ms_hook = null;
    }

    var woken: u8 = 0;
    const wake: Wake = .{ .context = &woken, .wake = wakeNothing };
    var client = try Client.init(testing.io, alloc, home, true, wake);
    defer client.deinit();

    try client.ensureReady(30_000);
    try testing.expect(client.stream != null);
    try testing.expectEqual(@as(usize, 2), Harness.connect_attempts);
    try testing.expectEqual(@as(usize, 0), Harness.sleep_count);
    try testing.expectEqual(@as(usize, 1), Harness.ready_outcomes);
    try testing.expectEqual(@as(?Client.ReadyOutcome, .ready), Harness.last_outcome);

    var trace_file = try std.Io.Dir.openFileAbsolute(testing.io, trace_path, .{});
    defer trace_file.close(testing.io);
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 64 * 1024);
    defer alloc.free(trace);
    const ready_idx = std.mem.find(u8, trace, "event=owner_ready ") orelse return error.MissingReadyTrace;
    const connected_idx = std.mem.find(u8, trace, "owner connected socket=") orelse return error.MissingConnectTrace;
    try testing.expect(connected_idx > ready_idx);
    try testing.expect(std.mem.find(u8, trace, "event=owner_ready_eof") == null);
    try testing.expect(std.mem.find(u8, trace, "event=owner_ready_dropped") == null);
}

test "an owner that exits with LockBusy gives EOF and does not wait for the deadline" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "lockeof");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    const run_dir = try std.Io.Dir.path.join(alloc, &.{ home, owner.run_dir_name });
    defer alloc.free(run_dir);
    try std.Io.Dir.cwd().createDir(testing.io, run_dir, .fromMode(0o700));
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ home, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "mcp-owner");

    var dir: io_mod.VerifiedDir = .{ .dir = try std.Io.Dir.openDirAbsolute(testing.io, run_dir, .{ .iterate = true }) };
    var lock_released = false;
    const build_names = owner.names();
    var held = try io_mod.acquireTimedAdvisoryLock(&dir, &build_names.lock, 0);
    defer {
        if (!lock_released) held.release();
        dir.close();
    }

    const Harness = struct {
        var active_io: std.Io = undefined;
        var active_gpa: Allocator = undefined;
        var active_home: []const u8 = "";
        var eof_observed = std.atomic.Value(bool).init(false);
        var observed_outcome: ?Client.ReadyOutcome = null;
        var busy_err: ?anyerror = null;
        var busy_thread: ?std.Thread = null;
        var mutex: std.Io.Mutex = .init;
        var cond: std.Io.Condition = .init;

        fn spawn(io: std.Io, _: []const u8, ready_write_fd: std.posix.fd_t) void {
            busy_thread = std.Thread.spawn(.{}, runBusyOwner, .{ io, ready_write_fd }) catch {
                _ = std.c.close(ready_write_fd);
                return;
            };
        }

        fn runBusyOwner(io: std.Io, write_fd: std.posix.fd_t) void {
            defer _ = std.c.close(write_fd);
            var stop = std.atomic.Value(bool).init(false);
            owner.serve(io, active_gpa, active_home, &stop, owner.test_client_version) catch |err| {
                busy_err = err;
                return;
            };
        }

        fn onReadyOutcome(outcome: Client.ReadyOutcome) void {
            mutex.lockUncancelable(active_io);
            observed_outcome = outcome;
            eof_observed.store(true, .release);
            cond.broadcast(active_io);
            mutex.unlock(active_io);
        }

        fn cleanup() void {
            if (busy_thread) |t| t.join();
            busy_thread = null;
        }
    };

    Harness.active_io = testing.io;
    Harness.active_gpa = alloc;
    Harness.active_home = home;
    Harness.eof_observed.store(false, .release);
    Harness.observed_outcome = null;
    Harness.busy_err = null;
    owner_test_controls.spawn_hook = Harness.spawn;
    owner_test_controls.on_ready_outcome = Harness.onReadyOutcome;
    defer {
        owner_test_controls.spawn_hook = null;
        owner_test_controls.on_ready_outcome = null;
        Harness.cleanup();
    }

    var stop_real = std.atomic.Value(bool).init(false);
    var real_thread: ?std.Thread = null;
    defer if (real_thread) |t| {
        stop_real.store(true, .release);
        t.join();
    };

    // Releases the lock only after `waitReadyPipe` returns `.eof` so a client
    // that waited for its 30 s deadline would time out instead of connecting.
    const Releaser = struct {
        fn run(
            io: std.Io,
            gpa: Allocator,
            fx_home: []const u8,
            lock_ptr: *io_mod.TimedAdvisoryLock,
            released_flag: *bool,
            stop_flag: *std.atomic.Value(bool),
            thread_slot: *?std.Thread,
        ) void {
            Harness.mutex.lockUncancelable(io);
            const EofObserved = struct {
                pub fn done(_: @This()) bool {
                    return Harness.eof_observed.load(.acquire);
                }
            };
            // Hang guard so a broken client cannot stall the test thread.
            _ = cond_wait.waitUntil(io, &Harness.cond, &Harness.mutex, .{ .duration = .{
                .raw = .fromMilliseconds(10_000),
                .clock = .awake,
            } }, EofObserved{}) catch false;
            Harness.mutex.unlock(io);
            if (!Harness.eof_observed.load(.acquire)) return;
            lock_ptr.release();
            released_flag.* = true;
            thread_slot.* = std.Thread.spawn(.{}, serveOnThread, .{ io, gpa, fx_home, stop_flag }) catch return;
        }
    };

    const releaser = try std.Thread.spawn(
        .{},
        Releaser.run,
        .{ testing.io, alloc, home, &held, &lock_released, &stop_real, &real_thread },
    );
    defer releaser.join();

    var woken: u8 = 0;
    const wake: Wake = .{ .context = &woken, .wake = wakeNothing };
    var client = try Client.init(testing.io, alloc, home, true, wake);
    defer client.deinit();

    try client.ensureReady(30_000);
    try testing.expect(client.stream != null);
    try testing.expect(Harness.eof_observed.load(.acquire));
    try testing.expectEqual(@as(?Client.ReadyOutcome, .eof), Harness.observed_outcome);
    Harness.cleanup();
    try testing.expectEqual(@as(?anyerror, error.LockBusy), Harness.busy_err);

    var trace_file = try std.Io.Dir.openFileAbsolute(testing.io, trace_path, .{});
    defer trace_file.close(testing.io);
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 64 * 1024);
    defer alloc.free(trace);
    const eof_idx = std.mem.find(u8, trace, "event=owner_ready_eof") orelse return error.MissingEofTrace;
    const connected_idx = std.mem.find(u8, trace, "owner connected socket=") orelse return error.MissingConnectTrace;
    try testing.expect(connected_idx > eof_idx);
    try testing.expect(std.mem.find(u8, trace, "event=owner_ready_dropped") == null);
}

test "a round without a fresh spawn probes with growing backoff capped at the deadline" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "backoff");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    const run_dir = try std.Io.Dir.path.join(alloc, &.{ home, owner.run_dir_name });
    defer alloc.free(run_dir);
    try std.Io.Dir.cwd().createDir(testing.io, run_dir, .fromMode(0o700));

    const Harness = struct {
        var fake_now_ms: i64 = 10_000;
        var connect_attempts: usize = 0;
        var sleeps: [8]u64 = undefined;
        var sleep_len: usize = 0;

        fn nowMs() i64 {
            return fake_now_ms;
        }

        fn sleepMs(pause_ms: u64) void {
            if (sleep_len < sleeps.len) {
                sleeps[sleep_len] = pause_ms;
                sleep_len += 1;
            }
            fake_now_ms += @intCast(pause_ms);
        }

        fn onConnectAttempt(_: bool) void {
            connect_attempts += 1;
        }
    };

    Harness.fake_now_ms = 10_000;
    Harness.connect_attempts = 0;
    Harness.sleep_len = 0;
    owner_test_controls.now_ms_hook = Harness.nowMs;
    owner_test_controls.sleep_ms_hook = Harness.sleepMs;
    owner_test_controls.on_connect_attempt = Harness.onConnectAttempt;
    defer {
        owner_test_controls.now_ms_hook = null;
        owner_test_controls.sleep_ms_hook = null;
        owner_test_controls.on_connect_attempt = null;
    }

    var woken: u8 = 0;
    const wake: Wake = .{ .context = &woken, .wake = wakeNothing };
    var client = try Client.init(testing.io, alloc, home, false, wake);
    defer client.deinit();

    try testing.expectError(error.SharingUnavailable, client.ensureReady(60));
    try testing.expectEqual(@as(usize, 5), Harness.connect_attempts);
    try testing.expectEqualSlices(u64, &.{ 5, 10, 20, 25 }, Harness.sleeps[0..Harness.sleep_len]);
}

test "backoff pause doubles from 5 ms and caps at 100 ms" {
    var pause = Client.nextRetryMs(0);
    try testing.expectEqual(@as(u64, 5), pause);
    pause = Client.nextRetryMs(pause);
    try testing.expectEqual(@as(u64, 10), pause);
    pause = Client.nextRetryMs(pause);
    try testing.expectEqual(@as(u64, 20), pause);
    pause = Client.nextRetryMs(pause);
    try testing.expectEqual(@as(u64, 40), pause);
    pause = Client.nextRetryMs(pause);
    try testing.expectEqual(@as(u64, 80), pause);
    pause = Client.nextRetryMs(pause);
    try testing.expectEqual(@as(u64, 100), pause);
    pause = Client.nextRetryMs(pause);
    try testing.expectEqual(@as(u64, 100), pause);
}

test "waitReadyPipe returns eof immediately on POLLNVAL" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "pollnval");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ home, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "mcp-owner");

    var fds: [2]std.c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    _ = std.c.close(fds[1]);
    _ = std.c.close(fds[0]);

    var woken: u8 = 0;
    const wake: Wake = .{ .context = &woken, .wake = wakeNothing };
    var client = try Client.init(testing.io, alloc, home, false, wake);
    defer client.deinit();

    const outcome = client.waitReadyPipe(
        .{ .handle = fds[0], .flags = .{ .nonblocking = false } },
        client.now() + 2_000,
    );
    try testing.expectEqual(Client.ReadyOutcome.eof, outcome);

    var trace_file = try std.Io.Dir.openFileAbsolute(testing.io, trace_path, .{});
    defer trace_file.close(testing.io);
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 64 * 1024);
    defer alloc.free(trace);
    try testing.expect(std.mem.find(u8, trace, "event=owner_ready_eof reason=nval") != null);
    try testing.expect(std.mem.find(u8, trace, "event=owner_ready_dropped") == null);
}

test "ensureReady returns SharingUnavailable and traces owner_ready_dropped when the ready pipe hits its deadline" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "readydrop");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    const run_dir = try std.Io.Dir.path.join(alloc, &.{ home, owner.run_dir_name });
    defer alloc.free(run_dir);
    try std.Io.Dir.cwd().createDir(testing.io, run_dir, .fromMode(0o700));
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ home, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "mcp-owner");

    const Harness = struct {
        var held_write_fd: ?std.posix.fd_t = null;

        fn spawn(_: std.Io, _: []const u8, ready_write_fd: std.posix.fd_t) void {
            held_write_fd = ready_write_fd;
        }

        fn cleanup() void {
            if (held_write_fd) |fd| {
                _ = std.c.close(fd);
                held_write_fd = null;
            }
        }
    };

    Harness.held_write_fd = null;
    owner_test_controls.spawn_hook = Harness.spawn;
    defer {
        owner_test_controls.spawn_hook = null;
        Harness.cleanup();
    }

    var woken: u8 = 0;
    const wake: Wake = .{ .context = &woken, .wake = wakeNothing };
    var client = try Client.init(testing.io, alloc, home, true, wake);
    defer client.deinit();

    try testing.expectError(error.SharingUnavailable, client.ensureReady(300));

    var trace_file = try std.Io.Dir.openFileAbsolute(testing.io, trace_path, .{});
    defer trace_file.close(testing.io);
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 64 * 1024);
    defer alloc.free(trace);
    try testing.expect(std.mem.find(u8, trace, "event=owner_ready_dropped reason=timeout") != null);
    try testing.expect(std.mem.find(u8, trace, "event=owner_ready ") == null);
    try testing.expect(std.mem.find(u8, trace, "event=owner_ready_eof") == null);
}

/// Fails with the time it took when a wait with a 300 ms deadline, under a
/// signal storm, ran for 1 s or more.
fn expectStormWaitEnded(started_ms: i64, what: []const u8) !void {
    const elapsed_ms = io_mod.milliTimestamp() - started_ms;
    testing.expect(elapsed_ms < 1_000) catch |err| {
        std.debug.print("the {s} took {d} ms against its 300 ms deadline\n", .{ what, elapsed_ms });
        return err;
    };
}

test "the wait for a spawned owner's ready byte keeps its deadline while signals interrupt it" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "ready-storm");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    var woken: u8 = 0;
    const wake: Wake = .{ .context = &woken, .wake = wakeNothing };
    var client = try Client.init(testing.io, alloc, home, false, wake);
    defer client.deinit();
    var ends: [2]std.posix.fd_t = undefined;
    if (std.c.pipe(&ends) != 0) return error.PipeFailed;
    defer _ = std.c.close(ends[1]);
    // The wait closes the read end.
    const read_end: std.Io.File = .{ .handle = ends[0], .flags = .{ .nonblocking = false } };

    var storm: signal_storm.Storm = .{};
    try storm.start();
    defer storm.stop();
    const started_ms = io_mod.milliTimestamp();
    try testing.expectEqual(Client.ReadyOutcome.timeout, client.waitReadyPipe(read_end, client.now() + 300));
    try expectStormWaitEnded(started_ms, "ready wait");
}

test "the wait for the owner's welcome keeps its deadline while signals interrupt it" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "welcome-storm");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    var woken: u8 = 0;
    const wake: Wake = .{ .context = &woken, .wake = wakeNothing };
    var client = try Client.init(testing.io, alloc, home, false, wake);
    defer client.deinit();
    var handles: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &handles) != 0) return error.SocketPairFailed;
    defer for (handles) |fd| {
        _ = std.c.close(fd);
    };
    // An owner that took the hello and never answers.
    const stream: std.Io.net.Stream = .{ .socket = .{ .handle = handles[0], .address = .{ .ip4 = .loopback(0) } } };

    var storm: signal_storm.Storm = .{};
    try storm.start();
    defer storm.stop();
    const started_ms = io_mod.milliTimestamp();
    try testing.expectError(error.SharingUnavailable, waitReadable(testing.io, stream, client.now() + 300));
    try expectStormWaitEnded(started_ms, "welcome wait");
}
