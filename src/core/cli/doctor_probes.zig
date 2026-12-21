//! fx doctor's network and process checks, under one deadline.
//!
//! The provider catalog request runs as a `std.Io` task and writes only its
//! own slot, then sets `done` with release. Each MCP server is checked by its
//! own `fx mcp show NAME --json` child, so one process makes one connect, and
//! at most `serverCap()` of them run at a time; the rest wait in a queue that
//! `wait` starts from as slots free. In a repository, `gh repo view --json
//! url` runs as one more child, outside that cap. Each child runs in its own
//! process group. One `std.Io` task per child reads its pipe to the end,
//! kills whatever the child left in its group once the child has exited,
//! and then reaps it.
//!
//! `wait` stops and joins all of it before it returns. At the deadline, or
//! when an ending signal arrives, it notes which probes finished in time,
//! cancels the catalog request and awaits it, kills every child still running
//! together with every process it started (also those in groups of their
//! own, such as the stdio servers an `fx mcp show` child starts), and joins
//! every waiter. The signal handler only records the signal; doctor's own
//! thread does the stopping and then ends by the signal. The caller reads
//! each result once, and a probe that finished after the deadline counts as
//! not finished (`tests/tla/doctor/Doctor.tla` NoTornReport,
//! NoChildAfterExit, NoTaskAfterReport, NoStartAfterSignalSeen, Reports).
//!
//! Probes are allocated with `std.heap.c_allocator` and left to the process
//! exit, which follows the report.
const std = @import("std");
const builtin = @import("builtin");
const doctor_areas = @import("doctor_areas.zig");
const model_catalog = @import("../gateway/model_catalog.zig");
const gateway_provider = @import("../gateway/gateway_provider.zig");
const credentials = @import("../auth/credentials.zig");
const gateway_endpoint = @import("../gateway_endpoint/gateway_endpoint.zig");
const model_provider = @import("../config/model_provider.zig");
const mcp_runtime = @import("../mcp_host/runtime.zig");
const output_contracts = @import("../output/output_contracts.zig");
const process_tree = @import("../execution/process_tree.zig");
const command_lex = @import("../shell_command/command_lex.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const error_words = @import("../shared/error_words.zig");
const fmt_rt = @import("../shared/fmt_rt.zig");
const io_mod = @import("../shared/io.zig");
const process_group = @import("../shared/process_group.zig");
const signal_disposition = @import("../shared/signal_disposition.zig");
const terminal_hangup = @import("../shared/terminal_hangup.zig");
const text_utils = @import("../shared/text_utils.zig");
const testing_close_hold = @import("../shared/testing_close_hold.zig");
const testing_pid = @import("../shared/testing_pid.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const doctor_runtime = @import("doctor_runtime.zig");
const child_status = @import("doctor_child_status.zig");
const status_words = @import("../mcp_host/status_words.zig");

const Allocator = std.mem.Allocator;
const Check = doctor_runtime.Check;
const CheckStatus = doctor_runtime.CheckStatus;
const ServerResult = output_contracts.McpServerResult;
const ChildStatusReader = child_status.ChildStatusReader;
const appendCheck = doctor_runtime.appendCheckOwnedFix;
const appendStaticFix = doctor_runtime.appendCheckOwnedStaticFix;

const default_deadline_ms: i64 = doctor_areas.default_deadline_ms;
const max_test_deadline_ms: i64 = 60_000;
/// After the deadline kills the children still running, how long their
/// waiters get to reap them before `wait` cancels the ones still blocked.
const reap_grace_ms: i64 = 1_000;
/// How long the stops of the checks still running get, all together, to
/// land before doctor looks at what each one started.
const stop_land_ms: i64 = 100;
/// How often `wait` looks at the done flags and the stop signal, and starts
/// queued MCP server checks.
const poll_ms: u64 = 5;
/// The fewest and the most MCP server checks that run at once.
const min_server_checks: usize = 4;
const max_server_checks: usize = 16;
/// The most of the limit a queued MCP server check must have left to start,
/// and the part of a shorter limit it needs instead (`checkShareMs`).
const max_check_share_ms: i64 = 1_000;
const check_share_divisor: i64 = 4;
/// gh's exit code for a command that needs a sign-in (`gh help exit-codes`).
const gh_auth_required: u8 = 4;

/// The one deadline for every probe. `FX_TEST_DOCTOR_DEADLINE_MS` shortens it
/// for tests; 0 ends it at once, so a test sees every check the limit cuts.
pub fn deadlineMs() i64 {
    return parseDeadlineMs(io_mod.getenv("FX_TEST_DOCTOR_DEADLINE_MS"));
}

fn parseDeadlineMs(raw: ?[]const u8) i64 {
    const value = std.fmt.parseInt(i64, raw orelse return default_deadline_ms, 10) catch return default_deadline_ms;
    if (value < 0 or value > max_test_deadline_ms) return default_deadline_ms;
    return value;
}

pub const CatalogOutcome = union(enum) {
    built_in: bool,
    loaded: struct {
        has_model: bool,
        refused_key: bool,
        /// Why only the public list loaded; null when the provider answered
        /// for the credential.
        public_only: ?credentials.CatalogPublicOnlyReason,
    },
    failed: model_catalog.FailureCategory,
};

pub const CatalogProbe = struct {
    provider: gateway_provider.CliModelCatalogProvider,
    access: credentials.CatalogAccess,
    endpoint: []const u8,
    model: []const u8,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    /// Whether the request finished by the deadline, as `wait` saw it. A
    /// result that came later is dropped.
    in_time: bool = false,
    /// Why no task could run the request; the probe is then done at once.
    start_error: ?anyerror = null,
    outcome: CatalogOutcome = .{ .failed = .runtime },
    task: ?std.Io.Future(void) = null,

    fn run(self: *CatalogProbe) void {
        const result = self.provider.fetch(std.heap.c_allocator, .{
            .access = self.access,
            .endpoint = self.endpoint,
            .cancel_flag = &self.cancel,
        });
        self.outcome = switch (result) {
            .loaded => |loaded| check: {
                const has_model = contains(loaded.ids.items, self.model) or model_catalog.findEntry(loaded.entries.items, self.model) != null;
                const failure = loaded.provenance.fallback_failure;
                if (loaded.built_in) {
                    if (failure) |f| break :check .{ .failed = f.category };
                    break :check .{ .built_in = has_model };
                }
                break :check .{ .loaded = .{
                    .has_model = has_model,
                    .refused_key = if (failure) |f| f.category == .authentication else false,
                    .public_only = loaded.provenance.access.public_only_reason,
                } };
            },
            .failure => |failed| .{ .failed = failed.failure.category },
        };
        self.done.store(true, .release);
    }

    /// Starts the request as a `std.Io` task, which `wait` awaits or
    /// cancels. `self` and everything it borrows must outlive `wait`.
    pub fn start(self: *CatalogProbe) void {
        self.task = io_mod.getIo().concurrent(run, .{self}) catch |err| {
            debug_trace.logf("doctor", "provider check could not start err={s}", .{@errorName(err)});
            self.start_error = err;
            self.done.store(true, .release);
            return;
        };
    }

    /// At the deadline: notes whether the request finished in time, and if
    /// not, cancels it. Either way, joins its task.
    fn finish(self: *CatalogProbe, io: std.Io) void {
        self.in_time = self.done.load(.acquire);
        var task = self.task orelse return;
        self.task = null;
        if (self.in_time) return task.await(io);
        // The fetch polls the flag; the Io cancel also ends a read or a
        // connect that is blocked.
        self.cancel.store(true, .release);
        task.cancel(io);
        debug_trace.logf("doctor", "provider check did not finish by the deadline; its late result is dropped", .{});
    }
};

fn contains(ids: []const []u8, model: []const u8) bool {
    for (ids) |id| if (std.mem.eql(u8, id, model)) return true;
    return false;
}

/// One child process, in its own process group, whose exit doctor reads
/// after reaping it.
pub const ProcessProbe = struct {
    name: []const u8,
    /// What `spawn` runs. A queued check keeps it until a slot frees, and
    /// `spawn` drops it once it has tried the start, so `argv` may point
    /// into a frame that ends after the start.
    argv: []const []const u8 = &.{},
    child: std.process.Child = undefined,
    /// The child's entry in the process door's list, which `spawn` sets
    /// once it starts.
    slot: process_group.Slot = undefined,
    /// Taken at spawn, before the waiter can reap the child. It is also the
    /// id of the child's process group.
    pid: std.posix.pid_t = 0,
    spawn_error: ?anyerror = null,
    /// Never started, because too little of the limit was left to start
    /// it, the limit came while it waited for a slot, or a signal came first.
    not_started: bool = false,
    /// Never started for the first of those reasons, before the limit itself
    /// was reached.
    start_cutoff: bool = false,
    /// Killed at the deadline or at an ending signal, so it did not finish
    /// in time.
    stopped: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    term: ?std.process.Child.Term = null,
    /// Reads the child's stdout as it arrives. Null when doctor needs only
    /// the exit status, and then the child's stdout goes nowhere.
    status: ?*ChildStatusReader = null,
    /// The SIGSTOP `stopTrees` sent has landed. Doctor's own thread only.
    stop_landed: bool = false,
    /// When `spawn` started it, and, once `wait` has stopped it, how long it
    /// had run by then. Doctor's own thread only.
    started_at: i64 = 0,
    stopped_after_ms: i64 = 0,
    /// Whether `waitWithProgress` has already accounted for this probe finishing
    /// or failing to start. Doctor's own thread only.
    reported: bool = false,

    /// A check of `argv` that has not started. The caller adds it to the
    /// list `wait` stops before it spawns it.
    fn create(alloc: Allocator, name: []const u8, argv: []const []const u8, status: ?*ChildStatusReader) !*ProcessProbe {
        const probe = try alloc.create(ProcessProbe);
        probe.* = .{ .name = name, .argv = argv, .status = status };
        return probe;
    }

    /// Spawns `argv` in a new process group, with `environ_map` or doctor's
    /// own environment, then reads its stdout to the end and reaps it in a
    /// task of `waiters`. Its stderr, and its stdout when it has no status
    /// reader, go nowhere and are never read. A spawn that fails, or a child
    /// no task can wait for, is done at once with `spawn_error` set.
    fn spawn(self: *ProcessProbe, waiters: *std.Io.Group, environ_map: ?*const std.process.Environ.Map) void {
        // The start copies `argv`, and nothing reads it after.
        defer self.argv = &.{};
        // Before the first child exists, so a signal never ends doctor while
        // a child it started is left running.
        installStopHandler();
        debug_trace.logf("doctor", "starting check {s}", .{self.name});
        const io = io_mod.getIo();
        self.started_at = io_mod.milliTimestamp();
        const spawned = process_group.spawn(io, .{
            .argv = self.argv,
            .environ_map = environ_map,
            .stdin = .ignore,
            .stdout = if (self.status != null) .pipe else .ignore,
            .stderr = .ignore,
            .pgid = 0,
        }, .{}) catch |err| {
            self.spawn_error = err;
            self.done.store(true, .release);
            return;
        };
        self.child = spawned.child;
        self.slot = spawned.slot;
        self.pid = self.child.id.?;
        waiters.concurrent(io, waitForExit, .{self}) catch |err| {
            // Nothing would read or reap it, so it stops now.
            debug_trace.logf("doctor", "check {s} has no task to wait for it err={s}; killing it with what it started", .{ self.name, @errorName(err) });
            stopTrees(&.{self});
            process_group.release(self.slot);
            self.child.kill(io);
            self.spawn_error = err;
            self.done.store(true, .release);
        };
    }

    fn waitForExit(self: *ProcessProbe) void {
        const io = io_mod.getIo();
        if (self.child.stdout) |file| {
            var chunk: [4096]u8 = undefined;
            while (true) {
                const n = file.readStreaming(io, &.{&chunk}) catch |err| {
                    if (err == error.Canceled) debug_trace.logf("doctor", "check {s}: stopped reading its output, which a process outside its group held open", .{self.name});
                    break;
                };
                // A read into a buffer with room returns 0 only at the end.
                if (n == 0) break;
                if (self.status) |reader| reader.feed(chunk[0..n]);
            }
        }
        if (self.status) |reader| reader.end();
        // `wait` cancels this task only after it killed the child, so the
        // reap ends at once; it must not be cut short, or the child stays a
        // zombie.
        const protection = io.swapCancelProtection(.blocked);
        // Whatever the child started in its group goes with it, once the
        // child exited and before it is collected: until then its pid, which
        // is the group's id, names no other process, and the group id stays
        // taken while any member lives, so this reaches only them. The child
        // is still listed, so a close's pass that comes first finds it.
        // In steps, not one blocking waitid: macOS reports a stopped child to
        // that call again at once. A cancel is the wait's only error, and
        // the protection keeps it out.
        process_tree.waitWhileRunning(io, self.pid) catch {};
        if (builtin.is_test) if (test_before_group_kill) |hook| hook(self.pid);
        // Only a child that exited and is not collected: one that the kernel
        // collected itself, under an inherited ignored SIGCHLD, leaves a pid
        // that may name another program's group, and one that still runs is
        // `wait`'s to stop and stays listed until it is reaped. An empty group
        // fails with no such process, which leaves nothing to do.
        if (process_tree.exitedChildIsUncollected(self.pid)) {
            std.posix.kill(-self.pid, .KILL) catch {};
            process_group.release(self.slot);
        }
        self.term = self.child.wait(io) catch null;
        _ = io.swapCancelProtection(protection);
        process_group.release(self.slot);
        self.done.store(true, .release);
    }
};

/// Kills each check in `probes` that is still running, with everything it
/// started, in three steps over all of them: every check's group is
/// stopped, so none starts anything more; doctor waits, `stop_land_ms` in
/// all, until each stop has landed or the check has exited, since kill(2)
/// only queues a SIGSTOP and a check still running could start a server
/// after doctor looked; then each tree is walked and killed. Their waiters
/// then reap them.
fn stopTrees(probes: []const *ProcessProbe) void {
    for (probes) |p| if (!p.done.load(.acquire) and p.pid != 0) std.posix.kill(-p.pid, .STOP) catch {};
    const limit = io_mod.milliTimestamp() + stop_land_ms;
    while (true) {
        var waiting = false;
        for (probes) |p| {
            if (p.stop_landed or p.pid == 0) continue;
            // A check that has exited can start nothing, so it counts as stopped.
            if (p.done.load(.acquire) or (process_tree.processIsStopped(std.heap.c_allocator, p.pid) catch false)) {
                p.stop_landed = true;
            } else {
                waiting = true;
            }
        }
        if (!waiting or io_mod.milliTimestamp() >= limit) break;
        io_mod.sleep(std.time.ns_per_ms);
    }
    for (probes) |p| {
        if (p.done.load(.acquire) or p.pid == 0) continue;
        if (!p.stop_landed) debug_trace.logf("doctor", "check {s} did not stop within {d} ms; killing it with what it started anyway", .{ p.name, stop_land_ms });
        killTree(p.pid);
    }
}

/// Test builds only. The test "stopping a check that keeps starting processes
/// in groups of their own leaves none of them" sets it to run, with the pid of
/// the check, once `killTree` has listed what the check started and before it
/// stops them: the moment a stop path that left the check running loses what
/// the check starts next.
var test_after_listing: if (builtin.is_test) ?*const fn (root: std.posix.pid_t) void else void = if (builtin.is_test) null else {};

/// Test builds only. The test "a process a check started whose stop lands
/// late leaves none of what it starts" sets it to run, with the pid of the
/// check, right after `killTree` has sent a stop to each process it found:
/// the moment a stop that has not landed yet lets a process start more.
var test_after_stop: if (builtin.is_test) ?*const fn (root: std.posix.pid_t) void else void = if (builtin.is_test) null else {};

/// Test builds only. The same test sets it to run, with the pid of the check,
/// each time `killTree` has listed the check's tree again after a stop and
/// before it decides whether it has everything: the moment a stop path that
/// listed before its stops landed loses what a process starts next.
var test_after_relisting: if (builtin.is_test) ?*const fn (root: std.posix.pid_t) void else void = if (builtin.is_test) null else {};

/// Test builds only. The test "a process whose state cannot be read counts as
/// running until the stop wait ends" sets it to answer for
/// `process_tree.processIsStopped` in `waitForStops`.
var test_stop_probe: if (builtin.is_test) ?*const fn (pid: std.posix.pid_t) anyerror!bool else void = if (builtin.is_test) null else {};

/// Test builds only. The test "a check's waiter kills what is left in its
/// group while the check's pid is still its own and listed" sets it to run,
/// with the pid of the check, right before the check's waiter kills what is
/// left in the check's group once the check has exited.
var test_before_group_kill: if (builtin.is_test) ?*const fn (pid: std.posix.pid_t) void else void = if (builtin.is_test) null else {};

/// The most times `killTree` stops what it found and looks again before it
/// kills what it has. Each look after the first finds only what a process
/// started before its stop landed, so a few are enough.
const max_stop_rounds: usize = 8;

/// Kills the process group of `pid`, which `stopTrees` has stopped, and
/// every process `pid` started outside it, such as the stdio MCP servers an
/// `fx mcp show` child starts in groups of their own, and their helper. A
/// group kill alone would leave a server the child had started but not yet
/// told its helper about. A child that started nothing is only killed. Any
/// other tree is stopped, looked at again until no process in it is new
/// (`stopUntilNoneNew`), and killed whole, and a process the kill skipped is
/// resumed (`process_tree.Tracker`). Only for a child not yet reaped, so its
/// id cannot have been reused.
fn killTree(pid: std.posix.pid_t) void {
    var tree = process_tree.Tracker.init(std.heap.c_allocator) catch return killGroup(pid);
    defer tree.deinit();
    tree.refresh(pid) catch |err| debug_trace.logf("doctor", "check {d}: could not list the processes it started err={s}", .{ pid, @errorName(err) });
    if (builtin.is_test) if (test_after_listing) |hook| hook(pid);
    const outside_group = tree.processes.items.len > 0;
    if (outside_group) _ = stopUntilNoneNew(&tree, pid);
    // The group goes first, so the pass below, which resumes what it
    // stopped and did not kill, cannot let the child run again.
    killGroup(pid);
    if (!outside_group) return;
    const outside = tree.signalOutsideProcessGroupChecked(.KILL, pid);
    if (outside.incomplete) debug_trace.logf("doctor", "check {d}: some processes it started outside its group could not be killed", .{pid});
}

fn killGroup(pid: std.posix.pid_t) void {
    std.posix.kill(-pid, .KILL) catch std.posix.kill(pid, .KILL) catch {};
}

/// Stops every process `tree` lists, waits until each stop has landed, and
/// lists the tree of the check `pid` again, until a listing finds no process
/// it did not have (`process_tree.Tracker.stopUntilNoneNew`). A process the
/// check started outside its group, such as the MCP owner with the servers of
/// the other checks still to start, can start one more after a listing that
/// came before its stop landed. Each round waits at most `stop_land_ms`, as
/// `stopTrees` does, and after `max_stop_rounds` doctor kills what it has.
/// Says whether a listing found nothing new.
fn stopUntilNoneNew(tree: *process_tree.Tracker, pid: std.posix.pid_t) StopRounds {
    var subject_buf: [32]u8 = undefined;
    return tree.stopUntilNoneNew(pid, .{
        .trace_scope = "doctor",
        .subject = std.mem.print(&subject_buf, "check {d}", .{pid}) catch "check",
        .max_rounds = max_stop_rounds,
        .land_ms = stop_land_ms,
        .after_stop = if (builtin.is_test) test_after_stop else null,
        .after_relisting = if (builtin.is_test) test_after_relisting else null,
        .stop_probe = if (builtin.is_test) test_stop_probe else null,
    });
}

const StopRounds = process_tree.Tracker.StopRounds;

/// Waits, `stop_land_ms` at most, until every process `tree` lists has
/// stopped, exited, or is gone, and returns how many still ran when it
/// stopped waiting (`process_tree.Tracker.waitForStops`).
fn waitForStops(tree: *const process_tree.Tracker) usize {
    return tree.waitForStops(stop_land_ms, if (builtin.is_test) test_stop_probe else null);
}

/// The signals that end doctor early. Each child is in its own group, so the
/// terminal's Ctrl-C reaches only doctor, which then stops the children.
const ending_signals = [_]std.posix.SIG{ .INT, .TERM, .HUP };
/// The first ending signal, or 0. The handler only records it. Doctor's own
/// thread looks at it after each child it starts and in `wait`, stops every
/// check, and then ends by it with the handler removed.
var stop_signal: std.atomic.Value(@typeInfo(std.posix.SIG).@"enum".tag_type) = .init(0);
/// Null for a signal doctor was started to ignore, which stays ignored (`signal_disposition.zig`).
var previous_actions: [ending_signals.len]?std.posix.Sigaction = @splat(null);
var handles_ending_signals = false;

/// Only doctor's own thread calls this, before it starts a child.
fn installStopHandler() void {
    if (handles_ending_signals or builtin.is_test) return;
    handles_ending_signals = true;
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = recordStopSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    for (ending_signals, &previous_actions) |sig, *previous| previous.* = signal_disposition.installUnlessIgnored(sig, &action);
}

fn restoreSignalActions() void {
    if (!handles_ending_signals) return;
    handles_ending_signals = false;
    for (ending_signals, &previous_actions) |sig, *previous| {
        const old = previous.* orelse continue;
        std.posix.sigaction(sig, &old, null);
        previous.* = null;
    }
}

/// Async-signal-safe: one atomic compare-and-swap, on whichever thread the
/// signal reached.
fn recordStopSignal(sig: std.posix.SIG) callconv(.c) void {
    _ = stop_signal.cmpxchgStrong(0, @backingInt(sig), .seq_cst, .seq_cst);
}

/// Whether an ending signal reached doctor while its handler was in place.
pub fn stopRequested() bool {
    return stop_signal.load(.seq_cst) != 0;
}

/// Whether doctor stops its checks early: an ending signal came, or the
/// terminal hung up (`hung_up`, which doctor's stdout watch sets). A hang-up
/// stops the checks as a signal does (`tests/tla/doctor/Doctor.tla` Signal),
/// and doctor then exits quietly instead of by a signal.
fn stopping(hung_up: *const std.atomic.Value(bool)) bool {
    return stopRequested() or hung_up.load(.seq_cst);
}

/// `stopping`, asked right before a check starts. The stdout watch looks at
/// stdout only every 50 ms, so this also looks at `stdout` itself (null: the
/// process's stdout): a hang-up the watch has not seen yet starts no check
/// (`tests/tla/cli_hangup/CliHangup.tla` `GoneIsQuiet`).
fn stoppingBeforeStart(hung_up: *const std.atomic.Value(bool), stdout: ?std.posix.fd_t) bool {
    return stopping(hung_up) or terminal_hangup.terminalHungUp(stdout orelse std.posix.STDOUT_FILENO);
}

/// The `hung_up` of a run whose terminal never hangs up, such as a test's.
const terminal_open: std.atomic.Value(bool) = .init(false);

/// Ends doctor by the signal `wait` returned, as the signal would have ended
/// it without doctor's handler, which `wait` has removed. Returns only when
/// what doctor found in place lets the process go on.
pub fn endBySignal(sig: std.posix.SIG) void {
    _ = std.c.raise(sig);
}

/// `fx mcp show` and the other `fx mcp` commands read a name that starts
/// with "-" as an option, and take no "--" before a name, so such a server
/// gets no child and no command in its fix.
fn readsAsOption(name: []const u8) bool {
    return name.len > 0 and name[0] == '-';
}

/// How many MCP server checks run at once on this machine (`serverCapFor`).
pub fn serverCap() usize {
    return serverCapFor(std.Thread.getCpuCount() catch min_server_checks);
}

/// One check for each of `cpus` CPUs, between `min_server_checks` and
/// `max_server_checks`, so many servers do not starve each other of the one
/// deadline.
fn serverCapFor(cpus: usize) usize {
    return std.math.clamp(cpus, min_server_checks, max_server_checks);
}

/// How much of a `limit_ms` limit must be left for a queued check to start:
/// `max_check_share_ms`, or a quarter (`check_share_divisor`) of a shorter
/// limit, so a short test limit still starts checks.
fn checkShareMs(limit_ms: i64) i64 {
    return @min(max_check_share_ms, @divTrunc(limit_ms, check_share_divisor));
}

/// Why checks still queued were never started: too little of the limit was
/// left to start one, the limit came while every slot was taken, an ending
/// signal came, or the terminal hung up.
const DropReason = enum { cutoff, limit, signal, hang_up };

/// The MCP server checks, one for each idle server in config order. At most
/// `cap` of them run at a time; the ones from `next` on wait for a slot.
pub const ServerChecks = struct {
    probes: []const *ProcessProbe = &.{},
    next: usize = 0,
    cap: usize = 1,
    /// The last moment a queued check may start: the deadline less the
    /// check's share of the limit (`checkShareMs`).
    last_start: i64 = std.math.maxInt(i64),
    /// Set when the terminal hung up (`stopping`).
    hung_up: *const std.atomic.Value(bool) = &terminal_open,
    /// The terminal doctor writes to, which each start looks at
    /// (`stoppingBeforeStart`). Null: the process's stdout. A test gives it
    /// a pty of its own.
    stdout: ?std.posix.fd_t = null,

    /// Starts the queued checks in order while fewer than `cap` run. Before
    /// each start it looks, in this order, at `last_start`, past which it
    /// drops the rest, so a check the limit cuts has had at least its share
    /// of it; then at an ending signal or a hang-up, and the deadline.
    /// Doctor's own thread only.
    pub fn startMore(self: *ServerChecks, waiters: *std.Io.Group, deadline: i64) void {
        while (self.next < self.probes.len and self.running() < self.cap) {
            if (io_mod.milliTimestamp() >= self.last_start) return self.dropQueued(.cutoff);
            if (stoppingBeforeStart(self.hung_up, self.stdout) or io_mod.milliTimestamp() >= deadline) return;
            self.probes[self.next].spawn(waiters, null);
            self.next += 1;
        }
    }

    /// The checks started that have not ended. A check holds its slot until
    /// its waiter has reaped it.
    fn running(self: *const ServerChecks) usize {
        var count: usize = 0;
        for (self.probes[0..self.next]) |p| {
            if (!p.done.load(.acquire)) count += 1;
        }
        return count;
    }

    /// The checks still queued are never started. Each gets a trace line
    /// that names it and says why.
    fn dropQueued(self: *ServerChecks, reason: DropReason) void {
        const why = switch (reason) {
            .cutoff => "too little of doctor's limit was left to start it",
            .limit => "doctor's limit came while it waited for a slot",
            .signal => "doctor got a signal first",
            .hang_up => "doctor's terminal hung up first",
        };
        for (self.probes[self.next..]) |p| {
            debug_trace.logf("doctor", "check {s} was never started, since {s}; dropping it", .{ p.name, why });
            p.start_cutoff = reason == .cutoff;
            p.not_started = true;
            p.done.store(true, .release);
        }
        self.next = self.probes.len;
    }
};

/// Queues one `fx mcp show NAME --json` check for each idle server, appends
/// each to `processes`, and starts the first ones up to `cap`, as
/// `ServerChecks.startMore` allows under `deadline`, which ends a limit of
/// `limit_ms`; `wait` starts the rest. An unapproved, rejected, or disabled
/// server is never idle, so it never gets a check. A queued check is in
/// `processes` before it can start, so `wait` always reaches it. No check
/// starts once `hung_up` is set.
pub fn startServerChildren(
    alloc: Allocator,
    waiters: *std.Io.Group,
    processes: *std.ArrayList(*ProcessProbe),
    statuses: []const mcp_runtime.Status,
    self_exe: []const u8,
    deadline: i64,
    limit_ms: i64,
    cap: usize,
    hung_up: *const std.atomic.Value(bool),
) !ServerChecks {
    const first = processes.items.len;
    for (statuses) |status| {
        if (status.state != .idle or readsAsOption(status.name)) continue;
        try processes.ensureUnusedCapacity(alloc, 1);
        const name = try alloc.dupe(u8, status.name);
        const argv = try alloc.dupe([]const u8, &.{ self_exe, "mcp", "show", name, "--json" });
        const reader = try alloc.create(ChildStatusReader);
        reader.init();
        processes.appendAssumeCapacity(try ProcessProbe.create(alloc, name, argv, reader));
    }
    // A copy, since gh's append may move the list.
    var servers: ServerChecks = .{
        .probes = try alloc.dupe(*ProcessProbe, processes.items[first..]),
        .cap = @max(1, cap),
        .last_start = deadline - checkShareMs(limit_ms),
        .hung_up = hung_up,
    };
    servers.startMore(waiters, deadline);
    return servers;
}

/// Starts `gh repo view --json url` in the workspace, which doctor runs in,
/// unless an ending signal or a hang-up came first (`stopping`), and appends
/// it to `processes`. gh
/// then reads the repository's remotes, the host, the active account,
/// `GH_HOST`, and `GH_REPO` itself, as it does for `fx pr` and `fx issue`.
/// It gets the environment those get, with prompts and the update check
/// turned off, so it never waits on a person or writes its update state.
pub fn startGh(alloc: Allocator, waiters: *std.Io.Group, processes: *std.ArrayList(*ProcessProbe), hung_up: *const std.atomic.Value(bool)) !?*ProcessProbe {
    if (stoppingBeforeStart(hung_up, null)) {
        const why = if (stopRequested()) "doctor got a signal first" else "doctor's terminal hung up first";
        debug_trace.logf("doctor", "check gh was never started, since {s}", .{why});
        return null;
    }
    try processes.ensureUnusedCapacity(alloc, 1);
    const probe = try ProcessProbe.create(alloc, "gh", &.{ "gh", "repo", "view", "--json", "url" }, null);
    processes.appendAssumeCapacity(probe);
    var environ = io_mod.cloneEnvironMap(alloc) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            probe.spawn_error = err;
            probe.done.store(true, .release);
            return probe;
        },
    };
    defer environ.deinit();
    try environ.put("GH_PROMPT_DISABLED", "1");
    try environ.put("GH_NO_UPDATE_NOTIFIER", "1");
    probe.spawn(waiters, &environ);
    return probe;
}

