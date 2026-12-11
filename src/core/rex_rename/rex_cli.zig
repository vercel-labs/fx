//! Runs the `rex` command for the session rename. Every call has a deadline
//! and a cancel flag. Each child leads its own process group, and every exit
//! path kills that group and reaps the child before the call returns. While
//! the kernel collects fx's children itself, it reaps the child, and the
//! group is killed only while the child runs (`killGroup`).

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const process_group = @import("../shared/process_group.zig");
const testing_close_hold = @import("../shared/testing_close_hold.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const process_tree = @import("../execution/process_tree.zig");

/// A `rex` call talks to a local socket; a slower one is treated as failed.
pub const default_deadline_ms: u64 = 5000;

const trace_scope = "rex_rename";
const poll_step_ms: u64 = 20;
const read_buf_bytes = 4096;
const max_argv = 8;

pub const Cli = struct {
    rex_path: []const u8,
    deadline_ms: u64 = default_deadline_ms,
    cancel: *const std.atomic.Value(bool),

    /// Runs `rex <args>` and returns its stdout when it exits 0 and the
    /// output fits in `out`. Null otherwise. The result points into `out`.
    pub fn capture(self: *const Cli, args: []const []const u8, out: []u8) ?[]const u8 {
        var argv_buf: [max_argv][]const u8 = undefined;
        if (args.len + 1 > argv_buf.len) return null;
        argv_buf[0] = self.rex_path;
        @memcpy(argv_buf[1 .. args.len + 1], args);
        return self.run(argv_buf[0 .. args.len + 1], out);
    }

    fn run(self: *const Cli, argv: []const []const u8, out: []u8) ?[]const u8 {
        if (self.cancel.load(.acquire)) return null;
        const io = io_mod.getIo();
        const spawned = process_group.spawn(io, .{
            .argv = argv,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
            .pgid = 0,
        }, .{}) catch |err| {
            traceFailure("spawn", err);
            return null;
        };
        var child = spawned.child;
        defer reap(io, &child, spawned.slot);

        const pid = child.id orelse return null;
        const stdout = child.stdout orelse return null;
        const budget_ms: i64 = std.math.cast(i64, self.deadline_ms) orelse std.math.maxInt(i64);
        var watch: Watch = .{
            .pid = pid,
            .deadline_at_ms = io_mod.awakeMilliTimestamp() +| budget_ms,
            .cancel = self.cancel,
        };
        var watcher = startWatch(io, &watch) catch |err| {
            traceFailure("watch task", err);
            return null;
        };
        const bytes = readBounded(io, stdout, out);
        // Output over the cap or a failed read ends the call now.
        if (bytes == null) killGroup(pid);
        // The watcher still enforces the deadline and the cancel flag while
        // the child finishes after closing its output. The child stays
        // uncollected, so its group id stays reserved for the kill below.
        waitForExit(pid);
        watch.done.store(true, .release);
        watcher.await(io);

        // Anything the child left running in its group goes with it.
        killGroup(pid);
        const captured = bytes orelse return null;
        if (process_tree.kernelCollectsExitedChildren()) {
            // The kernel collected the child, and its exit code with it.
            debug_trace.logf(trace_scope, "rex call failed step=exit reason=kernel_collects_children", .{});
            return null;
        }
        const term = child.wait(io) catch |err| {
            traceFailure("wait", err);
            return null;
        };
        return switch (term) {
            .exited => |code| if (code == 0) captured else blk: {
                debug_trace.logf(trace_scope, "rex call failed step=exit code={d}", .{code});
                break :blk null;
            },
            .signal, .stopped, .unknown => blk: {
                debug_trace.logf(trace_scope, "rex call failed step=exit reason=signal", .{});
                break :blk null;
            },
        };
    }
};

/// Kills the child's process group when the deadline passes or the cancel
/// flag turns true. It runs as its own task, and the caller awaits it before
/// the group is killed again, so no pid is signalled after it was reaped.
const Watch = struct {
    pid: std.process.Child.Id,
    deadline_at_ms: i64,
    cancel: *const std.atomic.Value(bool),
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *Watch) void {
        while (!self.done.load(.acquire)) {
            if (self.cancel.load(.acquire) or io_mod.awakeMilliTimestamp() >= self.deadline_at_ms) {
                killGroup(self.pid);
                return;
            }
            // A blocked read has no deadline of its own, so the watcher checks
            // the clock and the cancel flag in short steps.
            io_mod.sleep(poll_step_ms * std.time.ns_per_ms);
        }
    }
};

