//! The one door every child fx starts goes through (`spawn`, `runChild`,
//! `run`), and the one list of the children fx has not reaped yet and of
//! its connections to the shared MCP owner.
//!
//! Each entry is listed with its owner and with how it stops, until its
//! caller calls `release`: once the child exited and before it is reaped
//! (`reapIfExited`, `waitAndReap`), or after it killed a child it stops and
//! before it reaps it (`killAndReap`), or once it closed the connection. A
//! child is never reaped while listed, so no stop reaches its pid once the
//! pid is free:
//! - `group`: a child that leads a process group of its own is killed with
//!   its group; `process`: one in another's group, fx's own included, is
//!   killed alone, never by group;
//! - `supervisor`: a command's foreground supervisor gets its force request
//!   and stops the command's whole tree itself;
//! - `terminal`: a terminal's launcher is never signalled. Its terminal stops
//!   by its own stop (hang-up, grace, kill, record marked lost), which the
//!   terminal client registers (`setTerminalStop`), and only then is the
//!   launcher reaped. When fx dies, the launcher's watchdog kills the shell's
//!   group as fx's end closes its pipe;
//! - `connection`: a connection to the shared MCP owner is shut down, so the
//!   owner stops the servers only this fx held.
//!
//! The owner is the hooks runtime that started a hook, or 0 for a child that
//! belongs to fx itself. A cancel stops only what the turns own
//! (`killTurnChildren`), and leaves fx's own children to fx's exit. A close,
//! the end of the client's input, and the window's hang-up while no turn
//! runs stop every entry, each by how it stops, in the same one pass
//! (`stopEvery`). A handler that ends fx in signal context stops every child
//! it can by signal (`killLive`) (`tests/tla/recovery/HeadlessClose.tla`
//! CloseStop, StopsByKind, CancelScope).
//!
//! A start takes its slot in one step with the check that fx's end began
//! (`stopEvery`, `stopAll`): once it began, no start spawns. From a close's
//! save on, a start holds on the close's latch until the closer ends fx. A
//! stop first waits for the starts that took a slot to list their child
//! (`HeadlessClose.tla` NoStepAfterClose, ChildrenStopped). A child listed
//! after the save is stopped at once. A child that must outlive fx, the
//! shared MCP owner and the MCP stop helper, starts through
//! `spawnOutliving`: it holds and is refused the same way, and is not
//! listed. An owner's pid is kept only so that `reapOutliving` waits for it
//! if it exits while fx lives; the stop helper's is not kept, because its
//! owner may still signal that pid. scripts/check-process-door-boundary.sh refuses a
//! start anywhere else.
//!
//! No child gets the `fx mcp call` access that an outer fx's command gave
//! this fx, whether it has an environment of its own or gets fx's
//! (`withoutInheritedBridgeNames`).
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
//! signals itself stops first (`stopEvery`, `stopAll`, or `killLive` in
//! signal context) before it ends fx or puts the signal's default back, and
//! so does fx's normal exit. A signal fx was started to ignore
//! stays ignored. `tests/tla/process_group/ProcessGroup.tla` models this.
//!
//! Every child the door starts gets the close signals at their default,
//! whatever fx itself does with them (`setChildDefaults`).

