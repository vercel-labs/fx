//! The real Rex for the resume rule: runs the `rex` command. Every call has a
//! deadline and a cancel flag. Each child leads its own process group, and every
//! exit path kills that group and reaps the child before the call returns. While
//! the kernel collects fx's children itself, it reaps the child, and the group is
//! killed only while the child runs (`killGroup`).

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const process_group = @import("../shared/process_group.zig");
const testing_close_hold = @import("../shared/testing_close_hold.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const testing_pid = @import("../shared/testing_pid.zig");
const apply = @import("apply.zig");
const process_tree = @import("../execution/process_tree.zig");
const records = @import("records.zig");

const default_deadline_ms: u64 = 5000;

const trace_scope = "rex_rule";
const poll_step_ms: u64 = 20;
const max_stdout_bytes = records.max_answer_bytes;
const runner = Runner(trace_scope, "wait for the leader");

pub const Cli = struct {
    rex_path: []const u8,
    block: []const u8,
    deadline_ms: u64 = default_deadline_ms,
    cancel: *std.atomic.Value(bool),

    pub fn rex(self: *Cli) apply.Rex {
        return .{
            .ctx = self,
            .records = recordsFn,
            .check = checkFn,
            .reload = reloadFn,
            .pause = pauseFn,
        };
    }

    fn from(ctx: *anyopaque) *Cli {
        return @ptrCast(@alignCast(ctx));
    }

    fn recordsFn(ctx: *anyopaque, out: []u8) ?[]const u8 {
        const self = from(ctx);
        const argv = [_][]const u8{ self.rex_path, "block", "call", "-b", self.block, "program_resume_records" };
        const cap = @min(out.len, max_stdout_bytes);
        return self.capture(&argv, out[0..cap]);
    }

    fn checkFn(ctx: *anyopaque, init_path: []const u8) bool {
        const self = from(ctx);
        const argv = [_][]const u8{ self.rex_path, "config", "check", init_path };
        return self.exitsOk(&argv);
    }

    fn reloadFn(ctx: *anyopaque) bool {
        const self = from(ctx);
        const argv = [_][]const u8{ self.rex_path, "config", "reload" };
        return self.exitsOk(&argv);
    }

    fn pauseFn(ctx: *anyopaque, ms: u64) bool {
        const self = from(ctx);
        var remaining = ms;
        while (true) {
            if (self.cancel.load(.acquire)) return false;
            if (remaining == 0) return true;
            const step: u64 = @min(remaining, poll_step_ms);
            // Rex reads fx's report on its own schedule and sends no event, so fx waits
            // between asks, in short steps so a cancel at exit stops it at once.
            io_mod.sleep(step * std.time.ns_per_ms);
            remaining -= step;
        }
    }

    fn exitsOk(self: *Cli, argv: []const []const u8) bool {
        var buf: [max_stdout_bytes]u8 = undefined;
        return self.capture(argv, &buf) != null;
    }

    /// Runs `argv` with stdout piped, and returns stdout when the exit code is 0
    /// and stdout fits in `out`. Otherwise returns null. The watcher runs until
    /// the child has exited, so a rex that closes stdout and then hangs is still
    /// stopped. Every path kills the child's process group and reaps the child.
    fn capture(self: *Cli, argv: []const []const u8, out: []u8) ?[]const u8 {
        const io = io_mod.getIo();
        const spawned = process_group.spawn(io, .{
            .argv = argv,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
            .pgid = 0,
        }, .{}) catch |err| {
            runner.traceFailure("spawn", err);
            return null;
        };
        var child = spawned.child;
        defer runner.reap(io, &child, spawned.slot);

        const pid = child.id orelse return null;
        const stdout = child.stdout orelse return null;
        const budget_ms: i64 = std.math.cast(i64, self.deadline_ms) orelse std.math.maxInt(i64);
        const deadline_at_ms = io_mod.awakeMilliTimestamp() +| budget_ms;
        var watch: runner.Watch = .{
            .pid = pid,
            .deadline_at_ms = deadline_at_ms,
            .cancel = self.cancel,
        };
        var watcher = runner.startWatch(io, &watch) catch |err| {
            runner.traceFailure("watch task", err);
            return null;
        };
        const bytes = runner.readBounded(stdout, out, deadline_at_ms, self.cancel);
        if (bytes == null) runner.killGroup(pid);
        runner.waitForExit(pid, deadline_at_ms, self.cancel);
        watch.done.store(true, .release);
        watcher.await(io);

        runner.killGroup(pid);
        const captured = bytes orelse return null;
        if (process_tree.kernelCollectsExitedChildren()) {
            // The kernel collected the child, and its exit code with it.
            debug_trace.logf(trace_scope, "rex call failed step=exit reason=kernel_collects_children", .{});
            return null;
        }
        const term = child.wait(io) catch |err| {
            runner.traceFailure("wait", err);
            return null;
        };
        return switch (term) {
            .exited => |code| if (code == 0) captured else null,
            .signal, .stopped, .unknown => null,
        };
    }
};

/// What `test_signal_sent` reports.
pub const Sent = enum {
    /// SIGKILL to the child's process group.
    group,
    /// std's `Child.kill`, which sends SIGTERM to the child's pid.
    leader,
};

/// How long a step-by-step wait gives the leader to go after its group was
/// killed. The kernel collects it after SIGKILL either way.
const leader_exit_grace_ms: i64 = 200;

/// Bounded process-group watcher, reaper, and stdout reader shared by `rex`
/// callers. Parameterized by comptime `scope` and `wait_step` so each caller
/// keeps its own trace scope, wait step label, and test hook variables.
pub fn Runner(comptime scope: []const u8, comptime wait_step: []const u8) type {
    return struct {
        /// Kills the child's process group when the deadline passes or the cancel flag
        /// turns true. The read ends by itself then (`readBounded`), so the kill only
        /// ends what the call left running. It runs as its own task until the caller
        /// sets `done`, so it also stops a child that closed stdout and then hangs. The
        /// caller awaits it before the group is killed again, so no pid is signalled
        /// after it was reaped.
        pub const Watch = struct {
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
                    // A child that closed stdout can hang after the read ended, so this watcher checks
                    // the clock and the cancel flag every step, like the DeadlineWatch in
                    // app_agent_runtime.zig, until the child has exited.
                    io_mod.sleep(poll_step_ms * std.time.ns_per_ms);
                }
            }
        };

        /// Starts the call's watch. A test can make the start fail, as a lack of threads
        /// does.
        pub fn startWatch(io: std.Io, watch: *Watch) std.Io.ConcurrentError!std.Io.Future(void) {
            if (builtin.is_test and test_watch_start_fails) return error.ConcurrencyUnavailable;
            return io.concurrent(Watch.run, .{watch});
        }

        /// Waits until the child has exited, without collecting it, so its pid and its
        /// process group id stay reserved until `capture` reaps it. When the wait fails,
        /// the group is killed instead, so the child cannot outlive the call. While the
        /// kernel collects fx's children, it looks at the child in steps instead
        /// (`waitWhileRunning`).
        pub fn waitForExit(pid: std.process.Child.Id, deadline_at_ms: i64, cancel: *const std.atomic.Value(bool)) void {
            if (process_tree.kernelCollectsExitedChildren()) return waitWhileRunning(pid, deadline_at_ms, cancel);
            if (process_tree.waitUntilExitedUncollected(pid)) |_| {} else |err| {
                traceFailure(wait_step, err);
                killGroup(pid);
            }
        }

        /// How a step-by-step wait for the leader ended.
        const WaitEnd = enum { exited, deadline, cancel };

        /// Waits while `pid` runs, for as long as the call may last. While the kernel
        /// collects fx's children, macOS answers a blocking wait for one child only once
        /// every child of fx has ended, so the leader is looked at every `poll_step_ms`
        /// instead. On the deadline or a cancel the group is killed, which the guard
        /// allows while the leader runs, and the leader gets `leader_exit_grace_ms` to go.
        fn waitWhileRunning(pid: std.process.Child.Id, deadline_at_ms: i64, cancel: *const std.atomic.Value(bool)) void {
            const end = stepWhileRunning(pid, deadline_at_ms, cancel);
            if (end == .exited) return;
            debug_trace.logf(scope, "rex call failed step=" ++ wait_step ++ " reason={s}", .{@tagName(end)});
            killGroup(pid);
            _ = stepWhileRunning(pid, io_mod.awakeMilliTimestamp() +| leader_exit_grace_ms, null);
        }

        /// Looks at `pid` every `poll_step_ms` until it has exited, `until_ms` passes, or
        /// `cancel` turns true.
        fn stepWhileRunning(pid: std.process.Child.Id, until_ms: i64, cancel: ?*const std.atomic.Value(bool)) WaitEnd {
            while (process_tree.childIsRunning(pid)) {
                if (cancel) |flag| if (flag.load(.acquire)) return .cancel;
                if (io_mod.awakeMilliTimestamp() >= until_ms) return .deadline;
                io_mod.sleep(poll_step_ms * std.time.ns_per_ms);
            }
            return .exited;
        }

        /// Kills every process in the group that the child leads. The child was spawned
        /// with `pgid = 0`, so the group id is the child's pid, but only while fx holds
        /// the child or the child still runs. Once the kernel has collected an exited
        /// child itself (an inherited ignored SIGCHLD) and its group is empty, the pid
        /// can name another program's group, which fx cannot tell from this one, so
        /// the group is left alone. ESRCH means the group is gone.
        pub fn killGroup(pid: std.process.Child.Id) void {
            if (!process_tree.childHeldUntilCollected(pid) and !process_tree.childIsRunning(pid)) {
                debug_trace.logf(scope, "rex group kill skipped pid={d} reason=leader_not_held", .{pid});
                return;
            }
            if (builtin.is_test) if (test_signal_sent) |hook| hook(.group, pid);
            std.posix.kill(-pid, std.posix.SIG.KILL) catch |err| switch (err) {
                // macOS returns EPERM for a group whose only member has exited but is not reaped yet.
                error.ProcessNotFound, error.PermissionDenied => {},
                else => traceFailure("kill group", err),
            };
        }

        /// Ends the call's process group, ends the child's listing at the process door,
        /// then reaps the child. The group goes first, so a close that waits for the
        /// door to empty finds no process of the call left
        /// (`tests/tla/recovery/HeadlessClose.tla` CloseStop). A child that was already
        /// waited for has no id, so the group is not signalled after its pid is free.
        /// While the kernel collects fx's children, std's `kill` and `wait` find no
        /// child, and `kill` sends SIGTERM to a pid that may be free, so the child is
        /// only given up.
        pub fn reap(io: std.Io, child: *std.process.Child, slot: process_group.Slot) void {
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

        /// Gives up a child that the kernel collects itself: closes its pipes and drops
        /// its id, so nothing waits for its pid or signals it later.
        fn forget(io: std.Io, child: *std.process.Child) void {
            debug_trace.logf(scope, "rex child given up pid={d} reason=kernel_collects_children", .{child.id.?});
            if (child.stdin) |file| file.close(io);
            if (child.stdout) |file| file.close(io);
            if (child.stderr) |file| file.close(io);
            child.stdin = null;
            child.stdout = null;
            child.stderr = null;
            child.id = null;
        }

        /// Test builds only: a test sets it to see each signal a call sends, with the
        /// child's pid.
        pub var test_signal_sent: if (builtin.is_test) ?*const fn (Sent, std.process.Child.Id) void else void =
            if (builtin.is_test) null else {};

        /// Test builds only: a test sets it to make the call's watch fail to start.
        pub var test_watch_start_fails: if (builtin.is_test) bool else void = if (builtin.is_test) false else {};

        /// Reads at most `out.len` bytes. Null when the answer is longer, on a read error,
        /// or when the deadline passes or the cancel flag turns true first. The read ends
        /// by itself then, so a process that keeps stdout open cannot hold the call, not
        /// even one that no group kill may reach. It waits for the answer in steps of at
        /// most `poll_step_ms` and reads only what poll reported, so no read blocks.
        pub fn readBounded(
            file: std.Io.File,
            out: []u8,
            deadline_at_ms: i64,
            cancel: *const std.atomic.Value(bool),
        ) ?[]const u8 {
            var got: usize = 0;
            var spare: [1]u8 = undefined;
            while (true) {
                if (cancel.load(.acquire)) {
                    debug_trace.logf(scope, "rex call failed step=read reason=cancel", .{});
                    return null;
                }
                const left_ms = deadline_at_ms - io_mod.awakeMilliTimestamp();
                if (left_ms <= 0) {
                    debug_trace.logf(scope, "rex call failed step=read reason=deadline", .{});
                    return null;
                }
                var fds = [_]std.posix.pollfd{.{ .fd = file.handle, .events = std.posix.POLL.IN, .revents = 0 }};
                const step_ms: i32 = @intCast(@min(left_ms, @as(i64, poll_step_ms)));
                const ready = std.posix.poll(&fds, step_ms) catch |err| {
                    traceFailure("read", err);
                    return null;
                };
                if (ready == 0) continue;
                // An answer, its end, or an error waits, so the read returns at once.
                // Once `out` is full, one more byte shows that the answer is longer.
                const room = if (got < out.len) out[got..] else spare[0..];
                const count = std.posix.read(file.handle, room) catch |err| {
                    traceFailure("read", err);
                    return null;
                };
                if (count == 0) return out[0..got];
                if (got == out.len) {
                    debug_trace.logf(scope, "rex output over the cap bytes={d}", .{out.len});
                    return null;
                }
                got += count;
            }
        }

        pub fn traceFailure(step: []const u8, err: anyerror) void {
            debug_trace.logf(scope, "rex call failed step={s} error={s}", .{ step, @errorName(err) });
        }
    };
}

