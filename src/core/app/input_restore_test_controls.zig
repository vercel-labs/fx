//! A test control for the TUI's restore of prompts that fx accepted and did
//! not deliver. With `FX_TEST_INPUT_RESTORE_HELD` and
//! `FX_TEST_INPUT_RESTORE_RELEASE` set, the main loop writes `<held>` once it
//! has put the prompts back in the composer, before it draws a frame, then
//! waits until `<release>` exists, for at most a minute. A test can then kill
//! fx before the person saw the prompts (`tests/e2e/tui-resume.test.ts`, "a
//! prompt that comes back in the composer comes back again when fx is killed
//! before it draws it"). Only tests set the controls, so the libfx artifacts
//! leave them out.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const io_mod = @import("../shared/io.zig");
const hold_marker = @import("../shared/hold_marker.zig");

const max_hold_ms = 60_000;

/// Test builds only: an inline test sets it to hold the main loop after a
/// restore, in place of the file controls.
pub var test_hold: if (builtin.is_test) ?*const fn () void else void = if (builtin.is_test) null else {};

/// Called by the main loop after it put restored prompts in the composer.
pub fn holdAfterRestore() void {
    if (comptime build_options.libfx) return;
    if (builtin.is_test) {
        if (test_hold) |hold| hold();
        return;
    }
    const held = io_mod.getenvAbsolutePath("FX_TEST_INPUT_RESTORE_HELD") orelse return;
    const release = io_mod.getenvAbsolutePath("FX_TEST_INPUT_RESTORE_RELEASE") orelse return;
    hold_marker.write(held, "input_restored") catch return;
    const deadline = io_mod.milliTimestamp() + max_hold_ms;
    while (!pathExists(release) and io_mod.milliTimestamp() < deadline) {
        io_mod.sleep(std.time.ns_per_ms);
    }
}

fn pathExists(path: []const u8) bool {
    std.Io.Dir.accessAbsolute(io_mod.getIo(), path, .{}) catch return false;
    return true;
}

test "a test build holds only through its hook" {
    // Without a hook a hold returns at once, and the file controls are
    // never read.
    holdAfterRestore();
}