const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("debug_trace.zig");
const input_loop_guard = @import("input_loop_guard.zig");
const io_mod = @import("io.zig");
const close_latch = @import("close_latch.zig");
const child_wait = @import("child_wait.zig");
const signal_disposition = @import("signal_disposition.zig");
const child_env = @import("../child_env/child_env.zig");
const process_tree = @import("../execution/process_tree.zig");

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
    input_loop_guard.noteBlockingWork(.process_run);
    const deadline = options.timeout.toDeadline(io);
    try enter(io);
    defer leave(io);
    if (builtin.is_test) if (test_after_enter) |hook| hook();

    // The door holds from a close's save, lists the group, and kills it at
    // once when an ending signal, `stopAll`, or a close came between the
    // spawn and the list (`ProcessGroup.tla` `PromptStop`).
    const spawned = spawnUnreported(io, .{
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
    // A child the run did not collect is killed with its group while it is
    // listed, then collected; one the kernel collected only loses its listing.
    defer {
        killAndReap(&child, slot, "run");
        closePipes(io, &child);
    }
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

    // What the child left in its group is killed once the child exited and
    // before it is collected: until then its pid, which is the group's id,
    // names no other process, and the group id stays taken while any member
    // lives. The child is still listed, so a close's pass that comes first
    // finds it.
    try process_tree.waitWhileRunning(io, pid);
    if (builtin.is_test) if (test_before_group_kill) |hook| hook(pid);
    if (!process_tree.exitedChildIsUncollected(pid)) {
        // The kernel collected the child itself, under an inherited ignored
        // SIGCHLD, and its exit status with it, so the run has no result.
        debug_trace.logf("process_group", "run failed pid={d} reason=kernel_collects_children", .{pid});
        return error.Unexpected;
    }
    killGroup(pid);
    // Not std's wait: a cancel there drops the child's id without collecting it.
    const term = (reapIfExited(&child, slot) catch return error.Unexpected) orelse return error.Unexpected;
    const stdout_slice = try multi_reader.toOwnedSlice(0);
    errdefer gpa.free(stdout_slice);
    const stderr_slice = try multi_reader.toOwnedSlice(1);
    errdefer gpa.free(stderr_slice);
    return .{ .stdout = stdout_slice, .stderr = stderr_slice, .term = term };
}

/// How a listed entry stops, fixed when it is listed.
pub const Stop = enum(u3) {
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
    /// A terminal's launcher. It leads the terminal's session, and the shell
    /// runs in a group of its own, so killing the launcher would lose the
    /// terminal and leave its command running: its terminal stops by its own
    /// stop (`setTerminalStop`), and no signal from fx reaches it.
    terminal = 4,
    /// A connection to the shared MCP owner, by its descriptor: it is shut
    /// down. In signal context nothing is done, since fx's end closes it.
    connection = 5,
};

/// The signal a foreground supervisor takes as its force request.
pub const supervisor_stop_signal = std.posix.SIG.USR1;

/// Who started a child, for `killOwned`: a hooks runtime, or 0 for fx itself.
pub const Owner = u32;

/// Owners fit the list's entries, which keep 28 bits for them.
pub const owner_limit: Owner = 1 << 28;

/// What a start asks of the door besides `std.process.spawn`'s options.
pub const How = struct {
    /// The child is a foreground supervisor (`Stop.supervisor`).
    supervisor: bool = false,
    /// The child is a terminal's launcher (`Stop.terminal`).
    terminal: bool = false,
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
/// the calling thread holds here until the closer ends fx, and once fx's end
/// began it fails with `error.Canceled` and spawns nothing. A child listed
/// after the save, or once a signal's stop began, is stopped at once; its
/// caller reaps it as any other.
pub fn spawn(io: std.Io, options: std.process.SpawnOptions, how: How) SpawnError!Spawned {
    input_loop_guard.noteBlockingWork(.process_spawn);
    return spawnUnreported(io, options, how);
}

/// `spawn` for `run` and `runChild`, which report their own wait once.
fn spawnUnreported(io: std.Io, options: std.process.SpawnOptions, how: How) SpawnError!Spawned {
    return if (comptime can_start) spawnListed(io, options, how) else error.OperationUnsupported;
}

/// wasm starts no process, and its word is too short to pack one.
const can_start = builtin.target.os.tag != .wasi and @bitSizeOf(Word) >= 64;

fn spawnListed(io: std.Io, given: std.process.SpawnOptions, how: How) SpawnError!Spawned {
    var environment_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer environment_arena.deinit();
    const options = try withoutInheritedBridgeNames(environment_arena.allocator(), given);
    const leads_group = if (options.pgid) |group| group == 0 else false;
    const stop: Stop = if (how.supervisor) .supervisor else if (how.terminal) .terminal else if (leads_group) .group else .process;
    // A supervisor and a launcher make their own session; a group of their
    // own would not be theirs to lead.
    std.debug.assert(!(how.supervisor or how.terminal) or options.pgid == null);
    std.debug.assert(!(how.supervisor and how.terminal));
    try takeStart();
    defer endStart();
    const index = reserve() orelse {
        debug_trace.logf("process_group", "refused kind=child reason=every list entry is taken", .{});
        return error.TooManyChildren;
    };
    if (builtin.is_test) if (test_after_slot) |hook| hook();
    setChildDefaults(io);
    const child = std.process.spawn(io, options) catch |err| {
        entries[index].store(0, .seq_cst);
        return err;
    };
    const value = pack(child.id.?, stop, how.owner);
    entries[index].store(value, .seq_cst);
    // A close's save, or an ending signal, that came after the slot was taken
    // may have passed this child: the close's pass waits for it, a signal's
    // stop does not.
    if (close_latch.isClosing() or stopBegun()) stopEntry(value);
    return .{ .child = child, .slot = .{ .index = index, .value = value } };
}

/// Takes a start's place in the door's word, in one step with the check
/// that fx's end began (`stopAll`), so a start after it spawns nothing. From
/// a close's save on it holds instead, until the closer ends fx: a start
/// that took its place before the save sees the latch after it and leaves,
/// or the closer's pass sees the start and waits for it to list its child
/// (`HeadlessClose.tla` reserve_then_check, wait_skips_reserved).
fn takeStart() error{Canceled}!void {
    while (true) {
        close_latch.holdWhileClosing("process_start");
        var word = door.load(.seq_cst);
        while (true) {
            if (word & door_stopping != 0) return error.Canceled;
            word = door.cmpxchgWeak(word, word + 1, .seq_cst, .seq_cst) orelse break;
        }
        if (!close_latch.isClosing()) return;
        // The save came between the hold and the place: hold now. Outside
        // tests the hold lasts until fx ends.
        endStart();
    }
}

fn endStart() void {
    _ = door.fetchSub(1, .seq_cst);
}

/// The starts that took their place and have not listed their child yet.
fn startsInFlight() u32 {
    return door.load(.seq_cst) & ~door_stopping;
}

/// Ends a child's listing once its caller reaped it, or is about to, so no
/// stop reaches the id after it is free. A second call does nothing.
pub fn release(slot: Slot) void {
    _ = entries[slot.index].cmpxchgStrong(slot.value, 0, .seq_cst, .seq_cst);
}

/// Kills a listed child that may still run and reaps it, so no owned process
/// outlives its caller. The order holds for a close's pass: the child gets
/// SIGKILL while it is listed, so a pass that came first still finds it,
/// then its listing ends, then it is reaped, and until then its pid names
/// only it (`tests/tla/recovery/HeadlessClose.tla` `CloseStop`). SIGKILL
/// cannot be ignored, so the wait for its exit returns. A child that leads a
/// group of its own takes its group with it. No signal goes to a pid that no
/// longer names the child: a child its caller reaped already (`child.id`
/// null), or one the kernel collected itself under an inherited ignored
/// SIGCHLD, only loses its listing and its id. The child's pipes stay its
/// caller's to close.
pub fn killAndReap(child: *std.process.Child, slot: Slot, label: []const u8) void {
    if (comptime !can_start) return release(slot);
    const pid = child.id orelse return release(slot);
    child.id = null;
    if (!namesChild(pid)) {
        release(slot);
        debug_trace.logf("process", "{s} child given up pid={d} reason=kernel_collected", .{ label, pid });
        return;
    }
    if (builtin.is_test) if (test_before_kill) |hook| hook(pid);
    const killed = switch (stopOf(slot.value)) {
        .process => killChild(pid, label),
        .group => group: {
            killGroup(pid);
            // A leader that moved to another group is not in its own. Its pid
            // is signalled only while the kernel keeps it for fx: once the
            // group kill ended it, a kernel that collects children may have
            // freed the pid.
            break :group if (process_tree.childHeldUntilCollected(pid)) killChild(pid, label) else true;
        },
        // Each of these stops its own way (`Stop`), never by SIGKILL to it.
        .supervisor, .terminal, .connection => unreachable,
    };
    release(slot);
    // A failed kill could leave the wait blocked forever.
    if (!killed) return;
    awaitExit(pid);
    // A child the kernel collected meanwhile leaves nothing to reap.
    if (!process_tree.exitedChildIsUncollected(pid)) return;
    if (builtin.is_test) if (test_before_reap) |hook| hook(pid);
    var status: c_int = undefined;
    var system: child_wait.SystemWaitpid = .{};
    _ = child_wait.pollExit(pid, &status, &system);
}

/// Waits, without a cancel, until `pid`, a child of fx, no longer runs, and
/// collects nothing. While the kernel collects fx's children, macOS answers
/// a blocking wait for one child only once every child of fx has ended, so
/// the child is looked at in steps then; otherwise one blocking wait wakes
/// the moment it exits.
fn awaitExit(pid: std.posix.pid_t) void {
    if (process_tree.kernelCollectsExitedChildren()) {
        while (process_tree.childIsRunning(pid)) pause();
        return;
    }
    // A wait that cannot run finds a child that is gone, which the caller gives up.
    _ = process_tree.waitUntilExitedUncollected(pid) catch {};
}

/// Sends SIGKILL to `pid` alone. False when the kill failed for a reason
/// other than a child that is gone already.
fn killChild(pid: std.posix.pid_t, label: []const u8) bool {
    if (builtin.is_test) if (test_child_kill) |hook| hook(pid);
    std.posix.kill(pid, std.posix.SIG.KILL) catch |err| switch (err) {
        // ESRCH: no such process, so nothing is left to kill and the reap returns at once.
        error.ProcessNotFound => {},
        else => {
            debug_trace.logf("process", "{s} child kill failed pid={d} err={s}", .{ label, pid, @errorName(err) });
            return false;
        },
    };
    return true;
}

/// Whether `pid` still names fx's child: it runs, or it exited and the
/// kernel keeps it until fx collects it.
fn namesChild(pid: std.posix.pid_t) bool {
    return process_tree.childIsRunning(pid) or process_tree.childHeldUntilCollected(pid);
}

/// Stops a listed child that may still run, the way that lets it clean up
/// first, then as `killAndReap` does: SIGTERM and then SIGCONT go to its
/// group, or to it alone, while its pid still names it, so a program that
/// cleans up on SIGTERM, such as git with its lock files, can; SIGCONT wakes
/// a member that reading the terminal stopped. Then a wait, without a cancel,
/// until it exits, while it is still listed, so a close's pass that comes
/// meanwhile kills it; then `killAndReap` kills what it left in its group
/// and collects it.
pub fn terminateAndReap(child: *std.process.Child, slot: Slot, label: []const u8) void {
    if (comptime !can_start) return release(slot);
    const pid = child.id orelse return release(slot);
    if (namesChild(pid)) {
        const target = if (stopOf(slot.value) == .group) -pid else pid;
        for ([_]std.posix.SIG{ .TERM, .CONT }) |signal| {
            // ESRCH: the child and its group are gone, which the wait below finds.
            std.posix.kill(target, signal) catch |err| debug_trace.logf("process", "{s} child signal failed sig={t} err={s}", .{ label, signal, @errorName(err) });
        }
        awaitExit(pid);
    }
    killAndReap(child, slot, label);
}

/// Collects a listed child that exited, and ends its listing first, so no
/// stop reaches its pid once the pid is free
/// (`tests/tla/recovery/HeadlessClose.tla` `CloseStop`). It is null, and
/// collects nothing, while the child runs. A child that is gone, as one the
/// kernel collected itself under an inherited ignored SIGCHLD, or one with no
/// id, loses its listing and its id, and fails with `error.WaitFailed`.
pub fn reapIfExited(child: *std.process.Child, slot: Slot) error{WaitFailed}!?std.process.Child.Term {
    if (comptime !can_start) {
        release(slot);
        return error.WaitFailed;
    }
    const pid = child.id orelse {
        release(slot);
        return error.WaitFailed;
    };
    if (process_tree.childIsRunning(pid)) return null;
    release(slot);
    if (!process_tree.exitedChildIsUncollected(pid)) {
        child.id = null;
        return error.WaitFailed;
    }
    if (builtin.is_test) if (test_before_reap) |hook| hook(pid);
    const reaped = child_wait.reapExited(child) catch {
        child.id = null;
        return error.WaitFailed;
    };
    return reaped orelse error.WaitFailed;
}

/// Waits until a listed child exits, then collects it as `reapIfExited`
/// does, and closes its pipes, as `std.process.Child.wait` does. A cancel
/// ends the wait with `error.Canceled` and leaves the child running, listed,
/// and with its id and pipes, for its caller's `killAndReap`: std's wait
/// drops the id of a child it did not collect when it is canceled, which
/// would leave the child running.
pub fn waitAndReap(io: std.Io, child: *std.process.Child, slot: Slot) (error{WaitFailed} || std.Io.Cancelable)!std.process.Child.Term {
    if (comptime !can_start) return reapAndClose(io, child, slot);
    const pid = child.id orelse return reapAndClose(io, child, slot);
    if (builtin.is_test) if (test_before_exit_wait) |hook| hook(pid);
    try process_tree.waitWhileRunning(io, pid);
    return reapAndClose(io, child, slot);
}

/// `waitAndReap` with no cancel, in one blocking wait that wakes the moment
/// the child exits (`awaitExit`): for a thread of its own that may wait as
/// long as the child runs. A stop of the child, or a close's pass that finds
/// it listed, ends the wait.
pub fn waitAndReapBlocking(io: std.Io, child: *std.process.Child, slot: Slot) error{WaitFailed}!std.process.Child.Term {
    if (comptime !can_start) return reapAndClose(io, child, slot);
    const pid = child.id orelse return reapAndClose(io, child, slot);
    awaitExit(pid);
    return reapAndClose(io, child, slot);
}

fn reapAndClose(io: std.Io, child: *std.process.Child, slot: Slot) error{WaitFailed}!std.process.Child.Term {
    defer closePipes(io, child);
    return (try reapIfExited(child, slot)) orelse error.WaitFailed;
}

/// How often `waitWithDeadline` looks at the child.
const wait_poll_ms = 10;

/// Waits until a listed child exits or `deadline` passes, and collects it as
/// `reapIfExited` does. On timeout it returns `error.Timeout` and leaves the
/// child running and listed: the caller stops it with `killAndReap`.
pub fn waitWithDeadline(
    child: *std.process.Child,
    slot: Slot,
    deadline: std.Io.Clock.Timestamp,
) (error{ WaitFailed, Timeout } || std.Io.Cancelable)!std.process.Child.Term {
    const io = io_mod.getIo();
    while (true) {
        if (try reapIfExited(child, slot)) |term| return term;
        const now = std.Io.Clock.Timestamp.now(io, .awake);
        if (!std.Io.Clock.Timestamp.compare(now, .lt, deadline)) return error.Timeout;
        // std has no timed wait for a child, and every caller caps the wait at a few seconds.
        try std.Io.sleep(io, .fromMilliseconds(wait_poll_ms), .awake);
    }
}

var child_defaults_set = std.atomic.Value(bool).init(false);
var child_defaults_mutex: std.Io.Mutex = .init;

/// Makes every child forked from here on start with
/// `signal_disposition.child_default_signals` at their default: an exec keeps
/// a signal that fx ignores, and the ignore is fx's alone. std's spawn forks
/// through libc, which runs the handler in the child before its exec; on
/// macOS fx spawns with posix_spawn, whose attributes set the same signals
/// (`darwin_process_spawn.zig`).
fn setChildDefaults(io: std.Io) void {
    if (comptime !builtin.link_libc) return;
    if (child_defaults_set.load(.acquire)) return;
    child_defaults_mutex.lockUncancelable(io);
    defer child_defaults_mutex.unlock(io);
    if (child_defaults_set.load(.monotonic)) return;
    // Only ENOMEM fails it; the next start tries again.
    if (std.c.pthread_atfork(null, null, signal_disposition.defaultChildSignals) != 0) {
        debug_trace.logf("process_group", "child signal defaults unavailable; this child keeps the signals fx ignores", .{});
        return;
    }
    child_defaults_set.store(true, .release);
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
/// reaches it. An owner's pid is kept for `reapOutliving`, which waits for it
/// if it exits while fx lives; the caller never waits for it. The stop
/// helper's is not: its owner, `src/mcp/io/process.zig` `tell`, sends SIGKILL
/// to its pid, and a reaped pid can belong to another process by then, while
/// an unreaped zombie keeps its pid.
pub fn spawnOutliving(io: std.Io, given: std.process.SpawnOptions, why: Outlives) std.process.SpawnError!std.process.Child {
    input_loop_guard.noteBlockingWork(.process_spawn_outliving);
    var environment_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer environment_arena.deinit();
    const options = try withoutInheritedBridgeNames(environment_arena.allocator(), given);
    try takeStart();
    defer endStart();
    debug_trace.logf("process_group", "start kind=outliving reason={s}", .{@tagName(why)});
    setChildDefaults(io);
    const child = try std.process.spawn(io, options);
    if (why == .mcp_owner) if (child.id) |pid| keepOutliving(&outliving, pid, why);
    return child;
}

/// `options`, with none of the `fx mcp call` access that an outer fx's
/// command gave this fx, when fx's environment holds the bridge's names, as
/// when such a command started this fx. A child with no environment of its
/// own gets a copy of fx's without them. A child with one of its own, such
/// as a copy of fx's that a caller changed, loses each name whose value is
/// fx's own, in a copy, so the caller's map stays as it is. No child of fx
/// needs an outer fx's access; a command that the bridge registered keeps
/// the socket and token of this fx's own bridge, which are never the outer
/// ones. Both copies are made in `arena`. When fx's environment holds the
/// names and cannot be read, the child does not start (`RULES.md` R4.2).
/// When it holds neither name, `options` is unchanged, so a start pays
/// nothing.
fn withoutInheritedBridgeNames(arena: std.mem.Allocator, options: std.process.SpawnOptions) error{ OutOfMemory, AccessDenied }!std.process.SpawnOptions {
    return withoutBridgeNamesOf(arena, options, io_mod.cloneEnvironMap);
}

/// `withoutInheritedBridgeNames`, with fx's environment read by `readOwn`,
/// so a test can make the read fail.
fn withoutBridgeNamesOf(
    arena: std.mem.Allocator,
    options: std.process.SpawnOptions,
    comptime readOwn: fn (std.mem.Allocator) io_mod.CloneEnvironMapError!std.process.Environ.Map,
) error{ OutOfMemory, AccessDenied }!std.process.SpawnOptions {
    const own_socket = io_mod.getenv(child_env.bridge_socket_name);
    const own_token = io_mod.getenv(child_env.bridge_token_name);
    if (own_socket == null and own_token == null) return options;
    // Made in `arena` only when the child's environment changes, so a start
    // that keeps its options allocates nothing.
    var environment: std.process.Environ.Map = undefined;
    if (options.environ_map) |given| {
        const socket_inherited = holdsValue(given, child_env.bridge_socket_name, own_socket);
        const token_inherited = holdsValue(given, child_env.bridge_token_name, own_token);
        if (!socket_inherited and !token_inherited) return options;
        environment = try given.clone(arena);
        if (socket_inherited) _ = environment.swapRemove(child_env.bridge_socket_name);
        if (token_inherited) _ = environment.swapRemove(child_env.bridge_token_name);
    } else {
        environment = readOwn(arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                debug_trace.logf("process_group", "child not started: fx's environment holds the fx mcp call names and was not read err={s}", .{@errorName(err)});
                return error.AccessDenied;
            },
        };
        child_env.removeBridgeNames(&environment);
    }
    const kept = try arena.create(std.process.Environ.Map);
    kept.* = environment;
    var without = options;
    without.environ_map = kept;
    return without;
}

/// Whether `environment` gives `name` the value `own`, which fx inherited.
fn holdsValue(environment: *const std.process.Environ.Map, name: []const u8, own: ?[]const u8) bool {
    const value = environment.get(name) orelse return false;
    return std.mem.eql(u8, value, own orelse return false);
}

/// The most owners `spawnOutliving` keeps at once, with room for owners that
/// exit while fx lives.
pub const max_outliving = 16;

/// The children `spawnOutliving` started that fx has not reaped, by pid; 0 is
/// a free slot. Only the one `reapOutliving` that runs clears a slot.
var outliving: [max_outliving]std.atomic.Value(std.posix.pid_t) = @splat(.init(0));
var outliving_reaping: std.atomic.Value(bool) = .init(false);

/// Reaps each child `spawnOutliving` started that has exited, so none stays
/// a zombie while fx lives (`RULES.md` R3.9). It never blocks, so any thread
/// may call it: one that finds another call running returns at once, as that
/// call waits for every kept child.
pub fn reapOutliving() void {
    if (comptime can_start) reapOutlivingNow();
}

fn reapOutlivingNow() void {
    if (outliving_reaping.swap(true, .acquire)) return;
    defer outliving_reaping.store(false, .release);
    var system: child_wait.SystemWaitpid = .{};
    reapKept(&outliving, &system);
}

/// Puts `pid` in a free slot of `table`. With none free it keeps no record
/// and says so: that child, should it exit while fx lives, stays a zombie
/// until fx exits.
fn keepOutliving(table: []std.atomic.Value(std.posix.pid_t), pid: std.posix.pid_t, why: Outlives) void {
    for (table) |*slot| {
        if (slot.cmpxchgStrong(0, pid, .acq_rel, .monotonic) == null) return;
    }
    debug_trace.logf("process_group", "outliving child not kept reason=every slot is taken pid={d} kind={s}", .{ pid, @tagName(why) });
}

/// One non-blocking wait for each kept child (`child_wait.pollExit`): one
/// that exited, or that is no longer fx's child, leaves its slot.
/// `waiter.waitpid` makes one call; tests pass a fake.
fn reapKept(table: []std.atomic.Value(std.posix.pid_t), waiter: anytype) void {
    for (table) |*slot| {
        const pid = slot.load(.acquire);
        if (pid == 0) continue;
        var status: c_int = undefined;
        switch (child_wait.pollExit(pid, &status, waiter)) {
            .still_running => {},
            .exited, .failed => slot.store(0, .release),
        }
    }
}

/// Test-only: the pids `spawnOutliving` keeps now, in `out`.
pub fn outlivingForTest(out: *[max_outliving]std.posix.pid_t) []std.posix.pid_t {
    if (comptime !builtin.is_test) @compileError("outlivingForTest is test-only");
    var count: usize = 0;
    for (&outliving) |*slot| {
        const pid = slot.load(.acquire);
        if (pid == 0) continue;
        out[count] = pid;
        count += 1;
    }
    return out[0..count];
}

/// Runs a child as `std.process.run` does with `options`, through `spawn`:
/// same process group, same pipes, same limits. The caller owns the
/// result's `stdout` and `stderr`.
pub fn runChild(gpa: std.mem.Allocator, io: std.Io, options: std.process.RunOptions) (std.process.RunError || error{TooManyChildren})!std.process.RunResult {
    input_loop_guard.noteBlockingWork(.process_run_child);
    const spawned = try spawnUnreported(io, .{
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
    // A child left running is killed while it is listed; a child the wait
    // reaped has no id left.
    defer {
        killAndReap(&child, spawned.slot, "run child");
        closePipes(io, &child);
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

    const term = waitAndReap(io, &child, spawned.slot) catch |err| return switch (err) {
        error.WaitFailed => error.Unexpected,
        error.Canceled => error.Canceled,
    };
    const stdout_slice = try multi_reader.toOwnedSlice(0);
    errdefer gpa.free(stdout_slice);
    const stderr_slice = try multi_reader.toOwnedSlice(1);
    errdefer gpa.free(stderr_slice);
    return .{ .stdout = stdout_slice, .stderr = stderr_slice, .term = term };
}

/// Stops every listed child that a signal stops: for a handler that ends fx
/// in signal context, where `stopEvery` cannot wait. A terminal is left to
/// its launcher's watchdog, which kills the shell's group once fx's end
/// closes its pipe, and a connection closes with fx. Async-signal-safe:
/// atomic loads and kill(2).
pub fn killLive() void {
    for (&entries) |*entry| stopEntry(entry.load(.seq_cst));
}

/// Stops the listed children that `owner` started, and no other. Signal-safe
/// as `killLive`.
pub fn killOwned(owner: Owner) void {
    std.debug.assert(owner != 0);
    for (&entries) |*entry| {
        const value = entry.load(.seq_cst);
        if (value != 0 and value != reserved and ownerOf(value) == owner) stopEntry(value);
    }
}

/// For a cancel: stops the listed children the turns own, the hooks their
/// runtimes started, and none that belongs to fx itself, such as a terminal
/// or a server, which fx's exit ends by its own stop
/// (`tests/tla/recovery/HeadlessClose.tla` CancelScope). Signal-safe as
/// `killLive`.
pub fn killTurnChildren() void {
    for (&entries) |*entry| {
        const value = entry.load(.seq_cst);
        if (value != 0 and value != reserved and ownerOf(value) != 0) stopEntry(value);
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

/// Every stop of fx's children before fx gives back its terminal and its
/// signals: a close after its save, the end of the client's input (through
/// the closer), and the window's hang-up while no turn runs. In one pass it
/// closes the door, so no start spawns from here on, a SessionEnd hook of
/// the shutdown that follows included; waits for the starts that took their
/// place to list their child; stops every listed entry by how it stops: the
/// children a signal stops get it, every connection is shut down, and the
/// terminals stop by their own stop; then waits for every child to be
/// released, which its caller does once it reaped it, and for the runs in
/// flight to leave. All the waits share `wait_ms`. Returns how much of what
/// it waits for (`liveCount`) was left at the bound; fx ends anyway
/// (`HeadlessClose.tla` CloseStop, StopsByKind, ChildrenStopped,
/// `ProcessGroup.tla` HangupStop). Not for signal context.
pub fn stopEvery(wait_ms: u32) usize {
    _ = door.fetchOr(door_stopping, .seq_cst);
    var waited_ms: u32 = 0;
    while (startsInFlight() != 0 and waited_ms < wait_ms) : (waited_ms += stop_poll_ms) pause();
    killLive();
    if (comptime can_start) shutConnections();
    if (terminal_stop.load(.acquire)) |stop| stop();
    while (liveCount() != 0 and waited_ms < wait_ms) : (waited_ms += stop_poll_ms) {
        // Each child's caller releases it, and each run leaves, on its own
        // thread and signals no one, so the pass looks again within its bound.
        pause();
    }
    const left = liveCount();
    debug_trace.logf("process_group", "event=close_children_stopped left={d} waited_ms={d}", .{ left, waited_ms });
    return left;
}

/// Waits until `left` says none of the children another owner just
/// signalled still runs, such as the MCP servers after their SIGTERM at exit,
/// for at most `wait_ms`, and signals none, before `stopEvery` kills what is
/// left. Returns how many `left` last counted.
pub fn waitForSignalled(wait_ms: u32, left: *const fn () usize) usize {
    var waited_ms: u32 = 0;
    while (left() != 0 and waited_ms < wait_ms) : (waited_ms += stop_poll_ms) pause();
    return left();
}

/// The wait a close and an idle hang-up give `stopEvery`: a command's
/// supervisor ends the command's whole tree within it.
pub const stop_every_wait_ms: u32 = 2_000;

/// The terminal client's stop of every terminal fx runs, which `stopEvery`
/// calls. A terminal's launcher is listed as `Stop.terminal`.
pub fn setTerminalStop(stop: *const fn () void) void {
    terminal_stop.store(stop, .release);
}

/// What a stop waits for: the children still listed, a start's slot
/// included, the starts in flight, and the runs in flight, which leave once
/// they killed their group. Connections end with fx and are not waited for.
fn liveCount() usize {
    var count: usize = startsInFlight() + in_flight.load(.seq_cst);
    for (&entries) |*entry| {
        const value = entry.load(.seq_cst);
        if (value == 0 or (value != reserved and stopOf(value) == .connection)) continue;
        count += 1;
    }
    return count;
}

fn pause() void {
    // A plain nanosleep: fx's normal exit stops from atexit, when its
    // `std.Io` may be gone.
    const time: std.c.timespec = .{ .sec = 0, .nsec = stop_poll_ms * std.time.ns_per_ms };
    _ = std.c.nanosleep(&time, null);
}

/// Takes a connection's place before fx connects to the shared MCP owner:
/// it holds from a close's save and is refused once fx's end began, as a
/// child's start is. On success the caller lists the connection
/// (`listConnection`) or gives the place back (`abandonConnection`).
pub fn beginConnection() error{Canceled}!void {
    return takeStart();
}

pub fn abandonConnection() void {
    endStart();
}

/// Lists a connection fx opened to the shared MCP owner until the caller
/// releases it (`releaseConnection`), before it closes the descriptor. One
/// listed after a close's save, or once fx's end began, is shut down at
/// once: the close's pass may have passed it. Null when every entry is
/// taken; the caller then closes the connection.
pub fn listConnection(fd: std.posix.fd_t) ?Slot {
    defer endStart();
    const index = reserve() orelse {
        debug_trace.logf("process_group", "refused kind=connection reason=every list entry is taken", .{});
        return null;
    };
    const value = pack(fd, .connection, 0);
    entries[index].store(value, .seq_cst);
    if (close_latch.isClosing() or stopBegun()) {
        lockConnections();
        defer unlockConnections();
        _ = shutConnection(value);
    }
    return .{ .index = index, .value = value };
}

/// Ends a connection's listing, before its descriptor closes, so no pass
/// shuts down a descriptor that another file took since.
pub fn releaseConnection(slot: Slot) void {
    lockConnections();
    defer unlockConnections();
    release(slot);
}

fn shutConnections() void {
    lockConnections();
    defer unlockConnections();
    var ended: usize = 0;
    for (&entries) |*entry| {
        const value = entry.load(.seq_cst);
        if (value == 0 or value == reserved or stopOf(value) != .connection) continue;
        if (shutConnection(value)) ended += 1;
    }
    debug_trace.logf("process_group", "event=close_connections_ended count={d}", .{ended});
}

fn shutConnection(value: Word) bool {
    return std.c.shutdown(pidOf(value), std.c.SHUT.RDWR) == 0;
}

/// Held while a pass shuts connections down or a caller releases one, so a
/// descriptor is never shut after its owner closed it. Never in signal
/// context, and never with `std.Io`, which atexit may have taken down.
fn lockConnections() void {
    // A failed yield only makes this look again sooner.
    while (connection_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.Thread.yield() catch {};
}

fn unlockConnections() void {
    connection_lock.store(false, .release);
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
    _ = door.fetchOr(door_stopping, .seq_cst);
    killLive();
    var waited_ms: u32 = 0;
    while ((in_flight.load(.seq_cst) != 0 or startsInFlight() != 0) and waited_ms < stop_wait_ms) : (waited_ms += stop_poll_ms) {
        pause();
        // A run that listed its group since the last pass.
        killLive();
    }
}

/// Test-only: lets runs start again after a test that called `stopAll`, so a
/// later test sees the same state whichever tests ran before it.
pub fn resetStopForTest() void {
    if (comptime !builtin.is_test) @compileError("resetStopForTest is test-only");
    _ = door.fetchAnd(~door_stopping, .seq_cst);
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
/// The door's word: the starts that took their place and have not listed
/// their child yet, and `door_stopping` once `stopAll` began.
var door: std.atomic.Value(u32) = .init(0);
const door_stopping: u32 = 1 << 31;
var terminal_stop: std.atomic.Value(?*const fn () void) = .init(null);
var connection_lock: std.atomic.Value(bool) = .init(false);
/// The first ending signal the forwarder took, or 0.
var pending: std.atomic.Value(SigInt) = .init(0);
/// Held while a run enters or leaves, so the forwarder goes in when the
/// first run enters and out when the last one leaves.
var forward_mutex: std.Io.Mutex = .init;
/// The signals the forwarder took from their default for the runs in flight.
var taken: [ending_signals.len]bool = @splat(false);
var exit_hook_set = false;

var test_after_listing: if (builtin.is_test) ?*const fn (std.posix.pid_t) void else void =
    if (builtin.is_test) null else {};
/// Runs after a run entered and before it starts its child.
var test_after_enter: if (builtin.is_test) ?*const fn () void else void =
    if (builtin.is_test) null else {};
/// Runs after a start took its slot and before it spawns.
var test_after_slot: if (builtin.is_test) ?*const fn () void else void =
    if (builtin.is_test) null else {};
/// Runs with the child's pid right before `killAndReap` sends its SIGKILL.
pub var test_before_kill: if (builtin.is_test) ?*const fn (std.posix.pid_t) void else void =
    if (builtin.is_test) null else {};
/// Runs with the child's pid right before a run that read its child's
/// output to the end kills what is left in the child's group.
var test_before_group_kill: if (builtin.is_test) ?*const fn (std.posix.pid_t) void else void =
    if (builtin.is_test) null else {};
/// Runs with the child's pid right before the door collects a listed child
/// that exited.
pub var test_before_reap: if (builtin.is_test) ?*const fn (std.posix.pid_t) void else void =
    if (builtin.is_test) null else {};
/// Runs with the child's pid right before the door sends SIGKILL to the
/// child's group.
var test_group_kill: if (builtin.is_test) ?*const fn (std.posix.pid_t) void else void =
    if (builtin.is_test) null else {};
/// Runs with the child's pid right before `killAndReap` sends SIGKILL to the
/// child alone.
var test_child_kill: if (builtin.is_test) ?*const fn (std.posix.pid_t) void else void =
    if (builtin.is_test) null else {};
/// Runs with the child's pid right before `waitAndReap` waits for the child
/// to exit.
pub var test_before_exit_wait: if (builtin.is_test) ?*const fn (std.posix.pid_t) void else void =
    if (builtin.is_test) null else {};

const forward_handler: ?std.posix.Sigaction.handler_fn = forwardSignal;

/// Built at run time: `sigemptyset` cannot run at comptime. Async-signal-safe.
fn actionOf(handler: ?std.posix.Sigaction.handler_fn) std.posix.Sigaction {
    return .{ .handler = .{ .handler = handler }, .mask = std.posix.sigemptyset(), .flags = 0 };
}

fn stopBegun() bool {
    return door.load(.seq_cst) & door_stopping != 0 or pending.load(.seq_cst) != 0;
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

/// Kills every process in the group that `pid`, a child spawned with
/// `pgid = 0`, leads. Its pid is the group's id only while it names the
/// child (`namesChild`): once the kernel collected an exited child itself,
/// under an inherited ignored SIGCHLD, the pid may name another program's
/// group, so the group is left alone.
fn killGroup(pid: std.posix.pid_t) void {
    if (!namesChild(pid)) {
        debug_trace.logf("process_group", "group kill skipped pid={d} reason=leader_not_held", .{pid});
        return;
    }
    if (builtin.is_test) if (test_group_kill) |hook| hook(pid);
    // No such process: the group is already empty.
    std.posix.kill(-pid, .KILL) catch {};
}

/// Closes the pipes fx holds to `child` and clears them, as std's wait does.
pub fn closePipes(io: std.Io, child: *std.process.Child) void {
    if (child.stdin) |file| file.close(io);
    if (child.stdout) |file| file.close(io);
    if (child.stderr) |file| file.close(io);
    child.stdin = null;
    child.stdout = null;
    child.stderr = null;
}

/// The pid, or a connection's descriptor, in the low 32 bits, the stop in
/// the next 3, the owner above.
fn pack(id: std.posix.pid_t, stop: Stop, owner: Owner) Word {
    std.debug.assert((id > 0 or (stop == .connection and id == 0)) and owner < owner_limit);
    return @intCast((@as(u64, owner) << 35) | (@as(u64, @backingInt(stop)) << 32) | @as(u32, @bitCast(id)));
}

fn pidOf(value: Word) std.posix.pid_t {
    return @bitCast(@as(u32, @truncate(value)));
}

fn stopOf(value: Word) Stop {
    return @fromBackingInt(@as(u3, @truncate(@as(u64, value) >> 32)));
}

fn ownerOf(value: Word) Owner {
    return @intCast(@as(u64, value) >> 35);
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
        // Never a signal: the terminal's own stop and fx's end stop these.
        .terminal, .connection => {},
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

/// Puts the `fx mcp call` access of an outer fx's command, and one other
/// name, in this process's environment and in fx's view of it, as when an
/// outer fx's command started this fx. `restore` takes them away.
const OuterAccess = struct {
    const c = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    const kept_name = "PROCESS_DOOR_TEST_KEPT";
    view: std.process.Environ.Map,

    fn set() !OuterAccess {
        if (c.setenv(child_env.bridge_socket_name, "/tmp/fx-mcp-outer/s", 1) != 0) return error.SetenvFailed;
        if (c.setenv(child_env.bridge_token_name, "outer-token", 1) != 0) return error.SetenvFailed;
        if (c.setenv(kept_name, "kept", 1) != 0) return error.SetenvFailed;
        var view = try io_mod.cloneEnvironMap(std.testing.allocator);
        errdefer view.deinit();
        try view.put(child_env.bridge_socket_name, "/tmp/fx-mcp-outer/s");
        try view.put(child_env.bridge_token_name, "outer-token");
        try view.put(kept_name, "kept");
        return .{ .view = view };
    }

    fn restore(self: *OuterAccess) void {
        io_mod.resetEnvironForTest();
        self.view.deinit();
        _ = c.unsetenv(child_env.bridge_socket_name);
        _ = c.unsetenv(child_env.bridge_token_name);
        _ = c.unsetenv(kept_name);
    }
};

const show_access = "printf '%s|%s|%s' \"$FX_MCP_CALL_SOCKET\" \"$FX_MCP_CALL_TOKEN\" \"$PROCESS_DOOR_TEST_KEPT\"";

test "a child with no environment of its own gets none of the fx mcp call access fx inherited, and the rest" {
    if (comptime !can_start) return error.SkipZigTest;
    var outer = try OuterAccess.set();
    defer outer.restore();
    io_mod.setEnvironMap(&outer.view);

    const result = try run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "/bin/sh", "-c", show_access } });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    try std.testing.expectEqualStrings("||kept", result.stdout);
}

test "a child that outlives fx gets none of the fx mcp call access fx inherited" {
    if (comptime !can_start) return error.SkipZigTest;
    var outer = try OuterAccess.set();
    defer outer.restore();
    io_mod.setEnvironMap(&outer.view);

    const io = std.testing.io;
    var child = try spawnOutliving(io, .{ .argv = &.{ "/bin/sh", "-c", show_access }, .stdin = .ignore, .stdout = .pipe, .stderr = .ignore }, .mcp_stop_helper);
    var buffer: [256]u8 = undefined;
    var reader = child.stdout.?.reader(io, &buffer);
    const seen = try reader.interface.allocRemaining(std.testing.allocator, .limited(256));
    defer std.testing.allocator.free(seen);
    _ = try child.wait(io);
    try std.testing.expectEqualStrings("||kept", seen);
}

test "a child given a changed copy of fx's environment gets none of the fx mcp call access fx inherited, and the rest" {
    if (comptime !can_start) return error.SkipZigTest;
    var outer = try OuterAccess.set();
    defer outer.restore();
    io_mod.setEnvironMap(&outer.view);
    // As `fx mod add` gives git and `fx doctor` gives gh: fx's environment and a name of the caller's own.
    var given = try io_mod.cloneEnvironMap(std.testing.allocator);
    defer given.deinit();
    try given.put("PROCESS_DOOR_TEST_GIVEN", "given");

    const result = try run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "/bin/sh", "-c", show_access ++ "; printf '|%s' \"$PROCESS_DOOR_TEST_GIVEN\"" },
        .environ_map = &given,
    });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    try std.testing.expectEqualStrings("||kept|given", result.stdout);
    // The child got a copy: the caller's map still holds what it put there.
    try std.testing.expectEqualStrings("outer-token", given.get(child_env.bridge_token_name).?);
}

test "a command given this fx's own fx mcp call access keeps it, though fx inherited an outer fx's" {
    if (comptime !can_start) return error.SkipZigTest;
    var outer = try OuterAccess.set();
    defer outer.restore();
    io_mod.setEnvironMap(&outer.view);
    // As the bridge gives a command it registered: this fx's own socket and token.
    var given = try io_mod.cloneEnvironMap(std.testing.allocator);
    defer given.deinit();
    try given.put(child_env.bridge_socket_name, "/tmp/fx-mcp-own/s");
    try given.put(child_env.bridge_token_name, "own-token");

    const result = try run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "/bin/sh", "-c", show_access }, .environ_map = &given });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    try std.testing.expectEqualStrings("/tmp/fx-mcp-own/s|own-token|kept", result.stdout);
}

test "a child loses an outer fx's mcp call token that fx inherited without the socket" {
    if (comptime !can_start) return error.SkipZigTest;
    var outer = try OuterAccess.set();
    defer outer.restore();
    _ = outer.view.swapRemove(child_env.bridge_socket_name);
    if (OuterAccess.c.unsetenv(child_env.bridge_socket_name) != 0) return error.UnsetenvFailed;
    io_mod.setEnvironMap(&outer.view);
    var given = try io_mod.cloneEnvironMap(std.testing.allocator);
    defer given.deinit();

    for ([_]?*const std.process.Environ.Map{ null, &given }) |environment| {
        const result = try run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "/bin/sh", "-c", show_access }, .environ_map = environment });
        defer std.testing.allocator.free(result.stdout);
        defer std.testing.allocator.free(result.stderr);
        try std.testing.expectEqualStrings("||kept", result.stdout);
    }
}

