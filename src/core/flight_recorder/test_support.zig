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

/// The result of a worker that a test waits for. The worker calls `finish` once. The test calls `wait`, which blocks on
/// a semaphore until `finish` posts it or the timeout passes, so a worker that never finishes fails the test with
/// `error.TimedOut` instead of hanging it. The value is written before the post and read after the wait, and the
/// semaphore orders the two.
pub const Outcome = struct {
    done: std.Io.Semaphore = .{},
    value: u8 = 0,

    pub fn finish(self: *Outcome, io: std.Io, value: u8) void {
        self.value = value;
        self.done.post(io);
    }

    pub fn wait(self: *Outcome, io: std.Io, timeout_ms: i64) !u8 {
        self.done.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => return error.TimedOut,
            else => |e| return e,
        };
        return self.value;
    }
};
