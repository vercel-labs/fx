//! Runs a child the way `std.process.run` does, but in a process group of its
//! own, so nothing the child starts outlives the run: when the run ends, after
//! the child exits, a time limit, a cancel, or an error, fx kills whatever is
//! left in the group, as `fx doctor` does with its checks.
//!
//! The group also keeps the terminal's signals from the child, so fx kills
//! the group itself when an ending signal (SIGINT, SIGTERM, or SIGHUP) ends
//! fx. While a run is in flight, such a signal that is at its default goes to
//! `forwardSignal`, which kills every listed group, and fx then ends by the
//! signal as soon as no run is in flight. Code that handles one of these
//! signals itself calls `stopAll` before it ends fx (`killLive` in signal
//! context), and so does fx's normal exit. A signal fx was started to ignore
//! stays ignored. `tests/tla/process_group/ProcessGroup.tla` models this.

const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("debug_trace.zig");
const io_mod = @import("io.zig");
const close_latch = @import("close_latch.zig");

/// The `std.process.RunOptions` fields that fx's callers set.
pub const Options = struct {
    argv: []const []const u8,
    cwd: std.process.Child.Cwd = .inherit,
    environ_map: ?*const std.process.Environ.Map = null,
    stdout_limit: std.Io.Limit = .unlimited,
    stderr_limit: std.Io.Limit = .unlimited,
    /// Counts from the start of the run, not again after each read.
    timeout: std.Io.Timeout = .none,
};

