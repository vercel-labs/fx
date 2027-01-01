//! A test control for `fx doctor`'s session check, which runs beside its
//! network checks. With `FX_TEST_DOCTOR_SESSIONS_HELD` and
//! `FX_TEST_DOCTOR_SESSIONS_RELEASE` set, doctor writes `<held>` just before
//! it decides whether to start the session check, then waits until
//! `<release>` exists, for at most a minute. A test can then close the
//! terminal while doctor is held there and let it go at once
//! (`tests/e2e/cli.test.ts`, "fx doctor --fix whose terminal closes just
//! before its session check exits 129 and removes nothing"). Only tests set
//! the controls, so test builds and the libfx artifacts leave them out.
const builtin = @import("builtin");
const build_options = @import("build_options");
const io_mod = @import("../shared/io.zig");
const hold_marker = @import("../shared/hold_marker.zig");

/// Called by doctor before it decides whether to start the session check.
pub fn holdBeforeSessionCheck() void {
    if (comptime build_options.libfx or builtin.is_test) return;
    const held = io_mod.getenvAbsolutePath("FX_TEST_DOCTOR_SESSIONS_HELD") orelse return;
    const release = io_mod.getenvAbsolutePath("FX_TEST_DOCTOR_SESSIONS_RELEASE") orelse return;
    hold_marker.waitUntilRelease(held, release, "doctor_sessions held");
}
