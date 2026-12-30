//! Test controls for the write of a closing subagent's close
//! (`Runtime.settleClose`). With `FX_TEST_SUBAGENT_CLOSE_HELD` and
//! `FX_TEST_SUBAGENT_CLOSE_RELEASE` set, the thread that settles a close
//! writes `<held>.<n>` for the n-th close in the process, naming the child,
//! then waits until `<release>` or `<release>.<n>` exists, for at most a
//! minute, before it writes the close. The child is closing and the registry
//! still holds it, so a test can look at the list, the trace, and message
//! admission in that gap every time
//! (`tests/e2e/gateway-stream-lifecycle.test.ts`, "a message to a subagent
//! whose close is not written yet is refused"). Only tests set the
//! controls, so the libfx artifacts leave them out. A build that sets neither
//! control reads one environment variable per close and does nothing more.
//!
//! An inline test sets `test_hold` and `test_write_error` in place of the
//! file controls; a test build without them does nothing at all.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const end_test_controls = @import("end_test_controls.zig");

var holds = std.atomic.Value(u32).init(0);

/// Test builds only: an inline test sets it to hold a close's write.
pub var test_hold: if (builtin.is_test) ?*const fn (child_id: []const u8) void else void = if (builtin.is_test) null else {};

/// Test builds only: an inline test sets it to make each close's write fail
/// with this error, as a registry that refuses it would.
pub var test_write_error: if (builtin.is_test) ?anyerror else void = if (builtin.is_test) null else {};

/// Called by the thread that settles the close of `child_id`, after the child
/// is marked as being written and before the registry's lock is taken.
pub fn holdWrite(child_id: []const u8) void {
    if (comptime build_options.libfx) return;
    if (builtin.is_test) {
        if (test_hold) |hold| hold(child_id);
        return;
    }
    const files = end_test_controls.holdFiles("FX_TEST_SUBAGENT_CLOSE_HELD", "FX_TEST_SUBAGENT_CLOSE_RELEASE") orelse return;
    end_test_controls.holdOnFiles(&holds, files, "close_write child={s}", .{child_id});
}

/// The error an inline test asked each close's write to fail with, or null.
pub fn failedWrite() ?anyerror {
    if (comptime build_options.libfx) return null;
    if (builtin.is_test) return test_write_error;
    return null;
}