test "a start whose own environment holds none of the fx mcp call values fx inherited allocates nothing" {
    var outer = try OuterAccess.set();
    defer outer.restore();
    io_mod.setEnvironMap(&outer.view);
    // As the bridge gives a command it registered: an environment of its own with this fx's own socket.
    var given = std.process.Environ.Map.init(std.testing.allocator);
    defer given.deinit();
    try given.put(child_env.bridge_socket_name, "/tmp/fx-mcp-own/s");
    const options: std.process.SpawnOptions = .{ .argv = &.{"/bin/true"}, .environ_map = &given };
    // Every allocation fails, so a start that keeps its options passes only when it allocates nothing.
    const kept = try withoutBridgeNamesOf(std.testing.failing_allocator, options, io_mod.cloneEnvironMap);
    try std.testing.expect(kept.environ_map.? == &given);
}

test "a child with no environment of its own does not start when fx's environment holds the fx mcp call names and cannot be read" {
    var outer = try OuterAccess.set();
    defer outer.restore();
    io_mod.setEnvironMap(&outer.view);
    const unreadable = struct {
        fn read(_: std.mem.Allocator) io_mod.CloneEnvironMapError!std.process.Environ.Map {
            return error.EnvironmentUnavailable;
        }
    }.read;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const options: std.process.SpawnOptions = .{ .argv = &.{"/bin/true"} };
    try std.testing.expectError(error.AccessDenied, withoutBridgeNamesOf(arena, options, unreadable));

    // With neither name in fx's environment, a start reads nothing and keeps its options.
    _ = outer.view.swapRemove(child_env.bridge_socket_name);
    _ = outer.view.swapRemove(child_env.bridge_token_name);
    const kept = try withoutBridgeNamesOf(arena, options, unreadable);
    try std.testing.expect(kept.environ_map == null);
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
    defer resetStopForTest();

    var abort: std.atomic.Value(bool) = .init(false);
    const started = io_mod.milliTimestamp();
    const result = result: {
        // Joins the stopper on each exit, before the stop is reset above, so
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

/// What `test_before_group_kill` saw: whether it ran, whether the kernel still
/// held the child for fx, so its pid named no other process, and whether the
/// door still listed the child.
var group_kill_seen: std.atomic.Value(bool) = .init(false);
var held_at_group_kill: std.atomic.Value(bool) = .init(false);
var listed_at_group_kill: std.atomic.Value(bool) = .init(false);

fn recordGroupKill(pid: std.posix.pid_t) void {
    held_at_group_kill.store(process_tree.childHeldUntilCollected(pid), .seq_cst);
    listed_at_group_kill.store(isListed(pid), .seq_cst);
    group_kill_seen.store(true, .seq_cst);
}

test "a run kills what its child left in the group while the child's pid is still its own and listed" {
    group_kill_seen.store(false, .seq_cst);
    test_before_group_kill = recordGroupKill;
    defer test_before_group_kill = null;
    const result = try run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "/bin/sh", "-c", "printf ok" } });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);

    try std.testing.expectEqualStrings("ok", result.stdout);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    try std.testing.expect(group_kill_seen.load(.seq_cst));
    try std.testing.expect(held_at_group_kill.load(.seq_cst));
    try std.testing.expect(listed_at_group_kill.load(.seq_cst));
}