fn allDone(catalog: ?*CatalogProbe, processes: []const *ProcessProbe) bool {
    if (catalog) |c| if (!c.done.load(.acquire)) return false;
    for (processes) |p| if (!p.done.load(.acquire)) return false;
    return true;
}

/// One probe that finished before doctor's deadline, for incremental progress.
pub const Completion = struct {
    kind: enum { provider, mcp_server, gh },
    /// The MCP server's name for `.mcp_server`; empty otherwise.
    name: []const u8 = "",
    done: usize,
    total: usize,
};

/// Called on doctor's own thread once per probe that completes in time.
pub const Progress = struct {
    context: *anyopaque,
    report: *const fn (context: *anyopaque, event: Completion) void,
};

/// Waits until every probe is done, the deadline passes, an ending signal
/// arrives, or the terminal hangs up (`hung_up`), starting queued server
/// checks as slots free, then stops and
/// joins everything doctor started, so nothing runs after it returns. It
/// notes which probes finished in time, marks the checks still queued as
/// never started, cancels and awaits a catalog request still out, kills
/// every child still running with what it started, gives the waiters a
/// short grace to reap them, and then cancels and joins the waiters. It then
/// removes the signal handler and returns the signal that arrived, if one
/// did, for `endBySignal`.
pub fn wait(deadline: i64, catalog: ?*CatalogProbe, processes: []const *ProcessProbe, waiters: *std.Io.Group, servers: ?*ServerChecks, hung_up: *const std.atomic.Value(bool)) ?std.posix.SIG {
    return waitWithProgress(deadline, catalog, processes, processes.len, waiters, servers, hung_up, null);
}

/// Like `wait`, also reporting each probe that completes before `deadline` and
/// before an ending signal or hang-up. `processes[0..server_children]` are MCP
/// server checks; entries after them are `gh`.
pub fn waitWithProgress(
    deadline: i64,
    catalog: ?*CatalogProbe,
    processes: []const *ProcessProbe,
    server_children: usize,
    waiters: *std.Io.Group,
    servers: ?*ServerChecks,
    hung_up: *const std.atomic.Value(bool),
    progress: ?Progress,
) ?std.posix.SIG {
    const io = io_mod.getIo();
    var catalog_reported = if (catalog) |c| c.start_error != null else true;
    var total: usize = @intFromBool(!catalog_reported);
    for (processes) |p| {
        if (p.not_started or p.spawn_error != null) {
            p.reported = true;
        } else if (!p.reported) {
            total += 1;
        }
    }
    var completed: usize = 0;
    while (true) {
        if (servers) |queue| queue.startMore(waiters, deadline);
        const stop_now = stopping(hung_up);
        const timed_out = io_mod.milliTimestamp() >= deadline;
        if (!stop_now and !timed_out) {
            if (progress) |hook| reportCompleted(hook, catalog, &catalog_reported, processes, server_children, &completed, total);
        }
        if (timed_out or allDone(catalog, processes) or stop_now) break;
        io_mod.sleep(poll_ms * std.time.ns_per_ms);
    }
    const reason: DropReason = if (stopRequested()) .signal else if (hung_up.load(.seq_cst)) .hang_up else .limit;
    if (servers) |queue| queue.dropQueued(reason);
    const why = switch (reason) {
        .signal => "before doctor got a signal",
        .hang_up => "before doctor's terminal hung up",
        .limit, .cutoff => "by the deadline",
    };
    if (catalog) |c| c.finish(io);
    const stopped_at = io_mod.milliTimestamp();
    for (processes) |p| if (!p.done.load(.acquire) and p.pid != 0) {
        debug_trace.logf("doctor", "check {s} did not finish {s}; killing it with what it started and dropping its late result", .{ p.name, why });
        p.stopped_after_ms = stopped_at - p.started_at;
        p.stopped.store(true, .release);
    };
    stopTrees(processes);
    const reap_deadline = io_mod.milliTimestamp() + reap_grace_ms;
    while (io_mod.milliTimestamp() < reap_deadline and !allDone(null, processes)) {
        io_mod.sleep(poll_ms * std.time.ns_per_ms);
    }
    for (processes) |p| if (!p.done.load(.acquire)) {
        debug_trace.logf("doctor", "check {s} was not reaped within the grace; cancelling its waiter", .{p.name});
    };
    waiters.cancel(io);
    // A signal from here on takes the action doctor found in place.
    restoreSignalActions();
    const raw = stop_signal.load(.seq_cst);
    if (raw == 0) return null;
    return @fromBackingInt(raw);
}

/// The network checks doctor waits on, for its wait notice.
pub const Waiting = struct {
    /// The provider whose model list doctor asked for, if it asked.
    provider: ?model_provider.ProviderId = null,
    /// The MCP server checks started or queued.
    mcp_servers: usize = 0,
    gh: enum { not_checked, checking } = .not_checked,
};

/// The line doctor writes to a terminal's stderr while it waits on the
/// network checks it started, such as `checking AI Gateway, 3 MCP servers,
/// and gh (up to 5 s)...`, or null when it started none. The caller owns it.
pub fn waitNotice(alloc: Allocator, waiting: Waiting, deadline_ms: i64) Allocator.Error!?[]u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(alloc);
    var server_text: ?[]u8 = null;
    defer if (server_text) |text| alloc.free(text);
    if (waiting.provider) |id| try parts.append(alloc, providerLabel(id));
    if (waiting.mcp_servers > 0) {
        server_text = try fmt_rt.allocPrint(alloc, "{d} MCP server{s}", .{ waiting.mcp_servers, if (waiting.mcp_servers == 1) "" else "s" });
        try parts.append(alloc, server_text.?);
    }
    if (waiting.gh == .checking) try parts.append(alloc, "gh");
    const limit = seconds(deadline_ms);
    const p = parts.items;
    return switch (p.len) {
        0 => null,
        1 => try fmt_rt.allocPrint(alloc, "checking {s} (up to {d} s)...\n", .{ p[0], limit }),
        2 => try fmt_rt.allocPrint(alloc, "checking {s} and {s} (up to {d} s)...\n", .{ p[0], p[1], limit }),
        else => try fmt_rt.allocPrint(alloc, "checking {s}, {s}, and {s} (up to {d} s)...\n", .{ p[0], p[1], p[2], limit }),
    };
}

fn reportCompleted(
    hook: Progress,
    catalog: ?*CatalogProbe,
    catalog_reported: *bool,
    processes: []const *ProcessProbe,
    server_children: usize,
    completed: *usize,
    total: usize,
) void {
    if (!catalog_reported.*) if (catalog) |c| if (c.done.load(.acquire)) {
        catalog_reported.* = true;
        completed.* += 1;
        hook.report(hook.context, .{ .kind = .provider, .done = completed.*, .total = total });
    };
    for (processes, 0..) |p, i| {
        if (p.reported or !p.done.load(.acquire)) continue;
        p.reported = true;
        if (p.not_started or p.spawn_error != null or p.stopped.load(.acquire)) continue;
        completed.* += 1;
        hook.report(hook.context, .{
            .kind = if (i < server_children) .mcp_server else .gh,
            .name = if (i < server_children) p.name else "",
            .done = completed.*,
            .total = total,
        });
    }
}

/// One line for stderr when a single probe finishes in time, such as
/// `checked MCP server slack (1/13)\n`. Outside names are escaped for terminal
/// safety (RULES.md R4.6). The caller owns it.
pub fn completionNotice(alloc: Allocator, event: Completion, provider: model_provider.ProviderId) Allocator.Error![]u8 {
    return switch (event.kind) {
        .provider => fmt_rt.allocPrint(alloc, "checked {s} ({d}/{d})\n", .{ providerLabel(provider), event.done, event.total }),
        .mcp_server => alloc.print("checked MCP server {f} ({d}/{d})\n", .{ text_utils.terminalSafe(event.name), event.done, event.total }),
        .gh => fmt_rt.allocPrint(alloc, "checked gh ({d}/{d})\n", .{ event.done, event.total }),
    };
}

fn providerLabel(provider: model_provider.ProviderId) []const u8 {
    return switch (provider) {
        .gateway => "AI Gateway",
        .codex => "ChatGPT",
        .grok => "Grok",
        .google => "Google",
        .configured => "the configured provider",
    };
}

/// The name the checks give `provider`: the gateway endpoint, by its
/// address, while that setting is on.
fn checkedLabel(buf: []u8, provider: model_provider.ProviderId) []const u8 {
    if (provider == .gateway) if (gateway_endpoint.shownBaseUrl()) |base| {
        return std.mem.print(buf, "the gateway endpoint at {s}", .{base}) catch providerLabel(provider);
    };
    return providerLabel(provider);
}