const testing = std.testing;
const testing_fifo = @import("../shared/testing_fifo.zig");
const block_answer = "{\"records\":[{\"owner\":{\"pid\":7}}]}";
const gone_deadline_ms: i64 = 1000;

/// A fake `rex` script in its own tmp folder, with its absolute paths.
const Fake = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,

    fn create(script: []const u8) !Fake {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer arena.deinit();
        const root = try io_mod.dirRealpathAlloc(arena.allocator(), tmp.dir, ".");
        var fake: Fake = .{ .tmp = tmp, .arena = arena, .root = root };
        try fake.writeRex(script);
        return fake;
    }

    fn deinit(self: *Fake) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn join(self: *Fake, name: []const u8) ![]const u8 {
        return std.Io.Dir.path.join(self.arena.allocator(), &.{ self.root, name });
    }

    fn joinZ(self: *Fake, name: []const u8) ![:0]const u8 {
        return std.Io.Dir.path.joinZ(self.arena.allocator(), &.{ self.root, name });
    }

    fn writeRex(self: *Fake, script: []const u8) !void {
        const io = io_mod.getIo();
        try self.tmp.dir.writeFile(io, .{ .sub_path = "rex", .data = script });
        try self.tmp.dir.setFilePermissions(io, "rex", std.Io.File.Permissions.fromMode(0o755), .{});
    }

    fn cli(self: *Fake, cancel: *std.atomic.Value(bool)) !Cli {
        return .{ .rex_path = try self.join("rex"), .block = "fx.block", .cancel = cancel };
    }

    /// Reads a pid that the fake script wrote into `name`.
    fn readPid(self: *Fake, name: []const u8) !std.posix.pid_t {
        const text = try self.tmp.dir.readFileAlloc(io_mod.getIo(), name, self.arena.allocator(), .limited(64));
        return testing_pid.parse(text);
    }
};

