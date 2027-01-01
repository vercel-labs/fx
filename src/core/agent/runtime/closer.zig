//! How fx closes when SIGTERM, SIGHUP, or an outside SIGINT ends it: a
//! closed window, a logout, a reboot, or a supervisor's stop. Every host that
//! runs turns closes this way: the interactive app, `fx ask`, and `fx acp`
//! (`tests/tla/recovery/HeadlessClose.tla`, `tests/tla/recovery/Resume.tla`
//! Close).
//!
//! The signal handler only takes the signal and wakes the closer thread.
//! Outside signal context, that thread saves every request in flight marked
//! clean (`RequestRecovery.closeActive`) and marks every open session turn as
//! closed (`session_adapter.closeOpenTurns`), so the next launch resumes each
//! without counting a crash. From then on no request leaves fx, no hook
//! runs, and no tool starts (`close_latch`). It then stops every process fx
//! started, commands included, and calls the host's `Finish`, which ends fx
//! by the signal.
//!
//! One decision ends fx: the first close signal, or the host's own exit
//! (`claimExit`), whichever comes first. The other never ends it.
//!
//! The interactive app's own exit (a key exit, `/quit`, an error, a hang-up
//! with no turn running, an update's restart) begins with `beginExit`: it
//! sets the one deadline every wait of the exit shares, and this thread
//! watches it. The app saves what it can before `exitHandoverMs`, then ends
//! the exit itself (`finishExit`). When the deadline comes first, or a close
//! signal comes during the exit, such as a third Ctrl+C, this thread cuts
//! the exit: it saves and stops as for a signal and ends fx, so the turn the
//! exit did not finish stays open and the next launch resumes it
//! (`tests/tla/tui_close/TuiClose.tla` KeyExit, ExitWithinBudget,
//! SessionResumable).

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const request_recovery = @import("request_recovery.zig");
const session_adapter = @import("../../session/session_adapter.zig");
const process_group = @import("../../shared/process_group.zig");
const signal_disposition = @import("../../shared/signal_disposition.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const io_mod = @import("../../shared/io.zig");
const hold_marker = @import("../../shared/hold_marker.zig");
const test_markers = @import("../../shared/test_markers.zig");
const close_latch = @import("../../shared/close_latch.zig");

/// A process that a signal ends exits with this plus the signal's number,
/// as a shell reports it.
pub const signal_exit_base = 128;

/// The host's last step: it ends fx by `sig`, as a death by that signal
/// would, and does not return. It runs on the closer thread, after the save,
/// and is a signal handler too, so a host whose closer cannot start installs
/// it directly.
pub const Finish = std.posix.Sigaction.handler_fn;

/// How long an exit may take, from its start until fx ends, in
/// milliseconds. The app's own exit and every close share it: its SessionEnd
/// hooks, its sign-out revocations, and this thread's save and stop
/// (RULES P2, `tests/tla/tui_close/TuiClose.tla` ExitWithinBudget).
const exit_budget_ms: i64 = 2_000;

/// The end of the budget that no wait takes: the end deadline that every
/// wait shares (`close_latch.endDeadline`) is this long before the budget
/// ends, so the stop's last pass, the last words, and the process's own end
/// fit in it, also on a loaded machine. On a machine that gives fx almost no
/// CPU, the closer woke up to 580 ms after its cut time, and the cut itself
/// then took a few ms, so the waits end early enough for that wake.
const after_waits_reserve_ms: i64 = 750;

/// The least time the stop of every process waits for them to end, also when
/// the deadline passed, so each child gets its stop and a moment to end
/// before fx does (`tests/tla/recovery/HeadlessClose.tla` ChildrenStopped).
const stop_floor_ms: u32 = 100;

/// The end of the waits that a cut's save and stop keep (`saveAndStop`):
/// the closer cuts an exit still running this long before the deadline.
const save_and_stop_reserve_ms: i64 = 250;

/// The end of the waits that the host's exit keeps for its last steps after
/// them: its waits end this long before the deadline (`exitHandoverMs`), and
/// the steps after them, its own save and stop included, have until the cut.
const exit_steps_reserve_ms: i64 = 500;

/// The most the host's exit waits for its servers to end after it sent them
/// SIGTERM, before the stop kills what is left.
const signalled_grace_ms: u32 = 100;

/// The least that wait takes, also when the deadline passed, as on a machine
/// that gave the closer no CPU until after it: every stop gives what it
/// stops a moment to end, and a server SIGTERM reaches gets the time to
/// handle it before the kill (D13).
const signalled_floor_ms: u32 = 50;

/// Gives the children the host just signalled, such as its MCP servers, what
/// is left of the deadline up to `signalled_grace_ms`, but never less than
/// `signalled_floor_ms`, to end on their own, and ends the wait once `left`
/// counts none, before the stop kills what is left (`stopEvery`,
/// `tests/tla/mcp_host/HostLifecycle.tla` Quit, TermExit).
fn letSignalledChildrenEnd(left: SignalledLeft) void {
    const wait = signalledWaitMs();
    const still = process_group.waitForSignalled(wait, left);
    debug_trace.logf("app", "event=signalled_children_wait left={d} wait_ms={d}", .{ still, wait });
}

fn signalledWaitMs() u32 {
    return @max(signalled_floor_ms, @as(u32, @intCast(close_latch.waitWithin(signalled_grace_ms))));
}

/// How long the save waits of a close signal that cuts the host's exit, such
/// as a third Ctrl+C, may take: the person asked fx to end now, so a lock is
/// waited for only while a record that is being written finishes, and the
/// servers get their grace in the rest.
const signal_cut_waits_ms: i64 = 200;

/// The deadline every wait of an exit or a close shares when it begins at
/// `now_ms`: the budget less what it keeps after the waits.
pub fn waitsEndFrom(now_ms: i64) i64 {
    return now_ms + exit_budget_ms - after_waits_reserve_ms;
}

/// How long the stop of every process waits for them to end: what is left of
/// the deadline, but never less than `stop_floor_ms`.
fn stopWaitMs() u32 {
    return @max(stop_floor_ms, @as(u32, @intCast(close_latch.waitWithin(process_group.stop_every_wait_ms))));
}

/// Who ends fx, in every state: `open` until one claims it; the closer for
/// the close signal the handler took or for `deadline_cut`; the host's own
/// exit for `exit_running` (the closer may still cut it), `exit_finishing`,
/// and `exit_claimed`; or the close fx started on its own thread for
/// `close_taken`. Every reader branches on each of these
/// (`tests/tla/tui_close/TuiClose.tla` OneCloser, ChildrenStopped).
var end_claim: std.atomic.Value(i32) = .init(open);
/// Bit 1 = SIGINT seen during close, bit 2 = force-ending.
var wd_flags: std.atomic.Value(u8) = .init(0);
const open: i32 = 0;
const exit_claimed: i32 = -1;
const exit_running: i32 = -2;
/// The host's exit took its end and runs its own save and stop
/// (`finishExit`); a close signal meanwhile changes nothing, so the stop is
/// not cut before every child stopped (`tests/tla/tui_close/TuiClose.tla`
/// ChildrenStopped).
const exit_finishing: i32 = -3;
/// Above every signal number, so it counts as a close, and below
/// `close_taken`.
const deadline_cut: i32 = std.math.maxInt(i32) - 1;
/// A close that fx started on the calling thread took the end of fx
/// (`claimClose`), and that thread ends fx: a terminal that hangs up, or the
/// end of `fx acp`'s input. Above every signal number, so it counts as a
/// close, and never read as one.
const close_taken: i32 = std.math.maxInt(i32);

/// Whether `claim` says that fx ends on a thread other than the closer's: the
/// host's exit once it took its end, or a close on its own thread.
fn endsElsewhere(claim: i32) bool {
    return claim == exit_claimed or claim == exit_finishing or claim == close_taken;
}

/// Only a deadline may finish a requested restart. A signal always ends fx by that signal.
pub const ExitCut = enum(u8) { deadline, signal };
const ExitFinish = *const fn (ExitCut) u8;
var exit_finish: std.atomic.Value(?ExitFinish) = .init(null);
/// Set by `beginExit` before it claims the exit, so the closer runs the
/// exit's finish on every cut: also on a close signal that claimed the end
/// before the closer read the exit's wake.
var exit_began: std.atomic.Value(bool) = .init(false);

/// The handler reads these two, so `start` stores them before it returns,
/// and so before any host installs `handler`. They are atomic because a
/// signal can run the handler on a thread that never synchronized with the
/// start. The closer thread gets its own copies when it spawns.
var wake_write: std.atomic.Value(std.posix.fd_t) = .init(-1);
var host_finish: std.atomic.Value(?Finish) = .init(null);
/// Async-signal-safe callback that wakes the interactive event loop when a
/// close signal arrives so the loop can run the single normal exit presentation
/// owner (leave alt screen with Kitty pop, erase transient UI only, print
/// resume hint) before `closerMain` re-raises the signal (RULES A4, UI-7.1).
var loop_wake_fn: std.atomic.Value(?*const fn () void) = .init(null);
const pres_none: u32 = 0;
const pres_armed: u32 = 1;
const pres_done: u32 = 2;
var presentation_state: std.atomic.Value(u32) = .init(pres_none);
/// Short bounded wait for the main event loop's exit presentation after
/// `saveAndStop()`, clamped by the exit budget so a hung main thread falls back
/// to the minimal async-signal-safe restore within `ExitWithinBudget` (RULES P2).
const signal_presentation_wait_ms: i64 = 250;

/// Set by `start` on the host's main thread, and read only there.
var started = false;
/// Test-only: the closer thread `start` spawned, joined in `resetForTest` so
/// one test's closer never outlives its reset into the next test.
var closer_thread_for_test: ?std.Thread = null;

const hold_poll_ms: u64 = 50;
var held_claims_for_test: std.atomic.Value(u32) = .init(0);
var exit_watches_started_for_test: std.atomic.Value(u32) = .init(0);
var exit_watches_left_for_test: std.atomic.Value(u32) = .init(0);

fn finishInSignal(sig: std.posix.SIG) void {
    on_closer_thread = false;
    if (host_finish.load(.acquire)) |finish| finish(sig);
    if (comptime !builtin.is_test) {
        if (comptime builtin.target.os.tag == .linux or builtin.target.os.tag == .macos) {
            var unblock = std.posix.sigemptyset();
            std.posix.sigaddset(&unblock, sig);
            std.posix.sigprocmask(std.posix.SIG.UNBLOCK, &unblock, null);
        }
        std.c._exit(signal_exit_base + @as(c_int, @intCast(@backingInt(sig))));
    }
}

/// The handler to install for each close signal, once `start` returned
/// true. Must remain async-signal-safe: atomic loads and exchanges, one
/// `write(2)`, and the host's `Finish`.
pub fn handler(sig: std.posix.SIG) callconv(.c) void {
    const number: i32 = @intCast(@backingInt(sig));
    var expected: i32 = open;
    while (true) {
        const claimed = end_claim.cmpxchgStrong(expected, number, .seq_cst, .seq_cst) orelse {
            if (sig == .INT and (wd_flags.fetchOr(1, .seq_cst) & 1) != 0) {
                if ((wd_flags.fetchOr(2, .seq_cst) & 2) == 0) finishInSignal(sig);
                return;
            }
            wakeCloser();
            if (loop_wake_fn.load(.acquire)) |wake| wake();
            return;
        };
        // The host's exit runs: the signal cuts it, and the closer saves
        // and ends fx by the signal.
        if (claimed == exit_running and expected == open) {
            expected = exit_running;
            continue;
        }
        // End at once once the host claimed its exit, or on a second SIGINT while closing.
        if ((claimed == exit_claimed or (sig == .INT and (wd_flags.fetchOr(1, .seq_cst) & 1) != 0)) and (wd_flags.fetchOr(2, .seq_cst) & 2) == 0) finishInSignal(sig);
        return;
    }
}

/// Wakes the closer thread. Async-signal-safe: one `write(2)`.
fn wakeCloser() void {
    const byte = [1]u8{1};
    _ = std.c.write(wake_write.load(.acquire), &byte, 1);
}

/// Whether a close claimed the end of fx: a close signal the handler took,
/// a hang-up, or the end of `fx acp`'s input. Async-signal-safe, so a
/// host's own signal handler can ask it: once a close was taken, a later
/// signal changes nothing (`tests/tla/recovery/HeadlessClose.tla` Signal).
pub fn closeTaken() bool {
    return end_claim.load(.seq_cst) > open;
}

/// Whether a close signal (`SIGTERM`, `SIGHUP`, or outside `SIGINT`) has
/// claimed the end of fx. Async-signal-safe and lock-free so the interactive
/// event loop can check it on wake and run normal exit presentation (RULES A4).
pub fn closeSignalPending() bool {
    const claim = end_claim.load(.seq_cst);
    return claim > open and claim != deadline_cut and claim != close_taken;
}

/// Arms the main-thread exit-presentation handoff while the interactive event
/// loop runs. If a close signal already arrived before arming, wakes the loop
/// immediately.
pub fn armLoopSignalPresentation(wake: *const fn () void) void {
    loop_wake_fn.store(wake, .release);
    _ = presentation_state.cmpxchgStrong(pres_none, pres_armed, .seq_cst, .seq_cst);
    if (closeSignalPending()) wake();
}

/// Disarms the main-thread exit-presentation handoff once the event loop exits
/// cleanly (without a pending close signal).
pub fn disarmLoopSignalPresentation() void {
    if (presentation_state.cmpxchgStrong(pres_armed, pres_none, .seq_cst, .seq_cst) == null) {
        loop_wake_fn.store(null, .release);
    }
}

/// Signals `closerMain` that the main thread has finished normal exit
/// presentation (left alt screen, erased transient UI, restored modes, printed
/// resume hint) and `closerMain` may immediately re-raise the signal.
pub fn finishLoopSignalPresentation() void {
    loop_wake_fn.store(null, .release);
    presentation_state.store(pres_done, .release);
}

/// Waits on the main thread after signal exit presentation until `closerMain`
/// re-raises the winning signal and ends fx with status `128 + sig`.
pub fn holdForCloseSignal() void {
    const claimed = end_claim.load(.seq_cst);
    holdUntilEnd(exit_claimed, claimed);
}

fn waitForLoopPresentation() void {
    if (presentation_state.load(.acquire) != pres_armed) return;
    const within: i64 = @intCast(close_latch.waitWithin(@intCast(signal_presentation_wait_ms)));
    const wait_ms: i64 = @max(@as(i64, 50), within);
    const deadline_ms = io_mod.awakeMilliTimestamp() + wait_ms;
    while (presentation_state.load(.acquire) == pres_armed) {
        if (io_mod.awakeMilliTimestamp() >= deadline_ms) break;
        io_mod.sleep(2 * std.time.ns_per_ms);
    }
}

/// A host calls this when its run ended, before it gives the close signals
/// back, and ends fx itself only once it returns. It claims the end of fx
/// for the host's exit, also one that `beginExit` began. When a close signal
/// came first, even one whose save has not begun yet, or the exit was cut at
/// its deadline, it never returns: the closer ends fx
/// (`tests/tla/recovery/HeadlessClose.tla` OneEnd,
/// `tests/tla/tui_close/TuiClose.tla` OneCloser).
pub fn claimExit() void {
    claimOrHold(exit_claimed);
}

/// Begins the host's own exit: sets the one deadline its waits and the
/// close's save share (`waitsEndFrom`), and has the closer thread watch it.
/// The host then saves what it can before `exitHandoverMs` and ends the
/// exit with `finishExit`. Past the cut, or on a close signal during the
/// exit, the closer cuts it: it saves and stops, then runs `finish`. At the
/// deadline `finish` can replace fx for an upgrade or return the exit status.
/// A signal ends fx by that signal. Calling it again changes nothing. When
/// a close signal came first, it never returns, as `claimExit`.
pub fn beginExit(finish: ExitFinish) void {
    exit_finish.store(finish, .release);
    exit_began.store(true, .release);
    _ = close_latch.setEndDeadline(waitsEndFrom(io_mod.awakeMilliTimestamp()));
    const claimed = end_claim.cmpxchgStrong(open, exit_running, .seq_cst, .seq_cst) orelse {
        debug_trace.logf("app", "event=exit_begun budget_ms={d}", .{exit_budget_ms});
        wakeCloser();
        return;
    };
    if (claimed == exit_running or claimed == exit_claimed or claimed == exit_finishing) return;
    holdUntilEnd(exit_running, claimed);
}

/// Ends the host's own exit on the host's thread: it takes the end of fx
/// from the closer, or from `open` when no exit began, then saves and stops
/// as a close does, within what is left of the deadline, so whatever the exit
/// left running stops (`tests/tla/tui_close/TuiClose.tla` OneCloser,
/// ChildrenStopped). A close signal meanwhile changes nothing. Then it claims
/// the exit, and a close signal after that ends fx at once. When the exit was
/// cut first, or a close took the end, it never returns, as `claimExit`.
/// Returns how many records the save wrote.
pub fn finishExit() usize {
    var expected: i32 = exit_running;
    while (true) {
        const claimed = end_claim.cmpxchgStrong(expected, exit_finishing, .seq_cst, .seq_cst) orelse {
            const saved = saveAndStop();
            end_claim.store(exit_claimed, .seq_cst);
            return saved;
        };
        // No exit began, as for a host with no closer: it takes its end from
        // `open` the same way, before the save.
        if (claimed == open and expected == exit_running) {
            expected = open;
            continue;
        }
        if (claimed != exit_claimed) holdUntilEnd(exit_finishing, claimed);
        return 0;
    }
}

/// Cuts the host's own exit now, as its deadline would, for a host whose
/// wait ran out at `exitHandoverMs`: the closer saves and stops, then ends
/// fx by the exit's finish. Without a closer thread, it does both itself.
/// It never returns outside tests.
pub fn cutExit() void {
    const claimed = end_claim.cmpxchgStrong(exit_running, deadline_cut, .seq_cst, .seq_cst) orelse {
        debug_trace.logf("app", "event=exit_cut reason=wait_ended", .{});
        if (started) {
            wakeCloser();
            holdUntilEnd(exit_running, deadline_cut);
            return;
        }
        _ = saveAndStop();
        finishDeadlineCut();
        return;
    };
    // No exit began, or the host already took its end: nothing to cut.
    if (claimed == open or claimed == exit_claimed or claimed == exit_finishing) return;
    holdUntilEnd(exit_running, claimed);
}

fn finishDeadlineCut() void {
    if ((wd_flags.fetchOr(2, .seq_cst) & 2) != 0) return if (!builtin.is_test) holdUntilEnd(deadline_cut, deadline_cut);
    const status = if (exit_finish.load(.acquire)) |exit| exit(.deadline) else 0;
    if (!builtin.is_test) std.c._exit(status);
}

/// The awake-clock time by which the host's exit hands over to the save and
/// stop, or null when no exit or close set a deadline. Every wait of the
/// exit ends by then: for a thread, a hook, a revocation, or a save.
pub fn exitHandoverMs() ?i64 {
    const deadline = close_latch.endDeadline() orelse return null;
    return deadline - exit_steps_reserve_ms;
}

/// When the closer cuts the host's exit that still runs, on the awake clock.
fn exitCutMs() ?i64 {
    const deadline = close_latch.endDeadline() orelse return null;
    return deadline - save_and_stop_reserve_ms;
}

/// Claims the end of fx for a close that fx starts on the calling thread,
/// before that close saves and ends fx itself: a terminal that hangs up, or
/// the end of `fx acp`'s input. It takes the end from the host's exit that
/// runs, too, and the closer then steps aside. When a close signal came
/// first, or the host's exit runs its own save and stop, it never returns,
/// as `claimExit`; a close signal after it changes nothing.
pub fn claimClose() void {
    claimOrHold(close_taken);
}

fn claimOrHold(claim: i32) void {
    var expected: i32 = open;
    while (true) {
        const claimed = end_claim.cmpxchgStrong(expected, claim, .seq_cst, .seq_cst) orelse return;
        if (claimed == exit_claimed) return;
        // The host's own exit runs, and this claim ends it: the closer no
        // longer cuts it.
        if (claimed == exit_running and expected == open) {
            expected = exit_running;
            continue;
        }
        holdUntilEnd(claim, claimed);
        return;
    }
}

/// Waits for whoever `claimed` names to end fx: the closer, the host's exit
/// that runs its save and stop, or a close on its own thread.
fn holdUntilEnd(claim: i32, claimed: i32) void {
    if (builtin.is_test) _ = held_claims_for_test.fetchAdd(1, .seq_cst);
    debug_trace.logf("app", "event=close_claim_held claim={d} taken={d}", .{ claim, claimed });
    // The caller must not end fx, so it waits for the process to end.
    // Outside tests nothing gives the claim back, so nothing ever wakes
    // this; it polls only so a test's reset can end it.
    while (end_claim.load(.seq_cst) != open) io_mod.sleep(hold_poll_ms * std.time.ns_per_ms);
}

/// Saves every request in flight marked clean and marks every open session
/// turn as closed, so a close during a tool is not read as a crash
/// (`tests/tla/recovery/Resume.tla` NoFalseCrash), then stops every process
/// fx started (`stopEveryProcess`), and last removes the host's own files
/// (`setRemoveFiles`). Returns how many records it saved. A terminal that
/// hangs up closes through this on the main thread.
pub fn saveAndStop() usize {
    // This thread ends fx after the save, so it must never hold for it.
    close_latch.enterClose();
    // A close signal's save and stop keeps the exit's budget; an exit that
    // began first keeps its own deadline.
    _ = close_latch.setEndDeadline(waitsEndFrom(io_mod.awakeMilliTimestamp()));
    // From here on no child starts: the process door holds on the latch
    // that `closeActive` sets.
    const saved = request_recovery.RequestRecovery.closeActive();
    // Before the first mark, so no session takes an unfinished end from here
    // on, also one the marks skip (`Session.admit`).
    close_latch.beginMarks();
    const marked = session_adapter.closeOpenTurns();
    debug_trace.logf("app", "event=closing_turns_marked turns_marked={d}", .{marked});
    stopEveryProcess();
    if (remove_files.load(.acquire)) |remove| remove();
    return saved;
}

/// The step a host sets that removes the files only its own run needs, such
/// as the tool images its terminal draws from
/// (`tool_image_display.removeFolderForClose`). Every close and the exit's
/// own end run it, after the stop. Safe from any thread.
const RemoveFiles = *const fn () void;
var remove_files: std.atomic.Value(?RemoveFiles) = .init(null);

/// Sets the host's `RemoveFiles`, once, before a close can run.
pub fn setRemoveFiles(remove: RemoveFiles) void {
    remove_files.store(remove, .release);
}

/// Stops every child fx started and every connection it holds, through the
/// process door's one list and in one pass: each stops by how it was listed,
/// a command's supervisor by its force request, a hook or a server by its
/// group, a terminal by its own stop, and a connection to the shared MCP
/// owner by its shutdown, so the owner stops the servers only this process
/// held. Nothing fx started acts after the close's save. It runs after the
/// save, so nothing it ends can change what the close saved
/// (`tests/tla/recovery/HeadlessClose.tla` CloseStop, StopsByKind,
/// `tests/tla/process_group/ProcessGroup.tla` `OwnerStop`). A process that
/// left its session with setsid outside a command's supervisor is not fx's
/// to find, and runs on.
fn stopEveryProcess() void {
    close_latch.stopProcesses();
    stopEveryChild();
}

/// The step a host sets that asks the children it owns to end, before the
/// stop kills what is left: the MCP host's SIGTERM to its servers
/// (`mcp_host.signalServersForExit`). Safe from any thread.
const SignalChildren = *const fn () void;
/// How many of the children `SignalChildren` signalled still run
/// (`mcp_host.serversLeftForExit`). Safe from any thread.
const SignalledLeft = *const fn () usize;
var signal_children: std.atomic.Value(?SignalChildren) = .init(null);
var signalled_left: std.atomic.Value(?SignalledLeft) = .init(null);

/// Sets the host's `SignalChildren` and its `SignalledLeft`, once, before a
/// close can run.
pub fn setSignalChildren(signal: SignalChildren, left: SignalledLeft) void {
    signalled_left.store(left, .release);
    signal_children.store(signal, .release);
}

/// Stops every child fx started, as every close and every cut does: the
/// host's own signal first, such as SIGTERM to the MCP servers, a short grace
/// for them to end, then the kill of what is left, each within the deadline
/// (`tests/tla/mcp_host/HostLifecycle.tla` Quit, TermExit,
/// `tests/tla/recovery/HeadlessClose.tla` StopsByKind).
pub fn stopEveryChild() void {
    if (signal_children.load(.acquire)) |signal| {
        signal();
        letSignalledChildrenEnd(signalled_left.load(.acquire).?);
    }
    const left = process_group.stopEvery(stopWaitMs());
    // Each command's supervisor stops it once fx is gone.
    if (left != 0) debug_trace.logf("app", "event=close_children_left count={d} reason=stop_wait_ended", .{left});
}

/// Starts the closer thread once per process, with the first host's
/// `Finish`. Call it on the host's main thread, before the host installs
/// `handler`. Returns false when the thread cannot run; the host then ends
/// by the signal without the save.
pub fn start(finish: Finish) bool {
    if (started) return true;
    // Close-on-exec, so the commands and servers fx starts do not inherit it.
    const wake = std.Io.Threaded.pipe2(.{ .CLOEXEC = true }) catch return false;
    const thread = std.Thread.spawn(.{}, closerMain, .{ wake[0], finish }) catch |err| {
        debug_trace.logf("app", "closer unavailable err={t}", .{err});
        _ = std.c.close(wake[0]);
        _ = std.c.close(wake[1]);
        return false;
    };
    if (comptime builtin.is_test) {
        closer_thread_for_test = thread;
    } else {
        thread.detach();
    }
    host_finish.store(finish, .release);
    wake_write.store(wake[1], .release);
    started = true;
    return true;
}

/// The signals that close a process with no terminal of its own, where an
/// outside SIGINT is a close too (`fx acp`).
const all_close_signals = [_]std.posix.SIG{ .TERM, .HUP, .INT };

/// What each signal had before `installAll` took it, so `restore` puts it
/// back. Null for a signal the install left alone.
const Installed = struct {
    old: [all_close_signals.len]?std.posix.Sigaction = @splat(null),

    pub fn restore(self: *Installed) void {
        for (all_close_signals, &self.old) |sig, *old| {
            const action = old.* orelse continue;
            std.posix.sigaction(sig, &action, null);
            old.* = null;
        }
    }
};

/// Starts the closer with `finish` and hands it SIGTERM, SIGHUP, and
/// SIGINT. A signal that starts ignored stays ignored
/// (`signal_disposition.zig`). Without the closer, `finish` takes the
/// signals itself.
pub fn installAll(finish: Finish) Installed {
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = if (start(finish)) handler else finish },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    var installed: Installed = .{};
    for (all_close_signals, &installed.old) |sig, *old| old.* = signal_disposition.installUnlessIgnored(sig, &action);
    return installed;
}

