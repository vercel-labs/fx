//! A test control for `fx doctor`'s session check, which runs beside its
//! network checks. With `FX_TEST_DOCTOR_SESSIONS_HELD` and
//! `FX_TEST_DOCTOR_SESSIONS_RELEASE` set, doctor writes `<held>` just before
//! it decides whether to start the session check, then waits until
//! `<release>` exists, for at most a minute. A test can then close the
//! terminal while doctor is held there and let it go at once
//! (`tests/e2e/cli.test.ts`, "fx doctor --fix whose terminal closes just
//! before its session check exits 129 and removes nothing"). Only tests set
//! the controls, so test builds and the libfx artifacts leave them out.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const io_mod = @import("../shared/io.zig");
const hold_marker = @import("../shared/hold_marker.zig");

const max_hold_ms = 60_000;

/// Called by doctor before it decides whether to start the session check.
pub fn holdBeforeSessionCheck() void {
    if (comptime build_options.libfx or builtin.is_test) return;
    const held = io_mod.getenvAbsolutePath("FX_TEST_DOCTOR_SESSIONS_HELD") orelse return;
    const release = io_mod.getenvAbsolutePath("FX_TEST_DOCTOR_SESSIONS_RELEASE") orelse return;
    // A marker that cannot be written skips the hold; the test that set the
    // controls then fails on the missing marker.
    hold_marker.write(held, "doctor_sessions held") catch return;
    const deadline = io_mod.milliTimestamp() + max_hold_ms;
    // The release is a file the test writes from its own process, which
    // gives fx no event to wait on, so the hold looks for it each
    // millisecond, as the other test holds do.
    while (!pathExists(release) and io_mod.milliTimestamp() < deadline) {
        io_mod.sleep(std.time.ns_per_ms);
    }
}

fn pathExists(path: []const u8) bool {
    std.Io.Dir.accessAbsolute(io_mod.getIo(), path, .{}) catch return false;
    return true;
}