/// A killed process can stay a zombie until its parent reaps it, so poll for
/// ESRCH up to a deadline.
fn expectGone(pid: std.posix.pid_t) !void {
    const started = io_mod.awakeMilliTimestamp();
    while (true) {
        if (std.c.errno(std.c.kill(pid, @fromBackingInt(@intCast(0)))) == .SRCH) return;
        if (io_mod.awakeMilliTimestamp() - started > gone_deadline_ms) return error.ProcessStillRunning;
        // The process is not fx's child, so no wait call reports its exit; the test polls kill(pid, 0).
        io_mod.sleep(poll_step_ms * std.time.ns_per_ms);
    }
}

const answer_script =
    \\#!/bin/sh
    \\if [ "$1" = block ]; then printf '%s' '{"records":[{"owner":{"pid":7}}]}'; fi
    \\exit 0
    \\
;

const check_script =
    \\#!/bin/sh
    \\if [ "$1" = config ] && [ "$2" = check ] && grep -q BROKEN "$3"; then exit 1; fi
    \\exit 0
    \\
;

test "rex resume cli records returns the block answer" {
    var fake = try Fake.create(answer_script);
    defer fake.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    var cli = try fake.cli(&cancel);
    var r = cli.rex();
    var buf: [records.max_answer_bytes]u8 = undefined;
    const got = r.records(r.ctx, &buf) orelse return error.TestUnexpectedNull;
    try testing.expectEqualStrings(block_answer, got);
}

