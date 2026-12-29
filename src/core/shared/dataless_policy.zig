//! macOS file policy for a file or folder that is only in cloud storage.
//! By default a call that needs its content waits for the download, which may
//! never finish. A thread that runs tools turns that wait off, so the call
//! fails at once.
const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("debug_trace.zig");
const io_mod = @import("io.zig");

pub const supported = builtin.target.os.tag == .macos;
pub const unavailable_text = "not downloaded from cloud storage (such as iCloud); ask the person to download it";
/// Ends the text of a path lookup that failed with an error macOS also gives
/// for a file that is only in cloud storage.
pub const lookup_hint = " may be in cloud storage (such as iCloud) and not downloaded; if so, ask the person to download it.";
/// The reason that the person reads in the failed call's row.
pub const row_reason = "may be only in cloud storage, such as iCloud";

const c = if (supported) struct {
    extern "c" fn getiopolicy_np(iotype: c_int, scope: c_int) c_int;
    extern "c" fn setiopolicy_np(iotype: c_int, scope: c_int, policy: c_int) c_int;
} else struct {};
const policy_type: c_int = 3;
const scope_thread: c_int = 1;
const materialize_off: c_int = 1;
const SF_DATALESS: u32 = 0x40000000;
var refusal_traced = std.atomic.Value(bool).init(false);

fn traceRefusal() void {
    if (!refusal_traced.swap(true, .acq_rel)) debug_trace.logf("core", "event=dataless_policy_unavailable", .{});
}

/// A saved thread policy value. Thread scope only: macOS otherwise waits for a
/// download, and child processes keep the default.
pub const Guard = struct {
    saved: ?c_int = null,

    pub fn restore(self: Guard) void {
        if (comptime supported) {
            if (self.saved) |saved| _ = c.setiopolicy_np(policy_type, scope_thread, saved);
        }
    }
};

/// This thread's own value, or null when macOS does not give one.
pub fn threadValue() ?i32 {
    if (comptime supported) {
        const value = c.getiopolicy_np(policy_type, scope_thread);
        if (value >= 0) return value;
        traceRefusal();
    }
    return null;
}

/// Turns off materialization waits on this thread, saving its old value.
pub fn off() Guard {
    return if (comptime supported) set(materialize_off) else .{};
}

/// Copies another thread's policy to this thread, saving this thread's old value.
pub fn adopt(value: ?i32) Guard {
    return if (comptime supported) set(value orelse return .{}) else .{};
}

fn set(wanted: c_int) Guard {
    if (comptime supported) {
        const saved = threadValue() orelse return .{};
        if (saved == wanted) return .{};
        if (c.setiopolicy_np(policy_type, scope_thread, wanted) < 0) {
            traceRefusal();
            return .{};
        }
        return .{ .saved = saved };
    }
    return .{};
}

/// Call it only after a read failed: it costs one fstat.
pub fn handleIsDataless(file: std.Io.File) bool {
    if (comptime supported) {
        var st: std.c.Stat = undefined;
        if (std.c.fstat(file.handle, &st) != 0) return false;
        return st.flags & SF_DATALESS != 0;
    }
    return false;
}

/// Call it only after a call on `path` failed. Below a cloud folder every stat
/// fails with an errno that Zig reports as `error.Unexpected`.
pub fn pathFailedOnCloudStorage(path: []const u8) bool {
    if (comptime supported) {
        const st = io_mod.posixStat(io_mod.getIo(), std.Io.Dir.cwd().handle, path, false) catch |err| return err == error.Unexpected;
        return st.flags & SF_DATALESS != 0;
    }
    return false;
}

/// Whether `path`, or a folder above it, is not downloaded. One stat that never
/// waits, and no call outside macOS.
pub fn pathIsOnlyInCloud(path: []const u8) bool {
    const policy = off();
    defer policy.restore();
    return pathFailedOnCloudStorage(path);
}

test "dataless policy restores the saved thread value" {
    if (comptime !supported) return error.SkipZigTest;
    const original = c.getiopolicy_np(policy_type, scope_thread);
    defer _ = c.setiopolicy_np(policy_type, scope_thread, original);
    for ([_]c_int{ 0, 2 }) |value| {
        _ = c.setiopolicy_np(policy_type, scope_thread, value);
        const guard = off();
        try std.testing.expectEqual(@as(c_int, materialize_off), c.getiopolicy_np(policy_type, scope_thread));
        guard.restore();
        try std.testing.expectEqual(value, c.getiopolicy_np(policy_type, scope_thread));
    }
}

test "nested dataless policy guards keep the outer value" {
    if (comptime !supported) return error.SkipZigTest;
    const original = c.getiopolicy_np(policy_type, scope_thread);
    defer _ = c.setiopolicy_np(policy_type, scope_thread, original);
    _ = c.setiopolicy_np(policy_type, scope_thread, 0);
    const outer = off();
    const inner = off();
    try std.testing.expectEqual(@as(c_int, materialize_off), c.getiopolicy_np(policy_type, scope_thread));
    inner.restore();
    try std.testing.expectEqual(@as(c_int, materialize_off), c.getiopolicy_np(policy_type, scope_thread));
    outer.restore();
    try std.testing.expectEqual(@as(c_int, 0), c.getiopolicy_np(policy_type, scope_thread));
}

test "dataless policy adopt keeps the process value and restores the thread value" {
    if (comptime !supported) return error.SkipZigTest;
    const original = c.getiopolicy_np(policy_type, scope_thread);
    defer _ = c.setiopolicy_np(policy_type, scope_thread, original);
    const process_value = c.getiopolicy_np(policy_type, 0);
    _ = c.setiopolicy_np(policy_type, scope_thread, 0);
    const guard = adopt(@intCast(materialize_off));
    try std.testing.expectEqual(@as(c_int, materialize_off), c.getiopolicy_np(policy_type, scope_thread));
    try std.testing.expectEqual(process_value, c.getiopolicy_np(policy_type, 0));
    guard.restore();
    try std.testing.expectEqual(@as(c_int, 0), c.getiopolicy_np(policy_type, scope_thread));
    try std.testing.expectEqual(process_value, c.getiopolicy_np(policy_type, 0));
}

test "pathFailedOnCloudStorage ignores a stale errno" {
    if (comptime !supported) return error.SkipZigTest;
    std.c._errno().* = 11;
    try std.testing.expect(!pathFailedOnCloudStorage("/"));
    try std.testing.expect(!pathFailedOnCloudStorage("/no-such-dataless-path"));
}
