//! Runs the `rex` command for the session rename. Every call has a deadline
//! and a cancel flag. Each child leads its own process group, and every exit
//! path kills that group and reaps the child before the call returns. While
//! the kernel collects fx's children itself, it reaps the child, and the
//! group is killed only while the child's pid still names it (`killGroup`).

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
        const deadline_at_ms = io_mod.awakeMilliTimestamp() +| budget_ms;
        var watch: Watch = .{
            .pid = pid,
            .deadline_at_ms = deadline_at_ms,
            .cancel = self.cancel,
        };
        var watcher = startWatch(io, &watch) catch |err| {
            traceFailure("watch task", err);
            return null;
        };
        const bytes = readBounded(stdout, out, deadline_at_ms, self.cancel);
        // Output over the cap, a failed read, the deadline, or a cancel ends
        // the call now.
        if (bytes == null) killGroup(pid);
        // The watcher still enforces the deadline and the cancel flag while
        // the child finishes after closing its output. The child stays
        // uncollected, so its group id stays reserved for the kill below.
        waitForExit(pid, deadline_at_ms, self.cancel);
        watch.done.store(true, .release);
        watcher.await(io);

        // Anything the child left running in its group goes with it.
        killGroup(pid);
        const captured = bytes orelse return null;
        // Not std's wait: the child's listing ends before it is collected.
        const reaped = process_group.reapIfExited(&child, spawned.slot) catch {
            // The kernel collected the child, and its exit code with it.
            debug_trace.logf(trace_scope, "rex call failed step=exit reason=kernel_collected", .{});
            return null;
        };
        // Still running after the wait gave up: the deferred reap kills it.
        const term = reaped orelse return null;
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
/// flag turns true. The read ends by itself then (`readBounded`), so the kill
/// only ends what the call left running, and a child that closed its output
/// and hangs. It runs as its own task, and the caller awaits it before the
/// group is killed again, so no pid is signalled after it was reaped.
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
            // A child that closed its output can hang after the read ended, so
            // the watcher checks the clock and the cancel flag in short steps
            // until the child has exited.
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

/// Waits until `pid` has exited, and leaves it for the call to collect.
/// When the wait cannot run, the group is killed so the child exits.
/// While the kernel collects fx's children, it looks at the child in steps
/// instead (`waitWhileRunning`).
fn waitForExit(pid: std.process.Child.Id, deadline_at_ms: i64, cancel: *const std.atomic.Value(bool)) void {
    if (process_tree.kernelCollectsExitedChildren()) return waitWhileRunning(pid, deadline_at_ms, cancel);
    _ = process_tree.waitUntilExitedUncollected(pid) catch |err| {
        traceFailure("wait for exit", err);
        killGroup(pid);
    };
}

/// How long a step-by-step wait gives the child to go after its group was
/// killed. The kernel collects it after SIGKILL either way.
const leader_exit_grace_ms: i64 = 200;

/// How a step-by-step wait for the child ended.
const WaitEnd = enum { exited, deadline, cancel };

/// Waits while `pid` runs, for as long as the call may last. While the kernel
/// collects fx's children, macOS answers a blocking wait for one child only
/// once every child of fx has ended, so the child is looked at every
/// `poll_step_ms` instead. On the deadline or a cancel the group is killed,
/// which the guard allows while the child runs, and the child gets
/// `leader_exit_grace_ms` to go.
fn waitWhileRunning(pid: std.process.Child.Id, deadline_at_ms: i64, cancel: *const std.atomic.Value(bool)) void {
    const end = stepWhileRunning(pid, deadline_at_ms, cancel);
    if (end == .exited) return;
    debug_trace.logf(trace_scope, "rex call failed step=wait for exit reason={s}", .{@tagName(end)});
    killGroup(pid);
    _ = stepWhileRunning(pid, io_mod.awakeMilliTimestamp() +| leader_exit_grace_ms, null);
}