/// Starts the call's watch. A test can make the start fail, as a lack of
/// threads does.
fn startWatch(io: std.Io, watch: *Watch) std.Io.ConcurrentError!std.Io.Future(void) {
    if (builtin.is_test and test_watch_start_fails) return error.ConcurrencyUnavailable;
    return io.concurrent(Watch.run, .{watch});
}

/// Waits until `pid` has exited, and leaves it for `child.wait` to collect.
/// When the wait cannot run, the group is killed so `child.wait` returns.
fn waitForExit(pid: std.process.Child.Id) void {
    _ = process_tree.waitUntilExitedUncollected(pid) catch |err| {
        traceFailure("wait for exit", err);
        killGroup(pid);
    };
}

/// Kills every process in the group that the child leads. The child was
/// spawned with `pgid = 0`, so the group id is the child's pid, but only while
/// fx holds the child or the child still runs. Once the kernel has collected
/// an exited child itself (an inherited ignored SIGCHLD) and its group is
/// empty, the pid can name another program's group, which fx cannot tell
/// from this one, so the group is left alone.
fn killGroup(pid: std.process.Child.Id) void {
    if (!process_tree.childHeldUntilCollected(pid) and !process_tree.childIsRunning(pid)) {
        debug_trace.logf(trace_scope, "rex group kill skipped pid={d} reason=leader_not_held", .{pid});
        return;
    }
    if (builtin.is_test) if (test_signal_sent) |hook| hook(.group, pid);
    std.posix.kill(-pid, std.posix.SIG.KILL) catch |err| switch (err) {
        // The group is gone. macOS returns EPERM for a group whose only
        // member has exited but is not reaped yet.
        error.ProcessNotFound, error.PermissionDenied => {},
        else => traceFailure("kill group", err),
    };
}

/// Ends the call's process group, ends the child's listing at the process
/// door, then reaps the child. The group goes first, so a close that waits
/// for the door to empty finds no process of the call left
/// (`tests/tla/recovery/HeadlessClose.tla` CloseStop). A child that was
/// already waited for has no id, so its pid is not signalled once it is free.
/// While the kernel collects fx's children, std's `kill` and `wait` find no
/// child, and `kill` sends SIGTERM to a pid that may be free, so the child is
/// only given up.
fn reap(io: std.Io, child: *std.process.Child, slot: process_group.Slot) void {
    const pid = child.id orelse {
        process_group.release(slot);
        return;
    };
    killGroup(pid);
    process_group.release(slot);
    if (process_tree.kernelCollectsExitedChildren()) return forget(io, child);
    if (builtin.is_test) if (test_signal_sent) |hook| hook(.leader, pid);
    child.kill(io);
}

/// Gives up a child that the kernel collects itself: closes its pipes and
/// drops its id, so nothing waits for its pid or signals it later.
fn forget(io: std.Io, child: *std.process.Child) void {
    debug_trace.logf(trace_scope, "rex child given up pid={d} reason=kernel_collects_children", .{child.id.?});
    if (child.stdin) |file| file.close(io);
    if (child.stdout) |file| file.close(io);
    if (child.stderr) |file| file.close(io);
    child.stdin = null;
    child.stdout = null;
    child.stderr = null;
    child.id = null;
}

/// What `test_signal_sent` reports.
const Sent = enum {
    /// SIGKILL to the child's process group.
    group,
    /// std's `Child.kill`, which sends SIGTERM to the child's pid.
    leader,
};

/// Test builds only: a test sets it to see each signal a call sends, with the
/// child's pid.
var test_signal_sent: if (builtin.is_test) ?*const fn (Sent, std.process.Child.Id) void else void =
    if (builtin.is_test) null else {};

/// Test builds only: a test sets it to make the call's watch fail to start.
var test_watch_start_fails: if (builtin.is_test) bool else void = if (builtin.is_test) false else {};

/// Reads at most `out.len` bytes. Null when the output is longer, or on a read error.
fn readBounded(io: std.Io, file: std.Io.File, out: []u8) ?[]const u8 {
    var read_buf: [read_buf_bytes]u8 = undefined;
    var reader = file.readerStreaming(io, &read_buf);
    const got = reader.interface.readSliceShort(out) catch |err| {
        traceFailure("read", err);
        return null;
    };
    if (got < out.len) return out[0..got];
    _ = reader.interface.takeByte() catch |err| switch (err) {
        error.EndOfStream => return out[0..got],
        else => {
            traceFailure("read", err);
            return null;
        },
    };
    debug_trace.logf(trace_scope, "rex output over the cap bytes={d}", .{out.len});
    return null;
}

fn traceFailure(step: []const u8, err: anyerror) void {
    debug_trace.logf(trace_scope, "rex call failed step={s} error={s}", .{ step, @errorName(err) });
}