/// The provider and model checks from the catalog slot, read after `wait`:
/// a request that had not finished by the deadline is a provider that could
/// not be reached. The credential counts as accepted only when the provider
/// answered for it; a public list says nothing about it.
pub fn catalogChecks(
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    probe: *const CatalogProbe,
    provider: model_provider.ProviderId,
    deadline_ms: i64,
) !void {
    var label_buf: [96]u8 = undefined;
    const label = checkedLabel(&label_buf, provider);
    const login = doctor_runtime.loginCommand(provider);
    if (probe.start_error) |err| {
        try appendStaticFix(checks, alloc, .provider, .fail, try alloc.print("fx could not start the check of {s} ({f})", .{ label, error_words.of(err) }), doctor_areas.Area.again(.auth));
        return;
    }
    if (!probe.in_time) {
        try appendStaticFix(checks, alloc, .provider, .fail, try fmt_rt.allocPrint(alloc, "could not reach {s} in {d} s", .{ label, seconds(deadline_ms) }), "check the network connection, then " ++ doctor_areas.Area.again(.auth));
        return;
    }
    switch (probe.outcome) {
        .built_in => |has_model| {
            try appendStaticFix(checks, alloc, .auth, .warn, try fmt_rt.allocPrint(alloc, "fx used its built-in {s} model list. The credential was not verified.", .{label}), "send a prompt to check access");
            if (has_model) {
                try appendCheck(checks, alloc, .model, .ok, try fmt_rt.allocPrint(alloc, "{s} is in the built-in list", .{probe.model}), null);
            } else {
                try appendStaticFix(checks, alloc, .model, .warn, try fmt_rt.allocPrint(alloc, "{s} is not in the built-in list", .{probe.model}), "fx models");
            }
        },
        .failed => |category| switch (category) {
            .authentication => try appendStaticFix(checks, alloc, .auth, .fail, try fmt_rt.allocPrint(alloc, "{s} refused the credential", .{label}), login),
            .rate_limited => try appendStaticFix(checks, alloc, .provider, .warn, try fmt_rt.allocPrint(alloc, "{s} rate-limited the check, so the credential is not confirmed", .{label}), doctor_areas.Area.again(.auth) ++ " in a minute"),
            .malformed_response => try appendStaticFix(checks, alloc, .provider, .fail, try fmt_rt.allocPrint(alloc, "{s} sent a model list fx cannot read", .{label}), doctor_areas.Area.again(.auth) ++ " later"),
            .resource_exhausted => try appendStaticFix(checks, alloc, .provider, .fail, try alloc.dupe(u8, "fx ran out of memory reading the model list"), "close other programs, then " ++ doctor_areas.Area.again(.auth)),
            // The provider answered, but with an error status.
            .gateway_unavailable, .http_status => try appendStaticFix(checks, alloc, .provider, .fail, try fmt_rt.allocPrint(alloc, "{s} answered the check with an error", .{label}), doctor_areas.Area.again(.auth) ++ " later"),
            .cancellation, .transport, .runtime => try appendStaticFix(checks, alloc, .provider, .fail, try fmt_rt.allocPrint(alloc, "could not reach {s}", .{label}), "check the network connection, then " ++ doctor_areas.Area.again(.auth)),
        },
        .loaded => |loaded| {
            if (loaded.refused_key) {
                try appendStaticFix(checks, alloc, .auth, .fail, try fmt_rt.allocPrint(alloc, "{s} refused the credential", .{label}), login);
            } else if (loaded.public_only) |reason| {
                const fix = if (reason == .fx_login_team_required) "fx teams" else login;
                try appendStaticFix(checks, alloc, .auth, .warn, try fmt_rt.allocPrint(alloc, "{s} sent only its public model list, so the credential is not confirmed", .{label}), fix);
            } else {
                try appendCheck(checks, alloc, .auth, .ok, try fmt_rt.allocPrint(alloc, "{s} accepted the credential", .{label}), null);
            }
            if (loaded.has_model) {
                try appendCheck(checks, alloc, .model, .ok, try fmt_rt.allocPrint(alloc, "{s} is available", .{probe.model}), null);
            } else if (loaded.public_only != null) {
                try appendStaticFix(checks, alloc, .model, .warn, try fmt_rt.allocPrint(alloc, "{s} is not in the models fx can see", .{probe.model}), "fx models");
            } else {
                try appendStaticFix(checks, alloc, .model, .fail, try fmt_rt.allocPrint(alloc, "{s} is not an available model", .{probe.model}), "fx models");
            }
        },
    }
}

fn seconds(ms: i64) i64 {
    return doctor_areas.deadlineSeconds(ms);
}

/// One line for each MCP server checked by a child, read after `wait`, and
/// what doctor found for each in `results`.
pub fn serverChildChecks(
    checks: *std.ArrayList(Check),
    results: *std.ArrayList(ServerResult),
    alloc: Allocator,
    children: []const *ProcessProbe,
    deadline_ms: i64,
) !void {
    for (children) |c| {
        try results.ensureUnusedCapacity(alloc, 1);
        const found = try serverChildCheck(checks, alloc, c, deadline_ms);
        results.appendAssumeCapacity(.{ .name = c.name, .connection = found.connection, .authentication = found.authentication });
    }
}

const Found = struct {
    connection: ServerResult.Connection,
    authentication: ServerResult.Authentication = .not_checked,
};

/// `fx mcp VERB NAME` with NAME quoted for a shell, so a name from a config
/// file is always one argument and never a command of its own. The caller
/// owns it.
fn mcpCommand(alloc: Allocator, verb: []const u8, name: []const u8) Allocator.Error![]u8 {
    const quoted = try command_lex.quoteWord(alloc, name);
    defer alloc.free(quoted);
    return fmt_rt.allocPrint(alloc, "fx mcp {s} {s}", .{ verb, quoted });
}

/// Appends a check whose fix is `fx mcp VERB NAME`. It takes `detail` and frees it when the fix cannot be made, which
/// `appendCheck` could not do for a detail it never received.
fn appendMcpCheck(checks: *std.ArrayList(Check), alloc: Allocator, status: CheckStatus, detail: []u8, verb: []const u8, name: []const u8) !void {
    const fix = mcpCommand(alloc, verb, name) catch |err| {
        alloc.free(detail);
        return err;
    };
    try appendCheck(checks, alloc, .mcp, status, detail, fix);
}

fn serverChildCheck(checks: *std.ArrayList(Check), alloc: Allocator, c: *const ProcessProbe, deadline_ms: i64) !Found {
    const failed: Found = .{ .connection = .failed };
    const timed_out: Found = .{ .connection = .timed_out };
    if (c.not_started) {
        const detail = if (c.start_cutoff)
            try fmt_rt.allocPrint(alloc, "{s} was not checked: too little of doctor's {d} s limit was left to start it", .{ c.name, seconds(deadline_ms) })
        else
            try fmt_rt.allocPrint(alloc, "{s} was not checked: doctor reached its {d} s limit before it could start the check", .{ c.name, seconds(deadline_ms) });
        try appendMcpCheck(checks, alloc, .fail, detail, "show", c.name);
        return timed_out;
    }
    if (c.stopped.load(.acquire)) {
        // Its own time, which a check started late in the limit had less of.
        const tenths = @divTrunc(c.stopped_after_ms + 50, 100);
        try appendMcpCheck(checks, alloc, .fail, try fmt_rt.allocPrint(alloc, "{s} did not answer in {d}.{d} s, when doctor's {d} s limit ended", .{ c.name, @divTrunc(tenths, 10), @mod(tenths, 10), seconds(deadline_ms) }), "show", c.name);
        return timed_out;
    }
    if (c.spawn_error) |err| {
        try appendMcpCheck(checks, alloc, .fail, try alloc.print("{s} could not be checked: fx could not start a check ({f})", .{ c.name, error_words.of(err) }), "show", c.name);
        return failed;
    }
    const term = c.term orelse {
        try appendMcpCheck(checks, alloc, .fail, try fmt_rt.allocPrint(alloc, "{s} could not be checked: fx lost its check", .{c.name}), "show", c.name);
        return failed;
    };
    if (term != .exited) {
        try appendMcpCheck(checks, alloc, .fail, try alloc.print("{s}: fx crashed while checking it ({f})", .{ c.name, term }), "show", c.name);
        return failed;
    }
    const parsed = c.status.?.result() catch {
        try appendMcpCheck(checks, alloc, .fail, try fmt_rt.allocPrint(alloc, "{s}: fx could not read its check", .{c.name}), "show", c.name);
        return failed;
    };
    const word = std.meta.stringToEnum(ChildWord, parsed.status) orelse return wordFailure(checks, alloc, c.name, parsed.status, parsed.err);
    switch (word) {
        .ready => {
            try appendCheck(checks, alloc, .mcp, .ok, try alloc.print("{s} {f}", .{ c.name, status_words.ready(parsed.tools) }), null);
            return .{ .connection = .ready, .authentication = .ok };
        },
        .needs_login => {
            try appendMcpCheck(checks, alloc, .fail, try fmt_rt.allocPrint(alloc, "{s} needs sign-in", .{c.name}), "login", c.name);
            return .{ .connection = .failed, .authentication = .needs_login };
        },
        // Not connected yet, with a login saved: an idle server whose sign-in is in order gets no line (`statusLine`).
        .idle => if (parsed.saved_login) return .{ .connection = .not_checked } else return didNotStart(checks, alloc, c.name),
        .connecting, .retrying => return didNotStart(checks, alloc, c.name),
        .failed => return wordFailure(checks, alloc, c.name, parsed.status, parsed.err),
        // Doctor starts a check only for an idle server, so these mean the config changed after doctor read it.
        .disabled, .waiting_for_approval, .rejected, .not_supported, .missing_env, .invalid_env => return wordFailure(checks, alloc, c.name, parsed.status, parsed.err),
    }
}

fn didNotStart(checks: *std.ArrayList(Check), alloc: Allocator, name: []const u8) !Found {
    try appendMcpCheck(checks, alloc, .fail, try fmt_rt.allocPrint(alloc, "{s} did not start", .{name}), "show", name);
    return .{ .connection = .failed };
}

/// The `status` words `fx mcp show NAME --json` writes: `token` in `src/core/mcp_host/status_words.zig`, which a test here walks.
const ChildWord = enum {
    ready,
    needs_login,
    connecting,
    retrying,
    idle,
    failed,
    disabled,
    waiting_for_approval,
    rejected,
    not_supported,
    missing_env,
    invalid_env,
};

/// A failed line in the child's own word and error, for a status that has no finding of its own.
fn wordFailure(checks: *std.ArrayList(Check), alloc: Allocator, name: []const u8, word: []const u8, err: ?[]const u8) !Found {
    try appendMcpCheck(checks, alloc, .fail, try fmt_rt.allocPrint(alloc, "{s} {s}: {s}", .{ name, word, err orelse "no detail" }), "show", name);
    return .{ .connection = .failed };
}

/// Lines for servers that get no child, as the doctor process's own runtime
/// reads them without starting any.
pub fn serverStatusChecks(checks: *std.ArrayList(Check), alloc: Allocator, statuses: []const mcp_runtime.Status) !void {
    for (statuses) |s| {
        const status, const detail = (try statusLine(alloc, s)) orelse continue;
        // A server the person turned off or rejected is their choice, not a
        // problem, so its line has no fix.
        const fix = if (status == .ok) null else statusFix(alloc, s) catch |err| {
            alloc.free(detail);
            return err;
        };
        try appendCheck(checks, alloc, .mcp, status, detail, fix);
    }
}

/// The status and detail of a server that gets no child, or null when it
/// gets one, so that each configured server gets one line. The caller owns
/// the detail.
fn statusLine(alloc: Allocator, s: mcp_runtime.Status) Allocator.Error!?struct { CheckStatus, []u8 } {
    return switch (s.state) {
        .idle => if (readsAsOption(s.name)) .{ .warn, try fmt_rt.allocPrint(alloc, "{s} was not checked: fx mcp show reads a name that starts with \"-\" as an option", .{s.name}) } else null,
        .waiting_for_approval => .{ .warn, try fmt_rt.allocPrint(alloc, "{s} is waiting for approval", .{s.name}) },
        .missing_env, .invalid_env => .{ .fail, try fmt_rt.allocPrint(alloc, "{s} needs {s}", .{ s.name, s.missing orelse "an environment variable" }) },
        .unsupported => .{ .warn, try fmt_rt.allocPrint(alloc, "{s} uses a transport fx does not support", .{s.name}) },
        .failed => .{ .fail, try fmt_rt.allocPrint(alloc, "{s} failed: {s}", .{ s.name, s.last_error orelse "no detail" }) },
        .disabled => .{ .ok, try fmt_rt.allocPrint(alloc, "{s} is turned off, so fx does not start it", .{s.name}) },
        .rejected => .{ .ok, try fmt_rt.allocPrint(alloc, "{s} was rejected, so fx does not start it", .{s.name}) },
        .connecting, .ready, .retrying => null,
    };
}

/// The fix on a server's status line. Every `fx mcp` command reads a name
/// that starts with "-" as an option and takes no "--" before it, so such a
/// server, whatever its state, can only be renamed in the file it comes
/// from; that is decided before the state is. The caller owns it.
fn statusFix(alloc: Allocator, s: mcp_runtime.Status) Allocator.Error![]u8 {
    if (readsAsOption(s.name)) {
        const file = try configFile(alloc, s);
        defer alloc.free(file);
        return fmt_rt.allocPrint(alloc, "rename the server in {s} so its name does not start with \"-\"", .{file});
    }
    return switch (s.state) {
        .waiting_for_approval => mcpCommand(alloc, "approve", s.name),
        .missing_env, .invalid_env => {
            const variable = if (s.missing) |name| try command_lex.quoteWord(alloc, name) else try alloc.dupe(u8, "the variable");
            defer alloc.free(variable);
            return fmt_rt.allocPrint(alloc, "set {s}, then " ++ doctor_areas.Area.again(.mcp), .{variable});
        },
        .unsupported => {
            const quoted = try command_lex.quoteWord(alloc, s.name);
            defer alloc.free(quoted);
            if (s.source == .mod) {
                const file = try configFile(alloc, s);
                defer alloc.free(file);
                return fmt_rt.allocPrint(alloc, "give {s} a stdio command or an HTTP URL in {s}", .{ quoted, file });
            }
            return fmt_rt.allocPrint(alloc, "give {s} a stdio command or an HTTP URL, or run fx mcp remove {s}", .{ quoted, quoted });
        },
        .idle, .failed, .connecting, .ready, .retrying, .rejected, .disabled => mcpCommand(alloc, "show", s.name),
    };
}

/// The file a server's config comes from, as fx names it to the user. Only
/// an ACP client gives `acp` servers, and doctor never runs under one.
fn configFile(alloc: Allocator, s: mcp_runtime.Status) Allocator.Error![]u8 {
    return switch (s.source) {
        .workspace => alloc.dupe(u8, ".mcp.json"),
        .profile, .acp => alloc.dupe(u8, profile_paths.displayText("~/.fx/mcp.json")),
        .mod => fmt_rt.allocPrint(alloc, "{s}/mods/{s}/mod.json", .{ profile_paths.displayRoot(), s.mod_name orelse "unknown" }),
    };
}

/// The gh line, read after `wait`, from how `gh repo view --json url` ended:
/// 0 when gh can use this repository, `gh_auth_required` when it needs a
/// sign-in. gh's output is never read, since it can hold remote URLs and
/// tokens; only its exit status is traced. Null `probe`: a signal ended the
/// checks before gh started, and doctor does not report.
pub fn ghCheck(checks: *std.ArrayList(Check), alloc: Allocator, probe: ?*const ProcessProbe, deadline_ms: i64) !void {
    const p = probe orelse return;
    const see_why = "run gh repo view to see why";
    if (p.spawn_error) |err| {
        const why = "fx pr --create and fx issue --create need it";
        if (err == error.FileNotFound) {
            return appendStaticFix(checks, alloc, .gh, .warn, try fmt_rt.allocPrint(alloc, "GitHub CLI not found on PATH; {s}", .{why}), "install gh from https://cli.github.com");
        }
        return appendStaticFix(checks, alloc, .gh, .warn, try alloc.print("GitHub CLI could not start ({f}); {s}", .{ error_words.of(err), why }), "gh --version");
    }
    if (p.stopped.load(.acquire)) {
        return appendStaticFix(checks, alloc, .gh, .warn, try fmt_rt.allocPrint(alloc, "gh repo view did not answer in {d} s", .{seconds(deadline_ms)}), see_why);
    }
    const term = p.term orelse return appendStaticFix(checks, alloc, .gh, .warn, try alloc.dupe(u8, "gh repo view gave no result"), see_why);
    debug_trace.logf("doctor", "gh repo view ended {f}", .{term});
    switch (term) {
        .exited => |code| switch (code) {
            0 => try appendCheck(checks, alloc, .gh, .ok, try alloc.dupe(u8, "gh can use this repository"), null),
            gh_auth_required => try appendStaticFix(checks, alloc, .gh, .warn, try alloc.dupe(u8, "gh is not signed in for this repository"), "gh auth login"),
            else => try appendStaticFix(checks, alloc, .gh, .warn, try alloc.dupe(u8, "gh could not use this repository"), see_why),
        },
        else => try appendStaticFix(checks, alloc, .gh, .warn, try alloc.print("gh repo view ended early ({f})", .{term}), see_why),
    }
}

fn freeChecks(alloc: Allocator, checks: *std.ArrayList(Check)) void {
    for (checks.items) |*entry| entry.deinit(alloc);
    checks.deinit(alloc);
}

/// Gives `reader` one whole child answer, as `waitForExit` does.
fn answer(reader: *ChildStatusReader, bytes: []const u8) void {
    reader.init();
    reader.feed(bytes);
    reader.end();
}

test "catalog checks cover every outcome the slot can hold after wait" {
    const alloc = std.testing.allocator;
    var probe: CatalogProbe = .{
        .provider = undefined,
        .access = .{ .public_only = .no_credential },
        .endpoint = "",
        .model = "m/one",
    };
    const Case = struct { done: bool, outcome: CatalogOutcome, want: []const struct { []const u8, CheckStatus } };
    const cases = [_]Case{
        // A late result counts as no answer, whatever it says.
        .{ .done = false, .outcome = .{ .loaded = .{ .has_model = true, .refused_key = false, .public_only = null } }, .want = &.{.{ "provider", .fail }} },
        .{ .done = true, .outcome = .{ .failed = .authentication }, .want = &.{.{ "auth", .fail }} },
        .{ .done = true, .outcome = .{ .failed = .rate_limited }, .want = &.{.{ "provider", .warn }} },
        .{ .done = true, .outcome = .{ .failed = .transport }, .want = &.{.{ "provider", .fail }} },
        .{ .done = true, .outcome = .{ .failed = .resource_exhausted }, .want = &.{.{ "provider", .fail }} },
        .{ .done = true, .outcome = .{ .loaded = .{ .has_model = true, .refused_key = false, .public_only = null } }, .want = &.{ .{ "auth", .ok }, .{ "model", .ok } } },
        .{ .done = true, .outcome = .{ .loaded = .{ .has_model = true, .refused_key = true, .public_only = .authenticated_credential_rejected } }, .want = &.{ .{ "auth", .fail }, .{ "model", .ok } } },
        .{ .done = true, .outcome = .{ .loaded = .{ .has_model = false, .refused_key = false, .public_only = null } }, .want = &.{ .{ "auth", .ok }, .{ "model", .fail } } },
        // A public list, such as an fx login with no team loads, never confirms the credential.
        .{ .done = true, .outcome = .{ .loaded = .{ .has_model = false, .refused_key = false, .public_only = .fx_login_team_required } }, .want = &.{ .{ "auth", .warn }, .{ "model", .warn } } },
        .{ .done = true, .outcome = .{ .loaded = .{ .has_model = true, .refused_key = false, .public_only = .no_credential } }, .want = &.{ .{ "auth", .warn }, .{ "model", .ok } } },
    };
    for (cases) |case| {
        probe.in_time = case.done;
        probe.outcome = case.outcome;
        var checks: std.ArrayList(Check) = .empty;
        defer freeChecks(alloc, &checks);
        try catalogChecks(&checks, alloc, &probe, .gateway, 5_000);
        try std.testing.expectEqual(case.want.len, checks.items.len);
        for (case.want, checks.items) |want, got| {
            try std.testing.expectEqualStrings(want[0], @tagName(got.name));
            try std.testing.expectEqual(want[1], got.status);
            try std.testing.expectEqual(got.status != .ok, got.fix != null);
        }
    }
}

