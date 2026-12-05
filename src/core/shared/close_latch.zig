//! The latch a close sets once it saved the turns: from then on nothing that
//! acts for a turn may start. Every request fx sends holds at the one place
//! it opens (`net_proxy.open`), every hook holds at the one place the hooks
//! host runs them (`hooks_host` `Runtime.dispatchOn`), and every tool holds
//! at its start, so the records the close saved stay the last true state
//! (`tests/tla/recovery/HeadlessClose.tla` NoStepAfterClose). The closer ends
//! the process after its save, so outside tests a hold lasts until then.
//!
//! A tool that returns once the close began to stop fx's processes holds
//! too (`holdToolEnd`), so a stopped command's or server's end is not saved.
//!
//! Only `RequestRecovery.closeActive` sets the latch. The thread that runs
//! the close (`closer.saveAndStop`) must never hold: it would wait for its
//! own end, and fx would never end.

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("io.zig");
const debug_trace = @import("debug_trace.zig");

var closing: std.atomic.Value(bool) = .init(false);
var marking: std.atomic.Value(bool) = .init(false);
/// The close began to stop every process fx started, after its save.
var processes_stopped: std.atomic.Value(bool) = .init(false);

/// Set on the thread that runs the close: the closer thread, or the thread
/// that closes on a hang-up or the end of input.
threadlocal var runs_close = false;

const hold_poll_ms: u64 = 50;
var held_for_test: std.atomic.Value(u32) = .init(0);

/// Marks the calling thread as the one that runs the close, before it sets
/// the latch, saves, and ends fx.
pub fn enterClose() void {
    runs_close = true;
}

/// Sets the latch. The caller saves the turns next and then ends fx.
pub fn close() void {
    closing.store(true, .seq_cst);
}

pub fn isClosing() bool {
    return closing.load(.seq_cst);
}

/// Whether the calling thread runs the close (`enterClose`). The session
/// takes the close's own writes from it after the mark, and refuses every
/// other thread's end of a turn that did not complete
/// (`session_adapter.Session.writeHeld`).
pub fn runsClose() bool {
    return runs_close;
}

/// Says the close saved and now marks the open sessions' turns
/// (`closer.saveAndStop`). From then on every session refuses the end of a
/// turn that did not complete, also a session the close does not mark: one
/// busy past the close's wait, or one whose turn starts later
/// (`session_adapter.Session.writeHeld`).
pub fn beginMarks() void {
    marking.store(true, .seq_cst);
}

pub fn marksBegan() bool {
    return marking.load(.seq_cst);
}

/// Set by the closer, after its save, as it begins to stop every process fx
/// started.
pub fn stopProcesses() void {
    processes_stopped.store(true, .seq_cst);
}

/// Holds a tool that returns once the close began to stop fx's processes:
/// the process it waited on, a command or a server, may be one the stop
/// ended, so its end is not saved, and the log keeps the call running for
/// the next launch to report (`tests/tla/recovery/HeadlessClose.tla`
/// StoppedToolUnsaved).
pub fn holdToolEnd() void {
    if (processes_stopped.load(.seq_cst)) holdWhileClosing("tool_end");
}

/// Holds the calling thread once a close set the latch, until the closer
/// ends fx. `what` names the step that holds, for the trace.
pub fn holdWhileClosing(what: []const u8) void {
    if (!closing.load(.seq_cst)) return;
    // The thread that runs the close would wait for its own end, and fx
    // would never end. The safe builds that the close drills run stop here.
    std.debug.assert(!runs_close);
    debug_trace.logf("app", "event=close_hold step={s}", .{what});
    if (builtin.is_test) _ = held_for_test.fetchAdd(1, .seq_cst);
    // Outside tests nothing clears the latch, so this waits until the closer
    // ends fx. It polls only so a test's reset can end it.
    while (closing.load(.seq_cst)) io_mod.sleep(hold_poll_ms * std.time.ns_per_ms);
}

/// Test-only: ends every hold, after a test that closed.
pub fn resetForTest() void {
    if (comptime !builtin.is_test) @compileError("resetForTest is test-only");
    runs_close = false;
    closing.store(false, .seq_cst);
    marking.store(false, .seq_cst);
    processes_stopped.store(false, .seq_cst);
    held_for_test.store(0, .seq_cst);
}

/// Test-only: how many holds began since the last reset.
pub fn heldForTest() u32 {
    if (comptime !builtin.is_test) @compileError("heldForTest is test-only");
    return held_for_test.load(.seq_cst);
}

test "a hold waits only while the latch is set" {
    resetForTest();
    defer resetForTest();
    holdWhileClosing("test");
    try std.testing.expectEqual(@as(u32, 0), heldForTest());

    const Closer = struct {
        fn run() void {
            close();
        }
    };
    const closer = try std.Thread.spawn(.{}, Closer.run, .{});
    closer.join();
    const Holder = struct {
        returned: std.atomic.Value(bool) = .init(false),
        fn run(self: *@This()) void {
            holdWhileClosing("test");
            self.returned.store(true, .seq_cst);
        }
    };
    var holder = Holder{};
    const thread = try std.Thread.spawn(.{}, Holder.run, .{&holder});
    while (heldForTest() == 0) {
        // A failed yield only makes this wait look again sooner.
        std.Thread.yield() catch {};
    }
    const returned_while_closing = holder.returned.load(.seq_cst);
    resetForTest();
    thread.join();
    try std.testing.expect(!returned_while_closing);
    try std.testing.expect(holder.returned.load(.seq_cst));
}