const testing = std.testing;
const testing_fifo = @import("../shared/testing_fifo.zig");

/// A fake `rex` script in its own tmp folder.
const Fake = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    rex_path: []const u8,

    fn create(script: []const u8) !Fake {
        const io = io_mod.getIo();
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer arena.deinit();
        try tmp.dir.writeFile(io, .{ .sub_path = "rex", .data = script });
        try tmp.dir.setFilePermissions(io, "rex", std.Io.File.Permissions.fromMode(0o755), .{});
        const root = try io_mod.dirRealpathAlloc(arena.allocator(), tmp.dir, ".");
        const rex_path = try std.Io.Dir.path.join(arena.allocator(), &.{ root, "rex" });
        return .{ .tmp = tmp, .arena = arena, .rex_path = rex_path };
    }

    fn deinit(self: *Fake) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    /// The absolute path of `name` in the fake's folder.
    fn join(self: *Fake, name: []const u8) ![:0]const u8 {
        const dir = std.Io.Dir.path.dirname(self.rex_path).?;
        return std.Io.Dir.path.joinZ(self.arena.allocator(), &.{ dir, name });
    }

    fn writeRex(self: *Fake, script: []const u8) !void {
        const io = io_mod.getIo();
        try self.tmp.dir.writeFile(io, .{ .sub_path = "rex", .data = script });
        try self.tmp.dir.setFilePermissions(io, "rex", std.Io.File.Permissions.fromMode(0o755), .{});
    }
};

/// Ignores SIGCHLD, as a parent that ignores it leaves fx, until `restore`.
/// The kernel then collects each exited child itself.
const IgnoredChildSignal = struct {
    previous: std.posix.Sigaction,

    fn begin() IgnoredChildSignal {
        const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
        var previous: std.posix.Sigaction = undefined;
        std.posix.sigaction(std.posix.SIG.CHLD, &ignore, &previous);
        return .{ .previous = previous };
    }

    fn restore(self: *const IgnoredChildSignal) void {
        std.posix.sigaction(std.posix.SIG.CHLD, &self.previous, null);
    }
};

/// Counts the signals that calls send, by kind, while armed.
const SentSignals = struct {
    var group: std.atomic.Value(usize) = .init(0);
    var leader: std.atomic.Value(usize) = .init(0);

    fn arm() void {
        group.store(0, .seq_cst);
        leader.store(0, .seq_cst);
        test_signal_sent = &record;
    }

    fn disarm() void {
        test_signal_sent = null;
    }

    fn record(sent: Sent, _: std.process.Child.Id) void {
        switch (sent) {
            .group => _ = group.fetchAdd(1, .seq_cst),
            .leader => _ = leader.fetchAdd(1, .seq_cst),
        }
    }
};

/// The read end of a FIFO that a process of the fake rex holds open for as
/// long as it lives, so the FIFO's end is that process's death. The process
/// writes one byte first, which shows that it holds the FIFO.
const Holder = struct {
    fd: std.posix.fd_t,

    fn open(path: [:0]const u8) !Holder {
        try testing_fifo.makeFifo(path);
        // The open does not wait for a writer; the reads below do.
        const fd = std.c.open(path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true });
        if (fd < 0) return error.TestFifoOpenFailed;
        errdefer _ = std.c.close(fd);
        if (std.c.fcntl(fd, std.c.F.SETFL, @as(c_int, 0)) != 0) return error.TestFifoOpenFailed;
        return .{ .fd = fd };
    }

    fn close(self: Holder) void {
        _ = std.c.close(self.fd);
    }

    /// Blocks until the holder has ended, and returns how long that took in
    /// milliseconds. The holder's own sleep bounds the wait.
    fn waitGone(self: Holder) !i64 {
        var byte: [1]u8 = undefined;
        if (try std.posix.read(self.fd, &byte) != 1) return error.TestHolderNeverStarted;
        const started = io_mod.awakeMilliTimestamp();
        if (try std.posix.read(self.fd, &byte) != 0) return error.TestHolderWroteMore;
        return io_mod.awakeMilliTimestamp() - started;
    }
};