test "rex resume cli check is true for a good file and false for a broken one" {
    var fake = try Fake.create(check_script);
    defer fake.deinit();
    const io = io_mod.getIo();
    try fake.tmp.dir.writeFile(io, .{ .sub_path = "good.lua", .data = "return {}\n" });
    try fake.tmp.dir.writeFile(io, .{ .sub_path = "broken.lua", .data = "BROKEN\n" });
    var cancel = std.atomic.Value(bool).init(false);
    var cli = try fake.cli(&cancel);
    var r = cli.rex();
    try testing.expect(r.check(r.ctx, try fake.join("good.lua")));
    try testing.expect(!r.check(r.ctx, try fake.join("broken.lua")));
}

test "rex resume cli reload is true when rex exits 0" {
    var fake = try Fake.create(check_script);
    defer fake.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    var cli = try fake.cli(&cancel);
    var r = cli.rex();
    try testing.expect(r.reload(r.ctx));
}

test "rex resume cli refuses an answer over the 64 KiB cap" {
    var fake = try Fake.create(
        \\#!/bin/sh
        \\head -c 70000 /dev/zero
        \\exit 0
        \\
    );
    defer fake.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    var cli = try fake.cli(&cancel);
    var r = cli.rex();
    var buf: [records.max_answer_bytes]u8 = undefined;
    try testing.expect(r.records(r.ctx, &buf) == null);
}