test "a run kills what its child left running in the group once the child exits" {
    // The child and what it starts inherit the pipe's write end, so the
    // pipe ends when the last of them dies.
    var fds: [2]std.c.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);
    var write_open = true;
    defer if (write_open) {
        _ = std.c.close(fds[1]);
    };
    const result = try run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 30 >/dev/null 2>&1 &" },
    });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);

    _ = std.c.close(fds[1]);
    write_open = false;
    const poll_once = @import("poll_once.zig");
    var poll_fds = [_]std.posix.pollfd{.{ .fd = fds[0], .events = std.posix.POLL.IN, .revents = 0 }};
    const ended = while (true) switch (try poll_once.pollOnce(&poll_fds, 10_000)) {
        .ready => break true,
        .timed_out => break false,
        .interrupted => {},
    };
    try std.testing.expect(ended);
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try std.posix.read(fds[0], &byte));
}

const IgnoredChildSignal = @import("testing_child_signal.zig").IgnoredChildSignal;

/// The group kills the door sent while `test_group_kill` is `countGroupKill`.
var group_kills: std.atomic.Value(usize) = .init(0);

fn countGroupKill(_: std.posix.pid_t) void {
    _ = group_kills.fetchAdd(1, .seq_cst);
}

/// Holds a run, right after it listed its child, until the child exited.
fn awaitChildExit(pid: std.posix.pid_t) void {
    recordListing(pid);
    // The test's own time limit ends a child that never exits.
    process_tree.waitWhileRunning(std.testing.io, pid) catch {};
}

