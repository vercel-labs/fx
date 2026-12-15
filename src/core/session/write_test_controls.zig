//! A test control for writes of one session that run at the same time. With
//! `FX_TEST_SESSION_WRITE_HELD` and `FX_TEST_SESSION_WRITE_RELEASE` set, a
//! write that has compactor records due (D50) writes `<held>.<n>` for the
//! n-th such write in the process, holding how many records it took, then
//! waits until `<release>` or
//! `<release>.<n>` exists, for at most a minute. A test then knows how many
//! writes took the due records, and when to let them go
//! (`tests/e2e/gateway-stream-lifecycle.test.ts`, "a compaction commit while
//! a subagent finishes lists each record once";
//! `tests/tla/drivers/session/write.test.ts`). The cancel mark has three
//! more (`noteCancelMarkSynced`, `cancelMarkDeferred`, and `holdCancelScan`
//! for inline tests), a failed tool-call write one (`toolCallsWriteFails`),
//! a failed accepted-input write one (`inputAcceptedWriteFails`), and one
//! for a worker that refuses typed prompts (`workerRefusesPrompts`). Only
//! tests set the controls, so the libfx artifacts leave them out.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const io_mod = @import("../shared/io.zig");
const hold_marker = @import("../shared/hold_marker.zig");

const max_hold_ms = 60_000;

var holds = std.atomic.Value(u32).init(0);

/// Test builds only: an inline test sets it to hold a write where it took
/// its due records, in place of the file controls.
pub var test_hold: if (builtin.is_test) ?*const fn (count: usize) void else void = if (builtin.is_test) null else {};

/// Test builds only: an inline test sets it to inspect every batch sent by
/// `Session.write`. `events_ptr` points to `len` `sm.Event` values when `len > 0`.
pub var test_write_sink: if (builtin.is_test) ?*const fn (events_ptr: ?*const anyopaque, len: usize) void else void = if (builtin.is_test) null else {};

/// Test builds only: an inline test sets it to hold the cancel marker's scan
/// where it reached an open turn, before it writes that turn's mark.
pub var test_cancel_scan_hold: if (builtin.is_test) ?*const fn () void else void = if (builtin.is_test) null else {};

/// Called by the cancel marker's scan for each open turn it reached, before
/// it writes the turn's mark.
pub fn holdCancelScan() void {
    if (comptime !builtin.is_test) return;
    if (test_cancel_scan_hold) |hold| hold();
}

/// Called by `Session.write` with the batch passed to the session manager.
pub fn recordWriteBatch(events: anytype) void {
    if (comptime build_options.libfx) return;
    if (builtin.is_test) {
        if (test_write_sink) |sink| sink(if (events.len > 0) @ptrCast(events.ptr) else null, events.len);
    }
}

/// Called by a write that took `count` due records, before it appends them.
pub fn holdDueRecords(count: usize) void {
    if (comptime build_options.libfx) return;
    if (builtin.is_test) {
        if (test_hold) |hold| hold(count);
        return;
    }
    const held = io_mod.getenvAbsolutePath("FX_TEST_SESSION_WRITE_HELD") orelse return;
    const release = io_mod.getenvAbsolutePath("FX_TEST_SESSION_WRITE_RELEASE") orelse return;
    const n = holds.fetchAdd(1, .seq_cst) + 1;
    var marker_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const marker = std.mem.print(&marker_buf, "{s}.{d}", .{ held, n }) catch return;
    var own_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const own_release = std.mem.print(&own_buf, "{s}.{d}", .{ release, n }) catch return;
    var count_buf: [32]u8 = undefined;
    const contents = std.mem.print(&count_buf, "records_due count={d}", .{count}) catch return;
    hold_marker.write(marker, contents) catch return;
    const deadline = io_mod.milliTimestamp() + max_hold_ms;
    while (!pathExists(release) and !pathExists(own_release) and io_mod.milliTimestamp() < deadline) {
        io_mod.sleep(std.time.ns_per_ms);
    }
}

/// Called by the cancel marker after a turn's cancel mark is synced (D108).
/// With `FX_TEST_CANCEL_MARK_SYNCED` set, writes that file, so a test can
/// end fx in the moment after the sync and before the turn's own end.
pub fn noteCancelMarkSynced() void {
    if (comptime build_options.libfx or builtin.is_test) return;
    const path = io_mod.getenvAbsolutePath("FX_TEST_CANCEL_MARK_SYNCED") orelse return;
    // A test that finds no file fails on its own wait.
    hold_marker.write(path, "cancel_mark_synced") catch {};
}

/// With `FX_TEST_CANCEL_MARK_DEFERRED=1`, the cancel marker leaves every mark
/// to the close, so a test can close fx between the cancel and its mark.
pub fn cancelMarkDeferred() bool {
    if (comptime build_options.libfx or builtin.is_test) return false;
    const value = io_mod.getenv("FX_TEST_CANCEL_MARK_DEFERRED") orelse return false;
    return std.mem.eql(u8, value, "1");
}

/// With `FX_TEST_SESSION_TOOL_CALLS_FAIL=1`, every write of a turn's
/// running tool calls fails as a full disk fails it, so a test can show that
/// no tool runs without its saved intent (`tests/e2e/cli.test.ts` and
/// `tests/e2e/acp.test.ts`, "a refused tool-call write runs no tool").
pub fn toolCallsWriteFails() bool {
    if (comptime build_options.libfx or builtin.is_test) return false;
    const value = io_mod.getenv("FX_TEST_SESSION_TOOL_CALLS_FAIL") orelse return false;
    return std.mem.eql(u8, value, "1");
}

/// With `FX_TEST_INPUT_ACCEPTED_FAIL` set to an absolute path, each write of
/// a typed prompt's `input_accepted` line fails as a full disk fails it while
/// that file exists, so a test can show that such a prompt stays in the
/// composer and is never sent, then send it once the file is gone
/// (`tests/e2e/tui-hooks.test.ts`, "a prompt fx cannot save stays in the
/// composer, whether it would wait for a hook check or go straight to the
/// worker"; `tests/tla/drivers/session/accepted-input.test.ts`).
pub fn inputAcceptedWriteFails() bool {
    if (comptime build_options.libfx or builtin.is_test) return false;
    const path = io_mod.getenvAbsolutePath("FX_TEST_INPUT_ACCEPTED_FAIL") orelse return false;
    return pathExists(path);
}

/// With `FX_TEST_WORKER_REFUSES_PROMPT` set to an absolute path, the worker
/// refuses each prompt a person typed, as a failed allocation refuses it,
/// while that file exists, so a test can show what becomes of prompts the
/// worker turns away (`tests/e2e/tui-hooks.test.ts`, "prompts the worker
/// refuses after a hook check come back in the composer when the session
/// reopens").
pub fn workerRefusesPrompts() bool {
    if (comptime build_options.libfx or builtin.is_test) return false;
    const path = io_mod.getenvAbsolutePath("FX_TEST_WORKER_REFUSES_PROMPT") orelse return false;
    return pathExists(path);
}

fn pathExists(path: []const u8) bool {
    std.Io.Dir.accessAbsolute(io_mod.getIo(), path, .{}) catch return false;
    return true;
}

test "a test build holds only through its hook" {
    // Without a hook a hold returns at once, and the file controls are
    // never read.
    holdDueRecords(3);
    try std.testing.expectEqual(@as(u32, 0), holds.load(.seq_cst));
}
