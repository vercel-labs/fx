//! The one door every child fx starts goes through (`spawn`, `runChild`,
//! `run`), and the one list of the children fx has not reaped yet.
//!
//! From a close's save on, no child starts: each start holds on the close's
//! latch until the closer ends fx, and a child listed after the save, which
//! the close's stop may have passed, is stopped at once. Each child is listed
//! with how it stops, until its caller reaps it and calls `release`: a child
//! that leads a process group of its own is killed with its group, one that
//! runs in fx's own group is killed alone, never by group, and a foreground
//! supervisor gets its force request, so it stops the command's whole tree
//! itself. A close's stop (`stopForClose`), an ending signal (`killLive`), and
//! fx's normal exit (`stopAll`) stop every listed child that way
//! (`tests/tla/recovery/HeadlessClose.tla` CloseStop, NoStepAfterClose). A
//! child that must outlive fx, the shared MCP owner and the MCP stop helper,
//! starts through `spawnOutliving`: it holds from the save too, and is not
//! listed. scripts/check-process-door-boundary.sh refuses a start anywhere
//! else.
//!
//! `run` runs a child the way `std.process.run` does, but in a process group
//! of its own, so nothing the child starts outlives the run: when the run
//! ends, after the child exits, a time limit, a cancel, or an error, fx kills
//! whatever is left in the group, as `fx doctor` does with its checks.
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
    try enter(io);
    defer leave(io);

    // The door holds from a close's save, lists the group, and kills it at
    // once when an ending signal, `stopAll`, or a close came between the
    // spawn and the list (`ProcessGroup.tla` `PromptStop`).
    const spawned = spawn(io, .{
        .argv = options.argv,
        .cwd = options.cwd,
        .environ_map = options.environ_map,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    }, .{}) catch |err| return switch (err) {
        error.TooManyChildren => error.SystemResources,
        else => |e| e,
    };
    var child = spawned.child;
    const pid = child.id.?;
    const slot = spawned.slot;
    var reaped = false;
    defer if (!reaped) {
        // The child is not reaped yet, so the id that names its group is
        // still its own.
        killGroup(pid);
        release(slot);
        child.kill(io);
    };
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
    release(slot);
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

/// How a listed child stops, fixed when it is listed.
pub const Stop = enum(u2) {
    /// It runs in fx's own process group, or in another's: only its pid is
    /// killed, so a signal never reaches fx's own group.
    process = 1,
    /// It leads a process group of its own (spawned with `pgid = 0`): its
    /// whole group is killed.
    group = 2,
    /// A foreground supervisor: it gets `supervisor_stop_signal`, its force
    /// request, and stops the command's whole tree itself. Killing it would
    /// leave the descendants that left the command's group, and on gVisor
    /// killing a subreaper that still has children ends the whole sandbox.
    supervisor = 3,
};

/// The signal a foreground supervisor takes as its force request.
pub const supervisor_stop_signal = std.posix.SIG.USR1;

/// Who started a child, for `killOwned`; 0 belongs to none.
pub const Owner = u32;

/// What a start asks of the door besides `std.process.spawn`'s options.
pub const How = struct {
    /// The child is a foreground supervisor (`Stop.supervisor`).
    supervisor: bool = false,
    owner: Owner = 0,
};

/// A listed child: its entry and the value the entry holds, which `release`
/// frees only while it still holds it.
pub const Slot = struct {
    index: usize,
    value: Word,
};

/// One list entry. wasm32 has no 64-bit atomics and starts no process, so
/// there the word is never packed.
pub const Word = if (@bitSizeOf(usize) >= 64) u64 else usize;

pub const Spawned = struct {
    child: std.process.Child,
    slot: Slot,
};

pub const SpawnError = std.process.SpawnError || error{
    /// Every entry of the list is taken, so the child does not start: fx
    /// starts no child it could not stop.
    TooManyChildren,
};

/// Starts a child, as `std.process.spawn` does with `options`, and lists it
/// until the caller reaps it and calls `release`. From a close's save on,
/// the calling thread holds here until the closer ends fx. A child listed
/// once a stop began is stopped at once; its caller reaps it as any other.
pub fn spawn(io: std.Io, options: std.process.SpawnOptions, how: How) SpawnError!Spawned {
    return if (comptime can_start) spawnListed(io, options, how) else error.OperationUnsupported;
}

/// wasm starts no process, and its word is too short to pack one.
const can_start = builtin.target.os.tag != .wasi and @bitSizeOf(Word) >= 64;