test "a run whose child the kernel collected under an ignored SIGCHLD fails, and never signals the child's group" {
    group_kills.store(0, .seq_cst);
    test_group_kill = countGroupKill;
    defer test_group_kill = null;
    test_after_listing = recordListing;
    defer test_after_listing = null;
    const ignored = IgnoredChildSignal.begin();
    defer ignored.restore();

    // The exit status went with the child, so the run has no result.
    try std.testing.expectError(error.Unexpected, run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "exit 0" },
    }));
    try std.testing.expectEqual(@as(usize, 0), group_kills.load(.seq_cst));
    try std.testing.expect(!isListed(seen_pid.load(.seq_cst)));
}

test "a run that times out after the kernel collected its child under an ignored SIGCHLD never signals the child's group" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const member_pid_path = try std.Io.Dir.path.join(alloc, &.{ dir, "member.pid" });
    defer alloc.free(member_pid_path);
    // The sleep keeps the output open in the child's group once the child
    // exits, so only the time limit ends the run.
    const script = try alloc.print("sleep 30 & echo $! > \"{s}\"", .{member_pid_path});
    defer alloc.free(script);

    group_kills.store(0, .seq_cst);
    test_group_kill = countGroupKill;
    defer test_group_kill = null;
    test_after_listing = awaitChildExit;
    defer test_after_listing = null;
    const ignored = IgnoredChildSignal.begin();
    defer ignored.restore();
    defer if (tmp.dir.readFileAlloc(std.testing.io, "member.pid", alloc, .limited(32))) |text| {
        defer alloc.free(text);
        const member = std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, text, " \n"), 10) catch 0;
        // Cleanup: the run leaves the member, which the test started.
        if (member > 0) std.posix.kill(member, std.posix.SIG.KILL) catch {};
    } else |_| {};

    try std.testing.expectError(error.Timeout, run(alloc, std.testing.io, .{
        .argv = &.{ "/bin/sh", "-c", script },
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(300), .clock = .awake } },
    }));
    try std.testing.expectEqual(@as(usize, 0), group_kills.load(.seq_cst));
    try std.testing.expect(!isListed(seen_pid.load(.seq_cst)));
}