test "a public list asks for the step that would let the provider answer" {
    const alloc = std.testing.allocator;
    var probe: CatalogProbe = .{ .provider = undefined, .access = .{ .public_only = .no_credential }, .endpoint = "", .model = "m", .in_time = true };
    const Case = struct { provider: model_provider.ProviderId, reason: credentials.CatalogPublicOnlyReason, fix: []const u8 };
    for ([_]Case{
        .{ .provider = .gateway, .reason = .fx_login_team_required, .fix = "fx teams" },
        .{ .provider = .gateway, .reason = .fx_login_refresh_required, .fix = "fx login" },
        .{ .provider = .codex, .reason = .chatgpt_subscription, .fix = "fx login codex" },
        .{ .provider = .grok, .reason = .grok_subscription, .fix = "fx login grok" },
    }) |case| {
        probe.outcome = .{ .loaded = .{ .has_model = true, .refused_key = false, .public_only = case.reason } };
        var checks: std.ArrayList(Check) = .empty;
        defer freeChecks(alloc, &checks);
        try catalogChecks(&checks, alloc, &probe, case.provider, 5_000);
        try std.testing.expectEqual(CheckStatus.warn, checks.items[0].status);
        try std.testing.expect(std.mem.endsWith(u8, checks.items[0].detail, "so the credential is not confirmed"));
        try std.testing.expectEqualStrings(case.fix, checks.items[0].fix.?);
    }
}

test "a refused key never reads as accepted" {
    const alloc = std.testing.allocator;
    var probe: CatalogProbe = .{ .provider = undefined, .access = .{ .public_only = .no_credential }, .endpoint = "", .model = "m", .in_time = true };
    probe.outcome = .{ .loaded = .{ .has_model = true, .refused_key = true, .public_only = .authenticated_credential_rejected } };
    var checks: std.ArrayList(Check) = .empty;
    defer freeChecks(alloc, &checks);
    try catalogChecks(&checks, alloc, &probe, .gateway, 5_000);
    try std.testing.expectEqual(CheckStatus.fail, checks.items[0].status);
    try std.testing.expectEqualStrings("fx login", checks.items[0].fix.?);
}

test "deadline override accepts only a bounded number that is not negative" {
    try std.testing.expectEqual(default_deadline_ms, parseDeadlineMs(null));
    try std.testing.expectEqual(@as(i64, 0), parseDeadlineMs("0"));
    try std.testing.expectEqual(@as(i64, 1), parseDeadlineMs("1"));
    try std.testing.expectEqual(max_test_deadline_ms, parseDeadlineMs("60000"));
    for ([_][]const u8{ "-1", "abc", "", "60001" }) |raw| {
        try std.testing.expectEqual(default_deadline_ms, parseDeadlineMs(raw));
    }
    try std.testing.expectEqual(@as(i64, 1), seconds(1));
    try std.testing.expectEqual(@as(i64, 5), seconds(5_000));
    try std.testing.expectEqual(@as(i64, 2), seconds(1_001));
}

/// Stands in for a provider that never answers: only the cancel flag ends
/// its catalog request.
const HungCatalog = struct {
    returned: std.atomic.Value(bool) = .init(false),
    fn fetch(raw: ?*anyopaque, _: Allocator, input: gateway_provider.CliModelCatalogInput) gateway_provider.CliModelCatalogResult {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        while (!input.cancel_flag.?.load(.acquire)) io_mod.sleep(std.time.ns_per_ms);
        self.returned.store(true, .release);
        return .{ .failure = .{ .access = .init(input.access), .anonymous_fallback_used = false, .failure = .{ .category = .cancellation } } };
    }
};

test "a terminal hang-up ends doctor's wait long before its deadline and starts no other check" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var hung: HungCatalog = .{};
    var probe: CatalogProbe = .{
        .provider = .{ .context = &hung, .fetch_fn = HungCatalog.fetch },
        .access = .{ .public_only = .no_credential },
        .endpoint = "",
        .model = "m",
    };
    probe.start();
    try std.testing.expect(probe.start_error == null);
    // As doctor's stdout watch leaves it once the terminal hung up.
    var hung_up = std.atomic.Value(bool).init(true);
    const alloc = std.heap.c_allocator;
    var waiters: std.Io.Group = .init;
    var processes: std.ArrayList(*ProcessProbe) = .empty;
    const queued = [_]mcp_runtime.Status{.{ .name = "queued", .source = .profile, .transport = .stdio, .state = .idle }};
    const far = io_mod.milliTimestamp() + 60_000;
    var servers = try startServerChildren(alloc, &waiters, &processes, &queued, "/nonexistent/fx", far, 60_000, 4, &hung_up);
    try std.testing.expectEqual(@as(usize, 0), servers.next);
    try std.testing.expect(try startGh(alloc, &waiters, &processes, &hung_up) == null);
    const started = io_mod.milliTimestamp();
    // No signal came, so wait returns none.
    try std.testing.expect(wait(far, &probe, processes.items, &waiters, &servers, &hung_up) == null);
    try std.testing.expect(io_mod.milliTimestamp() - started < reap_grace_ms);
    try std.testing.expect(hung.returned.load(.acquire));
    try std.testing.expect(!probe.in_time);
    try std.testing.expect(processes.items[0].not_started);
    try std.testing.expectEqual(@as(std.posix.pid_t, 0), processes.items[0].pid);
}

test "a catalog request still out at the deadline is cancelled and joined before wait returns" {
    var hung: HungCatalog = .{};
    var probe: CatalogProbe = .{
        .provider = .{ .context = &hung, .fetch_fn = HungCatalog.fetch },
        .access = .{ .public_only = .no_credential },
        .endpoint = "",
        .model = "m",
    };
    probe.start();
    try std.testing.expect(probe.start_error == null);
    var waiters: std.Io.Group = .init;
    const started = io_mod.milliTimestamp();
    try std.testing.expect(wait(started + 50, &probe, &.{}, &waiters, null, &terminal_open) == null);
    try std.testing.expect(hung.returned.load(.acquire));
    try std.testing.expect(probe.task == null);
    try std.testing.expect(!probe.in_time);
    try std.testing.expect(io_mod.milliTimestamp() - started < 50 + reap_grace_ms);

    const alloc = std.testing.allocator;
    var checks: std.ArrayList(Check) = .empty;
    defer freeChecks(alloc, &checks);
    try catalogChecks(&checks, alloc, &probe, .gateway, 50);
    try std.testing.expectEqualStrings("could not reach AI Gateway in 1 s", checks.items[0].detail);
}

fn groupProbeSettled(err: std.posix.KillError) !bool {
    return switch (err) {
        error.ProcessNotFound => true,
        // On macOS, kill(-pgid, 0) can return EPERM briefly right after the
        // group leader is reaped while the kernel finishes tearing down the group.
        error.PermissionDenied => false,
        else => err,
    };
}

test "doctor group probe retries PermissionDenied and settles on ProcessNotFound" {
    try std.testing.expectEqual(false, try groupProbeSettled(error.PermissionDenied));
    try std.testing.expectEqual(true, try groupProbeSettled(error.ProcessNotFound));
}

test "doctor group probe reports an unexpected kill error instead of settling" {
    try std.testing.expectError(error.Unexpected, groupProbeSettled(error.Unexpected));
}

test "a child still running at the deadline is killed with its group and its waiter joined" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.heap.c_allocator;
    var waiters: std.Io.Group = .init;
    var reader: ChildStatusReader = undefined;
    reader.init();
    // The grandchild holds the pipe open, as a server a check started would.
    const probe = try ProcessProbe.create(alloc, "hung", &.{ "/bin/sh", "-c", "sleep 30 & sleep 30" }, &reader);
    probe.spawn(&waiters, null);
    const started = io_mod.milliTimestamp();
    try std.testing.expect(wait(started + 50, null, &.{probe}, &waiters, null, &terminal_open) == null);
    try std.testing.expect(io_mod.milliTimestamp() - started < 50 + reap_grace_ms);
    try std.testing.expect(probe.done.load(.acquire));
    try std.testing.expect(probe.stopped.load(.acquire));
    try std.testing.expect(probe.term.? == .signal);
    // Nothing is left in the child's group, once the system reaps the
    // grandchild it killed.
    const settle_max_polls = 200;
    const settle_poll_ms = 5;
    var left = true;
    for (0..settle_max_polls) |_| {
        std.posix.kill(-probe.pid, @fromBackingInt(@intCast(0))) catch |err| {
            if (try groupProbeSettled(err)) {
                left = false;
                break;
            }
            io_mod.sleep(settle_poll_ms * std.time.ns_per_ms);
            continue;
        };
        io_mod.sleep(settle_poll_ms * std.time.ns_per_ms);
    }
    try std.testing.expect(!left);
}

/// Starts `probe` and returns the pid its script writes to `name` in `dir`. A text that is not a number yet is
/// read again; a pid that names no one process fails at once with `error.PidNotPositive`. On an error,
/// it first stops the probe with what it started and joins its waiter, so a failed test leaves no check running
/// and no waiter reading the test's stack.
fn spawnAwaitingPid(alloc: Allocator, probe: *ProcessProbe, waiters: *std.Io.Group, dir: std.Io.Dir, name: []const u8) !std.posix.pid_t {
    probe.spawn(waiters, null);
    errdefer _ = wait(io_mod.milliTimestamp(), null, &.{probe}, waiters, null, &terminal_open);
    for (0..2_000) |_| {
        if (dir.readFileAlloc(io_mod.getIo(), name, alloc, .limited(32))) |text| {
            defer alloc.free(text);
            if (std.fmt.parseInt(std.posix.pid_t, text, 10)) |pid| {
                return testing_pid.check(pid) catch error.PidNotPositive;
            } else |_| {}
        } else |_| {}
        io_mod.sleep(5 * std.time.ns_per_ms);
    }
    return error.PidNotWritten;
}

test "a check whose pid file holds a pid that names no one process is stopped and its waiter joined before the test fails" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.heap.c_allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const cases = [_]struct { bad: []const u8, name: []const u8 }{ .{ .bad = "0", .name = "zero.pid" }, .{ .bad = "-1", .name = "minus.pid" }, .{ .bad = "1", .name = "one.pid" } };
    for (cases) |case| {
        const pid_file = try std.Io.Dir.path.join(alloc, &.{ dir, case.name });
        defer alloc.free(pid_file);
        var waiters: std.Io.Group = .init;
        var reader: ChildStatusReader = undefined;
        reader.init();
        // It writes the bad pid, then holds its stdout open in the probe's own group.
        const probe = try ProcessProbe.create(alloc, "bad", &.{ "/bin/sh", "-c", "printf %s \"$1\" > \"$0\"; exec sleep 20", pid_file, case.bad }, &reader);
        const started = io_mod.milliTimestamp();
        try std.testing.expectError(error.PidNotPositive, spawnAwaitingPid(alloc, probe, &waiters, tmp.dir, case.name));
        try std.testing.expect(io_mod.milliTimestamp() - started < reap_grace_ms + 1_000);
        try std.testing.expect(probe.done.load(.acquire));
        try std.testing.expect(probe.term.? == .signal);
    }
}

test "a waiter blocked by a process that left the group is cancelled after the grace and still reaps" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.heap.c_allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const pid_file = try std.Io.Dir.path.join(alloc, &.{ dir, "escaped.pid" });
    defer alloc.free(pid_file);
    // A new session, so the group kill misses it, and it keeps stdout open.
    const script = "perl -MPOSIX -e 'POSIX::setsid(); open(F, \">\", $ARGV[0]) or exit 1; print F $$; close F; sleep 20' \"$0\" & exit 0";
    var waiters: std.Io.Group = .init;
    var reader: ChildStatusReader = undefined;
    reader.init();
    const probe = try ProcessProbe.create(alloc, "escaped", &.{ "/bin/sh", "-c", script, pid_file }, &reader);
    // The pid file is written after setsid, so the group kill then misses it.
    const escaped = try spawnAwaitingPid(alloc, probe, &waiters, tmp.dir, "escaped.pid");
    defer std.posix.kill(escaped, .KILL) catch {};
    const started = io_mod.milliTimestamp();
    try std.testing.expect(wait(started + 50, null, &.{probe}, &waiters, null, &terminal_open) == null);
    const took = io_mod.milliTimestamp() - started;
    try std.testing.expect(probe.done.load(.acquire));
    // The child exited on its own; only the waiter was stuck on the pipe.
    try std.testing.expect(probe.term.? == .exited);
    try std.testing.expect(took >= reap_grace_ms and took < 50 + reap_grace_ms + 1_000);
}

test "a server whose name fx mcp would read as an option gets no child and a rename fix in every state" {
    const alloc = std.testing.allocator;
    var checks: std.ArrayList(Check) = .empty;
    defer freeChecks(alloc, &checks);
    const statuses = [_]mcp_runtime.Status{
        .{ .name = "-x", .source = .profile, .transport = .stdio, .state = .idle },
        .{ .name = "--help", .source = .workspace, .transport = .stdio, .state = .idle },
        .{ .name = "normal", .source = .profile, .transport = .stdio, .state = .idle },
        .{ .name = "-w", .source = .workspace, .transport = .stdio, .state = .waiting_for_approval },
        .{ .name = "-u", .source = .profile, .transport = .sse, .state = .unsupported },
        .{ .name = "-f", .source = .profile, .transport = .stdio, .state = .failed, .last_error = "boom" },
        .{ .name = "-m", .source = .profile, .transport = .http, .state = .missing_env, .missing = "TOKEN" },
        .{ .name = "-i", .source = .workspace, .transport = .stdio, .state = .invalid_env },
    };
    try serverStatusChecks(&checks, alloc, &statuses);
    try std.testing.expectEqual(@as(usize, 7), checks.items.len);
    try std.testing.expectEqual(CheckStatus.warn, checks.items[0].status);
    try std.testing.expectEqualStrings("-x was not checked: fx mcp show reads a name that starts with \"-\" as an option", checks.items[0].detail);
    const profile_fix = "rename the server in ~/.fx/mcp.json so its name does not start with \"-\"";
    const project_fix = "rename the server in .mcp.json so its name does not start with \"-\"";
    try std.testing.expectEqualStrings(profile_fix, checks.items[0].fix.?);
    try std.testing.expectEqualStrings(project_fix, checks.items[1].fix.?);
    try std.testing.expectEqualStrings("-w is waiting for approval", checks.items[2].detail);
    try std.testing.expectEqualStrings(project_fix, checks.items[2].fix.?);
    try std.testing.expectEqualStrings("-u uses a transport fx does not support", checks.items[3].detail);
    try std.testing.expectEqualStrings(profile_fix, checks.items[3].fix.?);
    try std.testing.expectEqualStrings("-f failed: boom", checks.items[4].detail);
    try std.testing.expectEqualStrings(profile_fix, checks.items[4].fix.?);
    try std.testing.expectEqualStrings("-m needs TOKEN", checks.items[5].detail);
    try std.testing.expectEqualStrings(profile_fix, checks.items[5].fix.?);
    try std.testing.expectEqualStrings("-i needs an environment variable", checks.items[6].detail);
    try std.testing.expectEqualStrings(project_fix, checks.items[6].fix.?);

    var mod_checks: std.ArrayList(Check) = .empty;
    defer freeChecks(alloc, &mod_checks);
    try serverStatusChecks(&mod_checks, alloc, &.{
        .{ .name = "-mod", .source = .mod, .mod_name = "alpha", .transport = .stdio, .state = .idle },
        .{ .name = "old-sse", .source = .mod, .mod_name = "alpha", .transport = .sse, .state = .unsupported },
    });
    try std.testing.expectEqual(@as(usize, 2), mod_checks.items.len);
    try std.testing.expectEqualStrings("rename the server in ~/.fx/mods/alpha/mod.json so its name does not start with \"-\"", mod_checks.items[0].fix.?);
    try std.testing.expectEqualStrings("give old-sse a stdio command or an HTTP URL in ~/.fx/mods/alpha/mod.json", mod_checks.items[1].fix.?);

    var waiters: std.Io.Group = .init;
    var processes: std.ArrayList(*ProcessProbe) = .empty;
    defer processes.deinit(std.heap.c_allocator);
    // Past the deadline already, so no child starts for `normal` either.
    var servers = try startServerChildren(std.heap.c_allocator, &waiters, &processes, &statuses, "/nonexistent/fx", 0, 5_000, 4, &terminal_open);
    try std.testing.expectEqual(@as(usize, 1), processes.items.len);
    try std.testing.expectEqualStrings("normal", processes.items[0].name);
    try std.testing.expect(wait(0, null, processes.items, &waiters, &servers, &terminal_open) == null);
    try std.testing.expect(processes.items[0].not_started);
}

