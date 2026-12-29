//! Test controls for the slot of a subagent's work that has ended. With
//! `FX_TEST_SUBAGENT_PUBLISH_HELD` and `FX_TEST_SUBAGENT_PUBLISH_RELEASE`
//! set, the slot writes `<held>.<n>` for the n-th end in the process, naming
//! the child, once the host's end hook has returned, then waits until
//! `<release>` or `<release>.<n>` exists, for at most a minute, before it
//! takes its next work or publishes that it is done. The work has ended and
//! the host has chosen what follows, but the slot has not gone on, so a test
//! can send a stop or a close into that gap every time
//! (`tests/e2e/gateway-stream-lifecycle.test.ts`, "a stop right after a
//! subagent's turn ended finds it not working" and "a close right after a
//! subagent's turn ended closes it as an idle one"). Only tests set the
//! controls, so the libfx artifacts leave them out. A build that sets neither
//! control reads one environment variable per end and does nothing more.
//!
//! An inline test sets `test_hold` in place of the file controls; a test
//! build without it does nothing at all.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const end_test_controls = @import("end_test_controls.zig");

var holds = std.atomic.Value(u32).init(0);

/// Test builds only: an inline test sets it to hold a slot after its end.
pub var test_hold: if (builtin.is_test) ?*const fn (child_id: []const u8) void else void = if (builtin.is_test) null else {};

/// Called by the slot of `child_id` once the host's end hook has returned,
/// before the slot goes on to its next work or publishes its completion.
pub fn holdPublish(child_id: []const u8) void {
    if (comptime build_options.libfx) return;
    if (builtin.is_test) {
        if (test_hold) |hold| hold(child_id);
        return;
    }
    const files = end_test_controls.holdFiles("FX_TEST_SUBAGENT_PUBLISH_HELD", "FX_TEST_SUBAGENT_PUBLISH_RELEASE") orelse return;
    end_test_controls.holdOnFiles(&holds, files, "publish child={s}", .{child_id});
}
