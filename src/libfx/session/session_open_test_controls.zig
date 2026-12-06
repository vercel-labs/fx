//! Test controls for the session picker's open, which runs off the UI
//! thread (`SessionPickerOpen`). With `FX_TEST_SESSION_OPEN_HELD` and
//! `FX_TEST_SESSION_OPEN_RELEASE` set, the n-th open in the process writes
//! `<held>.<n>` once it holds the session open, then waits until
//! `<release>` or `<release>.<n>` exists, or the open is cancelled, for at
//! most a minute. A test then knows the row shows its loading state, and
//! when Esc lands with the session's lock held (`tests/e2e/tui-resume-open.test.ts`,
//! "Enter on a slow session shows Opening… on its row, a second Enter opens
//! nothing extra, and keys stay responsive"). `FX_TEST_SESSION_FINALIZE_HELD`
//! and `FX_TEST_SESSION_FINALIZE_RELEASE` hold the worker's finalize of the
//! replayed transcript the same way, except that a cancel does not end the
//! hold, as it does not stop a finalize midway ("a theme change while the
//! open finalizes waits for the install"). Only tests set the controls, so test
//! builds and the libfx artifacts leave them out.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const io_mod = @import("../../core/shared/io.zig");
const hold_marker = @import("../../core/shared/hold_marker.zig");

const max_hold_ms = 60_000;

var open_holds = std.atomic.Value(u32).init(0);
var finalize_holds = std.atomic.Value(u32).init(0);

/// Called by the open's worker once the session is open and decoded.
pub fn holdOpen(cancel: *const std.atomic.Value(bool)) void {
    hold("FX_TEST_SESSION_OPEN_HELD", "FX_TEST_SESSION_OPEN_RELEASE", &open_holds, "session_open held", cancel);
}

/// Called by the open's worker before it finalizes the replayed transcript.
pub fn holdFinalize() void {
    hold("FX_TEST_SESSION_FINALIZE_HELD", "FX_TEST_SESSION_FINALIZE_RELEASE", &finalize_holds, "session_finalize held", null);
}

fn hold(
    comptime held_env: []const u8,
    comptime release_env: []const u8,
    count: *std.atomic.Value(u32),
    marker_text: []const u8,
    cancel: ?*const std.atomic.Value(bool),
) void {
    if (comptime build_options.libfx or builtin.is_test) return;
    const held = io_mod.getenvAbsolutePath(held_env) orelse return;
    const release = io_mod.getenvAbsolutePath(release_env) orelse return;
    const n = count.fetchAdd(1, .seq_cst) + 1;
    var marker_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const marker = std.mem.print(&marker_buf, "{s}.{d}", .{ held, n }) catch return;
    var own_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const own_release = std.mem.print(&own_buf, "{s}.{d}", .{ release, n }) catch return;
    // A marker that cannot be written skips the hold; the test that set the
    // controls then fails on the missing marker.
    hold_marker.write(marker, marker_text) catch return;
    const deadline = io_mod.milliTimestamp() + max_hold_ms;
    while (!pathExists(release) and !pathExists(own_release) and
        !(if (cancel) |flag| flag.load(.acquire) else false) and io_mod.milliTimestamp() < deadline)
    {
        io_mod.sleep(std.time.ns_per_ms);
    }
}

fn pathExists(path: []const u8) bool {
    std.Io.Dir.accessAbsolute(io_mod.getIo(), path, .{}) catch return false;
    return true;
}