test "a queued server check never starts once stdout hung up, before the stdout watch looks again" {
    const test_pty = @import("../shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;
    const pty = try test_pty.TestPty.open();
    var master: ?std.posix.fd_t = pty.master;
    defer if (master) |fd| test_pty.closeTestFd(fd);
    defer test_pty.closeTestFd(pty.slave);
    const alloc = std.heap.c_allocator;
    var waiters: std.Io.Group = .init;
    var processes: std.ArrayList(*ProcessProbe) = .empty;
    defer processes.deinit(alloc);
    const queued = [_]mcp_runtime.Status{.{ .name = "queued", .source = .profile, .transport = .stdio, .state = .idle }};
    // Queued while a stop holds it back, so nothing starts yet.
    var held_back = std.atomic.Value(bool).init(true);
    const far = io_mod.milliTimestamp() + 60_000;
    var servers = try startServerChildren(alloc, &waiters, &processes, &queued, "/nonexistent/fx", far, 60_000, 4, &held_back);
    try std.testing.expectEqual(@as(usize, 0), servers.next);
    servers.hung_up = &terminal_open;
    servers.stdout = pty.slave;
    try std.testing.expect(!stoppingBeforeStart(&terminal_open, pty.slave));

    test_pty.closeTestFd(pty.master);
    master = null;
    // The watch's flag has not caught up, as `terminal_open` stands for.
    try std.testing.expect(!stopping(&terminal_open));
    try std.testing.expect(stoppingBeforeStart(&terminal_open, pty.slave));
    servers.startMore(&waiters, far);
    try std.testing.expectEqual(@as(usize, 0), servers.next);
    try std.testing.expect(wait(0, null, processes.items, &waiters, &servers, &terminal_open) == null);
    try std.testing.expect(processes.items[0].not_started);
    try std.testing.expectEqual(@as(std.posix.pid_t, 0), processes.items[0].pid);
}

test "every fix line passes a name from a config file to a shell as one word" {
    const alloc = std.testing.allocator;
    const hostile = "x; touch /tmp/p #";
    var checks: std.ArrayList(Check) = .empty;
    defer freeChecks(alloc, &checks);
    try serverStatusChecks(&checks, alloc, &.{
        .{ .name = hostile, .source = .workspace, .transport = .stdio, .state = .waiting_for_approval },
        .{ .name = "it's", .source = .profile, .transport = .sse, .state = .unsupported },
        .{ .name = "$(id)", .source = .profile, .transport = .stdio, .state = .failed },
        .{ .name = "env", .source = .profile, .transport = .stdio, .state = .missing_env, .missing = "A`id`" },
        .{ .name = "unnamed", .source = .profile, .transport = .stdio, .state = .invalid_env },
    });
    var login_reader: ChildStatusReader = undefined;
    answer(&login_reader, "{\"status\":\"needs_login\"}");
    var login: ProcessProbe = .{ .name = "a b", .term = .{ .exited = 0 }, .status = &login_reader };
    var unstarted: ProcessProbe = .{ .name = "`id`", .not_started = true };
    var results: std.ArrayList(ServerResult) = .empty;
    defer results.deinit(alloc);
    try serverChildChecks(&checks, &results, alloc, &.{ &login, &unstarted }, 5_000);
    const want = [_][]const u8{
        "fx mcp approve 'x; touch /tmp/p #'",
        "give 'it'\\''s' a stdio command or an HTTP URL, or run fx mcp remove 'it'\\''s'",
        "fx mcp show '$(id)'",
        "set 'A`id`', then run fx doctor mcp again",
        "set the variable, then run fx doctor mcp again",
        "fx mcp login 'a b'",
        "fx mcp show '`id`'",
    };
    try std.testing.expectEqual(want.len, checks.items.len);
    for (want, checks.items) |fix, check| try std.testing.expectEqualStrings(fix, check.fix.?);
}

test "doctor reads each status word that fx mcp show can write" {
    const alloc = std.testing.allocator;
    // A row with only a word is a failed check with no sign-in finding.
    const Row = struct {
        word: []const u8,
        login: []const u8 = "null",
        check: ?CheckStatus = .fail,
        connection: ServerResult.Connection = .failed,
        authentication: ServerResult.Authentication = .not_checked,
    };
    const rows = [_]Row{
        .{ .word = "ready", .check = .ok, .connection = .ready, .authentication = .ok },
        .{ .word = "needs_login", .authentication = .needs_login },
        .{ .word = "connecting" },
        .{ .word = "retrying" },
        // Idle with no saved login: the check did not start it.
        .{ .word = "idle" },
        .{ .word = "failed" },
        // Not connected yet, with a login saved: nothing is wrong, so there is no line.
        .{ .word = "idle", .login = "\"saved\"", .check = null, .connection = .not_checked },
        .{ .word = "disabled" },
        .{ .word = "waiting_for_approval" },
        .{ .word = "rejected" },
        .{ .word = "not_supported" },
        .{ .word = "missing_env" },
        .{ .word = "invalid_env" },
        .{ .word = "a_word_from_a_newer_fx" },
    };
    for (rows) |row| {
        const body = try alloc.print("{{\"status\":\"{s}\",\"login\":{s},\"error\":null,\"tools\":[]}}", .{ row.word, row.login });
        defer alloc.free(body);
        var reader: ChildStatusReader = undefined;
        answer(&reader, body);
        var probe: ProcessProbe = .{ .name = "server", .term = .{ .exited = 0 }, .status = &reader };
        var checks: std.ArrayList(Check) = .empty;
        defer freeChecks(alloc, &checks);
        var results: std.ArrayList(ServerResult) = .empty;
        defer results.deinit(alloc);
        try serverChildChecks(&checks, &results, alloc, &.{&probe}, 5_000);
        try std.testing.expectEqual(@as(usize, if (row.check == null) 0 else 1), checks.items.len);
        if (row.check) |status| try std.testing.expectEqual(status, checks.items[0].status);
        try std.testing.expectEqual(@as(usize, 1), results.items.len);
        try std.testing.expectEqual(row.connection, results.items[0].connection);
        try std.testing.expectEqual(row.authentication, results.items[0].authentication);
    }
}

/// One check of a server for each way `serverChildCheck` ends: every `status` word the child can write, a word from a
/// newer fx, an answer that is no JSON, and each state of a child that never answered.
fn checkEveryServerChildCheck(alloc: Allocator) !void {
    // Every word the child can write, from the enum `serverChildCheck` reads them with, and one it does not know.
    inline for (std.enums.values(ChildWord)) |word| try checkChildWord(alloc, @tagName(word));
    try checkChildWord(alloc, "a_word_from_a_newer_fx");
    var unreadable_reader: ChildStatusReader = undefined;
    answer(&unreadable_reader, "not json");
    var unreadable: ProcessProbe = .{ .name = "unreadable", .term = .{ .exited = 0 }, .status = &unreadable_reader };
    try runServerChildCheck(alloc, &unreadable);
    var cut_off: ProcessProbe = .{ .name = "cut_off", .not_started = true, .start_cutoff = true };
    try runServerChildCheck(alloc, &cut_off);
    var not_reached: ProcessProbe = .{ .name = "not_reached", .not_started = true };
    try runServerChildCheck(alloc, &not_reached);
    var stopped: ProcessProbe = .{ .name = "stopped", .stopped_after_ms = 1_234 };
    stopped.stopped.store(true, .release);
    try runServerChildCheck(alloc, &stopped);
    var no_spawn: ProcessProbe = .{ .name = "no_spawn", .spawn_error = error.FileNotFound };
    try runServerChildCheck(alloc, &no_spawn);
    var lost: ProcessProbe = .{ .name = "lost" };
    try runServerChildCheck(alloc, &lost);
    var crashed: ProcessProbe = .{ .name = "crashed", .term = .{ .signal = .SEGV } };
    try runServerChildCheck(alloc, &crashed);
}

fn checkChildWord(alloc: Allocator, comptime word: []const u8) !void {
    var reader: ChildStatusReader = undefined;
    answer(&reader, "{\"status\":\"" ++ word ++ "\",\"error\":\"why\",\"tools\":[]}");
    var probe: ProcessProbe = .{ .name = "server", .term = .{ .exited = 0 }, .status = &reader };
    try runServerChildCheck(alloc, &probe);
}

fn runServerChildCheck(alloc: Allocator, probe: *ProcessProbe) !void {
    var checks: std.ArrayList(Check) = .empty;
    defer freeChecks(alloc, &checks);
    var results: std.ArrayList(ServerResult) = .empty;
    defer results.deinit(alloc);
    try serverChildChecks(&checks, &results, alloc, &.{probe}, 5_000);
}

test "a server check that runs out of memory at any allocation leaks nothing, whatever the child said" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, checkEveryServerChildCheck, .{});
}

fn checkEveryCatalogOutcome(alloc: Allocator) !void {
    const reasons = [_]?credentials.CatalogPublicOnlyReason{ null, .fx_login_team_required, .no_credential };
    const providers = [_]model_provider.ProviderId{ .gateway, .codex, .grok, .google, .{ .configured = .{ .len = 0 } } };
    for (providers) |provider| {
        var started: CatalogProbe = .{ .provider = undefined, .access = undefined, .endpoint = "", .model = "m", .start_error = error.SystemResources };
        try runCatalogChecks(alloc, &started, provider);
        var late: CatalogProbe = .{ .provider = undefined, .access = undefined, .endpoint = "", .model = "m" };
        try runCatalogChecks(alloc, &late, provider);
        for ([_]bool{ false, true }) |listed| {
            var fixed: CatalogProbe = .{ .provider = undefined, .access = undefined, .endpoint = "", .model = "m", .in_time = true, .outcome = .{ .built_in = listed } };
            try runCatalogChecks(alloc, &fixed, provider);
        }
        inline for (std.enums.values(model_catalog.FailureCategory)) |category| {
            var failed: CatalogProbe = .{ .provider = undefined, .access = undefined, .endpoint = "", .model = "m", .in_time = true, .outcome = .{ .failed = category } };
            try runCatalogChecks(alloc, &failed, provider);
        }
        for ([_]bool{ false, true }) |refused| for ([_]bool{ false, true }) |has_model| for (reasons) |reason| {
            var loaded: CatalogProbe = .{
                .provider = undefined,
                .access = undefined,
                .endpoint = "",
                .model = "m",
                .in_time = true,
                .outcome = .{ .loaded = .{ .has_model = has_model, .refused_key = refused, .public_only = reason } },
            };
            try runCatalogChecks(alloc, &loaded, provider);
        };
    }
}

fn runCatalogChecks(alloc: Allocator, probe: *const CatalogProbe, provider: model_provider.ProviderId) !void {
    var checks: std.ArrayList(Check) = .empty;
    defer freeChecks(alloc, &checks);
    try catalogChecks(&checks, alloc, probe, provider, 5_000);
    try std.testing.expect(checks.items.len >= 1);
}

test "the provider and model checks that run out of memory at any allocation leak nothing, whatever the outcome" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, checkEveryCatalogOutcome, .{});
}

fn checkEveryGhOutcome(alloc: Allocator) !void {
    var not_found: ProcessProbe = .{ .name = "gh", .spawn_error = error.FileNotFound };
    var cannot_start: ProcessProbe = .{ .name = "gh", .spawn_error = error.AccessDenied };
    var slow: ProcessProbe = .{ .name = "gh" };
    slow.stopped.store(true, .release);
    var no_result: ProcessProbe = .{ .name = "gh" };
    var signalled: ProcessProbe = .{ .name = "gh", .term = .{ .signal = .SEGV } };
    var usable: ProcessProbe = .{ .name = "gh", .term = .{ .exited = 0 } };
    var signed_out: ProcessProbe = .{ .name = "gh", .term = .{ .exited = gh_auth_required } };
    var other: ProcessProbe = .{ .name = "gh", .term = .{ .exited = 1 } };
    for ([_]*ProcessProbe{ &not_found, &cannot_start, &slow, &no_result, &signalled, &usable, &signed_out, &other }) |probe| {
        var checks: std.ArrayList(Check) = .empty;
        defer freeChecks(alloc, &checks);
        try ghCheck(&checks, alloc, probe, 5_000);
        try std.testing.expectEqual(@as(usize, 1), checks.items.len);
    }
}

test "the gh check that runs out of memory at any allocation leaks nothing, however gh ended" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, checkEveryGhOutcome, .{});
}

test "a check fx could not start says why in words, not by the error's name" {
    const alloc = std.testing.allocator;
    var checks: std.ArrayList(Check) = .empty;
    defer freeChecks(alloc, &checks);
    var catalog: CatalogProbe = .{ .provider = undefined, .access = undefined, .endpoint = "", .model = "m", .start_error = error.AccessDenied };
    try catalogChecks(&checks, alloc, &catalog, .gateway, 5_000);
    var results: std.ArrayList(ServerResult) = .empty;
    defer results.deinit(alloc);
    var server: ProcessProbe = .{ .name = "server", .spawn_error = error.AccessDenied };
    try serverChildChecks(&checks, &results, alloc, &.{&server}, 5_000);
    var gh: ProcessProbe = .{ .name = "gh", .spawn_error = error.AccessDenied };
    try ghCheck(&checks, alloc, &gh, 5_000);

    var found: usize = 0;
    for (checks.items) |check| {
        try std.testing.expect(std.mem.find(u8, check.detail, "AccessDenied") == null);
        if (std.mem.startsWith(u8, check.detail, "fx could not start the check of ")) {
            try std.testing.expect(std.mem.endsWith(u8, check.detail, " (access was denied)"));
            found += 1;
        }
        if (std.mem.eql(u8, check.detail, "server could not be checked: fx could not start a check (access was denied)")) found += 1;
        if (std.mem.startsWith(u8, check.detail, "GitHub CLI could not start (access was denied); ")) found += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), found);
}

test "doctor knows every status word that fx mcp list and show can write" {
    for (std.enums.values(mcp_runtime.State)) |state| {
        for ([_]bool{ false, true }) |needs_login| {
            for ([_]bool{ false, true }) |signed_in| {
                const status: mcp_runtime.Status = .{ .name = "x", .source = .profile, .transport = .http, .state = state, .needs_login = needs_login, .signed_in = signed_in };
                const word = status_words.token(status);
                std.testing.expect(std.meta.stringToEnum(ChildWord, word) != null) catch |err| {
                    std.debug.print("doctor does not know the status word {s}\n", .{word});
                    return err;
                };
            }
        }
    }
}

test "each checked server's result matches its line" {
    const alloc = std.testing.allocator;
    var ready_reader: ChildStatusReader = undefined;
    answer(&ready_reader, "{\"status\":\"ready\",\"tools\":[{}]}");
    var login_reader: ChildStatusReader = undefined;
    answer(&login_reader, "{\"status\":\"needs_login\",\"error\":null,\"tools\":[]}");
    var ready: ProcessProbe = .{ .name = "ready", .term = .{ .exited = 0 }, .status = &ready_reader };
    var login: ProcessProbe = .{ .name = "login", .term = .{ .exited = 0 }, .status = &login_reader };
    var late: ProcessProbe = .{ .name = "late" };
    late.stopped.store(true, .release);
    var unstarted: ProcessProbe = .{ .name = "unstarted", .not_started = true };
    var crashed: ProcessProbe = .{ .name = "crashed", .term = .{ .signal = .SEGV } };
    var checks: std.ArrayList(Check) = .empty;
    defer freeChecks(alloc, &checks);
    var results: std.ArrayList(ServerResult) = .empty;
    defer results.deinit(alloc);
    try serverChildChecks(&checks, &results, alloc, &.{ &ready, &login, &late, &unstarted, &crashed }, 5_000);
    const want = [_]struct { CheckStatus, ServerResult.Connection, ServerResult.Authentication }{
        .{ .ok, .ready, .ok },
        .{ .fail, .failed, .needs_login },
        .{ .fail, .timed_out, .not_checked },
        .{ .fail, .timed_out, .not_checked },
        .{ .fail, .failed, .not_checked },
    };
    for (want, checks.items, results.items) |w, check, result| {
        try std.testing.expectEqual(w[0], check.status);
        try std.testing.expectEqual(w[1], result.connection);
        try std.testing.expectEqual(w[2], result.authentication);
    }
}

test "a check killed at the deadline takes with it what it started in a group of its own" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.heap.c_allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const pid_file = try std.Io.Dir.path.join(alloc, &.{ dir, "server.pid" });
    defer alloc.free(pid_file);
    // Like an `fx mcp show` child and its stdio server: the server moves to a
    // group of its own, ignores SIGTERM and holds the pipe, and the child
    // waits on it. It ignores SIGHUP too: the kernel hangs up a stopped
    // process in a group that its parent's death orphans, which would end it
    // without fx's own kill of what a check started outside its group, and
    // this test must prove that kill.
    const script = "perl -MPOSIX -e '$SIG{HUP} = \"IGNORE\"; $SIG{TERM} = \"IGNORE\"; POSIX::setpgid(0, 0); open(F, \">\", $ARGV[0]) or exit 1; print F $$; close F; sleep 20' \"$0\" & wait";
    var waiters: std.Io.Group = .init;
    var reader: ChildStatusReader = undefined;
    reader.init();
    const probe = try ProcessProbe.create(alloc, "server", &.{ "/bin/sh", "-c", script, pid_file }, &reader);
    const server = try spawnAwaitingPid(alloc, probe, &waiters, tmp.dir, "server.pid");
    var server_alive = true;
    defer if (server_alive) std.posix.kill(server, .KILL) catch {};
    const started = io_mod.milliTimestamp();
    try std.testing.expect(wait(started + 50, null, &.{probe}, &waiters, null, &terminal_open) == null);
    // The pipe closed with the server, so no waiter needed the grace.
    try std.testing.expect(io_mod.milliTimestamp() - started < 50 + reap_grace_ms);
    try std.testing.expect(probe.stopped.load(.acquire));
    var gone = false;
    for (0..200) |_| {
        if (!try process_tree.processIsAlive(alloc, server)) {
            server_alive = false;
            gone = true;
            break;
        }
        io_mod.sleep(5 * std.time.ns_per_ms);
    }
    try std.testing.expect(gone);
}

/// How long a test waits for a stop path that may block before its watchdog
/// kills what the test started. A stop that works returns in about a second.
const stop_bound_ms: i64 = 10_000;

/// Kills `pids` and their groups if `disarm` has not been called `stop_bound_ms`
/// after `arm`. A check that nothing kills stays stopped by `stopTrees`, and
/// the waiter that `wait` cancels can only end when the check does, so a
/// missing kill would hang the test. It kills with `std.posix.kill` itself, so
/// a bug planted in the stop path cannot disable it.
const StopWatchdog = struct {
    pids: []const std.posix.pid_t,
    over: std.Io.Event = .unset,
    /// Written by the watchdog's thread, read after `disarm` joins it.
    fired: bool = false,
    thread: ?std.Thread = null,

    fn arm(self: *StopWatchdog) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    /// Ends the watchdog and returns whether it had to kill. Calling it again
    /// returns the same answer.
    fn disarm(self: *StopWatchdog) bool {
        self.over.set(io_mod.getIo());
        if (self.thread) |thread| thread.join();
        self.thread = null;
        return self.fired;
    }

    fn run(self: *StopWatchdog) void {
        const limit = io_mod.milliTimestamp() + stop_bound_ms;
        while (!self.over.isSet()) {
            const left = limit - io_mod.milliTimestamp();
            if (left <= 0) {
                self.fired = true;
                killStarted(self.pids);
                return;
            }
            // A timeout or a wake-up with no signal sends the loop back to the clock and the flag.
            self.over.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(left) } }) catch {};
        }
    }
};

/// What a test prints, with the call that was blocked and `stop_bound_ms`,
/// when its watchdog had to kill. The test prints it itself: the direct-write
/// audit lists the `std.debug.print` sites outside test blocks one by one
/// (`tests/e2e/render-lab/audit-direct-writes.ts`).
const stop_path_hung_fmt = "{s} had not returned after {d} ms, so the watchdog killed the processes it waited on: the stop path did not end them\n";

/// Kills each of `pids` and its group. A pid of 0 or 1 would signal the test's
/// own group or every process, so it is skipped (`testing_pid.group`).
fn killStarted(pids: []const std.posix.pid_t) void {
    for (pids) |pid| {
        const group = testing_pid.group(pid) catch continue;
        // A group that has already ended is what the kill is for.
        std.posix.kill(group, .KILL) catch {};
        // So is a process that has.
        std.posix.kill(pid, .KILL) catch {};
    }
}

/// Ends a check's process and its group unless its waiter has reaped it (`done`): after the reap, its pid may name
/// another process.
fn killUnreaped(pid: std.posix.pid_t, done: *const std.atomic.Value(bool)) void {
    if (!done.load(.acquire)) killStarted(&.{pid});
}