/// Like `std.process.run`: the caller owns the result's `stdout` and `stderr`.
/// Fails with `error.Canceled`, and starts no child, once fx is ending.
pub fn run(gpa: std.mem.Allocator, io: std.Io, options: Options) std.process.RunError!std.process.RunResult {
    const deadline = options.timeout.toDeadline(io);
    // Once a close saved, no helper starts (`close_latch`).
    close_latch.holdWhileClosing("helper_start");
    try enter(io);
    defer leave(io);

    var child = try std.process.spawn(io, .{
        .argv = options.argv,
        .cwd = options.cwd,
        .environ_map = options.environ_map,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    });
    const pid = child.id.?;
    const slot = list(pid);
    var reaped = false;
    defer if (!reaped) {
        // The child is not reaped yet, so the id that names its group is
        // still its own.
        killGroup(pid);
        unlist(slot);
        child.kill(io);
    };
    // An ending signal, `stopAll`, or a close's save that came between the
    // spawn and the list missed this group (`ProcessGroup.tla` `PromptStop`).
    if (stopBegun() or close_latch.isClosing()) killGroup(pid);
    if (builtin.is_test) if (test_after_listing) |hook| hook(pid);

    var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(gpa, io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();

    const stdout_reader = multi_reader.reader(0);
    const stderr_reader = multi_reader.reader(1);
    while (multi_reader.fill(64, deadline)) |_| {
        if (options.stdout_limit.toInt()) |limit| {
            if (stdout_reader.buffered().len > limit) return error.StreamTooLong;
        }
        if (options.stderr_limit.toInt()) |limit| {
            if (stderr_reader.buffered().len > limit) return error.StreamTooLong;
        }
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try multi_reader.checkAnyError();

    const term = try child.wait(io);
    reaped = true;
    unlist(slot);
    // The group id stays taken while any member lives, so this reaches only
    // what the child started; an empty group fails with no such process,
    // which leaves nothing to do.
    killGroup(pid);
    const stdout_slice = try multi_reader.toOwnedSlice(0);
    errdefer gpa.free(stdout_slice);
    const stderr_slice = try multi_reader.toOwnedSlice(1);
    errdefer gpa.free(stderr_slice);
    return .{ .stdout = stdout_slice, .stderr = stderr_slice, .term = term };
}

/// Kills every listed group: the groups of the runs in flight. For a handler
/// that ends fx in signal context, where `stopAll` cannot wait.
/// Async-signal-safe: atomic loads and kill(2).
pub fn killLive() void {
    for (&listed) |*entry| {
        const pid = entry.load(.seq_cst);
        if (pid > 0) killGroup(pid);
    }
}

/// For code that ends fx because of an ending signal it handles itself, and
/// for fx's normal exit: no run starts any more, every listed group is
/// killed, and it waits up to `stop_wait_ms` for the runs in flight to
/// leave, which they do once their child is gone (`ProcessGroup.tla`
/// `OwnerStop`, `OwnerEnd`). Not for signal context, since it waits.
pub fn stopAll() void {
    stopping.store(true, .seq_cst);
    killLive();
    var waited_ms: u32 = 0;
    while (in_flight.load(.seq_cst) != 0 and waited_ms < stop_wait_ms) : (waited_ms += stop_poll_ms) {
        // A plain nanosleep: fx's normal exit calls this from atexit, when
        // its `std.Io` may be gone.
        const pause: std.c.timespec = .{ .sec = 0, .nsec = stop_poll_ms * std.time.ns_per_ms };
        _ = std.c.nanosleep(&pause, null);
        // A run that listed its group since the last pass.
        killLive();
    }
}

/// Test-only: lets runs start again after a test that called `stopAll`, so a
/// later test sees the same state whichever tests ran before it.
pub fn resetStopForTest() void {
    if (comptime !builtin.is_test) @compileError("resetStopForTest is test-only");
    stopping.store(false, .seq_cst);
}

const stop_wait_ms = 500;
const stop_poll_ms = 5;

/// The ending signals fx passes on to the groups of its runs, as doctor does.
const ending_signals = [_]std.posix.SIG{ .INT, .TERM, .HUP };
const SigInt = @typeInfo(std.posix.SIG).@"enum".tag_type;

/// The groups of the runs in flight: each entry holds a leader's pid, which
/// is also its group id, or 0. More runs than this at once go unlisted.
var listed: [max_listed]std.atomic.Value(std.posix.pid_t) = @splat(.init(0));
const max_listed = 64;
/// Runs from before their spawn until their group is killed.
var in_flight: std.atomic.Value(u32) = .init(0);
/// The first ending signal the forwarder took, or 0.
var pending: std.atomic.Value(SigInt) = .init(0);
/// `stopAll` has begun.
var stopping: std.atomic.Value(bool) = .init(false);
/// Held while a run enters or leaves, so the forwarder goes in when the
/// first run enters and out when the last one leaves.
var forward_mutex: std.Io.Mutex = .init;
/// The signals the forwarder took from their default for the runs in flight.
var taken: [ending_signals.len]bool = @splat(false);
var exit_hook_set = false;

var test_after_listing: if (builtin.is_test) ?*const fn (std.posix.pid_t) void else void =
    if (builtin.is_test) null else {};

const forward_handler: ?std.posix.Sigaction.handler_fn = forwardSignal;

/// Built at run time: `sigemptyset` cannot run at comptime. Async-signal-safe.
fn actionOf(handler: ?std.posix.Sigaction.handler_fn) std.posix.Sigaction {
    return .{ .handler = .{ .handler = handler }, .mask = std.posix.sigemptyset(), .flags = 0 };
}

fn stopBegun() bool {
    return stopping.load(.seq_cst) or pending.load(.seq_cst) != 0;
}

/// A run enters before its spawn. The first one in takes each ending signal
/// that is at its default; one ignored or handled elsewhere is left alone
/// (`ProcessGroup.tla` `IgnoredStaysIgnored`). No run starts once fx is
/// ending.
fn enter(io: std.Io) error{Canceled}!void {
    forward_mutex.lockUncancelable(io);
    defer forward_mutex.unlock(io);
    if (stopBegun()) return error.Canceled;
    if (in_flight.load(.seq_cst) == 0) {
        for (ending_signals, &taken) |sig, *took| {
            var current: std.posix.Sigaction = undefined;
            std.posix.sigaction(sig, null, &current);
            took.* = current.handler.handler == std.posix.SIG.DFL;
            const forward = actionOf(forward_handler);
            if (took.*) std.posix.sigaction(sig, &forward, null);
        }
    }
    if (!exit_hook_set) {
        exit_hook_set = true;
        if (atexit(stopAllAtExit) != 0) debug_trace.logf("process_group", "the exit hook could not be set; a run still in flight at exit keeps its group", .{});
    }
    _ = in_flight.fetchAdd(1, .seq_cst);
}

/// A run leaves after its group is killed. The last one out puts back the
/// default of each signal the forwarder took and still holds
/// (`ProcessGroup.tla` `ForeignKept`), then ends fx by the signal the
/// forwarder took, if any (`Ends`).
fn leave(io: std.Io) void {
    forward_mutex.lockUncancelable(io);
    defer forward_mutex.unlock(io);
    if (in_flight.fetchSub(1, .seq_cst) != 1) return;
    for (ending_signals, &taken) |sig, *took| {
        if (!took.*) continue;
        took.* = false;
        var current: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, null, &current);
        const default = actionOf(std.posix.SIG.DFL);
        if (current.handler.handler == forward_handler) std.posix.sigaction(sig, &default, null);
    }
    const sig = pending.load(.seq_cst);
    if (sig != 0) endBySignal(@fromBackingInt(sig));
}

/// Takes an ending signal at its default while runs are in flight: kills
/// every listed group, and ends fx by the signal unless a run is still in
/// flight; then the last run to leave does, after it killed its group, so a
/// child spawned but not yet listed cannot outlive fx (`ProcessGroup.tla`
/// `NoGroupAfterEnd`). Async-signal-safe: atomics, kill(2), sigaction(2),
/// sigprocmask(2), raise(3), and _exit(2).
fn forwardSignal(sig: std.posix.SIG) callconv(.c) void {
    _ = pending.cmpxchgStrong(0, @backingInt(sig), .seq_cst, .seq_cst);
    killLive();
    if (in_flight.load(.seq_cst) == 0) endBySignal(@fromBackingInt(pending.load(.seq_cst)));
}

/// Ends fx as the signal does at its default.
fn endBySignal(sig: std.posix.SIG) noreturn {
    const default = actionOf(std.posix.SIG.DFL);
    std.posix.sigaction(sig, &default, null);
    var unblock = std.posix.sigemptyset();
    std.posix.sigaddset(&unblock, sig);
    std.posix.sigprocmask(std.posix.SIG.UNBLOCK, &unblock, null);
    _ = std.c.raise(sig);
    // Reached only when the signal could not end fx: end with the status it
    // gives.
    std.c._exit(128 + @as(c_int, @intCast(@backingInt(sig))));
}

fn stopAllAtExit() callconv(.c) void {
    stopAll();
}

extern "c" fn atexit(function: *const fn () callconv(.c) void) c_int;

fn killGroup(pid: std.posix.pid_t) void {
    // No such process: the group is already empty.
    std.posix.kill(-pid, .KILL) catch {};
}

fn list(pid: std.posix.pid_t) ?usize {
    for (&listed, 0..) |*entry, index| {
        if (entry.cmpxchgStrong(0, pid, .seq_cst, .seq_cst) == null) return index;
    }
    debug_trace.logf("process_group", "child {d}: no free entry; an ending signal does not reach its group", .{pid});
    return null;
}

fn unlist(slot: ?usize) void {
    const index = slot orelse return;
    listed[index].store(0, .seq_cst);
}

fn isListed(pid: std.posix.pid_t) bool {
    for (&listed) |*entry| {
        if (entry.load(.seq_cst) == pid) return true;
    }
    return false;
}

// Test-only: a group fx cannot signal (EPERM) must still count as alive
// because a setuid or another-user member may genuinely remain.
fn groupLives(pid: std.posix.pid_t) bool {
    std.posix.kill(-pid, @fromBackingInt(@intCast(0))) catch |err| return switch (err) {
        error.ProcessNotFound => false,
        else => true,
    };
    return true;
}

var seen_pid: std.atomic.Value(std.posix.pid_t) = .init(0);
var seen_listed: std.atomic.Value(bool) = .init(false);
var seen_int: ?std.posix.Sigaction.handler_fn = null;
var seen_hup: ?std.posix.Sigaction.handler_fn = null;

fn recordListing(pid: std.posix.pid_t) void {
    seen_listed.store(isListed(pid), .seq_cst);
    var int_action: std.posix.Sigaction = undefined;
    std.posix.sigaction(.INT, null, &int_action);
    seen_int = int_action.handler.handler;
    var hup_action: std.posix.Sigaction = undefined;
    std.posix.sigaction(.HUP, null, &hup_action);
    seen_hup = hup_action.handler.handler;
    seen_pid.store(pid, .seq_cst);
}

test "a run lists its group and takes a default ending signal while it runs, then gives both back" {
    const default = actionOf(std.posix.SIG.DFL);
    var saved_int: std.posix.Sigaction = undefined;
    std.posix.sigaction(.INT, &default, &saved_int);
    defer std.posix.sigaction(.INT, &saved_int, null);
    const ignore_action = actionOf(std.posix.SIG.IGN);
    var saved_hup: std.posix.Sigaction = undefined;
    std.posix.sigaction(.HUP, &ignore_action, &saved_hup);
    defer std.posix.sigaction(.HUP, &saved_hup, null);

    test_after_listing = recordListing;
    defer test_after_listing = null;
    const result = try run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "/bin/sh", "-c", "printf ok" } });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);

    try std.testing.expectEqualStrings("ok", result.stdout);
    try std.testing.expect(seen_listed.load(.seq_cst));
    try std.testing.expect(seen_int == forward_handler);
    // A signal fx was started to ignore stays ignored.
    try std.testing.expect(seen_hup == std.posix.SIG.IGN);
    try std.testing.expect(!isListed(seen_pid.load(.seq_cst)));
    var int_after: std.posix.Sigaction = undefined;
    std.posix.sigaction(.INT, null, &int_after);
    try std.testing.expect(int_after.handler.handler == std.posix.SIG.DFL);
    var hup_after: std.posix.Sigaction = undefined;
    std.posix.sigaction(.HUP, null, &hup_after);
    try std.testing.expect(hup_after.handler.handler == std.posix.SIG.IGN);
    try std.testing.expectEqual(@as(u32, 0), in_flight.load(.seq_cst));
}