/// Owns the read end of the wake pipe.
/// Set only on the closer thread, where the host's `Finish` runs as plain
/// code and not in a signal handler.
threadlocal var on_closer_thread = false;

/// Whether the caller runs on the closer thread, so a `Finish` may trace.
/// Async-signal-safe: one thread-local load.
pub fn onCloserThread() bool {
    return on_closer_thread;
}

fn closerMain(wake_read: std.posix.fd_t, finish: Finish) void {
    on_closer_thread = true;
    defer _ = std.c.close(wake_read);
    if (!waitForWake(wake_read, null)) return;
    var claim = end_claim.load(.seq_cst);
    if (claim == exit_running) claim = watchExit(wake_read) orelse exit_claimed;
    // Every wake follows a claim, and outside tests no claim is ever given
    // back: only a test's reset leaves none, and a save then would close
    // the latch for the tests after it.
    if (claim == open) return;
    // Another ends fx: the host's exit took its end, also before this thread
    // read `beginExit`'s wake, or a close on its own thread took it.
    if (endsElsewhere(claim)) {
        if (builtin.is_test) _ = exit_watches_left_for_test.fetchAdd(1, .seq_cst);
        return;
    }
    // A signal that cuts the exit ends fx at once: its waits end soon, not at
    // the exit's deadline.
    if (claim != deadline_cut and exit_began.load(.acquire)) {
        close_latch.pullEndDeadline(io_mod.awakeMilliTimestamp() + signal_cut_waits_ms);
    }
    const saved = saveAndStop();
    if (claim == deadline_cut) {
        debug_trace.logf("app", "event=exit_cut reason=deadline records_saved={d}", .{saved});
        holdBeforeFinish();
        finishDeadlineCut();
        return;
    }
    const sig: std.posix.SIG = @fromBackingInt(@intCast(claim));
    debug_trace.logf("app", "event=closing signal={d} records_saved={d}", .{ claim, saved });
    holdBeforeFinish();
    if ((wd_flags.fetchOr(2, .seq_cst) & 2) != 0) return if (!builtin.is_test) holdUntilEnd(claim, claim);
    // A signal that cut the host's exit, such as a third Ctrl+C, ends it as
    // the cut at the deadline does: the exit's finish says what it would have
    // said, then the signal ends fx.
    if (exit_began.load(.acquire)) {
        if (exit_finish.load(.acquire)) |exit| _ = exit(.signal);
    } else {
        // Give the live interactive event loop a short bounded window to run
        // the single normal exit presentation owner (leave alt screen with
        // Kitty pop, erase transient UI only, print resume hint) before
        // re-raising `sig`. If the loop is hung or absent, falls back to
        // `finish(sig)` cleanly within `ExitWithinBudget` (RULES A4, RULES P2).
        waitForLoopPresentation();
    }
    finish(sig);
    // `finish` does not return outside tests. If it ever did, fx would still
    // run with every turn held, so it ends here with the status the signal
    // gives.
    if (!builtin.is_test) std.c._exit(signal_exit_base + claim);
}

