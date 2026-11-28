//! Test helpers for the flight recorder tests. Only test blocks import this file.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;

extern "c" fn mkfifoat(fd: c_int, path: [*:0]const u8, mode: std.c.mode_t) c_int;

/// Creates a named pipe called `name` in `dir`, so a test can put a non-regular file where a segment or the summary
/// goes.
pub fn makeFifo(dir: std.Io.Dir, name: []const u8) !void {
    var path: [256]u8 = @splat(0);
    if (name.len >= path.len) return error.NameTooLong;
    @memcpy(path[0..name.len], name);
    switch (builtin.target.os.tag) {
        .linux => {
            const rc = std.os.linux.mknodat(dir.handle, @ptrCast(&path), std.os.linux.S.IFIFO | 0o600, 0);
            if (std.os.linux.errno(rc) != .SUCCESS) return error.MakeFifoFailed;
        },
        .macos => {
            if (mkfifoat(dir.handle, @ptrCast(&path), 0o600) != 0) return error.MakeFifoFailed;
        },
        else => return error.Unsupported,
    }
}

/// Waits up to `timeout_ms` for a worker to store a nonzero state, so a worker that waits forever fails the test with
/// `error.TimedOut` instead of hanging it.
pub fn awaitState(state: *const std.atomic.Value(u8), timeout_ms: u64) !u8 {
    var waited: u64 = 0;
    while (waited < timeout_ms) : (waited += 10) {
        const value = state.load(.acquire);
        if (value != 0) return value;
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.TimedOut;
}