test "stopAll kills a listed group, waits for its run to leave, and keeps later runs from starting" {
    const Stopper = struct {
        fn run(abort: *std.atomic.Value(bool)) void {
            // Waits for the run to list its group; the test's 10 s limit ends a
            // run that never does, and a run that fails first sets `abort`.
            while (seen_pid.load(.seq_cst) == 0) {
                if (abort.load(.seq_cst)) return;
                std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake) catch return;
            }
            stopAll();
        }
    };
    seen_pid.store(0, .seq_cst);
    test_after_listing = recordListing;
    defer test_after_listing = null;
    defer stopping.store(false, .seq_cst);

    var abort: std.atomic.Value(bool) = .init(false);
    const started = io_mod.milliTimestamp();
    const result = result: {
        // Joins the stopper on each exit, before `stopping` is reset above, so
        // it never calls stopAll after this test ends.
        const thread = try std.Thread.spawn(.{}, Stopper.run, .{&abort});
        defer thread.join();
        errdefer abort.store(true, .seq_cst);
        break :result try run(std.testing.allocator, std.testing.io, .{
            .argv = &.{ "/bin/sh", "-c", "sleep 30 & sleep 30" },
            .timeout = .{ .duration = .{ .raw = .fromMilliseconds(10_000), .clock = .awake } },
        });
    };
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);

    try std.testing.expect(io_mod.milliTimestamp() - started < 5_000);
    try std.testing.expect(result.term == .signal);
    // Settle briefly: on macOS, kill(-pgid, 0) can return EPERM for a moment
    // right after the group leader is reaped before ESRCH settles.
    const target_pgid = seen_pid.load(.seq_cst);
    const settle_max_polls = 600;
    const settle_poll_ms = 5;
    var left = true;
    for (0..settle_max_polls) |_| {
        if (!groupLives(target_pgid)) {
            left = false;
            break;
        }
        io_mod.sleep(settle_poll_ms * std.time.ns_per_ms);
    }
    try std.testing.expect(!left);
    try std.testing.expectEqual(@as(u32, 0), in_flight.load(.seq_cst));
    try std.testing.expectError(error.Canceled, run(std.testing.allocator, std.testing.io, .{ .argv = &.{"/bin/true"} }));
}

test "the time limit counts from the start of the run, not again after each read" {
    const started = io_mod.milliTimestamp();
    const outcome = run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "while :; do printf .; sleep 0.1; done" },
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(500), .clock = .awake } },
    });
    try std.testing.expectError(error.Timeout, outcome);
    try std.testing.expect(io_mod.milliTimestamp() - started < 3_000);
}