test "a rex call returns its output only when rex exits 0" {
    var cancel: std.atomic.Value(bool) = .init(false);
    var ok = try Fake.create("#!/bin/sh\nprintf '%s|' \"$@\"\n");
    defer ok.deinit();
    var out: [256]u8 = undefined;
    const cli: Cli = .{ .rex_path = ok.rex_path, .cancel = &cancel };
    try testing.expectEqualStrings("session|rename|--|block:1|a b|", cli.capture(&.{ "session", "rename", "--", "block:1", "a b" }, &out).?);

    var failing = try Fake.create("#!/bin/sh\necho partial\nexit 1\n");
    defer failing.deinit();
    const bad: Cli = .{ .rex_path = failing.rex_path, .cancel = &cancel };
    try testing.expect(bad.capture(&.{"ls"}, &out) == null);

    const missing: Cli = .{ .rex_path = "/nonexistent/fx-test/rex", .cancel = &cancel };
    try testing.expect(missing.capture(&.{"ls"}, &out) == null);
}

test "a rex call that prints more than the cap is refused" {
    var cancel: std.atomic.Value(bool) = .init(false);
    var fake = try Fake.create("#!/bin/sh\nprintf '0123456789'\n");
    defer fake.deinit();
    var out: [4]u8 = undefined;
    const cli: Cli = .{ .rex_path = fake.rex_path, .cancel = &cancel };
    try testing.expect(cli.capture(&.{"ls"}, &out) == null);
}

test "a rex call that hangs past its deadline is killed with its group" {
    var cancel: std.atomic.Value(bool) = .init(false);
    // The child keeps stdout open in a grandchild, so only a group kill ends the read.
    var fake = try Fake.create("#!/bin/sh\nsleep 30 &\nsleep 30\n");
    defer fake.deinit();
    var out: [64]u8 = undefined;
    const cli: Cli = .{ .rex_path = fake.rex_path, .cancel = &cancel, .deadline_ms = 200 };
    const started = io_mod.awakeMilliTimestamp();
    try testing.expect(cli.capture(&.{"ls"}, &out) == null);
    try testing.expect(io_mod.awakeMilliTimestamp() - started < 10_000);
}

test "a rex call that closes its output and exits 0 soon after succeeds" {
    var cancel: std.atomic.Value(bool) = .init(false);
    var fake = try Fake.create("#!/bin/sh\nprintf ok\nexec >&-\nsleep 0.05\nexit 0\n");
    defer fake.deinit();
    var out: [64]u8 = undefined;
    const cli: Cli = .{ .rex_path = fake.rex_path, .cancel = &cancel };
    try testing.expectEqualStrings("ok", cli.capture(&.{"ls"}, &out).?);
}

test "a rex call that closes its output and then hangs is killed at its deadline" {
    var cancel: std.atomic.Value(bool) = .init(false);
    var fake = try Fake.create("#!/bin/sh\nprintf ok\nexec >&-\nsleep 30\n");
    defer fake.deinit();
    var out: [64]u8 = undefined;
    const cli: Cli = .{ .rex_path = fake.rex_path, .cancel = &cancel, .deadline_ms = 200 };
    const started = io_mod.awakeMilliTimestamp();
    try testing.expect(cli.capture(&.{"ls"}, &out) == null);
    try testing.expect(io_mod.awakeMilliTimestamp() - started < 10_000);
}

test "a rex call that exits ends what it left running in its group" {
    var cancel: std.atomic.Value(bool) = .init(false);
    var fake = try Fake.create("");
    defer fake.deinit();
    const alive = try fake.join("alive");
    var holder = try Holder.open(alive);
    defer holder.close();
    // The sleep stays in the call's group after rex exits, and only it holds the FIFO then.
    const script = try fake.arena.allocator().print(
        "#!/bin/sh\nexec 3>\"{s}\"\nsleep 30 >/dev/null 2>&1 &\nprintf x >&3\nprintf ok\n",
        .{alive},
    );
    try fake.writeRex(script);
    var out: [64]u8 = undefined;
    const cli: Cli = .{ .rex_path = fake.rex_path, .cancel = &cancel };
    try testing.expectEqualStrings("ok", cli.capture(&.{"ls"}, &out).?);
    try testing.expect(try holder.waitGone() < 10_000);
}

test "a rex call never signals its group once the kernel collected its leader" {
    var cancel: std.atomic.Value(bool) = .init(false);
    var fake = try Fake.create("#!/bin/sh\nprintf ok\n");
    defer fake.deinit();
    var out: [64]u8 = undefined;
    const cli: Cli = .{ .rex_path = fake.rex_path, .cancel = &cancel };
    SentSignals.arm();
    defer SentSignals.disarm();
    const ignored = IgnoredChildSignal.begin();
    defer ignored.restore();
    // The exit code went with the leader, so the call has no result.
    try testing.expect(cli.capture(&.{"ls"}, &out) == null);
    try testing.expectEqual(@as(usize, 0), SentSignals.group.load(.seq_cst));
    try testing.expectEqual(@as(usize, 0), SentSignals.leader.load(.seq_cst));
}