/// The ignore of SIGCHLD a hook began in the middle of a run, which the test
/// restores.
var ignored_mid_run: ?IgnoredChildSignal = null;

fn ignoreChildSignal(_: std.posix.pid_t) void {
    ignored_mid_run = IgnoredChildSignal.begin();
}

fn restoreChildSignal() void {
    const ignored = ignored_mid_run orelse return;
    ignored.restore();
    ignored_mid_run = null;
}

/// Holds a run, right after it listed its child, until the child exited,
/// then ignores SIGCHLD: the kernel still keeps the exited child, as macOS
/// keeps each child of an fx that inherited an ignored SIGCHLD.
fn awaitChildExitThenIgnore(pid: std.posix.pid_t) void {
    awaitChildExit(pid);
    ignoreChildSignal(pid);
}

/// A pipe whose write end each child a test starts inherits, so the read end
/// ends once every process that holds it died.
const MemberPipe = struct {
    fds: [2]std.c.fd_t,
    write_open: bool = true,

    fn open() !MemberPipe {
        var fds: [2]std.c.fd_t = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
        return .{ .fds = fds };
    }

    fn close(self: *MemberPipe) void {
        _ = std.c.close(self.fds[0]);
        if (self.write_open) _ = std.c.close(self.fds[1]);
    }

    /// Closes the test's own write end and waits, for at most 10 seconds,
    /// until the read end ends.
    fn expectEveryHolderGone(self: *MemberPipe) !void {
        _ = std.c.close(self.fds[1]);
        self.write_open = false;
        const poll_once = @import("poll_once.zig");
        var poll_fds = [_]std.posix.pollfd{.{ .fd = self.fds[0], .events = std.posix.POLL.IN, .revents = 0 }};
        const ended = while (true) switch (try poll_once.pollOnce(&poll_fds, 10_000)) {
            .ready => break true,
            .timed_out => break false,
            .interrupted => {},
        };
        try std.testing.expect(ended);
        var byte: [1]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 0), try std.posix.read(self.fds[0], &byte));
    }
};

test "a run kills what its child left in the group though SIGCHLD is ignored, while the kernel keeps the exited child" {
    var members = try MemberPipe.open();
    defer members.close();
    test_before_group_kill = ignoreChildSignal;
    defer test_before_group_kill = null;
    defer restoreChildSignal();

    const result = try run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 30 >/dev/null 2>&1 &" },
    });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    restoreChildSignal();
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    try members.expectEveryHolderGone();
}

test "a run that times out kills its group and collects its child though SIGCHLD is ignored, while the kernel keeps the exited child" {
    var members = try MemberPipe.open();
    defer members.close();
    group_kills.store(0, .seq_cst);
    test_group_kill = countGroupKill;
    defer test_group_kill = null;
    test_after_listing = awaitChildExitThenIgnore;
    defer test_after_listing = null;
    defer restoreChildSignal();

    // The sleep keeps the output open once the child exits, so only the time
    // limit ends the run.
    try std.testing.expectError(error.Timeout, run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 30 &" },
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(300), .clock = .awake } },
    }));
    const pid = seen_pid.load(.seq_cst);
    const left_uncollected = process_tree.exitedChildIsUncollected(pid);
    restoreChildSignal();
    try std.testing.expectEqual(@as(usize, 1), group_kills.load(.seq_cst));
    try std.testing.expect(!left_uncollected);
    try std.testing.expect(!isListed(pid));
    try members.expectEveryHolderGone();
}

/// The kills of a child alone the door sent while `test_child_kill` is
/// `countChildKill`.
var child_kills: std.atomic.Value(usize) = .init(0);

fn countChildKill(_: std.posix.pid_t) void {
    _ = child_kills.fetchAdd(1, .seq_cst);
}

test "killAndReap sends no signal to a child the kernel collected under an ignored SIGCHLD" {
    const io = std.testing.io;
    const ignored = IgnoredChildSignal.begin();
    defer ignored.restore();
    const spawned = try spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "exit 0" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }, .{});
    var child = spawned.child;
    const pid = child.id.?;
    defer release(spawned.slot);
    // The kernel collects it as it exits.
    try process_tree.waitWhileRunning(io, pid);

    kill_seen.store(false, .seq_cst);
    test_before_kill = recordListedAtKill;
    defer test_before_kill = null;
    killAndReap(&child, spawned.slot, "test child");
    try std.testing.expect(!kill_seen.load(.seq_cst));
    try std.testing.expect(child.id == null);
    try std.testing.expect(!isListed(pid));
}

test "killAndReap ends a running group leader under an ignored SIGCHLD by its group, never by its pid the kernel may free" {
    const io = std.testing.io;
    // Another child of fx that runs until the test ends it, as fx's terminals
    // and servers do: while the kernel collects fx's children, macOS answers
    // a blocking wait for one child only once this one has ended too.
    const sibling = try spawn(io, .{ .argv = &.{"cat"}, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore }, .{});
    var sibling_child = sibling.child;
    defer {
        killAndReap(&sibling_child, sibling.slot, "test sibling");
        closePipes(io, &sibling_child);
    }
    const ignored = IgnoredChildSignal.begin();
    defer ignored.restore();
    const spawned = try spawn(io, sleeperOptions(0), .{});
    var child = spawned.child;
    const pid = child.id.?;
    defer killAndReap(&child, spawned.slot, "test child");

    group_kills.store(0, .seq_cst);
    test_group_kill = countGroupKill;
    defer test_group_kill = null;
    child_kills.store(0, .seq_cst);
    test_child_kill = countChildKill;
    defer test_child_kill = null;
    killAndReap(&child, spawned.slot, "test child");
    try std.testing.expectEqual(@as(usize, 1), group_kills.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), child_kills.load(.seq_cst));
    try std.testing.expect(child.id == null);
    try std.testing.expect(!isListed(pid));
}

fn collectFirst(pid: std.posix.pid_t) void {
    _ = std.c.waitpid(pid, null, 0);
}

test "reapIfExited drops the id of a child another wait collected first" {
    const io = std.testing.io;
    const spawned = try spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "exit 0" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }, .{});
    var child = spawned.child;
    const pid = child.id.?;
    defer release(spawned.slot);
    try process_tree.waitWhileRunning(io, pid);

    test_before_reap = collectFirst;
    defer test_before_reap = null;
    try std.testing.expectError(error.WaitFailed, reapIfExited(&child, spawned.slot));
    // A later killAndReap must not signal the pid, which is free now.
    try std.testing.expect(child.id == null);
    try std.testing.expect(!isListed(pid));
}

/// What `test_before_reap` saw: whether it ran, and whether the door still
/// listed the child it was about to collect.
var reap_seen: std.atomic.Value(bool) = .init(false);
var listed_at_reap: std.atomic.Value(bool) = .init(false);

fn recordListedAtReap(pid: std.posix.pid_t) void {
    listed_at_reap.store(isListed(pid), .seq_cst);
    reap_seen.store(true, .seq_cst);
}

test "runChild ends its child's listing before it collects the child" {
    reap_seen.store(false, .seq_cst);
    listed_at_reap.store(true, .seq_cst);
    test_before_reap = recordListedAtReap;
    defer test_before_reap = null;
    const result = try runChild(std.testing.allocator, std.testing.io, .{ .argv = &.{ "/bin/sh", "-c", "printf ok" } });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    try std.testing.expectEqualStrings("ok", result.stdout);
    try std.testing.expect(reap_seen.load(.seq_cst));
    try std.testing.expect(!listed_at_reap.load(.seq_cst));
}

/// Set once a wait for a child's exit begins, with the child's pid.
var exit_wait_begun: std.Io.Event = .unset;
var exit_wait_pid: std.atomic.Value(std.posix.pid_t) = .init(0);

fn noteExitWait(pid: std.posix.pid_t) void {
    exit_wait_pid.store(pid, .seq_cst);
    exit_wait_begun.set(std.testing.io);
}

test "a cancel of runChild's wait for its child kills the child while it is listed" {
    const io = std.testing.io;
    exit_wait_begun = .unset;
    test_before_exit_wait = noteExitWait;
    defer test_before_exit_wait = null;
    kill_seen.store(false, .seq_cst);
    listed_at_kill.store(false, .seq_cst);
    test_before_kill = recordListedAtKill;
    defer test_before_kill = null;

    // The child closes its output and goes on, so the run waits for its exit.
    var future = try io.concurrent(runChild, .{ std.testing.allocator, io, std.process.RunOptions{
        .argv = &.{ "/bin/sh", "-c", "exec >&- 2>&-; exec sleep 30" },
    } });
    exit_wait_begun.waitUncancelable(io);
    try std.testing.expectError(error.Canceled, future.cancel(io));
    const pid = exit_wait_pid.load(.seq_cst);
    // Cleanup on failure only: a child left running keeps its pid.
    defer if (process_tree.childIsRunning(pid)) std.posix.kill(pid, std.posix.SIG.KILL) catch {};
    try std.testing.expect(kill_seen.load(.seq_cst));
    try std.testing.expect(listed_at_kill.load(.seq_cst));
    try std.testing.expect(!process_tree.childIsRunning(pid));
    try std.testing.expect(!process_tree.exitedChildIsUncollected(pid));
}