/// Watches the host's exit until it ends: returns `deadline_cut` once the
/// exit was cut at `exitCutMs` or by `cutExit`, or the signal that cut it,
/// or null when another ends fx (`endsElsewhere`): the host took its end, or
/// a close on its own thread did (`claimClose`), or a test's reset ended
/// this thread.
fn watchExit(wake_read: std.posix.fd_t) ?i32 {
    if (builtin.is_test) _ = exit_watches_started_for_test.fetchAdd(1, .seq_cst);
    while (true) {
        const cut_at = exitCutMs() orelse return null;
        const left = cut_at - io_mod.awakeMilliTimestamp();
        if (left <= 0) {
            const claimed = end_claim.cmpxchgStrong(exit_running, deadline_cut, .seq_cst, .seq_cst) orelse return deadline_cut;
            // A signal's claim comes before its wake: the next wake says
            // whether a signal cut the exit. A claim that wakes no one ends
            // fx on its own thread.
            if (endsElsewhere(claimed)) return null;
            if (claimed == deadline_cut) return deadline_cut;
            if (!waitForWake(wake_read, null)) return null;
        } else if (!waitForWake(wake_read, left)) return null;
        const claim = end_claim.load(.seq_cst);
        if (claim == exit_running) continue;
        if (endsElsewhere(claim)) return null;
        // A wake after the exit began comes from a close signal or `cutExit`.
        return claim;
    }
}