fn spawnListed(io: std.Io, options: std.process.SpawnOptions, how: How) SpawnError!Spawned {
    close_latch.holdWhileClosing("process_start");
    const leads_group = if (options.pgid) |group| group == 0 else false;
    const stop: Stop = if (how.supervisor) .supervisor else if (leads_group) .group else .process;
    // A supervisor makes its own session; a group of its own would be the
    // command's, not the supervisor's to lead.
    std.debug.assert(!how.supervisor or options.pgid == null);
    const index = reserve() orelse {
        debug_trace.logf("process_group", "refused kind=child reason=every list entry is taken", .{});
        return error.TooManyChildren;
    };
    const child = std.process.spawn(io, options) catch |err| {
        entries[index].store(0, .seq_cst);
        return err;
    };
    const value = pack(child.id.?, stop, how.owner);
    entries[index].store(value, .seq_cst);
    // A close, an ending signal, or `stopAll` that came between the hold and
    // the list may have passed this child.
    if (close_latch.isClosing() or stopBegun()) stopEntry(value);
    return .{ .child = child, .slot = .{ .index = index, .value = value } };
}

/// Ends a child's listing once its caller reaped it, or is about to, so no
/// stop reaches the id after it is free. A second call does nothing.
pub fn release(slot: Slot) void {
    _ = entries[slot.index].cmpxchgStrong(slot.value, 0, .seq_cst, .seq_cst);
}

/// Why a child that `spawnOutliving` starts must outlive fx.
pub const Outlives = enum {
    /// The shared MCP owner serves every fx on the profile; it stops the
    /// servers only a session held when that session's connection ends.
    mcp_owner,
    /// The MCP stop helper stops the servers that are left once fx is gone.
    mcp_stop_helper,
};

/// Starts a child that must outlive fx, as `std.process.spawn` does. It
/// holds from a close's save as `spawn` does, and is not listed, so no stop
/// reaches it.
pub fn spawnOutliving(io: std.Io, options: std.process.SpawnOptions, why: Outlives) std.process.SpawnError!std.process.Child {
    close_latch.holdWhileClosing("process_start");
    debug_trace.logf("process_group", "start kind=outliving reason={s}", .{@tagName(why)});
    return std.process.spawn(io, options);
}