/// Looks at `pid` every `poll_step_ms` until it has exited, `until_ms` passes,
/// or `cancel` turns true.
fn stepWhileRunning(pid: std.process.Child.Id, until_ms: i64, cancel: ?*const std.atomic.Value(bool)) WaitEnd {
    while (process_tree.childIsRunning(pid)) {
        if (cancel) |flag| if (flag.load(.acquire)) return .cancel;
        if (io_mod.awakeMilliTimestamp() >= until_ms) return .deadline;
        io_mod.sleep(poll_step_ms * std.time.ns_per_ms);
    }
    return .exited;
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

/// Ends the call's process group while the child is listed, then ends the
/// child's listing and reaps it (`process_group.killAndReap`). The group goes
/// first, so a close that waits for the door to empty finds no process of the
/// call left (`tests/tla/recovery/HeadlessClose.tla` CloseStop). A child that
/// was already collected has no id, and one the kernel collected itself is
/// only given up, so no pid is signalled once it is free.
fn reap(io: std.Io, child: *std.process.Child, slot: process_group.Slot) void {
    if (child.id) |pid| killGroup(pid);
    process_group.killAndReap(child, slot, trace_scope);
    process_group.closePipes(io, child);
}

/// What `test_signal_sent` reports.
const Sent = enum {
    /// SIGKILL to the child's process group.
    group,
};

/// Test builds only: a test sets it to see each signal a call sends, with the
/// child's pid.
var test_signal_sent: if (builtin.is_test) ?*const fn (Sent, std.process.Child.Id) void else void =
    if (builtin.is_test) null else {};

/// Test builds only: a test sets it to make the call's watch fail to start.
var test_watch_start_fails: if (builtin.is_test) bool else void = if (builtin.is_test) false else {};

/// Reads at most `out.len` bytes. Null when the output is longer, on a read
/// error, or when the deadline passes or the cancel flag turns true first. The
/// read ends by itself then, so a process that keeps the output open cannot
/// hold the call, not even one that no group kill may reach. It waits for the
/// output in steps of at most `poll_step_ms` and reads only what poll
/// reported, so no read blocks.
fn readBounded(
    file: std.Io.File,
    out: []u8,
    deadline_at_ms: i64,
    cancel: *const std.atomic.Value(bool),
) ?[]const u8 {
    var got: usize = 0;
    var spare: [1]u8 = undefined;
    while (true) {
        if (cancel.load(.acquire)) {
            debug_trace.logf(trace_scope, "rex call failed step=read reason=cancel", .{});
            return null;
        }
        const left_ms = deadline_at_ms - io_mod.awakeMilliTimestamp();
        if (left_ms <= 0) {
            debug_trace.logf(trace_scope, "rex call failed step=read reason=deadline", .{});
            return null;
        }
        var fds = [_]std.posix.pollfd{.{ .fd = file.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        const step_ms: i32 = @intCast(@min(left_ms, @as(i64, poll_step_ms)));
        const ready = std.posix.poll(&fds, step_ms) catch |err| {
            traceFailure("read", err);
            return null;
        };
        if (ready == 0) continue;
        // Output, its end, or an error waits, so the read returns at once.
        // Once `out` is full, one more byte shows that the output is longer.
        const room = if (got < out.len) out[got..] else spare[0..];
        const count = std.posix.read(file.handle, room) catch |err| {
            traceFailure("read", err);
            return null;
        };
        if (count == 0) return out[0..got];
        if (got == out.len) {
            debug_trace.logf(trace_scope, "rex output over the cap bytes={d}", .{out.len});
            return null;
        }
        got += count;
    }
}

fn traceFailure(step: []const u8, err: anyerror) void {
    debug_trace.logf(trace_scope, "rex call failed step={s} error={s}", .{ step, @errorName(err) });
}

const testing = std.testing;
const testing_fifo = @import("../shared/testing_fifo.zig");
const testing_pid = @import("../shared/testing_pid.zig");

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

    /// Reads a pid that the fake script wrote into `name`.
    fn readPid(self: *Fake, name: []const u8) !std.posix.pid_t {
        const text = try self.tmp.dir.readFileAlloc(io_mod.getIo(), name, self.arena.allocator(), .limited(64));
        return testing_pid.parse(text);
    }
};

/// How long past its deadline, or its cancel, a call may take to end.
const end_margin_ms: i64 = 2000;

/// Runs one call on a thread of its own, so a test can bound its wait for the
/// call and fail, instead of hanging, when the call blocks.
const BoundedCall = struct {
    cli: *const Cli,
    out: [64]u8 = undefined,
    result: ?[]const u8 = null,
    done: std.Io.Event = .unset,
    task: std.Io.Future(void) = undefined,

    fn start(self: *BoundedCall) !void {
        self.task = try io_mod.getIo().concurrent(run, .{self});
    }

    /// Waits for the call to end.
    fn finish(self: *BoundedCall) void {
        self.task.await(io_mod.getIo());
    }

    fn run(self: *BoundedCall) void {
        self.result = self.cli.capture(&.{"ls"}, &self.out);
        self.done.set(io_mod.getIo());
    }

    /// Whether the call has ended within `limit_ms`. A wait that wakes early
    /// without the event does not end the limit.
    fn endsWithin(self: *BoundedCall, limit_ms: i64) bool {
        const until_ms = io_mod.awakeMilliTimestamp() + limit_ms;
        while (!self.done.isSet()) {
            const left_ms = until_ms - io_mod.awakeMilliTimestamp();
            if (left_ms <= 0) return false;
            self.done.waitTimeout(io_mod.getIo(), .{ .duration = .{
                .clock = .awake,
                .raw = .fromMilliseconds(left_ms),
            } }) catch |err| switch (err) {
                error.Timeout => continue,
                error.Canceled => return false,
            };
        }
        return true;
    }
};

/// Blocks until the fake rex writes a line into the FIFO at `path`. The guard
/// ends the wait after its bound, so a script that never writes fails the test.
fn waitForLine(path: [:0]const u8) !void {
    var guard: testing_fifo.WriterGuard = .{};
    try guard.start(path);
    defer guard.finish();
    // The open waits for the script to open its end.
    const fd = std.c.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return error.TestFifoOpenFailed;
    defer _ = std.c.close(fd);
    var byte: [1]u8 = undefined;
    while (true) {
        if (try std.posix.read(fd, &byte) == 0) return error.TestFifoEndedEarly;
        if (byte[0] == '\n') return;
    }
}

/// Ends the sleep that a test's fake rex left in the call's group. Nothing
/// else ends it, so it still runs and its pid is still its own.
fn endMember(fake: *Fake) void {
    const pid = fake.readPid("member.pid") catch return;
    _ = std.c.kill(pid, std.posix.SIG.KILL);
}

const IgnoredChildSignal = @import("../shared/testing_child_signal.zig").IgnoredChildSignal;

/// Counts the signals that calls send, by kind, while armed.
const SentSignals = struct {
    var group: std.atomic.Value(usize) = .init(0);
    var leader: std.atomic.Value(usize) = .init(0);

    fn arm() void {
        group.store(0, .seq_cst);
        leader.store(0, .seq_cst);
        test_signal_sent = &record;
        process_group.test_before_kill = &recordLeader;
    }

    fn disarm() void {
        test_signal_sent = null;
        process_group.test_before_kill = null;
    }

    fn record(sent: Sent, _: std.process.Child.Id) void {
        switch (sent) {
            .group => _ = group.fetchAdd(1, .seq_cst),
        }
    }

    /// The door's kill of the leader's pid, which comes only while the pid
    /// still names the leader.
    fn recordLeader(_: std.posix.pid_t) void {
        _ = leader.fetchAdd(1, .seq_cst);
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

/// Whether the door still listed the call's child when it was about to
/// collect it, and whether that collect came.
const ReapAfterListing = struct {
    var reaped: std.atomic.Value(bool) = .init(false);
    var listed_at_reap: std.atomic.Value(bool) = .init(true);

    fn arm() void {
        reaped.store(false, .seq_cst);
        listed_at_reap.store(true, .seq_cst);
        process_group.test_before_reap = &record;
    }

    fn disarm() void {
        process_group.test_before_reap = null;
    }

    fn record(pid: std.posix.pid_t) void {
        listed_at_reap.store(process_group.stopOfListedForTest(pid) != null, .seq_cst);
        reaped.store(true, .seq_cst);
    }

    fn expectReapedAfterListing() !void {
        try testing.expect(reaped.load(.seq_cst));
        try testing.expect(!listed_at_reap.load(.seq_cst));
    }
};

test "a rex call ends its child's listing at the process door before it collects the child" {
    var cancel: std.atomic.Value(bool) = .init(false);
    var fake = try Fake.create("#!/bin/sh\nprintf ok\n");
    defer fake.deinit();
    var out: [64]u8 = undefined;
    const cli: Cli = .{ .rex_path = fake.rex_path, .cancel = &cancel };
    ReapAfterListing.arm();
    defer ReapAfterListing.disarm();
    try testing.expectEqualStrings("ok", cli.capture(&.{"ls"}, &out).?);
    try ReapAfterListing.expectReapedAfterListing();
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

test "a rex call whose leader the kernel collected ends at its deadline while a member holds its output" {
    var cancel: std.atomic.Value(bool) = .init(false);
    var fake = try Fake.create("");
    defer fake.deinit();
    // The sleep stays in the call's group with the output, and rex exits at once.
    const script = try fake.arena.allocator().print(
        "#!/bin/sh\nsleep 30 &\necho $! > \"{s}\"\nexit 0\n",
        .{try fake.join("member.pid")},
    );
    try fake.writeRex(script);
    const cli: Cli = .{ .rex_path = fake.rex_path, .cancel = &cancel, .deadline_ms = 300 };
    const ignored = IgnoredChildSignal.begin();
    defer ignored.restore();
    var call: BoundedCall = .{ .cli = &cli };
    try call.start();
    const ended = call.endsWithin(300 + end_margin_ms);
    endMember(&fake);
    call.finish();
    try testing.expect(ended);
    try testing.expect(call.result == null);
}

test "a rex call whose leader the kernel collected ends on a cancel while a member holds its output" {
    var cancel: std.atomic.Value(bool) = .init(false);
    var fake = try Fake.create("");
    defer fake.deinit();
    const started = try fake.join("started");
    try testing_fifo.makeFifo(started);
    // The sleep stays in the call's group with the output, rex exits at once,
    // and a second member reports well after the kernel collected rex.
    const script = try fake.arena.allocator().print(
        "#!/bin/sh\nsleep 30 &\necho $! > \"{s}\"\n(sleep 0.2; echo ready > \"{s}\") &\nexit 0\n",
        .{ try fake.join("member.pid"), started },
    );
    try fake.writeRex(script);
    const cli: Cli = .{ .rex_path = fake.rex_path, .cancel = &cancel, .deadline_ms = 30_000 };
    const ignored = IgnoredChildSignal.begin();
    defer ignored.restore();
    var call: BoundedCall = .{ .cli = &cli };
    try call.start();
    const ready = waitForLine(started);
    cancel.store(true, .release);
    const ended = call.endsWithin(end_margin_ms);
    endMember(&fake);
    call.finish();
    try ready;
    try testing.expect(ended);
    try testing.expect(call.result == null);
}

/// A child of the test process that outlives a call, as fx's terminals and
/// servers outlive a rex call. On macOS, while the kernel collects a process's
/// children, a blocking wait for one of them returns only once all have ended.
const Sibling = struct {
    child: std.process.Child,

    /// What a test spawns, in its own block, as the other child.
    const spawn_options: std.process.SpawnOptions = .{
        .argv = &.{ "sleep", "30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    };

    /// Ends the child once. While the kernel collects the test's children,
    /// std's `kill` would wait for a child it cannot find, so the child, which
    /// still runs, only gets SIGKILL and is given up.
    fn stop(self: *Sibling) void {
        const pid = self.child.id orelse return;
        if (!process_tree.kernelCollectsExitedChildren()) return self.child.kill(io_mod.getIo());
        // The child is the test's own and still runs, so the kill cannot fail.
        std.posix.kill(pid, std.posix.SIG.KILL) catch {};
        self.child.id = null;
    }
};

test "a rex call that goes over the cap ends in time while the kernel collects fx's children and fx has another child" {
    var cancel: std.atomic.Value(bool) = .init(false);
    // More than the call's 64 bytes, and rex still runs after them.
    var fake = try Fake.create("#!/bin/sh\nhead -c 100 /dev/zero\nsleep 1\n");
    defer fake.deinit();
    const cli: Cli = .{ .rex_path = fake.rex_path, .cancel = &cancel, .deadline_ms = 3000 };
    var sibling: Sibling = .{ .child = try std.process.spawn(io_mod.getIo(), Sibling.spawn_options) };
    defer sibling.stop();
    const ignored = IgnoredChildSignal.begin();
    defer ignored.restore();
    var call: BoundedCall = .{ .cli = &cli };
    try call.start();
    const ended = call.endsWithin(3000 + end_margin_ms);
    // The test's other child: ending it lets a call that still waits return.
    sibling.stop();
    call.finish();
    try testing.expect(ended);
    try testing.expect(call.result == null);
}

test "a rex call that hangs after it closed its output ends at its deadline while the kernel collects fx's children and fx has another child" {
    var cancel: std.atomic.Value(bool) = .init(false);
    var fake = try Fake.create("#!/bin/sh\nprintf ok\nexec >&-\nexec sleep 30\n");
    defer fake.deinit();
    const cli: Cli = .{ .rex_path = fake.rex_path, .cancel = &cancel, .deadline_ms = 300 };
    var sibling: Sibling = .{ .child = try std.process.spawn(io_mod.getIo(), Sibling.spawn_options) };
    defer sibling.stop();
    const ignored = IgnoredChildSignal.begin();
    defer ignored.restore();
    var call: BoundedCall = .{ .cli = &cli };
    try call.start();
    const ended = call.endsWithin(300 + end_margin_ms);
    sibling.stop();
    call.finish();
    try testing.expect(ended);
    try testing.expect(call.result == null);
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