test "rex resume cli gives up at its deadline and leaves no child behind" {
    var fake = try Fake.create("");
    defer fake.deinit();
    const pid_path = try fake.join("pid");
    const script = try fake.arena.allocator().print("#!/bin/sh\necho $$ > \"{s}\"\nexec sleep 10\n", .{pid_path});
    try fake.writeRex(script);

    var cancel = std.atomic.Value(bool).init(false);
    var cli = try fake.cli(&cancel);
    cli.deadline_ms = 300;
    var r = cli.rex();
    var buf: [records.max_answer_bytes]u8 = undefined;
    const started = io_mod.awakeMilliTimestamp();
    try testing.expect(r.records(r.ctx, &buf) == null);
    try testing.expect(io_mod.awakeMilliTimestamp() - started < 2000);

    try expectGone(try fake.readPid("pid"));
}

test "rex resume cli kills background children of the call at its deadline" {
    var fake = try Fake.create("");
    defer fake.deinit();
    const script = try fake.arena.allocator().print(
        "#!/bin/sh\necho $$ > \"{s}\"\nsleep 10 & echo $! > \"{s}\"\nexec sleep 10\n",
        .{ try fake.join("child.pid"), try fake.join("bg.pid") },
    );
    try fake.writeRex(script);

    var cancel = std.atomic.Value(bool).init(false);
    var cli = try fake.cli(&cancel);
    cli.deadline_ms = 300;
    var r = cli.rex();
    var buf: [records.max_answer_bytes]u8 = undefined;
    const started = io_mod.awakeMilliTimestamp();
    try testing.expect(r.records(r.ctx, &buf) == null);
    try testing.expect(io_mod.awakeMilliTimestamp() - started < 2000);

    try expectGone(try fake.readPid("child.pid"));
    try expectGone(try fake.readPid("bg.pid"));
}