/// Waits for the wake pipe's byte, for at most `timeout_ms` when it is set.
/// Returns false only when a test's reset closed the write end. A timeout
/// returns true, and the caller looks at the claim again.
fn waitForWake(wake_read: std.posix.fd_t, timeout_ms: ?i64) bool {
    var byte: [1]u8 = undefined;
    while (true) {
        if (timeout_ms) |ms| {
            var fds = [1]std.posix.pollfd{.{ .fd = wake_read, .events = std.posix.POLL.IN, .revents = 0 }};
            const ready = std.c.poll(&fds, 1, @intCast(@min(ms, std.math.maxInt(i32))));
            if (ready == 0) return true;
            // Any other failure falls back to the blocking read, so the
            // wait never spins.
            if (ready < 0 and std.posix.errno(ready) == .INTR) continue;
        }
        const read = std.c.read(wake_read, &byte, 1);
        if (read == 1) return true;
        if (read < 0 and std.posix.errno(read) == .INTR) continue;
        // Only a test's reset closes the write end.
        return false;
    }
}

/// Test-only, from the environment: with `FX_TEST_CLOSER_FINISH_HELD` and
/// `FX_TEST_CLOSER_FINISH_RELEASE` set, the closer thread writes the held
/// marker after its save and waits until the release file exists, for at
/// most a minute, before it ends fx. A test can end fx another way in that
/// gap and check that only the closer ends it
/// (`tests/tla/drivers/acp_eof/headless_close.test.ts`). libfx and the unit
/// tests leave it out, and a build without the controls reads one variable.
fn holdBeforeFinish() void {
    if (comptime build_options.libfx or builtin.is_test) return;
    const held = io_mod.getenvAbsolutePath("FX_TEST_CLOSER_FINISH_HELD") orelse return;
    const release = io_mod.getenvAbsolutePath("FX_TEST_CLOSER_FINISH_RELEASE") orelse return;
    hold_marker.write(held, "closer_finish_held") catch return;
    const deadline = io_mod.milliTimestamp() + 60 * std.time.ms_per_s;
    while (!test_markers.pathExists(release) and io_mod.milliTimestamp() < deadline) io_mod.sleep(std.time.ns_per_ms);
}