test "a rex call sends no signal to its leader's pid once the kernel collected the leader" {
    var cancel: std.atomic.Value(bool) = .init(false);
    // Output over the cap ends the call before it collects the leader.
    var fake = try Fake.create("#!/bin/sh\nprintf '0123456789'\n");
    defer fake.deinit();
    var out: [4]u8 = undefined;
    const cli: Cli = .{ .rex_path = fake.rex_path, .cancel = &cancel };
    SentSignals.arm();
    defer SentSignals.disarm();
    const ignored = IgnoredChildSignal.begin();
    defer ignored.restore();
    try testing.expect(cli.capture(&.{"ls"}, &out) == null);
    try testing.expectEqual(@as(usize, 0), SentSignals.leader.load(.seq_cst));
}

test "a rex call that hangs while the kernel collects fx's children is killed with its group at its deadline" {
    var cancel: std.atomic.Value(bool) = .init(false);
    // The child keeps stdout open in a grandchild, so only a group kill ends the read.
    var fake = try Fake.create("#!/bin/sh\nsleep 30 &\nsleep 30\n");
    defer fake.deinit();
    var out: [64]u8 = undefined;
    const cli: Cli = .{ .rex_path = fake.rex_path, .cancel = &cancel, .deadline_ms = 200 };
    SentSignals.arm();
    defer SentSignals.disarm();
    const ignored = IgnoredChildSignal.begin();
    defer ignored.restore();
    const started = io_mod.awakeMilliTimestamp();
    try testing.expect(cli.capture(&.{"ls"}, &out) == null);
    try testing.expect(io_mod.awakeMilliTimestamp() - started < 10_000);
    try testing.expect(SentSignals.group.load(.seq_cst) >= 1);
}

/// Records, at each group kill, whether the process door still listed the child.
const KillWhileListed = struct {
    var kills: std.atomic.Value(usize) = .init(0);
    var unlisted_kills: std.atomic.Value(usize) = .init(0);
    var pid: std.atomic.Value(std.process.Child.Id) = .init(0);

    fn arm() void {
        kills.store(0, .seq_cst);
        unlisted_kills.store(0, .seq_cst);
        pid.store(0, .seq_cst);
        test_signal_sent = &record;
    }

    fn disarm() void {
        test_signal_sent = null;
    }

    fn record(sent: Sent, child: std.process.Child.Id) void {
        if (sent != .group) return;
        pid.store(child, .seq_cst);
        _ = kills.fetchAdd(1, .seq_cst);
        if (process_group.stopOfListedForTest(child) == null) _ = unlisted_kills.fetchAdd(1, .seq_cst);
    }
};

test "a rex call that fails after its start keeps its child listed until its group is killed" {
    var cancel: std.atomic.Value(bool) = .init(false);
    var fake = try Fake.create("#!/bin/sh\nexec sleep 30\n");
    defer fake.deinit();
    var out: [64]u8 = undefined;
    const cli: Cli = .{ .rex_path = fake.rex_path, .cancel = &cancel };
    test_watch_start_fails = true;
    defer test_watch_start_fails = false;
    KillWhileListed.arm();
    defer KillWhileListed.disarm();
    try testing.expect(cli.capture(&.{"ls"}, &out) == null);
    try testing.expect(KillWhileListed.kills.load(.seq_cst) >= 1);
    try testing.expectEqual(@as(usize, 0), KillWhileListed.unlisted_kills.load(.seq_cst));
    try testing.expect(process_group.stopOfListedForTest(KillWhileListed.pid.load(.seq_cst)) == null);
}

test "a cancelled rex call does not start" {
    var cancel: std.atomic.Value(bool) = .init(true);
    var fake = try Fake.create("#!/bin/sh\necho ran\n");
    defer fake.deinit();
    var out: [64]u8 = undefined;
    const cli: Cli = .{ .rex_path = fake.rex_path, .cancel = &cancel };
    try testing.expect(cli.capture(&.{"ls"}, &out) == null);
}

test "a rex call holds at the process door once a close saved" {
    var fake = try Fake.create("#!/bin/sh\nexit 0\n");
    defer fake.deinit();
    const Call = struct {
        fn run(rex_path: []const u8) void {
            var cancel: std.atomic.Value(bool) = .init(false);
            var out: [64]u8 = undefined;
            const cli: Cli = .{ .rex_path = rex_path, .cancel = &cancel };
            _ = cli.capture(&.{"ls"}, &out);
        }
    };
    try testing.expect(try testing_close_hold.heldAfterSave(Call.run, .{fake.rex_path}));
}