test "waitAndReapBlocking ends a child's listing before it collects the child, and closes its pipes" {
    const io = std.testing.io;
    const spawned = try spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "exit 4" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    }, .{});
    var child = spawned.child;
    defer killAndReap(&child, spawned.slot, "test child");
    reap_seen.store(false, .seq_cst);
    listed_at_reap.store(true, .seq_cst);
    test_before_reap = recordListedAtReap;
    defer test_before_reap = null;

    try std.testing.expectEqual(std.process.Child.Term{ .exited = 4 }, try waitAndReapBlocking(io, &child, spawned.slot));
    try std.testing.expect(reap_seen.load(.seq_cst));
    try std.testing.expect(!listed_at_reap.load(.seq_cst));
    try std.testing.expect(child.id == null);
    try std.testing.expect(child.stdout == null);
}

test "killAndReap stops a listed child that ignores SIGTERM, and ends its listing" {
    const io = std.testing.io;
    const spawned = try spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "trap '' TERM; exec sleep 30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }, .{});
    var child = spawned.child;
    defer killAndReap(&child, spawned.slot, "test child");
    const pid = child.id.?;
    try std.testing.expect(isListed(pid));

    const started_ms = io_mod.milliTimestamp();
    killAndReap(&child, spawned.slot, "test child");
    try std.testing.expect(io_mod.milliTimestamp() - started_ms < 2000);
    try std.testing.expect(child.id == null);
    try std.testing.expect(!isListed(pid));
}

/// What `test_before_kill` saw: whether it ran, and whether the door still
/// listed the child it was about to kill.
var kill_seen: std.atomic.Value(bool) = .init(false);
var listed_at_kill: std.atomic.Value(bool) = .init(false);

fn recordListedAtKill(pid: std.posix.pid_t) void {
    listed_at_kill.store(isListed(pid), .seq_cst);
    kill_seen.store(true, .seq_cst);
}

test "runChild still lists a child that outlives its time limit when it kills it" {
    kill_seen.store(false, .seq_cst);
    listed_at_kill.store(false, .seq_cst);
    test_before_kill = recordListedAtKill;
    defer test_before_kill = null;
    try std.testing.expectError(error.Timeout, runChild(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "exec sleep 30" },
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } },
    }));
    try std.testing.expect(kill_seen.load(.seq_cst));
    try std.testing.expect(listed_at_kill.load(.seq_cst));
}

test "killAndReap kills the whole group of a child that leads one" {
    const io = std.testing.io;
    // The member keeps the output open after the leader dies, so the output
    // ends only once the whole group is dead.
    const spawned = try spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 30 & echo $!; wait" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        .pgid = 0,
    }, .{});
    var child = spawned.child;
    const output = child.stdout.?;
    child.stdout = null;
    defer output.close(io);
    defer killAndReap(&child, spawned.slot, "test child");

    var line: [32]u8 = undefined;
    const line_len = try std.posix.read(output.handle, &line);
    const member = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, line[0..line_len], "\n"), 10);
    // Cleanup on failure only: the member then still runs, so its pid is its own.
    errdefer std.posix.kill(member, std.posix.SIG.KILL) catch {};

    killAndReap(&child, spawned.slot, "test child");
    const poll_once = @import("poll_once.zig");
    var poll_fds = [_]std.posix.pollfd{.{ .fd = output.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    const ended = while (true) switch (try poll_once.pollOnce(&poll_fds, 10_000)) {
        .ready => break true,
        .timed_out => break false,
        .interrupted => {},
    };
    try std.testing.expect(ended);
    try std.testing.expectEqual(@as(usize, 0), try std.posix.read(output.handle, &line));
}

fn waitDeadline(ms: i64) std.Io.Clock.Timestamp {
    return .fromNow(std.testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(ms) });
}

test "waitWithDeadline times out a slow child and leaves it listed" {
    const io = std.testing.io;
    const spawned = try spawn(io, sleeperOptions(null), .{});
    var child = spawned.child;
    defer killAndReap(&child, spawned.slot, "test child");

    const started_ms = io_mod.milliTimestamp();
    try std.testing.expectError(error.Timeout, waitWithDeadline(&child, spawned.slot, waitDeadline(100)));
    try std.testing.expect(io_mod.milliTimestamp() - started_ms < 1000);
    try std.testing.expect(isListed(child.id.?));
}

test "waitWithDeadline returns how a finished child ended, and ends its listing" {
    const io = std.testing.io;
    const spawned = try spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "exit 3" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }, .{});
    var child = spawned.child;
    defer killAndReap(&child, spawned.slot, "test child");
    const pid = child.id.?;

    try std.testing.expectEqual(std.process.Child.Term{ .exited = 3 }, try waitWithDeadline(&child, spawned.slot, waitDeadline(5000)));
    try std.testing.expect(child.id == null);
    try std.testing.expect(!isListed(pid));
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

fn expectEndedBy(io: std.Io, child: *std.process.Child, expected: std.posix.SIG) !void {
    switch (try child.wait(io)) {
        .signal => |signal| try std.testing.expectEqual(expected, signal),
        else => return error.ChildNotSignaled,
    }
}

test "a start once fx's end began spawns nothing" {
    defer resetStopForTest();
    stopAll();
    try std.testing.expectError(error.Canceled, spawn(std.testing.io, sleeperOptions(0), .{}));
    try std.testing.expectEqual(@as(usize, 0), liveCount());
}

fn closeAtSlot() void {
    close_latch.close();
}

test "a child listed after a close's save is stopped at once, and release unlists it" {
    const io = std.testing.io;
    close_latch.resetForTest();
    defer close_latch.resetForTest();
    test_after_slot = closeAtSlot;
    defer test_after_slot = null;
    var late = try spawn(io, sleeperOptions(0), .{});
    try expectKilled(io, &late.child);
    release(late.slot);
    release(late.slot);
    try std.testing.expectEqual(@as(usize, 0), liveCount());
}

var slot_taken: std.atomic.Value(bool) = .init(false);
var slot_go: std.atomic.Value(bool) = .init(false);

fn holdAtSlot() void {
    slot_taken.store(true, .seq_cst);
    // A failed yield only makes this wait look again sooner.
    while (!slot_go.load(.seq_cst)) std.Thread.yield() catch {};
}

test "a close's pass counts a start that took its slot, which then cannot outlive it" {
    const io = std.testing.io;
    slot_taken.store(false, .seq_cst);
    slot_go.store(false, .seq_cst);
    test_after_slot = holdAtSlot;
    defer test_after_slot = null;
    const Start = struct {
        fn run(start_io: std.Io, out: *?Spawned) void {
            out.* = spawn(start_io, sleeperOptions(0), .{}) catch null;
        }
    };
    var started: ?Spawned = null;
    const thread = try std.Thread.spawn(.{}, Start.run, .{ io, &started });
    // A failed yield only makes this look again sooner.
    while (!slot_taken.load(.seq_cst)) std.Thread.yield() catch {};
    // The start holds between its slot and its spawn: the pass waits for it
    // and counts it at its bound, where a pass that counted only listed
    // children would return 0 and let fx end while it spawns.
    defer resetStopForTest();
    const left = stopEvery(20);
    slot_go.store(true, .seq_cst);
    thread.join();
    try std.testing.expect(left >= 1);
    var spawned = started orelse return error.StartFailed;
    defer release(spawned.slot);
    killLive();
    try expectKilled(io, &spawned.child);
}

var enter_reached: std.atomic.Value(bool) = .init(false);
var enter_go: std.atomic.Value(bool) = .init(false);

fn holdAfterEnter() void {
    enter_reached.store(true, .seq_cst);
    // A failed yield only makes this wait look again sooner.
    while (!enter_go.load(.seq_cst)) std.Thread.yield() catch {};
}

test "a stop closes the door first: a run that entered before it starts no child, and the stop waits for it to leave" {
    enter_reached.store(false, .seq_cst);
    enter_go.store(false, .seq_cst);
    test_after_enter = holdAfterEnter;
    defer test_after_enter = null;
    defer resetStopForTest();
    const Run = struct {
        fn go(outcome: *anyerror) void {
            const result = run(std.testing.allocator, std.testing.io, .{
                .argv = &.{ "/bin/sh", "-c", "sleep 30" },
                .timeout = .{ .duration = .{ .raw = .fromMilliseconds(3_000), .clock = .awake } },
            }) catch |err| {
                outcome.* = err;
                return;
            };
            std.testing.allocator.free(result.stdout);
            std.testing.allocator.free(result.stderr);
            outcome.* = error.ChildRan;
        }

        /// Lets the run go on once the stop closed the door, or after a
        /// stop that never closes it had its time.
        fn goOnceStopped() void {
            const give_up_ms = io_mod.milliTimestamp() + 2_000;
            // A failed yield only makes this look again sooner.
            while (!stopBegun() and io_mod.milliTimestamp() < give_up_ms) std.Thread.yield() catch {};
            enter_go.store(true, .seq_cst);
        }
    };
    var outcome: anyerror = error.RunNotEnded;
    const runner = try std.Thread.spawn(.{}, Run.go, .{&outcome});
    // A failed yield only makes this look again sooner.
    while (!enter_reached.load(.seq_cst)) std.Thread.yield() catch {};
    const releaser = try std.Thread.spawn(.{}, Run.goOnceStopped, .{});
    // A window's hang-up while no turn runs, between the run's entry and its
    // start: the run's start finds the door closed, and the stop returns
    // only after the run left, so fx gives SIGHUP back with no run in flight
    // (`tests/tla/process_group/ProcessGroup.tla` HangupStop).
    const left = stopEvery(5_000);
    releaser.join();
    runner.join();
    try std.testing.expectEqual(@as(usize, 0), left);
    try std.testing.expectEqual(@as(anyerror, error.Canceled), outcome);
    try std.testing.expectEqual(@as(u32, 0), in_flight.load(.seq_cst));
}

test "a cancel stops what the turns own and leaves fx's own children" {
    const io = std.testing.io;
    var own = try spawn(io, sleeperOptions(0), .{});
    defer release(own.slot);
    var hook = try spawn(io, sleeperOptions(0), .{ .owner = 7 });
    defer release(hook.slot);
    killTurnChildren();
    try expectKilled(io, &hook.child);
    // kill(2) sends SIGKILL before it returns, so had the cancel reached fx's
    // own child, it would end by SIGKILL, not by the SIGTERM sent now.
    _ = std.c.kill(-own.child.id.?, std.c.SIG.TERM);
    try expectEndedBy(io, &own.child, .TERM);
}