/// Test-only: ends the closer thread, forgets the host's `Finish`, and gives
/// back any claim on the end of fx, so the next `start` begins again.
pub fn resetForTest() void {
    if (comptime !builtin.is_test) @compileError("resetForTest is test-only");
    const write_end = wake_write.swap(-1, .seq_cst);
    if (write_end >= 0) _ = std.c.close(write_end);
    if (closer_thread_for_test) |thread| {
        closer_thread_for_test = null;
        thread.join();
    }
    host_finish.store(null, .seq_cst);
    loop_wake_fn.store(null, .seq_cst);
    presentation_state.store(pres_none, .seq_cst);
    exit_finish.store(null, .seq_cst);
    exit_began.store(false, .seq_cst);
    signal_children.store(null, .seq_cst);
    signalled_left.store(null, .seq_cst);
    remove_files.store(null, .seq_cst);
    started = false;
    end_claim.store(open, .seq_cst);
    wd_flags.store(0, .seq_cst);
    held_claims_for_test.store(0, .seq_cst);
    exit_watches_started_for_test.store(0, .seq_cst);
    exit_watches_left_for_test.store(0, .seq_cst);
}

/// Test-only: how many claims began to wait for the closer since the last
/// reset.
pub fn heldClaimsForTest() u32 {
    if (comptime !builtin.is_test) @compileError("heldClaimsForTest is test-only");
    return held_claims_for_test.load(.seq_cst);
}

// Tests.

/// A `Finish` that records its signal and returns, so the test binary goes
/// on.
const TestFinish = struct {
    var signal: std.atomic.Value(i32) = .init(0);
    var calls: std.atomic.Value(u32) = .init(0);

    fn finish(sig: std.posix.SIG) callconv(.c) void {
        signal.store(@intCast(@backingInt(sig)), .seq_cst);
        _ = calls.fetchAdd(1, .seq_cst);
    }

    fn waitForSignal() i32 {
        // A failed yield only makes this wait look again sooner.
        while (signal.load(.seq_cst) == 0) std.Thread.yield() catch {};
        return signal.load(.seq_cst);
    }
};

/// An `ExitFinish` that counts its calls and returns.
const TestExitFinish = struct {
    var calls: std.atomic.Value(u32) = .init(0);

    var cause: std.atomic.Value(ExitCut) = .init(.signal);

    fn finish(cut: ExitCut) u8 {
        cause.store(cut, .seq_cst);
        _ = calls.fetchAdd(1, .seq_cst);
        return 0;
    }
};

/// Waits until `value` reaches `target`.
fn waitForCount(value: *std.atomic.Value(u32), target: u32) void {
    // A failed yield only makes this wait look again sooner.
    while (value.load(.seq_cst) < target) std.Thread.yield() catch {};
}

/// Sets an end deadline that leaves the exit `cut_in_ms` before the closer
/// cuts it, before `beginExit`, whose own deadline then stands aside.
fn setShortExitBudget(cut_in_ms: i64) void {
    _ = close_latch.setEndDeadline(io_mod.awakeMilliTimestamp() + save_and_stop_reserve_ms + cut_in_ms);
}

fn resetAll() void {
    resetForTest();
    TestExitFinish.calls.store(0, .seq_cst);
    request_recovery.RequestRecovery.resetClosingForTest();
    process_group.resetStopForTest();
    TestFinish.signal.store(0, .seq_cst);
    TestFinish.calls.store(0, .seq_cst);
}

// Run it under the thread sanitizer too
// (`zig build test -Dsanitize-thread=true`): a host's state that reaches the
// closer thread or the handler unordered is a race it reports.
test "a close signal on a thread that never synchronized with the start reaches the host's finish" {
    resetAll();
    defer resetAll();
    // A signal can land on a thread that started before the closer and has
    // not synchronized with the host since. This thread only waits, with no
    // order, until the start published the wake pipe.
    const Signaller = struct {
        fn run() void {
            while (wake_write.load(.monotonic) < 0) std.atomic.spinLoopHint();
            handler(.TERM);
        }
    };
    const signaller = try std.Thread.spawn(.{}, Signaller.run, .{});
    try std.testing.expect(start(TestFinish.finish));
    signaller.join();
    try std.testing.expectEqual(@as(i32, @backingInt(std.posix.SIG.TERM)), TestFinish.waitForSignal());
}