/// Ignores SIGCHLD, as a parent that ignores it leaves fx, until `restore`. The
/// kernel then collects each exited child itself.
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
        runner.test_signal_sent = &record;
    }

    fn disarm() void {
        runner.test_signal_sent = null;
    }

    fn record(sent: Sent, _: std.process.Child.Id) void {
        switch (sent) {
            .group => _ = group.fetchAdd(1, .seq_cst),
            .leader => _ = leader.fetchAdd(1, .seq_cst),
        }
    }
};

test "rex resume cli ends what a rex that exits left running in its group" {
    var fake = try Fake.create("");
    defer fake.deinit();
    const script = try fake.arena.allocator().print(
        "#!/bin/sh\nsleep 10 >/dev/null 2>&1 & echo $! > \"{s}\"\nexit 0\n",
        .{try fake.join("bg.pid")},
    );
    try fake.writeRex(script);

    var cancel = std.atomic.Value(bool).init(false);
    var cli = try fake.cli(&cancel);
    var r = cli.rex();
    try testing.expect(r.reload(r.ctx));
    try expectGone(try fake.readPid("bg.pid"));
}

test "rex resume cli never signals the group once the kernel collected its leader" {
    var fake = try Fake.create(answer_script);
    defer fake.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    var cli = try fake.cli(&cancel);
    var r = cli.rex();
    var buf: [records.max_answer_bytes]u8 = undefined;
    SentSignals.arm();
    defer SentSignals.disarm();
    const ignored = IgnoredChildSignal.begin();
    defer ignored.restore();
    // The exit code went with the leader, so the call has no answer.
    try testing.expect(r.records(r.ctx, &buf) == null);
    try testing.expectEqual(@as(usize, 0), SentSignals.group.load(.seq_cst));
    try testing.expectEqual(@as(usize, 0), SentSignals.leader.load(.seq_cst));
}

test "rex resume cli sends no signal to the leader's pid once the kernel collected the leader" {
    // An answer over the cap ends the call before it collects the leader.
    var fake = try Fake.create(
        \\#!/bin/sh
        \\head -c 70000 /dev/zero
        \\exit 0
        \\
    );
    defer fake.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    var cli = try fake.cli(&cancel);
    var r = cli.rex();
    var buf: [records.max_answer_bytes]u8 = undefined;
    SentSignals.arm();
    defer SentSignals.disarm();
    const ignored = IgnoredChildSignal.begin();
    defer ignored.restore();
    try testing.expect(r.records(r.ctx, &buf) == null);
    try testing.expectEqual(@as(usize, 0), SentSignals.leader.load(.seq_cst));
}

test "rex resume cli kills a hung rex and its group at its deadline while the kernel collects fx's children" {
    var fake = try Fake.create("");
    defer fake.deinit();
    const script = try fake.arena.allocator().print(
        "#!/bin/sh\necho $$ > \"{s}\"\nsleep 10 & echo $! > \"{s}\"\nexec sleep 10\n",
        .{ try fake.join("child.pid"), try fake.join("bg.pid") },
    );
    try fake.writeRex(script);

    var cancel = std.atomic.Value(bool).init(false);
    var cli = try fake.cli(&cancel);
    cli.deadline_ms = 300;
    var r = cli.rex();
    var buf: [records.max_answer_bytes]u8 = undefined;
    SentSignals.arm();
    defer SentSignals.disarm();
    const ignored = IgnoredChildSignal.begin();
    defer ignored.restore();
    const started = io_mod.awakeMilliTimestamp();
    try testing.expect(r.records(r.ctx, &buf) == null);
    try testing.expect(io_mod.awakeMilliTimestamp() - started < 2000);
    try testing.expect(SentSignals.group.load(.seq_cst) >= 1);

    try expectGone(try fake.readPid("child.pid"));
    try expectGone(try fake.readPid("bg.pid"));
}

