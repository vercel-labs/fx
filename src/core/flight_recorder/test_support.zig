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

/// Creates a Unix socket file called `name` in `dir`. macOS refuses mknod for a socket, so there the socket is bound
/// at a short path under /tmp and then moved into `dir`.
pub fn makeSocket(dir: std.Io.Dir, io: std.Io, name: []const u8) !void {
    switch (builtin.target.os.tag) {
        .linux => {
            var path: [256]u8 = @splat(0);
            if (name.len >= path.len) return error.NameTooLong;
            @memcpy(path[0..name.len], name);
            const rc = std.os.linux.mknodat(dir.handle, @ptrCast(&path), std.os.linux.S.IFSOCK | 0o600, 0);
            if (std.os.linux.errno(rc) != .SUCCESS) return error.MakeSocketFailed;
        },
        .macos => {
            var random: [8]u8 = undefined;
            io.random(&random);
            var buf: [64]u8 = undefined;
            const bound_path = try std.mem.print(&buf, "/tmp/fx-test-sock-{x}", .{std.mem.readInt(u64, &random, .little)});
            // The socket is moved out of /tmp on success, so the path is then missing. The removal only tidies a bind that
            // failed part way, and a failure to remove it does not change what the test checks.
            defer std.Io.Dir.cwd().deleteFile(io, bound_path) catch {};
            const address: std.Io.net.UnixAddress = .{ .path = bound_path };
            var server = try address.listen(io, .{});
            server.deinit(io);
            try std.Io.Dir.cwd().rename(bound_path, dir, name, io);
        },
        else => return error.Unsupported,
    }
}

/// Writes `bytes` to a new regular file called `name` in `dir`.
pub fn writeFile(dir: std.Io.Dir, io: std.Io, name: []const u8, bytes: []const u8) !void {
    var file = try dir.createFile(io, name, .{
        .read = true,
        .truncate = true,
        .exclusive = false,
        .permissions = .fromMode(0o600),
    });
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}

const probe_file_name = "mode-probe";

/// True when the mode bits of `name` refuse this process: a read open fails with AccessDenied or PermissionDenied. Root
/// and CAP_DAC_OVERRIDE ignore the bits, so a test that needs a refusal skips when this is false.
pub fn fileModeRefuses(dir: std.Io.Dir, io: std.Io, name: []const u8) !bool {
    var file = dir.openFile(io, name, .{}) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return true,
        else => |e| return e,
    };
    file.close(io);
    return false;
}

/// True when the mode bits of `dir` refuse this process: creating a file in it fails with AccessDenied or
/// PermissionDenied. Root and CAP_DAC_OVERRIDE ignore the bits, so a test that needs a refusal skips when this is false.
pub fn dirModeRefuses(dir: std.Io.Dir, io: std.Io) !bool {
    var file = dir.createFile(io, probe_file_name, .{ .exclusive = true, .permissions = .fromMode(0o600) }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return true,
        else => |e| return e,
    };
    file.close(io);
    try dir.deleteFile(io, probe_file_name);
    return false;
}

/// Expects the file `name` in `dir` to hold exactly `expected`. A link named `name` is followed, so use this on the
/// file a link points at, to show that the file was never changed.
pub fn expectFileBytes(dir: std.Io.Dir, io: std.Io, name: []const u8, expected: []const u8) !void {
    var file = try dir.openFile(io, name, .{});
    defer file.close(io);
    var buf: [1024]u8 = undefined;
    const n = try file.readPositionalAll(io, &buf, 0);
    try testing.expectEqualStrings(expected, buf[0..n]);
}

/// The result of a worker that a test waits for, whose value has type `Code`. The worker calls `finish` once. The test
/// calls `wait`, which blocks on a semaphore until `finish` posts it or the timeout passes, so a worker that never
/// finishes fails the test with `error.TimedOut` instead of hanging it. The value is written before the post and read
/// after the wait, and the semaphore orders the two.
pub fn Outcome(comptime Code: type) type {
    return struct {
        done: std.Io.Semaphore = .{},
        value: Code = undefined,

        pub fn finish(self: *@This(), io: std.Io, value: Code) void {
            self.value = value;
            self.done.post(io);
        }

        pub fn wait(self: *@This(), io: std.Io, timeout_ms: i64) !Code {
            self.done.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake } }) catch |err| switch (err) {
                error.Timeout => return error.TimedOut,
                else => |e| return e,
            };
            return self.value;
        }
    };
}