/// Runs one claim on its own thread and reports when it returned.
const Claimer = struct {
    const Claim = enum { exit, close, begin_exit };

    claim: Claim,
    returned: std.atomic.Value(bool) = .init(false),

    fn run(self: *Claimer) void {
        switch (self.claim) {
            .exit => claimExit(),
            .close => claimClose(),
            .begin_exit => beginExit(TestExitFinish.finish),
        }
        self.returned.store(true, .seq_cst);
    }

    /// Returns whether the claim holds: it began to wait for the closer and
    /// has not returned. Waits until it holds or returned.
    fn holds(self: *Claimer) bool {
        while (heldClaimsForTest() == 0 and !self.returned.load(.seq_cst)) {
            // A failed yield only makes this wait look again sooner.
            std.Thread.yield() catch {};
        }
        return heldClaimsForTest() == 1 and !self.returned.load(.seq_cst);
    }
};

test "claimExit and claimClose hold once a close signal was taken, before the closer's save began" {
    for ([_]Claimer.Claim{ .exit, .close, .begin_exit }) |claim| {
        resetAll();
        defer resetAll();
        // No closer thread runs, so the save never begins: only the signal
        // is taken, as in the moment after the handler and before the
        // closer thread runs.
        handler(.HUP);
        var claimer = Claimer{ .claim = claim };
        const thread = try std.Thread.spawn(.{}, Claimer.run, .{&claimer});
        const held = claimer.holds();
        resetForTest();
        thread.join();
        try std.testing.expect(held);
    }
}

test "a close signal after the host claimed its exit ends fx by that signal at once" {
    resetAll();
    defer resetAll();
    try std.testing.expect(start(TestFinish.finish));
    claimExit();
    handler(.TERM);
    // The handler ended fx itself, before it returned.
    try std.testing.expectEqual(@as(i32, @backingInt(std.posix.SIG.TERM)), TestFinish.signal.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 1), TestFinish.calls.load(.seq_cst));
}

fn testFinish(_: std.posix.SIG) callconv(.c) void {}

test "installAll hands the closer each close signal, leaves one that starts ignored, and restore gives each back" {
    const at_default: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    const ignored: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    // SIGHUP starts ignored, as `nohup` leaves it.
    const starts = [_]std.posix.Sigaction{ at_default, ignored, at_default };
    var saved: [all_close_signals.len]std.posix.Sigaction = undefined;
    for (all_close_signals, starts, &saved) |sig, start_action, *old| std.posix.sigaction(sig, &start_action, old);
    defer for (all_close_signals, &saved) |sig, *old| std.posix.sigaction(sig, old, null);
    // The install starts the closer, so a later test starts from none.
    defer resetForTest();

    var installed = installAll(testFinish);
    var during: [all_close_signals.len]std.posix.Sigaction = undefined;
    for (all_close_signals, &during) |sig, *now| std.posix.sigaction(sig, null, now);
    installed.restore();
    var after: [all_close_signals.len]std.posix.Sigaction = undefined;
    for (all_close_signals, &after) |sig, *now| std.posix.sigaction(sig, null, now);

    // `handler` is an untagged C union, so compare the handler pointer, the
    // field the install sets.
    try std.testing.expect(during[0].handler.handler == handler);
    try std.testing.expect(during[1].handler.handler == std.posix.SIG.IGN);
    try std.testing.expect(during[2].handler.handler == handler);
    for (after, starts) |now, start_action| try std.testing.expect(now.handler.handler == start_action.handler.handler);
}

test "a close signal after a close that fx started itself changes nothing" {
    resetAll();
    defer resetAll();
    try std.testing.expect(start(TestFinish.finish));
    // The end of input or a hang-up claimed the close and goes on to
    // end fx itself.
    claimClose();
    handler(.TERM);
    try std.testing.expectEqual(@as(u32, 0), TestFinish.calls.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 0), heldClaimsForTest());
}

test "a close signal during the host's exit cuts it: the closer saves, runs the exit's finish, and ends fx by the signal" {
    resetAll();
    defer resetAll();
    try std.testing.expect(start(TestFinish.finish));
    beginExit(TestExitFinish.finish);
    // A third Ctrl+C, once the exit gave the terminal back.
    handler(.INT);
    try std.testing.expectEqual(@as(i32, @backingInt(std.posix.SIG.INT)), TestFinish.waitForSignal());
    // The exit's last words, once, before the signal ends fx.
    try std.testing.expectEqual(@as(u32, 1), TestExitFinish.calls.load(.seq_cst));
    try std.testing.expectEqual(ExitCut.signal, TestExitFinish.cause.load(.seq_cst));
    // Its save waits ended soon after the signal, not at the exit's deadline.
    try std.testing.expect(close_latch.endDeadline().? <= io_mod.awakeMilliTimestamp() + signal_cut_waits_ms);
    try std.testing.expect(close_latch.isClosing());
    // The exit's own end then waits for the closer.
    var claimer = Claimer{ .claim = .exit };
    const thread = try std.Thread.spawn(.{}, Claimer.run, .{&claimer});
    const held = claimer.holds();
    resetForTest();
    thread.join();
    try std.testing.expect(held);
}

test "the closer cuts a host's exit at its deadline: it saves, then ends fx as a finished exit does" {
    resetAll();
    defer resetAll();
    try std.testing.expect(start(TestFinish.finish));
    setShortExitBudget(20);
    beginExit(TestExitFinish.finish);
    waitForCount(&TestExitFinish.calls, 1);
    try std.testing.expectEqual(ExitCut.deadline, TestExitFinish.cause.load(.seq_cst));
    try std.testing.expect(close_latch.isClosing());
    try std.testing.expectEqual(@as(u32, 0), TestFinish.calls.load(.seq_cst));
    var claimer = Claimer{ .claim = .exit };
    const thread = try std.Thread.spawn(.{}, Claimer.run, .{&claimer});
    const held = claimer.holds();
    resetForTest();
    thread.join();
    try std.testing.expect(held);
}

test "a host's exit whose wait ran out is cut at once, and the closer ends fx as a finished exit does" {
    resetAll();
    defer resetAll();
    try std.testing.expect(start(TestFinish.finish));
    beginExit(TestExitFinish.finish);
    var cutter = struct {
        returned: std.atomic.Value(bool) = .init(false),
        fn run(self: *@This()) void {
            cutExit();
            self.returned.store(true, .seq_cst);
        }
    }{};
    const thread = try std.Thread.spawn(.{}, @TypeOf(cutter).run, .{&cutter});
    waitForCount(&TestExitFinish.calls, 1);
    const returned_before_reset = cutter.returned.load(.seq_cst);
    resetForTest();
    thread.join();
    try std.testing.expect(!returned_before_reset);
    try std.testing.expectEqual(@as(u32, 0), TestFinish.calls.load(.seq_cst));
}

test "a host's exit that finishes in time saves and stops itself and is never cut, then a close signal ends fx at once" {
    resetAll();
    defer resetAll();
    try std.testing.expect(start(TestFinish.finish));
    setShortExitBudget(20);
    beginExit(TestExitFinish.finish);
    _ = finishExit();
    try std.testing.expect(close_latch.isClosing());
    try std.testing.expectEqual(@as(u32, 0), heldClaimsForTest());
    // The claim the close handlers' removal then makes returns.
    claimExit();
    waitForCount(&exit_watches_left_for_test, 1);
    try std.testing.expectEqual(@as(u32, 0), TestExitFinish.calls.load(.seq_cst));
    handler(.INT);
    try std.testing.expectEqual(@as(u32, 1), TestFinish.calls.load(.seq_cst));
}

test "resetForTest waits for a pending close before clearing the host's finish" {
    resetAll();
    defer resetAll();
    try std.testing.expect(start(TestFinish.finish));
    beginExit(TestExitFinish.finish);
    handler(.INT);
    resetForTest();
    try std.testing.expectEqual(@as(u32, 1), TestExitFinish.calls.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 1), TestFinish.calls.load(.seq_cst));
}