/// How long past its deadline, or its cancel, a call may take to end.
const end_margin_ms: i64 = 2000;

/// Runs one records call on a thread of its own, so a test can bound its wait
/// for the call and fail, instead of hanging, when the call blocks.
const BoundedCall = struct {
    cli: *Cli,
    buf: [records.max_answer_bytes]u8 = undefined,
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
        var r = self.cli.rex();
        self.result = r.records(r.ctx, &self.buf);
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

/// Ends the sleep that a test's fake rex left in the call's group. Nothing else
/// ends it, so it still runs and its pid is still its own.
fn endMember(fake: *Fake) void {
    const pid = fake.readPid("member.pid") catch return;
    _ = std.c.kill(pid, std.posix.SIG.KILL);
}

test "rex resume cli ends a call at its deadline while a member holds the output of a leader the kernel collected" {
    var fake = try Fake.create("");
    defer fake.deinit();
    // The sleep stays in the call's group with the output, and rex exits at once.
    const script = try fake.arena.allocator().print(
        "#!/bin/sh\nsleep 30 &\necho $! > \"{s}\"\nexit 0\n",
        .{try fake.join("member.pid")},
    );
    try fake.writeRex(script);
    var cancel = std.atomic.Value(bool).init(false);
    var cli = try fake.cli(&cancel);
    cli.deadline_ms = 300;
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

test "rex resume cli ends a call on a cancel while a member holds the output of a leader the kernel collected" {
    var fake = try Fake.create("");
    defer fake.deinit();
    const started = try fake.joinZ("started");
    try testing_fifo.makeFifo(started);
    // The sleep stays in the call's group with the output, rex exits at once,
    // and a second member reports well after the kernel collected rex.
    const script = try fake.arena.allocator().print(
        "#!/bin/sh\nsleep 30 &\necho $! > \"{s}\"\n(sleep 0.2; echo ready > \"{s}\") &\nexit 0\n",
        .{ try fake.join("member.pid"), started },
    );
    try fake.writeRex(script);
    var cancel = std.atomic.Value(bool).init(false);
    var cli = try fake.cli(&cancel);
    cli.deadline_ms = 30_000;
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

    /// Ends the child once. While the kernel collects the test's children, std's
    /// `kill` would wait for a child it cannot find, so the child, which still
    /// runs, only gets SIGKILL and is given up.
    fn stop(self: *Sibling) void {
        const pid = self.child.id orelse return;
        if (!process_tree.kernelCollectsExitedChildren()) return self.child.kill(io_mod.getIo());
        // The child is the test's own and still runs, so the kill cannot fail.
        std.posix.kill(pid, std.posix.SIG.KILL) catch {};
        self.child.id = null;
    }
};

test "rex resume cli ends a call that goes over the cap in time while the kernel collects fx's children and fx has another child" {
    // More than the 64 KiB cap, and rex still runs after it.
    var fake = try Fake.create(
        \\#!/bin/sh
        \\head -c 70000 /dev/zero
        \\sleep 1
        \\
    );
    defer fake.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    var cli = try fake.cli(&cancel);
    cli.deadline_ms = 3000;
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

test "rex resume cli ends a call at its deadline when rex closed stdout and hangs while the kernel collects fx's children and fx has another child" {
    var fake = try Fake.create(
        \\#!/bin/sh
        \\printf ok
        \\exec 1>&-
        \\exec sleep 30
        \\
    );
    defer fake.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    var cli = try fake.cli(&cancel);
    cli.deadline_ms = 300;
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
        runner.test_signal_sent = &record;
    }

    fn disarm() void {
        runner.test_signal_sent = null;
    }

    fn record(sent: Sent, child: std.process.Child.Id) void {
        if (sent != .group) return;
        pid.store(child, .seq_cst);
        _ = kills.fetchAdd(1, .seq_cst);
        if (process_group.stopOfListedForTest(child) == null) _ = unlisted_kills.fetchAdd(1, .seq_cst);
    }
};

test "rex resume cli keeps a call's child listed until its group is killed when the call fails after its start" {
    var fake = try Fake.create(
        \\#!/bin/sh
        \\exec sleep 10
        \\
    );
    defer fake.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    var cli = try fake.cli(&cancel);
    var r = cli.rex();
    runner.test_watch_start_fails = true;
    defer runner.test_watch_start_fails = false;
    KillWhileListed.arm();
    defer KillWhileListed.disarm();
    try testing.expect(!r.reload(r.ctx));
    try testing.expect(KillWhileListed.kills.load(.seq_cst) >= 1);
    try testing.expectEqual(@as(usize, 0), KillWhileListed.unlisted_kills.load(.seq_cst));
    try testing.expect(process_group.stopOfListedForTest(KillWhileListed.pid.load(.seq_cst)) == null);
}

test "rex resume cli returns quickly when cancel is set during a call" {
    var fake = try Fake.create("");
    defer fake.deinit();
    const started = try fake.joinZ("started");
    try testing_fifo.makeFifo(started);
    const script = try fake.arena.allocator().print(
        "#!/bin/sh\necho ready > \"{s}\"\nexec sleep 10\n",
        .{started},
    );
    try fake.writeRex(script);
    var cancel = std.atomic.Value(bool).init(false);
    var cli = try fake.cli(&cancel);
    var call: BoundedCall = .{ .cli = &cli };
    try call.start();
    const ready = waitForLine(started);
    cancel.store(true, .release);
    const ended = call.endsWithin(end_margin_ms);
    call.finish();
    try ready;
    try testing.expect(ended);
    try testing.expect(call.result == null);
}

test "rex resume cli pause returns false at once when cancel is already set" {
    var fake = try Fake.create(answer_script);
    defer fake.deinit();
    var cancel = std.atomic.Value(bool).init(true);
    var cli = try fake.cli(&cancel);
    var r = cli.rex();
    try testing.expect(!r.pause(r.ctx, 60_000));
}

test "rex resume cli records keeps the answer when rex closes stdout and exits 0 later" {
    var fake = try Fake.create(
        \\#!/bin/sh
        \\if [ "$1" = block ]; then printf '%s' '{"records":[{"owner":{"pid":7}}]}'; fi
        \\exec 1>&-
        \\sleep 0.05
        \\exit 0
        \\
    );
    defer fake.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    var cli = try fake.cli(&cancel);
    var r = cli.rex();
    var buf: [records.max_answer_bytes]u8 = undefined;
    const got = r.records(r.ctx, &buf) orelse return error.TestUnexpectedNull;
    try testing.expectEqualStrings(block_answer, got);
}

test "rex resume cli stops a rex that closed stdout and then hangs, at its deadline" {
    var fake = try Fake.create("");
    defer fake.deinit();
    const script = try fake.arena.allocator().print(
        "#!/bin/sh\necho $$ > \"{s}\"\nprintf '%s' '{{\"records\":[{{\"owner\":{{\"pid\":7}}}}]}}'\nexec 1>&-\nexec sleep 60\n",
        .{try fake.join("pid")},
    );
    try fake.writeRex(script);

    var cancel = std.atomic.Value(bool).init(false);
    var cli = try fake.cli(&cancel);
    cli.deadline_ms = 300;
    var r = cli.rex();
    var buf: [records.max_answer_bytes]u8 = undefined;
    const started = io_mod.awakeMilliTimestamp();
    try testing.expect(r.records(r.ctx, &buf) == null);
    try testing.expect(io_mod.awakeMilliTimestamp() - started < 2000);

    try expectGone(try fake.readPid("pid"));
}

test "rex resume cli holds at the process door once a close saved" {
    var fake = try Fake.create(answer_script);
    defer fake.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    var cli = try fake.cli(&cancel);
    const Call = struct {
        fn run(rex_cli: *Cli) void {
            var r = rex_cli.rex();
            _ = r.reload(r.ctx);
        }
    };
    try testing.expect(try testing_close_hold.heldAfterSave(Call.run, .{&cli}));
}