/// Runs a child as `std.process.run` does with `options`, through `spawn`:
/// same process group, same pipes, same limits. The caller owns the
/// result's `stdout` and `stderr`.
pub fn runChild(gpa: std.mem.Allocator, io: std.Io, options: std.process.RunOptions) (std.process.RunError || error{TooManyChildren})!std.process.RunResult {
    const spawned = try spawn(io, .{
        .exe = options.exe,
        .argv = options.argv,
        .cwd = options.cwd,
        .environ_map = options.environ_map,
        .expand_arg0 = options.expand_arg0,
        .progress_node = options.progress_node,
        .create_no_window = options.create_no_window,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    }, .{});
    var child = spawned.child;
    // Released before the kill below reaps a child left running; a child
    // the wait reaped was released already.
    defer {
        release(spawned.slot);
        child.kill(io);
    }

    var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(gpa, io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();
    const stdout_reader = multi_reader.reader(0);
    const stderr_reader = multi_reader.reader(1);
    while (multi_reader.fill(options.reserve_amount, options.timeout)) |_| {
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
    release(spawned.slot);
    const stdout_slice = try multi_reader.toOwnedSlice(0);
    errdefer gpa.free(stdout_slice);
    const stderr_slice = try multi_reader.toOwnedSlice(1);
    errdefer gpa.free(stderr_slice);
    return .{ .stdout = stdout_slice, .stderr = stderr_slice, .term = term };
}

/// Stops every listed child by its stop. For a handler that ends fx in
/// signal context, where `stopAll` cannot wait. Async-signal-safe: atomic
/// loads and kill(2).
pub fn killLive() void {
    for (&entries) |*entry| stopEntry(entry.load(.seq_cst));
}

/// Stops the listed children that `owner` started, and no other. Signal-safe
/// as `killLive`.
pub fn killOwned(owner: Owner) void {
    for (&entries) |*entry| {
        const value = entry.load(.seq_cst);
        if (value != 0 and value != reserved and ownerOf(value) == owner) stopEntry(value);
    }
}

/// Whether an entry is free: a hint for a caller that refuses before it
/// prepares a start; `spawn` decides.
pub fn hasRoom() bool {
    for (&entries) |*entry| {
        if (entry.load(.seq_cst) == 0) return true;
    }
    return false;
}

/// For a close, after its save: no run starts, and every listed child stops
/// by its stop. Returns at once; `waitReleased` waits for them.
pub fn beginStopForClose() void {
    stopping.store(true, .seq_cst);
    killLive();
}

/// Waits up to `wait_ms` for every listed child to be released, which its
/// caller does once it reaped it. Returns how many were still listed at the
/// bound; the closer ends fx anyway.
pub fn waitReleased(wait_ms: u32) usize {
    var waited_ms: u32 = 0;
    while (listedCount() != 0 and waited_ms < wait_ms) : (waited_ms += stop_poll_ms) {
        // Each child's caller releases it on its own thread and signals no
        // one, so the close looks at the list again within its bound. A
        // child listed since the stop began was stopped as it was listed.
        const pause: std.c.timespec = .{ .sec = 0, .nsec = stop_poll_ms * std.time.ns_per_ms };
        _ = std.c.nanosleep(&pause, null);
    }
    const left = listedCount();
    debug_trace.logf("process_group", "event=close_children_stopped left={d} waited_ms={d}", .{ left, waited_ms });
    return left;
}

/// How many children are listed now.
pub fn listedCount() usize {
    var count: usize = 0;
    for (&entries) |*entry| {
        const value = entry.load(.seq_cst);
        if (value != 0 and value != reserved) count += 1;
    }
    return count;
}

/// For code that ends fx because of an ending signal it handles itself, and
/// for fx's normal exit: no run starts any more, every listed child is
/// stopped, and it waits up to `stop_wait_ms` for the runs in flight to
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

/// The children fx started and has not released: each entry packs a pid, its
/// stop, and its owner in one word, so a signal handler never reads one
/// child's pid with another's stop; 0 is free, and `reserved` holds an entry
/// for a start that has not spawned yet.
var entries: [max_children]std.atomic.Value(Word) = @splat(.init(0));
const max_children = 512;
const reserved: Word = std.math.maxInt(Word);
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

/// The pid in the low 32 bits, the stop in the next 2, the owner above.
fn pack(pid: std.posix.pid_t, stop: Stop, owner: Owner) Word {
    std.debug.assert(pid > 0 and owner < (1 << 29));
    return @intCast((@as(u64, owner) << 34) | (@as(u64, @backingInt(stop)) << 32) | @as(u32, @bitCast(pid)));
}

fn pidOf(value: Word) std.posix.pid_t {
    return @bitCast(@as(u32, @truncate(value)));
}

fn stopOf(value: Word) Stop {
    return @fromBackingInt(@intCast(@as(u2, @truncate(@as(u64, value) >> 32))));
}

fn ownerOf(value: Word) Owner {
    return @intCast(@as(u64, value) >> 34);
}

fn reserve() ?usize {
    for (&entries, 0..) |*entry, index| {
        if (entry.cmpxchgStrong(0, reserved, .seq_cst, .seq_cst) == null) return index;
    }
    return null;
}

/// Stops one listed child by its stop. Signal-safe: kill(2) only. A child
/// already gone makes kill fail with no such process, which leaves nothing
/// to do. A group kill reaches only a child that leads its own group, so
/// never fx's own.
fn stopEntry(value: Word) void {
    // With no start, no entry is ever listed.
    if (comptime can_start) stopListed(value);
}

fn stopListed(value: Word) void {
    if (value == 0 or value == reserved) return;
    const pid = pidOf(value);
    switch (stopOf(value)) {
        .group => _ = std.c.kill(-pid, std.c.SIG.KILL),
        .process => _ = std.c.kill(pid, std.c.SIG.KILL),
        .supervisor => _ = std.c.kill(pid, supervisor_stop_signal),
    }
}

fn isListed(pid: std.posix.pid_t) bool {
    for (&entries) |*entry| {
        const value = entry.load(.seq_cst);
        if (value != 0 and value != reserved and pidOf(value) == pid) return true;
    }
    return false;
}

/// How many children can be listed at once.
pub const capacity = max_children;

/// Test-only: lists a pid no process has in every free entry, so a start
/// finds the list full, and returns how many it took; the test gives each
/// back with `release`. No stop reaches a process through them.
pub fn fillForTest(out: []Slot) usize {
    if (comptime !builtin.is_test) @compileError("fillForTest is test-only");
    const fake_pid: std.posix.pid_t = 0x7ffffff0;
    var count: usize = 0;
    while (count < out.len) : (count += 1) {
        const index = reserve() orelse break;
        const value = pack(fake_pid, .process, 0);
        entries[index].store(value, .seq_cst);
        out[count] = .{ .index = index, .value = value };
    }
    return count;
}

/// Test-only: the stop a listed `pid` was listed with, or null.
pub fn stopOfListedForTest(pid: std.posix.pid_t) ?Stop {
    if (comptime !builtin.is_test) @compileError("stopOfListedForTest is test-only");
    for (&entries) |*entry| {
        const value = entry.load(.seq_cst);
        if (value != 0 and value != reserved and pidOf(value) == pid) return stopOf(value);
    }
    return null;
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

extern "c" fn getpgid(pid: std.posix.pid_t) std.posix.pid_t;

fn sleeperOptions(pgid: ?std.posix.pid_t) std.process.SpawnOptions {
    return .{
        .argv = &.{ "/bin/sh", "-c", "exec sleep 30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = pgid,
    };
}

fn expectKilled(io: std.Io, child: *std.process.Child) !void {
    switch (try child.wait(io)) {
        .signal => |signal| try std.testing.expectEqual(std.posix.SIG.KILL, signal),
        else => return error.ChildNotSignaled,
    }
}

test "a child in fx's own process group is stopped by its pid, never by group" {
    const io = std.testing.io;
    // Spawned with no group of its own, as std.process.run spawns: it runs in
    // the test's own process group.
    var own = try spawn(io, sleeperOptions(null), .{});
    defer release(own.slot);
    var leader = try spawn(io, sleeperOptions(0), .{});
    defer release(leader.slot);
    try std.testing.expectEqual(@as(?Stop, .process), stopOfListedForTest(own.child.id.?));
    try std.testing.expectEqual(@as(?Stop, .group), stopOfListedForTest(leader.child.id.?));
    try std.testing.expectEqual(getpgid(0), getpgid(own.child.id.?));

    // A stop of every listed child kills each alone or with its own group;
    // the test, in the same group as `own`, runs on.
    killLive();
    try expectKilled(io, &own.child);
    try expectKilled(io, &leader.child);
}

test "a supervisor is listed for its force request" {
    const io = std.testing.io;
    var supervisor = try spawn(io, sleeperOptions(null), .{ .supervisor = true });
    defer release(supervisor.slot);
    try std.testing.expectEqual(@as(?Stop, .supervisor), stopOfListedForTest(supervisor.child.id.?));
    supervisor.child.kill(io);
}

test "a child listed once a stop began is stopped at once, and release unlists it" {
    const io = std.testing.io;
    defer resetStopForTest();
    beginStopForClose();
    var late = try spawn(io, sleeperOptions(0), .{});
    try expectKilled(io, &late.child);
    release(late.slot);
    release(late.slot);
    try std.testing.expectEqual(@as(usize, 0), waitReleased(0));
}

test "no child starts once a close saved" {
    const io = std.testing.io;
    close_latch.resetForTest();
    defer close_latch.resetForTest();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const alloc = std.testing.allocator;
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const marker = try std.Io.Dir.path.join(alloc, &.{ dir, "ran" });
    defer alloc.free(marker);
    const script = try alloc.print("touch '{s}'", .{marker});
    defer alloc.free(script);

    close_latch.close();
    const Start = struct {
        fn run(start_io: std.Io, argv: []const []const u8, done: *std.atomic.Value(bool)) void {
            var started = spawn(start_io, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }, .{}) catch return;
            // The test reads only that the child ran; how it ended is not asked.
            _ = started.child.wait(start_io) catch {};
            release(started.slot);
            done.store(true, .seq_cst);
        }
    };
    var done: std.atomic.Value(bool) = .init(false);
    const argv = [_][]const u8{ "/bin/sh", "-c", script };
    const thread = try std.Thread.spawn(.{}, Start.run, .{ io, &argv, &done });
    // A failed yield only makes this wait look again sooner.
    while (close_latch.heldForTest() == 0) std.Thread.yield() catch {};
    const ran_while_closing = blk: {
        std.Io.Dir.accessAbsolute(io, marker, .{}) catch break :blk false;
        break :blk true;
    };
    const returned_while_closing = done.load(.seq_cst);
    close_latch.resetForTest();
    thread.join();
    try std.testing.expect(!ran_while_closing);
    try std.testing.expect(!returned_while_closing);
}

test "a full list refuses a start before it spawns" {
    var filled: [capacity]Slot = undefined;
    const count = fillForTest(&filled);
    defer for (filled[0..count]) |slot| release(slot);
    try std.testing.expect(!hasRoom());
    try std.testing.expectError(error.TooManyChildren, spawn(std.testing.io, sleeperOptions(0), .{}));
}