test "a close signal while the host's exit runs its own save and stop changes nothing" {
    resetAll();
    defer resetAll();
    try std.testing.expect(start(TestFinish.finish));
    beginExit(TestExitFinish.finish);
    // As `finishExit` holds it during its save.
    try std.testing.expectEqual(@as(?i32, null), end_claim.cmpxchgStrong(exit_running, exit_finishing, .seq_cst, .seq_cst));
    handler(.TERM);
    try std.testing.expectEqual(@as(u32, 0), TestFinish.calls.load(.seq_cst));
    try std.testing.expectEqual(exit_finishing, end_claim.load(.seq_cst));
}

test "a close fx starts on its own thread during the host's exit ends fx alone: the closer steps aside" {
    resetAll();
    defer resetAll();
    try std.testing.expect(start(TestFinish.finish));
    setShortExitBudget(20);
    beginExit(TestExitFinish.finish);
    // The end of `fx acp`'s input, or a terminal that hangs up, takes the
    // end of fx from the running exit and goes on to end fx itself.
    claimClose();
    // The closer watched the exit, saw the close at its cut time, and
    // returned without a save, an exit's finish, or the host's finish.
    while (exit_watches_left_for_test.load(.seq_cst) == 0 and TestExitFinish.calls.load(.seq_cst) == 0) {
        // A failed yield only makes this wait look again sooner.
        std.Thread.yield() catch {};
    }
    try std.testing.expectEqual(@as(u32, 1), exit_watches_left_for_test.load(.seq_cst));
    try std.testing.expect(!close_latch.isClosing());
    try std.testing.expectEqual(@as(u32, 0), TestExitFinish.calls.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 0), TestFinish.calls.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 0), heldClaimsForTest());
    // A close signal then changes nothing.
    handler(.TERM);
    try std.testing.expectEqual(@as(u32, 0), TestFinish.calls.load(.seq_cst));
}

test "resetForTest joins the closer thread before the next test starts" {
    defer resetAll();
    for (0..16) |_| {
        resetAll();
        try std.testing.expect(start(TestFinish.finish));
        beginExit(TestExitFinish.finish);
        waitForCount(&exit_watches_started_for_test, 1);
        resetAll();
        // Give any unjoined closer thread a turn to wake on pipe EOF and run
        // its exit path; after `resetAll` returns, nothing may touch counters.
        for (0..64) |_| std.Thread.yield() catch {};
        try std.testing.expectEqual(@as(u32, 0), exit_watches_left_for_test.load(.seq_cst));
    }
}

test "a close fx starts on its own thread while the host's exit runs its own save and stop holds" {
    resetAll();
    defer resetAll();
    try std.testing.expect(start(TestFinish.finish));
    beginExit(TestExitFinish.finish);
    // As `finishExit` holds it during its save.
    try std.testing.expectEqual(@as(?i32, null), end_claim.cmpxchgStrong(exit_running, exit_finishing, .seq_cst, .seq_cst));
    var claimer = Claimer{ .claim = .close };
    const thread = try std.Thread.spawn(.{}, Claimer.run, .{&claimer});
    const held = claimer.holds();
    resetForTest();
    thread.join();
    try std.testing.expect(held);
}

test "a host's exit that never began keeps its own save and stop free of close signals" {
    resetAll();
    defer resetAll();
    try std.testing.expect(start(TestFinish.finish));
    // A close signal that comes during the save, as one from the stop's own
    // step, which runs inside it.
    const Signal = struct {
        fn signal() void {
            handler(.TERM);
        }
        fn left() usize {
            return 0;
        }
    };
    setSignalChildren(Signal.signal, Signal.left);
    _ = finishExit();
    try std.testing.expectEqual(@as(u32, 0), TestFinish.calls.load(.seq_cst));
    try std.testing.expectEqual(exit_claimed, end_claim.load(.seq_cst));
    // Once the save is done, a close signal ends fx at once.
    handler(.INT);
    try std.testing.expectEqual(@as(u32, 1), TestFinish.calls.load(.seq_cst));
}

test "every wait of an exit ends by its handover, before the cut, within the budget" {
    resetAll();
    defer resetAll();
    try std.testing.expectEqual(@as(?i64, null), exitHandoverMs());
    const before = io_mod.awakeMilliTimestamp();
    beginExit(TestExitFinish.finish);
    const handover = exitHandoverMs().?;
    const after = io_mod.awakeMilliTimestamp();
    try std.testing.expect(handover >= before + exit_budget_ms - after_waits_reserve_ms - exit_steps_reserve_ms);
    try std.testing.expect(handover < exitCutMs().?);
    // Every wait ends early enough that the stop's floor still fits in the
    // budget, with time left for the process's own end.
    try std.testing.expect(close_latch.endDeadline().? + stop_floor_ms < before + exit_budget_ms);
    try std.testing.expect(close_latch.endDeadline().? <= after + exit_budget_ms - after_waits_reserve_ms);
    try std.testing.expect(stopWaitMs() >= stop_floor_ms);
    try std.testing.expect(stopWaitMs() <= exit_budget_ms - after_waits_reserve_ms);
    close_latch.resetForTest();
    _ = close_latch.setEndDeadline(io_mod.awakeMilliTimestamp() - 1);
    // Past the deadline, the stop still gives its children their floor.
    try std.testing.expectEqual(stop_floor_ms, stopWaitMs());
}

test "past the deadline, the signalled children still get the floor, and the wait ends once none is left" {
    resetAll();
    defer resetAll();
    _ = close_latch.setEndDeadline(io_mod.awakeMilliTimestamp() - 1);
    try std.testing.expectEqual(signalled_floor_ms, signalledWaitMs());
    const Left = struct {
        var polls: std.atomic.Value(u32) = .init(0);
        /// One child that ends at the third look.
        fn left() usize {
            return if (polls.fetchAdd(1, .seq_cst) < 2) 1 else 0;
        }
        fn never() usize {
            return 1;
        }
    };
    const began_ms = io_mod.awakeMilliTimestamp();
    letSignalledChildrenEnd(Left.never);
    try std.testing.expect(io_mod.awakeMilliTimestamp() - began_ms >= signalled_floor_ms);
    Left.polls.store(0, .seq_cst);
    letSignalledChildrenEnd(Left.left);
    try std.testing.expectEqual(@as(u32, 4), Left.polls.load(.seq_cst));
    // Before the deadline, the wait is the grace, as before.
    close_latch.resetForTest();
    _ = close_latch.setEndDeadline(io_mod.awakeMilliTimestamp() + 10_000);
    try std.testing.expectEqual(signalled_grace_ms, signalledWaitMs());
}

test "a close's stop asks the host's children to end, once, before it kills what is left" {
    resetAll();
    defer resetAll();
    const Signal = struct {
        var calls: std.atomic.Value(u32) = .init(0);
        fn signal() void {
            _ = calls.fetchAdd(1, .seq_cst);
        }
        fn left() usize {
            return 0;
        }
    };
    Signal.calls.store(0, .seq_cst);
    setSignalChildren(Signal.signal, Signal.left);
    _ = saveAndStop();
    try std.testing.expectEqual(@as(u32, 1), Signal.calls.load(.seq_cst));
    // A host that set none stops its children by the kill alone.
    resetAll();
    _ = saveAndStop();
    try std.testing.expectEqual(@as(u32, 1), Signal.calls.load(.seq_cst));
}