test "an ending signal during the fan-out stops what started, starts nothing more, and is returned" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.heap.c_allocator;
    defer stop_signal.store(0, .seq_cst);
    var waiters: std.Io.Group = .init;
    var processes: std.ArrayList(*ProcessProbe) = .empty;
    const first = try ProcessProbe.create(alloc, "first", &.{ "/bin/sh", "-c", "sleep 30" }, null);
    first.spawn(&waiters, null);
    var waited = false;
    // Set once `startServerChildren` returns, so the errdefer drops the checks it queued too.
    var servers_opt: ?*ServerChecks = null;
    // A test that fails before the stop must not return while a waiter still reads this stack.
    errdefer if (!waited) {
        _ = wait(io_mod.milliTimestamp(), null, processes.items, &waiters, servers_opt, &terminal_open);
    };
    // A test that fails before `wait` ends it leaves no `sleep` behind.
    defer killUnreaped(first.pid, &first.done);
    try processes.append(alloc, first);
    // The handler's whole work, as if the signal reached it now.
    recordStopSignal(.TERM);
    const later = [_]mcp_runtime.Status{.{ .name = "later", .source = .profile, .transport = .stdio, .state = .idle }};
    var servers = try startServerChildren(alloc, &waiters, &processes, &later, "/nonexistent/fx", io_mod.milliTimestamp() + 60_000, 60_000, 4, &terminal_open);
    servers_opt = &servers;
    try std.testing.expectEqual(@as(usize, 0), servers.next);
    try std.testing.expect(try startGh(alloc, &waiters, &processes, &terminal_open) == null);
    const started = io_mod.milliTimestamp();
    const first_pids = [_]std.posix.pid_t{first.pid};
    var watchdog: StopWatchdog = .{ .pids = &first_pids };
    try watchdog.arm();
    defer _ = watchdog.disarm();
    const stopped_by = wait(started + 60_000, null, processes.items, &waiters, &servers, &terminal_open);
    waited = true;
    try std.testing.expectEqual(std.posix.SIG.TERM, stopped_by.?);
    if (watchdog.disarm()) {
        std.debug.print(stop_path_hung_fmt, .{ "wait", stop_bound_ms });
        return error.StopPathHung;
    }
    // It stopped at the signal, not at the deadline, and never started the
    // check that waited in the queue.
    try std.testing.expect(io_mod.milliTimestamp() - started < reap_grace_ms);
    try std.testing.expect(first.stopped.load(.acquire));
    try std.testing.expect(first.term.? == .signal);
    try std.testing.expect(processes.items[1].not_started);
    try std.testing.expectEqual(@as(std.posix.pid_t, 0), processes.items[1].pid);
}

test "an early cleanup with server checks queued drops each one, starts none, and returns well under the grace" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.heap.c_allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try startTraceForTest(alloc, tmp);
    defer debug_trace.resetForTest();
    var waiters: std.Io.Group = .init;
    var processes: std.ArrayList(*ProcessProbe) = .empty;
    for ([_][]const u8{ "first", "second", "third", "fourth", "fifth" }) |name| try processes.append(alloc, try ProcessProbe.create(alloc, name, &.{ "/bin/sh", "-c", "sleep 30" }, null));
    var servers: ServerChecks = .{ .probes = processes.items, .cap = 2 };
    servers.startMore(&waiters, io_mod.milliTimestamp() + 30_000);
    var waited = false;
    // A test that fails before the cleanup must not return while a waiter still reads this stack.
    errdefer if (!waited) {
        _ = wait(io_mod.milliTimestamp(), null, processes.items, &waiters, &servers, &terminal_open);
    };
    try std.testing.expectEqual(@as(usize, 2), servers.next);
    // The deadline has already passed, so the cleanup must end the two running checks and drop the three queued ones.
    const started = io_mod.milliTimestamp();
    const stopped_by = wait(started, null, processes.items, &waiters, &servers, &terminal_open);
    waited = true;
    try std.testing.expect(stopped_by == null);
    try std.testing.expect(io_mod.milliTimestamp() - started < 500);
    try std.testing.expectEqual(processes.items.len, servers.next);
    for (processes.items, 0..) |p, i| {
        try std.testing.expect(p.done.load(.acquire));
        if (i < 2) {
            try std.testing.expect(p.stopped.load(.acquire) and p.term.? == .signal);
        } else {
            try std.testing.expect(p.not_started and !p.start_cutoff);
            try std.testing.expectEqual(@as(std.posix.pid_t, 0), p.pid);
        }
    }
    const trace = try readTraceForTest(alloc, tmp);
    // Only the two checks that the cap let start were ever started.
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, trace, "starting check "));
    for (processes.items[2..]) |p| {
        const line = try alloc.print("check {s} was never started, since doctor's limit came while it waited for a slot; dropping it", .{p.name});
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, line));
    }
}

test "no more server checks run at once than the cap, and the next starts when one ends" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.heap.c_allocator;
    var waiters: std.Io.Group = .init;
    var processes: std.ArrayList(*ProcessProbe) = .empty;
    for (0..5) |_| try processes.append(alloc, try ProcessProbe.create(alloc, "slow", &.{ "/bin/sh", "-c", "sleep 0.2" }, null));
    var servers: ServerChecks = .{ .probes = processes.items, .cap = 2 };
    const far = io_mod.milliTimestamp() + 30_000;
    servers.startMore(&waiters, far);
    var waited = false;
    // A test that fails before the stop must not return while a waiter still reads this stack.
    errdefer if (!waited) {
        _ = wait(io_mod.milliTimestamp(), null, processes.items, &waiters, &servers, &terminal_open);
    };
    try std.testing.expectEqual(@as(usize, 2), servers.next);
    // Both still run, so no slot is free.
    servers.startMore(&waiters, far);
    try std.testing.expectEqual(@as(usize, 2), servers.next);
    const started = io_mod.milliTimestamp();
    const stopped_by = wait(far, null, processes.items, &waiters, &servers, &terminal_open);
    waited = true;
    try std.testing.expect(stopped_by == null);
    for (processes.items) |p| {
        try std.testing.expect(!p.not_started and !p.stopped.load(.acquire));
        try std.testing.expect(p.term.? == .exited);
    }
    // Two at a time, the last three needed two more rounds of 0.2 s.
    try std.testing.expect(io_mod.milliTimestamp() - started >= 350);
}

/// Sends the doctor trace lines a test writes to `trace.log` in `tmp`.
fn startTraceForTest(alloc: Allocator, tmp: std.testing.TmpDir) !void {
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.Io.Dir.path.join(alloc, &.{ root, "trace.log" });
    defer alloc.free(path);
    debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, path, "doctor");
}

/// Ends the tracing `startTraceForTest` began and returns what it wrote.
/// The caller owns it.
fn readTraceForTest(alloc: Allocator, tmp: std.testing.TmpDir) ![]u8 {
    debug_trace.shutdown();
    return tmp.dir.readFileAlloc(io_mod.getIo(), "trace.log", alloc, .limited(1 << 20));
}

test "server checks still queued at the deadline are never started and say so" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.heap.c_allocator;
    var waiters: std.Io.Group = .init;
    var processes: std.ArrayList(*ProcessProbe) = .empty;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try startTraceForTest(alloc, tmp);
    defer debug_trace.resetForTest();
    for ([_][]const u8{ "first", "second", "third" }) |name| try processes.append(alloc, try ProcessProbe.create(alloc, name, &.{ "/bin/sh", "-c", "sleep 30" }, null));
    // No start cutoff, so the one slot is still taken when the limit comes.
    var servers: ServerChecks = .{ .probes = processes.items, .cap = 1 };
    const started = io_mod.milliTimestamp();
    servers.startMore(&waiters, started + 100);
    try std.testing.expect(wait(started + 100, null, processes.items, &waiters, &servers, &terminal_open) == null);
    try std.testing.expect(processes.items[0].stopped.load(.acquire));
    const trace = try readTraceForTest(alloc, tmp);
    for (processes.items[1..]) |p| {
        try std.testing.expect(p.not_started and !p.start_cutoff);
        try std.testing.expectEqual(@as(std.posix.pid_t, 0), p.pid);
        const line = try alloc.print("check {s} was never started, since doctor's limit came while it waited for a slot; dropping it", .{p.name});
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, line));
    }
    var checks: std.ArrayList(Check) = .empty;
    defer freeChecks(std.testing.allocator, &checks);
    var results: std.ArrayList(ServerResult) = .empty;
    defer results.deinit(std.testing.allocator);
    try serverChildChecks(&checks, &results, std.testing.allocator, processes.items, 1_000);
    try std.testing.expect(std.mem.startsWith(u8, checks.items[0].detail, "first did not answer in 0."));
    try std.testing.expect(std.mem.endsWith(u8, checks.items[0].detail, " s, when doctor's 1 s limit ended"));
    try std.testing.expectEqualStrings("third was not checked: doctor reached its 1 s limit before it could start the check", checks.items[2].detail);
}

test "the cap is one check per CPU, at least 4 and at most 16" {
    for ([_][2]usize{ .{ 1, 4 }, .{ 4, 4 }, .{ 8, 8 }, .{ 16, 16 }, .{ 64, 16 } }) |case| {
        try std.testing.expectEqual(case[1], serverCapFor(case[0]));
    }
}

test "a queued check needs a share of the limit left to start, and one too late is never started" {
    try std.testing.expectEqual(@as(i64, 1_000), checkShareMs(5_000));
    try std.testing.expectEqual(@as(i64, 300), checkShareMs(1_200));
    try std.testing.expectEqual(@as(i64, 0), checkShareMs(1));
    const alloc = std.heap.c_allocator;
    var waiters: std.Io.Group = .init;
    var processes: std.ArrayList(*ProcessProbe) = .empty;
    for ([_][]const u8{ "first", "second" }) |name| try processes.append(alloc, try ProcessProbe.create(alloc, name, &.{ "/bin/sh", "-c", "sleep 30" }, null));
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try startTraceForTest(alloc, tmp);
    defer debug_trace.resetForTest();
    // The deadline is still ahead, but the last moment to start has passed.
    const now = io_mod.milliTimestamp();
    var servers: ServerChecks = .{ .probes = processes.items, .cap = 4, .last_start = now - 1 };
    servers.startMore(&waiters, now + 60_000);
    try std.testing.expectEqual(processes.items.len, servers.next);
    for (processes.items) |p| {
        try std.testing.expect(p.not_started and p.start_cutoff and p.done.load(.acquire));
        try std.testing.expectEqual(@as(std.posix.pid_t, 0), p.pid);
    }
    // With nothing left to wait for, the wait ends at once.
    try std.testing.expect(wait(now + 60_000, null, processes.items, &waiters, &servers, &terminal_open) == null);
    try std.testing.expect(io_mod.milliTimestamp() - now < 1_000);
    const trace = try readTraceForTest(alloc, tmp);
    var checks: std.ArrayList(Check) = .empty;
    defer freeChecks(std.testing.allocator, &checks);
    var results: std.ArrayList(ServerResult) = .empty;
    defer results.deinit(std.testing.allocator);
    try serverChildChecks(&checks, &results, std.testing.allocator, processes.items, 60_000);
    for (processes.items, checks.items) |p, check| {
        const line = try alloc.print("check {s} was never started, since too little of doctor's limit was left to start it; dropping it", .{p.name});
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, line));
        const detail = try alloc.print("{s} was not checked: too little of doctor's 60 s limit was left to start it", .{p.name});
        try std.testing.expectEqualStrings(detail, check.detail);
        const fix = try alloc.print("fx mcp show {s}", .{p.name});
        try std.testing.expectEqualStrings(fix, check.fix.?);
    }
}

test "a signal drops each queued check with a trace line, and gh is never started" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.heap.c_allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try startTraceForTest(alloc, tmp);
    defer debug_trace.resetForTest();
    defer stop_signal.store(0, .seq_cst);
    var waiters: std.Io.Group = .init;
    var processes: std.ArrayList(*ProcessProbe) = .empty;
    const names = [_][]const u8{ "first", "second", "third" };
    for (names) |name| try processes.append(alloc, try ProcessProbe.create(alloc, name, &.{ "/bin/sh", "-c", "sleep 30" }, null));
    var servers: ServerChecks = .{ .probes = processes.items, .cap = 4 };
    // The handler's whole work, as if the signal reached it before any start.
    recordStopSignal(.TERM);
    try std.testing.expect(try startGh(alloc, &waiters, &processes, &terminal_open) == null);
    try std.testing.expectEqual(std.posix.SIG.TERM, wait(io_mod.milliTimestamp() + 60_000, null, processes.items, &waiters, &servers, &terminal_open).?);
    const trace = try readTraceForTest(alloc, tmp);
    for (names, processes.items) |name, p| {
        try std.testing.expect(p.not_started and !p.start_cutoff);
        try std.testing.expectEqual(@as(std.posix.pid_t, 0), p.pid);
        const line = try alloc.print("check {s} was never started, since doctor got a signal first; dropping it", .{name});
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, line));
    }
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "check gh was never started, since doctor got a signal first"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, trace, "starting check"));
}

test "a check the limit cuts says how long it ran, not the whole limit" {
    const alloc = std.testing.allocator;
    var cut: ProcessProbe = .{ .name = "late", .stopped_after_ms = 1_234 };
    cut.stopped.store(true, .release);
    var whole: ProcessProbe = .{ .name = "hung", .stopped_after_ms = 4_960 };
    whole.stopped.store(true, .release);
    var checks: std.ArrayList(Check) = .empty;
    defer freeChecks(alloc, &checks);
    var results: std.ArrayList(ServerResult) = .empty;
    defer results.deinit(alloc);
    try serverChildChecks(&checks, &results, alloc, &.{ &cut, &whole }, 5_000);
    try std.testing.expectEqualStrings("late did not answer in 1.2 s, when doctor's 5 s limit ended", checks.items[0].detail);
    try std.testing.expectEqualStrings("fx mcp show late", checks.items[0].fix.?);
    try std.testing.expectEqualStrings("hung did not answer in 5.0 s, when doctor's 5 s limit ended", checks.items[1].detail);
    try std.testing.expectEqual(ServerResult.Connection.timed_out, results.items[0].connection);
}

test "the gh line reads only how gh repo view ended" {
    const alloc = std.testing.allocator;
    var ok: ProcessProbe = .{ .name = "gh", .term = .{ .exited = 0 } };
    var signed_out: ProcessProbe = .{ .name = "gh", .term = .{ .exited = gh_auth_required } };
    var failed: ProcessProbe = .{ .name = "gh", .term = .{ .exited = 1 } };
    var crashed: ProcessProbe = .{ .name = "gh", .term = .{ .signal = .SEGV } };
    var late: ProcessProbe = .{ .name = "gh" };
    late.stopped.store(true, .release);
    var missing: ProcessProbe = .{ .name = "gh", .spawn_error = error.FileNotFound, .done = .init(true) };
    var lost: ProcessProbe = .{ .name = "gh" };
    const see_why = "run gh repo view to see why";
    const Case = struct { probe: *const ProcessProbe, status: CheckStatus, detail: []const u8, fix: ?[]const u8 };
    for ([_]Case{
        .{ .probe = &ok, .status = .ok, .detail = "gh can use this repository", .fix = null },
        .{ .probe = &signed_out, .status = .warn, .detail = "gh is not signed in for this repository", .fix = "gh auth login" },
        .{ .probe = &failed, .status = .warn, .detail = "gh could not use this repository", .fix = see_why },
        .{ .probe = &crashed, .status = .warn, .detail = "gh repo view ended early (terminated with signal SEGV)", .fix = see_why },
        .{ .probe = &late, .status = .warn, .detail = "gh repo view did not answer in 5 s", .fix = see_why },
        .{ .probe = &missing, .status = .warn, .detail = "GitHub CLI not found on PATH; fx pr --create and fx issue --create need it", .fix = "install gh from https://cli.github.com" },
        .{ .probe = &lost, .status = .warn, .detail = "gh repo view gave no result", .fix = see_why },
    }) |case| {
        var checks: std.ArrayList(Check) = .empty;
        defer freeChecks(alloc, &checks);
        try ghCheck(&checks, alloc, case.probe, 5_000);
        try std.testing.expectEqual(@as(usize, 1), checks.items.len);
        try std.testing.expectEqual(case.status, checks.items[0].status);
        try std.testing.expectEqualStrings(case.detail, checks.items[0].detail);
        if (case.fix) |fix| try std.testing.expectEqualStrings(fix, checks.items[0].fix.?) else try std.testing.expect(checks.items[0].fix == null);
    }
    // gh never started, because a signal came first: no line.
    var checks: std.ArrayList(Check) = .empty;
    defer freeChecks(alloc, &checks);
    try ghCheck(&checks, alloc, null, 5_000);
    try std.testing.expectEqual(@as(usize, 0), checks.items.len);
}

test "the wait notice names each network check doctor started and the limit" {
    const alloc = std.testing.allocator;
    const Case = struct { waiting: Waiting, want: ?[]const u8 };
    for ([_]Case{
        .{ .waiting = .{ .provider = .gateway, .mcp_servers = 3, .gh = .checking }, .want = "checking AI Gateway, 3 MCP servers, and gh (up to 5 s)...\n" },
        .{ .waiting = .{ .mcp_servers = 1 }, .want = "checking 1 MCP server (up to 5 s)...\n" },
        .{ .waiting = .{ .provider = .grok, .gh = .checking }, .want = "checking Grok and gh (up to 5 s)...\n" },
        .{ .waiting = .{}, .want = null },
    }) |case| {
        const notice = try waitNotice(alloc, case.waiting, 5_000);
        defer if (notice) |text| alloc.free(text);
        if (case.want) |want| try std.testing.expectEqualStrings(want, notice.?) else try std.testing.expect(notice == null);
    }
}

test "completionNotice formats each probe kind and escapes hostile server names" {
    const alloc = std.testing.allocator;
    const provider_line = try completionNotice(alloc, .{ .kind = .provider, .done = 1, .total = 3 }, .gateway);
    defer alloc.free(provider_line);
    try std.testing.expectEqualStrings("checked AI Gateway (1/3)\n", provider_line);

    const server_line = try completionNotice(alloc, .{ .kind = .mcp_server, .name = "s\x1b[31m1\n", .done = 2, .total = 3 }, .gateway);
    defer alloc.free(server_line);
    try std.testing.expectEqualStrings("checked MCP server s\\x1b[31m1\\x0a (2/3)\n", server_line);

    const gh_line = try completionNotice(alloc, .{ .kind = .gh, .done = 3, .total = 3 }, .gateway);
    defer alloc.free(gh_line);
    try std.testing.expectEqualStrings("checked gh (3/3)\n", gh_line);
}

test "waitWithProgress reports each probe that finishes in time once and skips dropped or late ones" {
    const alloc = std.testing.allocator;
    const Log = struct {
        alloc: Allocator,
        lines: std.ArrayList([]u8) = .empty,
        fn deinit(self: *@This()) void {
            for (self.lines.items) |line| self.alloc.free(line);
            self.lines.deinit(self.alloc);
        }
        fn report(context: *anyopaque, event: Completion) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            const line = completionNotice(self.alloc, event, .gateway) catch unreachable;
            self.lines.append(self.alloc, line) catch unreachable;
        }
    };

    var done_catalog = CatalogProbe{
        .provider = .{ .context = null, .fetch_fn = struct {
            fn fetch(_: ?*anyopaque, _: Allocator, _: gateway_provider.CliModelCatalogInput) gateway_provider.CliModelCatalogResult {
                unreachable;
            }
        }.fetch },
        .access = .{ .public_only = .no_credential },
        .endpoint = "",
        .model = "",
        .done = .init(true),
    };
    var mcp_gh = ProcessProbe{ .name = "gh", .done = .init(true) };
    var skipped = ProcessProbe{ .name = "cut", .not_started = true, .done = .init(true) };
    var failed_spawn = ProcessProbe{ .name = "bad", .spawn_error = error.FileNotFound, .done = .init(true) };
    var gh_proc = ProcessProbe{ .name = "gh", .done = .init(true) };
    const procs = [_]*ProcessProbe{ &mcp_gh, &skipped, &failed_spawn, &gh_proc };

    var waiters: std.Io.Group = .init;
    var log: Log = .{ .alloc = alloc };
    defer log.deinit();
    const far = io_mod.milliTimestamp() + 60_000;
    try std.testing.expect(waitWithProgress(far, &done_catalog, &procs, 3, &waiters, null, &terminal_open, .{ .context = &log, .report = Log.report }) == null);
    try std.testing.expectEqual(@as(usize, 3), log.lines.items.len);
    try std.testing.expectEqualStrings("checked AI Gateway (1/3)\n", log.lines.items[0]);
    try std.testing.expectEqualStrings("checked MCP server gh (2/3)\n", log.lines.items[1]);
    try std.testing.expectEqualStrings("checked gh (3/3)\n", log.lines.items[2]);

    // When the terminal already hung up or the deadline already expired, nothing reports.
    var late_proc = ProcessProbe{ .name = "late", .done = .init(true) };
    var silent_log: Log = .{ .alloc = alloc };
    defer silent_log.deinit();
    try std.testing.expect(waitWithProgress(0, null, &.{&late_proc}, 1, &waiters, null, &terminal_open, .{ .context = &silent_log, .report = Log.report }) == null);
    try std.testing.expectEqual(@as(usize, 0), silent_log.lines.items.len);

    var hung = std.atomic.Value(bool).init(true);
    try std.testing.expect(waitWithProgress(far, null, &.{&late_proc}, 1, &waiters, null, &hung, .{ .context = &silent_log, .report = Log.report }) == null);
    try std.testing.expectEqual(@as(usize, 0), silent_log.lines.items.len);
}

