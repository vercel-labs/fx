//! Test helper: watches the file calls of a scan or grep and checks the
//! cloud-file policy of the thread that makes each one.
const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("io.zig");
pub const is_macos = builtin.target.os.tag == .macos;

extern "c" fn getiopolicy_np(t: c_int, s: c_int) c_int;
extern "c" fn setiopolicy_np(t: c_int, s: c_int, p: c_int) c_int;

pub fn threadPolicy() c_int {
    return if (is_macos) getiopolicy_np(3, 1) else -1;
}

pub fn processPolicy() c_int {
    return if (is_macos) getiopolicy_np(3, 0) else -1;
}

pub fn setThreadPolicy(p: c_int) c_int {
    const old = threadPolicy();
    if (is_macos) _ = setiopolicy_np(3, 1, p);
    return old;
}

/// Fails like a path below a cloud folder does on macOS.
pub fn failCloudStat(path: []const u8) std.Io.Dir.StatFileError!void {
    if (std.mem.find(u8, path, "/cloud") != null or std.mem.startsWith(u8, path, "cloud") or std.mem.find(u8, path, ".gitignore") != null) return error.Unexpected;
}

pub const Probe = struct {
    pub var helpers: std.atomic.Value(usize) = .init(0);
    pub var bad: std.atomic.Value(bool) = .init(false);
    var expected: c_int = 1;
    var main_thread: usize = 0;
    var process_before: c_int = -1;

    pub fn start(expected_policy: c_int) void {
        helpers.store(0, .seq_cst);
        bad.store(false, .seq_cst);
        expected = expected_policy;
        main_thread = std.Thread.getCurrentId();
        process_before = processPolicy();
        io_mod.stat_check_for_test = &check;
    }

    pub fn stop() void {
        io_mod.stat_check_for_test = null;
    }

    fn check(_: []const u8) std.Io.Dir.StatFileError!void {
        if (std.Thread.getCurrentId() != main_thread) _ = helpers.fetchAdd(1, .seq_cst);
        if (is_macos and (threadPolicy() != expected or processPolicy() != process_before)) bad.store(true, .seq_cst);
    }

    pub fn verify(need_helpers: bool) !void {
        if (need_helpers) try std.testing.expect(helpers.load(.seq_cst) > 0);
        try std.testing.expect(!bad.load(.seq_cst));
    }
};