var terminal_stops: std.atomic.Value(u32) = .init(0);

fn countTerminalStop() void {
    _ = terminal_stops.fetchAdd(1, .seq_cst);
}

test "no signal from fx reaches a terminal's launcher, and the pass runs the terminal's own stop" {
    const io = std.testing.io;
    terminal_stops.store(0, .seq_cst);
    setTerminalStop(countTerminalStop);
    defer terminal_stop.store(null, .release);
    var launcher = try spawn(io, sleeperOptions(null), .{ .terminal = true });
    defer release(launcher.slot);
    try std.testing.expectEqual(@as(?Stop, .terminal), stopOfListedForTest(launcher.child.id.?));
    killLive();
    killTurnChildren();
    // The launcher stays listed until its terminal's stop reaps it, so the
    // pass counts it at its bound.
    defer resetStopForTest();
    try std.testing.expectEqual(@as(usize, 1), stopEvery(0));
    try std.testing.expectEqual(@as(u32, 1), terminal_stops.load(.seq_cst));
    _ = std.c.kill(launcher.child.id.?, std.c.SIG.TERM);
    try expectEndedBy(io, &launcher.child, .TERM);
}

/// Whether `fd`'s peer ended within `ms`: its read returns end of file.
fn peerEnded(fd: std.posix.fd_t, ms: i32) !bool {
    var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    if (try std.posix.poll(&fds, ms) == 0) return false;
    var byte: [1]u8 = undefined;
    return try std.posix.read(fd, &byte) == 0;
}

fn socketPair() ![2]std.posix.fd_t {
    var fds: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.SocketPairFailed;
    return fds;
}

test "a close's pass shuts every listed connection, and signal context leaves them" {
    const pair = try socketPair();
    defer for (pair) |fd| {
        _ = std.c.close(fd);
    };
    try beginConnection();
    const slot = listConnection(pair[0]) orelse return error.ListFull;
    killLive();
    try std.testing.expect(!try peerEnded(pair[1], 20));
    defer resetStopForTest();
    _ = stopEvery(0);
    try std.testing.expect(try peerEnded(pair[1], 1_000));
    releaseConnection(slot);
    try std.testing.expectEqual(@as(usize, 0), liveCount());
}

test "a connection listed after a close's save is shut at once" {
    close_latch.resetForTest();
    defer close_latch.resetForTest();
    const pair = try socketPair();
    defer for (pair) |fd| {
        _ = std.c.close(fd);
    };
    try beginConnection();
    close_latch.close();
    const slot = listConnection(pair[0]) orelse return error.ListFull;
    defer releaseConnection(slot);
    try std.testing.expect(try peerEnded(pair[1], 1_000));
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

/// Replays each of pids 1 to 4 its own waitpid replies and counts its calls.
/// Past a pid's replies it reports ECHILD, so a loop that asks too often
/// shows in `calls`.
const FakeOutlivingWaitpid = struct {
    replies: [5][]const child_wait.WaitpidResult,
    calls: [5]usize = @splat(0),

    pub fn waitpid(self: *FakeOutlivingWaitpid, pid: std.posix.pid_t, _: *c_int) child_wait.WaitpidResult {
        const index: usize = @intCast(pid);
        self.calls[index] += 1;
        const replies = self.replies[index];
        if (self.calls[index] > replies.len) return .{ .waited = -1, .err = .CHILD };
        return replies[self.calls[index] - 1];
    }
};

fn keptPids(table: []const std.atomic.Value(std.posix.pid_t), out: []std.posix.pid_t) []std.posix.pid_t {
    for (table, out) |*slot, *pid| pid.* = slot.load(.acquire);
    return out[0..table.len];
}

test "reaping outliving children keeps the running ones and frees the slot of each that exited or is not fx's" {
    const running: child_wait.WaitpidResult = .{ .waited = 0, .err = .SUCCESS };
    const interrupted: child_wait.WaitpidResult = .{ .waited = -1, .err = .INTR };
    var fake = FakeOutlivingWaitpid{ .replies = .{
        &.{},
        &.{ interrupted, running },
        &.{.{ .waited = 2, .err = .SUCCESS }},
        &.{.{ .waited = -1, .err = .CHILD }},
        &.{ interrupted, .{ .waited = 4, .err = .SUCCESS } },
    } };
    var table: [5]std.atomic.Value(std.posix.pid_t) = .{ .init(1), .init(0), .init(2), .init(3), .init(4) };

    reapKept(&table, &fake);

    var out: [5]std.posix.pid_t = undefined;
    try std.testing.expectEqualSlices(std.posix.pid_t, &.{ 1, 0, 0, 0, 0 }, keptPids(&table, &out));
    // One question each, and one more after each interrupted one.
    try std.testing.expectEqualSlices(usize, &.{ 0, 2, 1, 1, 2 }, &fake.calls);
    // A free slot is never asked about, and a second pass asks only pid 1.
    reapKept(&table, &fake);
    try std.testing.expectEqualSlices(usize, &.{ 0, 3, 1, 1, 2 }, &fake.calls);
}

test "an outliving child goes in a free slot, and a full table keeps no record and says so" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ dir, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "process_group");

    var table: [2]std.atomic.Value(std.posix.pid_t) = .{ .init(5), .init(0) };
    keepOutliving(&table, 6, .mcp_owner);
    keepOutliving(&table, 7, .mcp_stop_helper);

    var out: [2]std.posix.pid_t = undefined;
    try std.testing.expectEqualSlices(std.posix.pid_t, &.{ 5, 6 }, keptPids(&table, &out));
    var trace_file = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{});
    defer trace_file.close(std.testing.io);
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 64 * 1024);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "outliving child not kept reason=every slot is taken pid=7 kind=mcp_stop_helper") != null);
    try std.testing.expect(std.mem.find(u8, trace, "pid=6") == null);
}

test "a stop helper is never kept for the reap, so the pid its owner may still kill stays its own" {
    const io = std.testing.io;
    const helper = try spawnOutliving(io, .{ .argv = &.{ "/bin/sh", "-c", "exit 0" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .pgid = 0 }, .mcp_stop_helper);
    const helper_pid = helper.id.?;
    // Its own cleanup: the test waits for it, as nothing in fx does.
    defer _ = std.c.waitpid(helper_pid, null, 0);
    var kept: [max_outliving]std.posix.pid_t = undefined;
    try std.testing.expect(std.mem.findScalar(std.posix.pid_t, outlivingForTest(&kept), helper_pid) == null);
}

test "an outliving child is reaped once it exits, and the reap never waits for one that runs" {
    const io = std.testing.io;
    const long = try spawnOutliving(io, .{ .argv = &.{ "/bin/sh", "-c", "sleep 30" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .pgid = 0 }, .mcp_owner);
    const long_pid = long.id.?;
    defer {
        // Cleanup only: the sleeper may already be gone and reaped.
        std.posix.kill(long_pid, .KILL) catch {};
        _ = std.c.waitpid(long_pid, null, 0);
    }
    const short = try spawnOutliving(io, .{ .argv = &.{ "/bin/sh", "-c", "exit 0" }, .stdin = .ignore, .stdout = .pipe, .stderr = .ignore, .pgid = 0 }, .mcp_owner);
    const short_pid = short.id.?;
    // The pipe ends when the short child exits.
    const out = short.stdout.?;
    var byte: [1]u8 = undefined;
    while (std.c.read(out.handle, &byte, 1) != 0) {}
    out.close(io);

    var kept: [max_outliving]std.posix.pid_t = undefined;
    try std.testing.expect(std.mem.findScalar(std.posix.pid_t, outlivingForTest(&kept), long_pid) != null);
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 10_000;
    while (std.mem.findScalar(std.posix.pid_t, outlivingForTest(&kept), short_pid) != null) {
        if (std.Io.Clock.awake.now(io).toMilliseconds() > deadline) return error.ChildNeverReaped;
        const started = std.Io.Clock.awake.now(io).toMilliseconds();
        reapOutliving();
        // The sleeper still runs, so a reap that waited for it would take 30 s.
        try std.testing.expect(std.Io.Clock.awake.now(io).toMilliseconds() - started < 1_000);
        // An exited child can be waited for a moment after its pipe ends.
        std.Thread.yield() catch {};
    }
    // Nothing waits for it any more: a zombie would still answer.
    const again = std.c.waitpid(short_pid, null, std.c.W.NOHANG);
    try std.testing.expectEqual(@as(std.posix.pid_t, -1), again);
    try std.testing.expectEqual(std.c.E.CHILD, std.c.errno(again));
    try std.testing.expect(std.mem.findScalar(std.posix.pid_t, outlivingForTest(&kept), long_pid) != null);

    try std.posix.kill(long_pid, .KILL);
    while (std.mem.findScalar(std.posix.pid_t, outlivingForTest(&kept), long_pid) != null) {
        if (std.Io.Clock.awake.now(io).toMilliseconds() > deadline) return error.ChildNeverReaped;
        reapOutliving();
        // A killed child can be waited for a moment after the signal.
        std.Thread.yield() catch {};
    }
}

test "every child the door starts gets the close signals at their default, and fx keeps those it ignores" {
    const alloc = std.testing.allocator;
    const signals = signal_disposition.child_default_signals;
    const ignored = actionOf(std.posix.SIG.IGN);
    var saved: [signals.len]std.posix.Sigaction = undefined;
    for (signals, &saved) |sig, *old| std.posix.sigaction(sig, &ignored, old);
    defer for (signals, &saved) |sig, *old| std.posix.sigaction(sig, old, null);

    // perl's %SIG reads a signal the process started with ignored as IGNORE, on Linux and macOS alike.
    const probe = "print join(\",\", grep { ($SIG{$_} // \"\") eq \"IGNORE\" } qw(INT TERM HUP QUIT TSTP))";
    const result = try run(alloc, io_mod.getIo(), .{ .argv = &.{ "perl", "-e", probe } });
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    try std.testing.expectEqualStrings("", result.stdout);
    for (signals) |sig| {
        var now: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, null, &now);
        // `handler` is an untagged C union, so compare the handler pointer.
        try std.testing.expect(now.handler.handler == std.posix.SIG.IGN);
    }
}