/// The entries in `dir`, for tests.
fn entryCount(dir: std.Io.Dir) !usize {
    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next(io_mod.getIo())) |_| count += 1;
    return count;
}

/// The most processes one forker starts, after which it only waits for them.
/// A stop that works ends it after a few dozen; the cap bounds what a stop
/// path that never ends it, and a runner that starts the test again, can start.
const forker_start_cap: usize = 200;
const forker_start_cap_arg = std.fmt.comptimePrint("{d}", .{forker_start_cap});
const forker_rounds: usize = 5;
/// How long, all together, the processes the forkers started have to be
/// gone after the last stop. The test once gave each one this long, one
/// after the other, so no process may take longer than before.
const forker_reap_ms: i64 = 1_000;

/// Ends the forkers still running and every process still alive that one of
/// them recorded in `dir`, so a test that fails leaves none of them sleeping
/// on. A forker whose waiter has reaped it is left alone: its pid may be reused.
fn killForkerLeftovers(dir: std.Io.Dir, forkers: []const ?*ProcessProbe) void {
    for (forkers) |forker| {
        const probe = forker orelse continue;
        killUnreaped(probe.pid, &probe.done);
    }
    var it = dir.iterate();
    while (it.next(io_mod.getIo()) catch null) |entry| {
        const pid = testing_pid.parse(entry.name) catch continue;
        // A check that cannot be read is killed too: it may be alive.
        if (process_tree.processIsAlive(std.heap.c_allocator, pid) catch true) killStarted(&.{pid});
    }
}

/// What `holdUntilForkerMovesMore` waits on: the forker of the round that is
/// stopping, and the read end of the named pipe it writes a byte to for each
/// process it has moved to a group of its own. Doctor's own thread only, like
/// `ProcessProbe.stop_landed`.
var holding_forker: ?*ProcessProbe = null;
var moved_fd: std.posix.fd_t = -1;
const fifo_c = struct {
    extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
};
/// A byte written after the listing ended says a process was started after it
/// and has moved; the forker starts the next one only after writing it, so the
/// second byte proves the first of those.
const moves_to_wait_for: usize = 2;
/// The most the hook waits for them, far longer than a forker that runs needs.
const moves_wait_ms: i64 = 5_000;

fn movedBytesWithin(timeout_ms: i32) bool {
    var fds = [_]std.posix.pollfd{.{ .fd = moved_fd, .events = std.posix.POLL.IN, .revents = 0 }};
    return (std.posix.poll(&fds, timeout_ms) catch 0) > 0;
}

/// The `test_after_listing` hook of the forker test. It returns at once when
/// the forker is not running, as the real stop path leaves it. A stop path
/// that left it running waits here until the forker has moved two more
/// processes out of its group, so the first of them is one the listing missed.
fn holdUntilForkerMovesMore(root: std.posix.pid_t) void {
    const forker = holding_forker orelse return;
    if (forker.pid != root or forker.stop_landed) return;
    waitForMoves();
}

/// Waits, `moves_wait_ms` at most, until the process that writes to
/// `moved_fd` has moved `moves_to_wait_for` more processes out of its group.
/// Bytes from before the call are read first: they say nothing about what a
/// listing that just ended missed.
fn waitForMoves() void {
    var chunk: [64]u8 = undefined;
    // Bytes from before the listing ended say nothing about what it missed.
    while (movedBytesWithin(0)) {
        const n = std.posix.read(moved_fd, &chunk) catch return;
        if (n == 0) return;
    }
    const limit = io_mod.milliTimestamp() + moves_wait_ms;
    var moved: usize = 0;
    while (moved < moves_to_wait_for) {
        const left = limit - io_mod.milliTimestamp();
        if (left <= 0 or !movedBytesWithin(@intCast(left))) return;
        const n = std.posix.read(moved_fd, &chunk) catch return;
        // The forker and every process it started are gone.
        if (n == 0) return;
        moved += n;
    }
}

test "stopping a check that keeps starting processes in groups of their own leaves none of them" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.heap.c_allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var forkers: [forker_rounds]?*ProcessProbe = @splat(null);
    defer killForkerLeftovers(tmp.dir, &forkers);
    test_after_listing = &holdUntilForkerMovesMore;
    defer test_after_listing = null;
    defer holding_forker = null;
    // The forker starts a process about every millisecond, records its pid,
    // moves it to a group of its own, like a stdio server an `fx mcp show`
    // child starts, and writes a byte to a named pipe. It does all of that
    // itself, right after the fork, so that a byte says the process is out of
    // the group, and the pid is written first, so a process that is out of the
    // group is always one the test knows.
    //
    // The pipe is named, and the forker opens it by its path, because a child
    // cannot be handed an open descriptor: on macOS `std.process.spawn` leaves
    // it only stdin, stdout and stderr, even for a descriptor that is not
    // close-on-exec. The forker opens it without blocking, because the test
    // may die before the forker gets that far, and a blocking open would then
    // wait for a reader that never comes: with no reader the open fails, and
    // the forker ends. It clears the flag again, so its writes block as before.
    //
    // The pause bounds the storm: started as fast as the machine allows, a
    // stop that is slow to land lets thousands start, and the load they add
    // slows the stop and the exit of what it killed further, until the
    // processes fill the machine's memory. A longer pause leaves too few
    // starting at the stop to fail a stop path that lists them before it
    // stops the forker. Each ignores SIGHUP from its birth: the kernel hangs
    // up a stopped process in a group that its parent's death orphans, which
    // would end them without fx's own kill of what a check started outside
    // its group, and this test must prove that kill. The forker starts no
    // more than `$ARGV[1]` and then waits for them, so a stop path that never
    // ends it cannot start thousands, and a stop that lands late still finds a
    // check to stop.
    //
    // A stop path that does not stop the forker first loses only what the
    // forker starts between the listing and the forker's own stop, a few
    // milliseconds that a loaded machine may never give it. The hook closes
    // that gap: it holds `killTree` after the listing until the forker has
    // moved two more processes.
    const script =
        \\use Fcntl;
        \\$SIG{HUP} = "IGNORE";
        \\sysopen(W, $ARGV[2], O_WRONLY | O_NONBLOCK) or exit 1;
        \\my $flags = fcntl(W, F_GETFL, 0);
        \\defined $flags and fcntl(W, F_SETFL, $flags & ~O_NONBLOCK) or exit 1;
        \\for (1 .. $ARGV[1]) {
        \\    my $pid = fork();
        \\    exit 1 unless defined $pid;
        \\    if (!$pid) { close W; sleep 30; exit 0 }
        \\    open(F, ">", "$ARGV[0]/$pid") or exit 1;
        \\    close F;
        \\    setpgrp($pid, $pid);
        \\    syswrite(W, "x", 1);
        \\    select(undef, undef, undef, 0.001);
        \\}
        \\1 while wait() != -1;
    ;
    for (&forkers, 0..) |*forker, round| {
        var waiters: std.Io.Group = .init;
        // Made before `before` is read, so its entry is not counted as a
        // process the forker started. The read end is open, and never blocks,
        // before the forker opens the write end.
        var moved_path_buf: [std.posix.PATH_MAX]u8 = undefined;
        const moved_path = try std.mem.printSentinel(&moved_path_buf, "{s}/moved-{d}", .{ dir, round }, 0);
        if (fifo_c.mkfifo(moved_path, 0o600) != 0) return error.PipeFailed;
        defer _ = std.c.unlink(moved_path);
        const moved_read = std.c.open(moved_path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true });
        if (moved_read < 0) return error.PipeFailed;
        defer _ = std.c.close(moved_read);
        const before = try entryCount(tmp.dir);
        const argv = [_][]const u8{ "/usr/bin/perl", "-e", script, dir, forker_start_cap_arg, moved_path };
        const probe = try ProcessProbe.create(alloc, "forker", &argv, null);
        probe.spawn(&waiters, null);
        forker.* = probe;
        var waited = false;
        // A test that fails before the stop must not return while a waiter still reads this stack. `wait` is not
        // used here: its stop path reaches `killTree`, whose `test_after_listing` hook holds this test's stop.
        errdefer if (!waited) {
            killUnreaped(probe.pid, &probe.done);
            waiters.cancel(io_mod.getIo());
        };
        // Once it has started one, so the stop meets it while it starts more.
        // On a loaded machine that takes longer than any fixed wait.
        const started_one = for (0..1_000) |_| {
            if (try entryCount(tmp.dir) > before) break true;
            io_mod.sleep(5 * std.time.ns_per_ms);
        } else false;
        io_mod.sleep((5 * round) * std.time.ns_per_ms);
        probe.stopped.store(true, .release);
        holding_forker = probe;
        moved_fd = moved_read;
        // Under load the stop can take longer than `stop_land_ms` to land,
        // which `stopTrees` allows; what it started must be gone either way.
        stopTrees(&.{probe});
        const forker_pids = [_]std.posix.pid_t{probe.pid};
        var watchdog: StopWatchdog = .{ .pids = &forker_pids };
        try watchdog.arm();
        defer _ = watchdog.disarm();
        waiters.cancel(io_mod.getIo());
        waited = true;
        if (watchdog.disarm()) {
            std.debug.print(stop_path_hung_fmt, .{ "cancelling the forker's waiter", stop_bound_ms });
            return error.StopPathHung;
        }
        // Only after the stop, so a test that fails here does not leave the
        // forker starting processes.
        try std.testing.expect(started_one);
        try std.testing.expect(probe.done.load(.acquire));
    }
    // Every process any round started is gone, once the system reaps it.
    const left = try recordedLeftAlive(alloc, tmp.dir);
    if (left.alive != 0) std.debug.print("{d} of the {d} processes the forkers started were still alive {d} ms after the stops\n", .{ left.alive, left.started, forker_reap_ms });
    try std.testing.expect(left.alive == 0);
    try std.testing.expect(left.started > 0);
}

/// How many processes `dir` records by pid, and how many of them are still
/// alive `forker_reap_ms` after the call, once the system has had that long
/// to reap them.
fn recordedLeftAlive(alloc: Allocator, dir: std.Io.Dir) !struct { started: usize, alive: usize } {
    var started: usize = 0;
    var alive: usize = 0;
    const reap_limit = io_mod.milliTimestamp() + forker_reap_ms;
    var it = dir.iterate();
    while (try it.next(io_mod.getIo())) |entry| {
        const pid = testing_pid.parse(entry.name) catch continue;
        started += 1;
        while (try process_tree.processIsAlive(alloc, pid)) {
            if (io_mod.milliTimestamp() >= reap_limit) {
                alive += 1;
                break;
            }
            io_mod.sleep(5 * std.time.ns_per_ms);
        }
    }
    return .{ .started = started, .alive = alive };
}

/// Rounds of the late-stop test, each with a check of its own. A stop path
/// that does not wait for its stops to land loses a process in each round in
/// which it lists the tree while the owner still runs.
const late_stop_rounds: usize = 10;
/// How many processes the owner of one round starts once resumed, before it
/// stops itself: the stop that lands late.
const late_start_count: usize = 50;
const late_start_count_arg = std.fmt.comptimePrint("{d}", .{late_start_count});

/// What `landLate` and `holdWhileOwnerRuns` look in: the late-stop test's
/// folder and its round. Doctor's own thread only, like `holding_forker`.
var late_owner_dir: ?std.Io.Dir = null;
var late_round: usize = 0;
/// Whether `landLate` has let this round's owner run.
var late_stop_fired = false;

/// The pid of the owner of round `round`, from the file it names after
/// itself in `dir`, or null before it has written it.
fn lateOwnerPid(dir: std.Io.Dir, round: usize) ?std.posix.pid_t {
    var prefix_buf: [32]u8 = undefined;
    const prefix = std.mem.print(&prefix_buf, "owner-{d}-", .{round}) catch return null;
    var it = dir.iterate();
    while (it.next(io_mod.getIo()) catch null) |entry| {
        if (!std.mem.startsWith(u8, entry.name, prefix)) continue;
        return testing_pid.parse(entry.name[prefix.len..]) catch null;
    }
    return null;
}

/// The `test_after_stop` hook of the late-stop test. It undoes the stop that
/// `killTree` just sent the owner, which then starts `late_start_count`
/// processes and stops itself, as a stop that lands late does. It runs once
/// a round.
fn landLate(root: std.posix.pid_t) void {
    _ = root;
    if (late_stop_fired) return;
    const dir = late_owner_dir orelse return;
    const owner = lateOwnerPid(dir, late_round) orelse return;
    late_stop_fired = true;
    std.posix.kill(owner, .CONT) catch return;
}

/// The `test_after_relisting` hook of the late-stop test. It returns at once
/// when the owner has stopped, as a stop path that waits for its stops leaves
/// it. A stop path that listed while the owner still ran waits here until the
/// owner has moved two more processes (`waitForMoves`), so the first of them
/// is one the listing missed.
fn holdWhileOwnerRuns(root: std.posix.pid_t) void {
    _ = root;
    const dir = late_owner_dir orelse return;
    const owner = lateOwnerPid(dir, late_round) orelse return;
    if (process_tree.processIsStopped(std.heap.c_allocator, owner) catch true) return;
    waitForMoves();
}

test "a process a check started whose stop lands late leaves none of what it starts" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.heap.c_allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var checks: [late_stop_rounds]?*ProcessProbe = @splat(null);
    defer killForkerLeftovers(tmp.dir, &checks);
    test_after_stop = &landLate;
    defer test_after_stop = null;
    test_after_relisting = &holdWhileOwnerRuns;
    defer test_after_relisting = null;
    defer late_owner_dir = null;
    defer moved_fd = -1;
    // The check starts an owner in a session of its own, as an `fx mcp show`
    // child starts the MCP owner, which calls setsid, and waits. A session of
    // its own keeps the kernel from resuming the stopped owner when the
    // check's death would orphan its group. The owner records its pid, names
    // a file after itself, writes a byte to the round's named pipe, opened as
    // in the forker test, and idles until it is resumed after a stop. Then it
    // starts `$ARGV[1]` processes as fast as it can, each recorded before the
    // owner moves it to a group of its own and writes a byte, like the
    // servers the owner starts for the other checks, so a process out of the
    // owner's group is always one the test knows; and it stops itself. Each
    // ignores SIGHUP from its birth, as in the forker test, so only doctor's
    // kill ends what it started.
    const script =
        \\use POSIX ();
        \\use Fcntl;
        \\$SIG{HUP} = "IGNORE";
        \\my $go = 0;
        \\my $owner = fork();
        \\exit 1 unless defined $owner;
        \\if (!$owner) {
        \\    $SIG{CONT} = sub { $go = 1 };
        \\    POSIX::setsid() or exit 1;
        \\    sysopen(W, $ARGV[3], O_WRONLY | O_NONBLOCK) or exit 1;
        \\    my $flags = fcntl(W, F_GETFL, 0);
        \\    defined $flags and fcntl(W, F_SETFL, $flags & ~O_NONBLOCK) or exit 1;
        \\    open(F, ">", "$ARGV[0]/$$") or exit 1;
        \\    close F;
        \\    open(F, ">", "$ARGV[0]/owner-$ARGV[2]-$$") or exit 1;
        \\    close F;
        \\    syswrite(W, "r", 1);
        \\    select(undef, undef, undef, 0.005) until $go;
        \\    for (1 .. $ARGV[1]) {
        \\        my $pid = fork();
        \\        exit 1 unless defined $pid;
        \\        if (!$pid) { close W; sleep 30; exit 0 }
        \\        open(F, ">", "$ARGV[0]/$pid") or exit 1;
        \\        close F;
        \\        setpgrp($pid, $pid);
        \\        syswrite(W, "x", 1);
        \\    }
        \\    kill 'STOP', $$;
        \\    1 while wait() != -1;
        \\    exit 0;
        \\}
        \\1 while wait() != -1;
    ;
    for (&checks, 0..) |*check, round| {
        var waiters: std.Io.Group = .init;
        var moved_path_buf: [std.posix.PATH_MAX]u8 = undefined;
        const moved_path = try std.mem.printSentinel(&moved_path_buf, "{s}/late-moved-{d}", .{ dir, round }, 0);
        if (fifo_c.mkfifo(moved_path, 0o600) != 0) return error.PipeFailed;
        defer _ = std.c.unlink(moved_path);
        const moved_read = std.c.open(moved_path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true });
        if (moved_read < 0) return error.PipeFailed;
        defer _ = std.c.close(moved_read);
        moved_fd = moved_read;
        late_owner_dir = tmp.dir;
        late_round = round;
        late_stop_fired = false;
        var round_buf: [16]u8 = undefined;
        const round_arg = try std.mem.print(&round_buf, "{d}", .{round});
        const argv = [_][]const u8{ "/usr/bin/perl", "-e", script, dir, late_start_count_arg, round_arg, moved_path };
        const probe = try ProcessProbe.create(alloc, "late-owner", &argv, null);
        probe.spawn(&waiters, null);
        check.* = probe;
        var waited = false;
        // A test that fails before the stop must not return while a waiter
        // still reads this stack.
        errdefer if (!waited) {
            killUnreaped(probe.pid, &probe.done);
            waiters.cancel(io_mod.getIo());
        };
        // Once the owner is in its session and idles, so the first listing
        // finds it: it writes its first byte then.
        var ready_byte: [1]u8 = undefined;
        const ready = movedBytesWithin(@intCast(moves_wait_ms)) and (std.posix.read(moved_fd, &ready_byte) catch 0) == 1;
        probe.stopped.store(true, .release);
        stopTrees(&.{probe});
        waiters.cancel(io_mod.getIo());
        waited = true;
        try std.testing.expect(ready);
        // The stop path found the owner and stopped it, so the hook ran.
        try std.testing.expect(late_stop_fired);
        try std.testing.expect(probe.done.load(.acquire));
    }
    // Every process any owner started is gone, once the system reaps it.
    const left = try recordedLeftAlive(alloc, tmp.dir);
    if (left.alive != 0) std.debug.print("{d} of the {d} processes the late owners started were still alive {d} ms after the stops\n", .{ left.alive, left.started, forker_reap_ms });
    try std.testing.expect(left.alive == 0);
    // The owners, and at least one process an owner started once resumed.
    try std.testing.expect(left.started > late_stop_rounds);
}

fn unreadableState(pid: std.posix.pid_t) anyerror!bool {
    _ = pid;
    return error.ProcessIdentityUnavailable;
}

fn stoppedState(pid: std.posix.pid_t) anyerror!bool {
    _ = pid;
    return true;
}