test "every close and the exit's own end remove the host's files, after the children stop" {
    resetAll();
    defer resetAll();
    const Steps = struct {
        var order: std.atomic.Value(u32) = .init(0);
        var signalled_at: std.atomic.Value(u32) = .init(0);
        var removed_at: std.atomic.Value(u32) = .init(0);
        fn signal() void {
            signalled_at.store(order.fetchAdd(1, .seq_cst) + 1, .seq_cst);
        }
        fn left() usize {
            return 0;
        }
        fn remove() void {
            removed_at.store(order.fetchAdd(1, .seq_cst) + 1, .seq_cst);
        }
    };
    setSignalChildren(Steps.signal, Steps.left);
    setRemoveFiles(Steps.remove);
    _ = saveAndStop();
    try std.testing.expectEqual(@as(u32, 1), Steps.signalled_at.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 2), Steps.removed_at.load(.seq_cst));

    // The host's exit that finishes in time ends through the same step.
    resetAll();
    Steps.order.store(0, .seq_cst);
    Steps.removed_at.store(0, .seq_cst);
    setRemoveFiles(Steps.remove);
    _ = finishExit();
    try std.testing.expectEqual(@as(u32, 1), Steps.removed_at.load(.seq_cst));
}

test "armed loop signal presentation wakes on signal, unblocks closer on finish, and bounds a hung loop" {
    // 1. Happy path: handler wakes armed loop; finishLoopSignalPresentation unblocks closerMain.
    {
        resetAll();
        defer resetAll();
        const Hook = struct {
            var woke: std.atomic.Value(bool) = .init(false);
            fn wake() void {
                woke.store(true, .seq_cst);
                finishLoopSignalPresentation();
            }
        };
        Hook.woke.store(false, .seq_cst);
        try std.testing.expect(start(TestFinish.finish));
        armLoopSignalPresentation(Hook.wake);
        handler(.TERM);
        try std.testing.expect(closeSignalPending());
        try std.testing.expect(Hook.woke.load(.seq_cst));
        try std.testing.expectEqual(@as(i32, @intCast(@backingInt(std.posix.SIG.TERM))), TestFinish.waitForSignal());
        try std.testing.expectEqual(pres_done, presentation_state.load(.acquire));
    }

    // 2. Hung loop: never calls finishLoopSignalPresentation; closerMain still finishes within budget.
    {
        resetAll();
        defer resetAll();
        const Hook = struct {
            fn wake() void {}
        };
        try std.testing.expect(start(TestFinish.finish));
        armLoopSignalPresentation(Hook.wake);
        const start_ms = io_mod.awakeMilliTimestamp();
        handler(.TERM);
        try std.testing.expectEqual(@as(i32, @intCast(@backingInt(std.posix.SIG.TERM))), TestFinish.waitForSignal());
        try std.testing.expect(io_mod.awakeMilliTimestamp() - start_ms < 1_000);
    }
}

test "second SIGINT force-exits a wedged close once while first SIGINT in exit_finishing and repeated SIGTERM stay no-ops" {
    const int_num: i32 = @intCast(@backingInt(std.posix.SIG.INT));

    // 1. exit_finishing: 1st SIGINT arms, 2nd finishes once, 3rd is ignored.
    resetAll();
    defer resetAll();
    host_finish.store(TestFinish.finish, .seq_cst);
    end_claim.store(exit_finishing, .seq_cst);
    handler(.INT);
    try std.testing.expectEqual(@as(u32, 0), TestFinish.calls.load(.seq_cst));
    handler(.INT);
    try std.testing.expectEqual(@as(u32, 1), TestFinish.calls.load(.seq_cst));
    try std.testing.expectEqual(int_num, TestFinish.signal.load(.seq_cst));
    handler(.INT);
    try std.testing.expectEqual(@as(u32, 1), TestFinish.calls.load(.seq_cst));

    // 2. SIGTERM then 1st SIGINT no-op, 2nd SIGINT finishes once.
    resetAll();
    host_finish.store(TestFinish.finish, .seq_cst);
    handler(.TERM);
    try std.testing.expectEqual(@as(u32, 0), TestFinish.calls.load(.seq_cst));
    handler(.INT);
    try std.testing.expectEqual(@as(u32, 0), TestFinish.calls.load(.seq_cst));
    handler(.INT);
    try std.testing.expectEqual(@as(u32, 1), TestFinish.calls.load(.seq_cst));
    try std.testing.expectEqual(int_num, TestFinish.signal.load(.seq_cst));

    // 3. SIGINT from open then 2nd SIGINT finishes once.
    resetAll();
    host_finish.store(TestFinish.finish, .seq_cst);
    handler(.INT);
    try std.testing.expectEqual(@as(u32, 0), TestFinish.calls.load(.seq_cst));
    handler(.INT);
    try std.testing.expectEqual(@as(u32, 1), TestFinish.calls.load(.seq_cst));
    try std.testing.expectEqual(int_num, TestFinish.signal.load(.seq_cst));

    // 4. SIGTERM twice during exit_finishing stays no-op.
    resetAll();
    host_finish.store(TestFinish.finish, .seq_cst);
    end_claim.store(exit_finishing, .seq_cst);
    handler(.TERM);
    handler(.TERM);
    handler(.HUP);
    try std.testing.expectEqual(@as(u32, 0), TestFinish.calls.load(.seq_cst));

    // 5. on_closer_thread is cleared before host_finish runs in signal context.
    resetAll();
    const ThreadCheck = struct {
        var saw_closer: std.atomic.Value(bool) = .init(true);
        fn finish(_: std.posix.SIG) callconv(.c) void {
            saw_closer.store(onCloserThread(), .seq_cst);
        }
    };
    ThreadCheck.saw_closer.store(true, .seq_cst);
    host_finish.store(ThreadCheck.finish, .seq_cst);
    on_closer_thread = true;
    defer on_closer_thread = false;
    handler(.INT);
    handler(.INT);
    try std.testing.expect(!ThreadCheck.saw_closer.load(.seq_cst));
}

test "closer handler finishes once when a racing SIGINT already armed bit 1" {
    resetAll();
    defer resetAll();
    host_finish.store(TestFinish.finish, .seq_cst);
    // Simulate a concurrent SIGINT losing the end_claim CAS and setting bit 1 first.
    wd_flags.store(1, .seq_cst);
    handler(.INT);
    try std.testing.expectEqual(@as(u32, 1), TestFinish.calls.load(.seq_cst));
    try std.testing.expectEqual(@as(i32, @intCast(@backingInt(std.posix.SIG.INT))), TestFinish.signal.load(.seq_cst));
    try std.testing.expectEqual(@as(u8, 3), wd_flags.load(.seq_cst));
    handler(.INT);
    try std.testing.expectEqual(@as(u32, 1), TestFinish.calls.load(.seq_cst));
}

test "closerMain sets force-ending bit before calling exit(.signal)" {
    const SpyExit = struct {
        var called: std.atomic.Value(bool) = .init(false);
        var saw_force_bit: std.atomic.Value(bool) = .init(false);
        var finish_calls_during: std.atomic.Value(u32) = .init(99);

        fn finish(cut: ExitCut) u8 {
            if (cut == .signal) {
                saw_force_bit.store((wd_flags.load(.seq_cst) & 2) != 0, .seq_cst);
                // A second SIGINT mid-restore must not invoke host_finish concurrently.
                handler(.INT);
                finish_calls_during.store(TestFinish.calls.load(.seq_cst), .seq_cst);
                called.store(true, .seq_cst);
            }
            return 0;
        }
    };
    resetAll();
    defer resetAll();
    SpyExit.called.store(false, .seq_cst);
    SpyExit.saw_force_bit.store(false, .seq_cst);
    SpyExit.finish_calls_during.store(99, .seq_cst);
    try std.testing.expect(start(TestFinish.finish));
    beginExit(SpyExit.finish);
    handler(.INT);
    try std.testing.expectEqual(@as(i32, @intCast(@backingInt(std.posix.SIG.INT))), TestFinish.waitForSignal());
    try std.testing.expect(SpyExit.called.load(.seq_cst));
    try std.testing.expect(SpyExit.saw_force_bit.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 0), SpyExit.finish_calls_during.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 1), TestFinish.calls.load(.seq_cst));
}