test "a process whose state cannot be read counts as running until the stop wait ends" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = io_mod.getIo();
    var child = try std.process.spawn(io, .{ .argv = &.{ "/bin/sleep", "30" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .pgid = 0 });
    defer child.kill(io);
    var tree = try process_tree.Tracker.init(std.heap.c_allocator);
    defer tree.deinit();
    // This test's own children, the sleep among them, and the test's own
    // process, their root, which the wait counts too.
    try tree.refresh(std.c.getpid());
    var listed: usize = 1;
    for (tree.processes.items) |process| {
        if (!process.exited) listed += 1;
    }
    try std.testing.expect(listed > 1);
    defer test_stop_probe = null;
    test_stop_probe = &stoppedState;
    try std.testing.expectEqual(@as(usize, 0), waitForStops(&tree));
    test_stop_probe = &unreadableState;
    const started = io_mod.milliTimestamp();
    try std.testing.expectEqual(listed, waitForStops(&tree));
    try std.testing.expect(io_mod.milliTimestamp() - started >= stop_land_ms);
}

test "a probe keeps no argv once spawn has tried the start" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.heap.c_allocator;
    var waiters: std.Io.Group = .init;
    const cases = [_]struct { program: []const u8, starts: bool }{
        .{ .program = "/bin/sh", .starts = true },
        .{ .program = "/nonexistent/fx-doctor-probe", .starts = false },
    };
    for (cases) |case| {
        // Each round's argv is gone after it, as a caller's stack argv is
        // once its function returns.
        const argv = [_][]const u8{ case.program, "-c", "exit 0" };
        const probe = try ProcessProbe.create(alloc, "argv", &argv, null);
        defer alloc.destroy(probe);
        probe.spawn(&waiters, null);
        _ = wait(io_mod.milliTimestamp() + 5_000, null, &.{probe}, &waiters, null, &terminal_open);
        try std.testing.expectEqual(case.starts, probe.spawn_error == null);
        try std.testing.expectEqual(@as(usize, 0), probe.argv.len);
    }
}

test "a stop round whose stops have not all landed says how many in the trace, and one whose stops landed says nothing" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.heap.c_allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    // A shell starts a sleep and writes a byte to a named pipe, so the tree
    // has one process besides its root once the byte comes.
    var ready_path_buf: [std.posix.PATH_MAX]u8 = undefined;
    const ready_path = try std.mem.printSentinel(&ready_path_buf, "{s}/ready", .{dir}, 0);
    if (fifo_c.mkfifo(ready_path, 0o600) != 0) return error.PipeFailed;
    const ready = std.c.open(ready_path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true });
    if (ready < 0) return error.PipeFailed;
    defer _ = std.c.close(ready);
    var child = try std.process.spawn(io, .{ .argv = &.{ "/bin/sh", "-c", "sleep 30 & printf x > \"$1\"; wait", "sh", ready_path }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .pgid = 0 });
    defer child.kill(io);
    var fds = [_]std.posix.pollfd{.{ .fd = ready, .events = std.posix.POLL.IN, .revents = 0 }};
    if ((try std.posix.poll(&fds, 5_000)) == 0) return error.TestShellNeverStarted;
    const root = child.id.?;
    var tree = try process_tree.Tracker.init(alloc);
    defer tree.deinit();
    // The rounds below stop the sleep; the kill ends it before the shell's.
    defer _ = tree.signalAll(.KILL);
    try tree.refresh(root);
    try std.testing.expectEqual(@as(usize, 1), tree.processes.items.len);

    try startTraceForTest(alloc, tmp);
    defer debug_trace.resetForTest();
    defer test_stop_probe = null;
    test_stop_probe = &stoppedState;
    try std.testing.expectEqual(StopRounds.settled, stopUntilNoneNew(&tree, root));
    test_stop_probe = &unreadableState;
    try std.testing.expectEqual(StopRounds.settled, stopUntilNoneNew(&tree, root));

    const trace = try readTraceForTest(alloc, tmp);
    defer alloc.free(trace);
    var line_buf: [160]u8 = undefined;
    // The shell, the root, and its sleep: neither reads as stopped.
    const line = try std.mem.print(&line_buf, "check {d}: 2 of the processes it started had not stopped after {d} ms; listing them again anyway", .{ root, stop_land_ms });
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, line));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "had not stopped after"));
}

/// The forkers of round `round` that the second-round test's owner started,
/// from the files it names after each in `dir`.
fn lateForkerPids(dir: std.Io.Dir, round: usize, out: []std.posix.pid_t) []const std.posix.pid_t {
    var prefix_buf: [32]u8 = undefined;
    const prefix = std.mem.print(&prefix_buf, "forker-{d}-", .{round}) catch return out[0..0];
    var n: usize = 0;
    var it = dir.iterate();
    while (it.next(io_mod.getIo()) catch null) |entry| {
        if (n == out.len) break;
        if (!std.mem.startsWith(u8, entry.name, prefix)) continue;
        out[n] = testing_pid.parse(entry.name[prefix.len..]) catch continue;
        n += 1;
    }
    return out[0..n];
}

/// The `test_after_relisting` hook of the second-round test. When a forker
/// still runs at a listing, it waits until the forkers have moved two more
/// processes (`waitForMoves`), which only a later listing can find.
fn holdWhileForkersRun(root: std.posix.pid_t) void {
    _ = root;
    const dir = late_owner_dir orelse return;
    var buf: [8]std.posix.pid_t = undefined;
    const forkers = lateForkerPids(dir, late_round, &buf);
    const running = for (forkers) |forker| {
        if (!(process_tree.processIsStopped(std.heap.c_allocator, forker) catch true)) break true;
    } else false;
    if (running) waitForMoves();
}

/// The `test_after_stop` hook of the round-limit test: it resumes the owner
/// after every stop, so each round finds the processes it started since.
fn landEveryRound(root: std.posix.pid_t) void {
    _ = root;
    const dir = late_owner_dir orelse return;
    const owner = lateOwnerPid(dir, late_round) orelse return;
    std.posix.kill(owner, .CONT) catch return;
}

/// Starts the late-stop tests' check with `script` for round `round`, with the
/// round's named pipe at `moved_path`.
fn startLateCheck(alloc: Allocator, waiters: *std.Io.Group, dir: []const u8, script: []const u8, count_arg: []const u8, round: usize, moved_path: [:0]const u8) !*ProcessProbe {
    var round_buf: [16]u8 = undefined;
    const round_arg = try std.mem.print(&round_buf, "{d}", .{round});
    const argv = [_][]const u8{ "/usr/bin/perl", "-e", script, dir, count_arg, round_arg, moved_path };
    const probe = try ProcessProbe.create(alloc, "late-owner", &argv, null);
    probe.spawn(waiters, null);
    return probe;
}

/// The owner of the second-round test, as in the late-stop test, except that
/// once resumed it starts three forkers in groups of their own, each recorded
/// first and named in a file. Each forker starts up to `$ARGV[1]` processes,
/// one about every millisecond, as the forker test's does, and writes a byte
/// for each. Then the owner stops itself.
const forkers_script =
    \\use POSIX ();
    \\use Fcntl;
    \\$SIG{HUP} = "IGNORE";
    \\my $go = 0;
    \\my $owner = fork();
    \\exit 1 unless defined $owner;
    \\if (!$owner) {
    \\    $SIG{CONT} = sub { $go = 1 };
    \\    POSIX::setsid() or exit 1;
    \\    sysopen(W, $ARGV[3], O_WRONLY | O_NONBLOCK) or exit 1;
    \\    my $flags = fcntl(W, F_GETFL, 0);
    \\    defined $flags and fcntl(W, F_SETFL, $flags & ~O_NONBLOCK) or exit 1;
    \\    open(F, ">", "$ARGV[0]/$$") or exit 1;
    \\    close F;
    \\    open(F, ">", "$ARGV[0]/owner-$ARGV[2]-$$") or exit 1;
    \\    close F;
    \\    syswrite(W, "r", 1);
    \\    select(undef, undef, undef, 0.005) until $go;
    \\    for (1 .. 3) {
    \\        my $forker = fork();
    \\        exit 1 unless defined $forker;
    \\        if (!$forker) {
    \\            $SIG{CONT} = "DEFAULT";
    \\            for (1 .. $ARGV[1]) {
    \\                my $pid = fork();
    \\                exit 1 unless defined $pid;
    \\                if (!$pid) { close W; sleep 30; exit 0 }
    \\                open(F, ">", "$ARGV[0]/$pid") or exit 1;
    \\                close F;
    \\                setpgrp($pid, $pid);
    \\                syswrite(W, "x", 1);
    \\                select(undef, undef, undef, 0.001);
    \\            }
    \\            1 while wait() != -1;
    \\            exit 0;
    \\        }
    \\        open(F, ">", "$ARGV[0]/$forker") or exit 1;
    \\        close F;
    \\        open(F, ">", "$ARGV[0]/forker-$ARGV[2]-$forker") or exit 1;
    \\        close F;
    \\        setpgrp($forker, $forker);
    \\    }
    \\    kill 'STOP', $$;
    \\    1 while wait() != -1;
    \\    exit 0;
    \\}
    \\1 while wait() != -1;
;

/// The owner of the round-limit test: each time it is resumed, it starts
/// three processes in groups of their own, recorded first, and stops itself,
/// up to `$ARGV[1]` times.
const batches_script =
    \\use POSIX ();
    \\use Fcntl;
    \\$SIG{HUP} = "IGNORE";
    \\my $go = 0;
    \\my $owner = fork();
    \\exit 1 unless defined $owner;
    \\if (!$owner) {
    \\    $SIG{CONT} = sub { $go = 1 };
    \\    POSIX::setsid() or exit 1;
    \\    sysopen(W, $ARGV[3], O_WRONLY | O_NONBLOCK) or exit 1;
    \\    my $flags = fcntl(W, F_GETFL, 0);
    \\    defined $flags and fcntl(W, F_SETFL, $flags & ~O_NONBLOCK) or exit 1;
    \\    open(F, ">", "$ARGV[0]/$$") or exit 1;
    \\    close F;
    \\    open(F, ">", "$ARGV[0]/owner-$ARGV[2]-$$") or exit 1;
    \\    close F;
    \\    syswrite(W, "r", 1);
    \\    for (1 .. $ARGV[1]) {
    \\        select(undef, undef, undef, 0.005) until $go;
    \\        $go = 0;
    \\        for (1 .. 3) {
    \\            my $pid = fork();
    \\            exit 1 unless defined $pid;
    \\            if (!$pid) { close W; sleep 30; exit 0 }
    \\            open(F, ">", "$ARGV[0]/$pid") or exit 1;
    \\            close F;
    \\            setpgrp($pid, $pid);
    \\            syswrite(W, "x", 1);
    \\        }
    \\        kill 'STOP', $$;
    \\    }
    \\    1 while wait() != -1;
    \\    exit 0;
    \\}
    \\1 while wait() != -1;
;

test "processes that a process found after the first stop starts are found in a later round" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.heap.c_allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var checks: [3]?*ProcessProbe = @splat(null);
    defer killForkerLeftovers(tmp.dir, &checks);
    test_after_stop = &landLate;
    defer test_after_stop = null;
    test_after_relisting = &holdWhileForkersRun;
    defer test_after_relisting = null;
    defer late_owner_dir = null;
    defer moved_fd = -1;
    for (&checks, 0..) |*check, round| {
        var waiters: std.Io.Group = .init;
        var moved_path_buf: [std.posix.PATH_MAX]u8 = undefined;
        const moved_path = try std.mem.printSentinel(&moved_path_buf, "{s}/forkers-moved-{d}", .{ dir, round }, 0);
        if (fifo_c.mkfifo(moved_path, 0o600) != 0) return error.PipeFailed;
        defer _ = std.c.unlink(moved_path);
        const moved_read = std.c.open(moved_path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true });
        if (moved_read < 0) return error.PipeFailed;
        defer _ = std.c.close(moved_read);
        moved_fd = moved_read;
        late_owner_dir = tmp.dir;
        late_round = round;
        late_stop_fired = false;
        const probe = try startLateCheck(alloc, &waiters, dir, forkers_script, "100", round, moved_path);
        check.* = probe;
        var waited = false;
        errdefer if (!waited) {
            killUnreaped(probe.pid, &probe.done);
            waiters.cancel(io_mod.getIo());
        };
        var ready_byte: [1]u8 = undefined;
        const ready = movedBytesWithin(@intCast(moves_wait_ms)) and (std.posix.read(moved_fd, &ready_byte) catch 0) == 1;
        probe.stopped.store(true, .release);
        stopTrees(&.{probe});
        waiters.cancel(io_mod.getIo());
        waited = true;
        try std.testing.expect(ready);
        try std.testing.expect(late_stop_fired);
        try std.testing.expect(probe.done.load(.acquire));
    }
    const left = try recordedLeftAlive(alloc, tmp.dir);
    if (left.alive != 0) std.debug.print("{d} of the {d} processes the forkers started were still alive {d} ms after the stops\n", .{ left.alive, left.started, forker_reap_ms });
    try std.testing.expect(left.alive == 0);
    // Each round's owner and forkers, and more.
    try std.testing.expect(left.started > 4 * checks.len);
}

test "the stop rounds end at their limit when every round finds more, and the stop still leaves nothing" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.heap.c_allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var checks: [1]?*ProcessProbe = @splat(null);
    defer killForkerLeftovers(tmp.dir, &checks);
    defer test_after_stop = null;
    defer late_owner_dir = null;
    defer moved_fd = -1;
    var waiters: std.Io.Group = .init;
    var moved_path_buf: [std.posix.PATH_MAX]u8 = undefined;
    const moved_path = try std.mem.printSentinel(&moved_path_buf, "{s}/batches-moved", .{dir}, 0);
    if (fifo_c.mkfifo(moved_path, 0o600) != 0) return error.PipeFailed;
    defer _ = std.c.unlink(moved_path);
    const moved_read = std.c.open(moved_path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true });
    if (moved_read < 0) return error.PipeFailed;
    defer _ = std.c.close(moved_read);
    moved_fd = moved_read;
    late_owner_dir = tmp.dir;
    late_round = 0;
    const resumes = std.fmt.comptimePrint("{d}", .{2 * max_stop_rounds});
    const probe = try startLateCheck(alloc, &waiters, dir, batches_script, resumes, 0, moved_path);
    checks[0] = probe;
    var waited = false;
    errdefer if (!waited) {
        killUnreaped(probe.pid, &probe.done);
        waiters.cancel(io_mod.getIo());
    };
    var ready_byte: [1]u8 = undefined;
    try std.testing.expect(movedBytesWithin(@intCast(moves_wait_ms)) and (std.posix.read(moved_fd, &ready_byte) catch 0) == 1);
    var tree = try process_tree.Tracker.init(alloc);
    defer tree.deinit();
    try tree.refresh(probe.pid);
    test_after_stop = &landEveryRound;
    const rounds = stopUntilNoneNew(&tree, probe.pid);
    test_after_stop = null;
    try std.testing.expectEqual(StopRounds.kept_growing, rounds);
    // Doctor's own stop then ends the check with everything it found.
    probe.stopped.store(true, .release);
    stopTrees(&.{probe});
    waiters.cancel(io_mod.getIo());
    waited = true;
    try std.testing.expect(probe.done.load(.acquire));
    const left = try recordedLeftAlive(alloc, tmp.dir);
    if (left.alive != 0) std.debug.print("{d} of the {d} processes the owner started were still alive {d} ms after the stop\n", .{ left.alive, left.started, forker_reap_ms });
    try std.testing.expect(left.alive == 0);
    // The owner, and a batch for each round.
    try std.testing.expect(left.started >= 1 + 3 * max_stop_rounds);
}

test "a check whose waiter has reaped it is not signalled again, and one it has not is ended" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = io_mod.getIo();
    // This test's own `sleep`, which it reaps itself, stands in for the check: its pid stays its own until then.
    for ([_]bool{ true, false }) |reaped| {
        var child = try std.process.spawn(io, .{ .argv = &.{ "/bin/sleep", "30" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .pgid = 0 });
        const pid = child.id.?;
        var done: std.atomic.Value(bool) = .init(reaped);
        killUnreaped(pid, &done);
        // SIGTERM goes after any signal `killUnreaped` sent, so the signal the child ended by says which came first.
        std.posix.kill(pid, .TERM) catch {};
        const term = try child.wait(io);
        try std.testing.expect(term == .signal);
        try std.testing.expectEqual(if (reaped) std.posix.SIG.TERM else std.posix.SIG.KILL, term.signal);
    }
}

/// What `test_before_group_kill` saw: whether it ran, whether the kernel still
/// held the check for doctor, so its pid named no other process, and whether
/// the process door still listed the check.
var group_kill_seen: std.atomic.Value(bool) = .init(false);
var held_at_group_kill: std.atomic.Value(bool) = .init(false);
var listed_at_group_kill: std.atomic.Value(bool) = .init(false);

fn recordGroupKill(pid: std.posix.pid_t) void {
    held_at_group_kill.store(process_tree.childHeldUntilCollected(pid), .seq_cst);
    listed_at_group_kill.store(process_group.stopOfListedForTest(pid) != null, .seq_cst);
    group_kill_seen.store(true, .seq_cst);
}

test "a check's waiter kills what is left in its group while the check's pid is still its own and listed" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.heap.c_allocator;
    group_kill_seen.store(false, .seq_cst);
    test_before_group_kill = recordGroupKill;
    defer test_before_group_kill = null;
    var waiters: std.Io.Group = .init;
    const probe = try ProcessProbe.create(alloc, "quick", &.{ "/bin/sh", "-c", "exit 0" }, null);
    defer alloc.destroy(probe);
    probe.spawn(&waiters, null);
    _ = wait(io_mod.milliTimestamp() + 10_000, null, &.{probe}, &waiters, null, &terminal_open);

    try std.testing.expect(probe.done.load(.acquire));
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, probe.term.?);
    try std.testing.expect(group_kill_seen.load(.seq_cst));
    try std.testing.expect(held_at_group_kill.load(.seq_cst));
    try std.testing.expect(listed_at_group_kill.load(.seq_cst));
}

test "a check that has already exited does not hold up the stop of the others" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.heap.c_allocator;
    const io = io_mod.getIo();
    // No waiter reaps it, so it stays a zombie that can start nothing.
    var exited: ProcessProbe = .{ .name = "exited" };
    exited.child = try std.process.spawn(io, .{ .argv = &.{ "/bin/sh", "-c", "exit 0" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .pgid = 0 });
    exited.pid = exited.child.id.?;
    defer _ = exited.child.wait(io) catch {};
    for (0..1_000) |_| {
        if (!try process_tree.processIsAlive(alloc, exited.pid)) break;
        io_mod.sleep(std.time.ns_per_ms);
    }
    const started = io_mod.milliTimestamp();
    stopTrees(&.{&exited});
    try std.testing.expect(exited.stop_landed);
    try std.testing.expect(io_mod.milliTimestamp() - started < stop_land_ms);
}

test "a check holds at the process door once a close saved" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const HeldCheck = struct {
        fn run() void {
            const alloc = std.heap.c_allocator;
            var waiters: std.Io.Group = .init;
            // Only whether the start held counts.
            const probe = ProcessProbe.create(alloc, "held", &.{ "/bin/sh", "-c", "exit 0" }, null) catch return;
            defer alloc.destroy(probe);
            probe.spawn(&waiters, null);
            _ = wait(io_mod.milliTimestamp() + 5_000, null, &.{probe}, &waiters, null, &terminal_open);
        }
    };
    try std.testing.expect(try testing_close_hold.heldAfterSave(HeldCheck.run, .{}));
}
