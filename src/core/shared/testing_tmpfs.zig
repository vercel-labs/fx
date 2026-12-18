//! Test support: a folder on tmpfs (`/dev/shm`), where a file keeps any
//! modification time a test gives it, also one far outside what a disk file
//! system stores, such as 10^16 seconds before or after 1970.

const std = @import("std");

/// A fresh folder under `/dev/shm`, removed with everything in it by `deinit`.
pub const TmpfsDir = struct {
    dir: std.Io.Dir,
    /// The folder's absolute path, which the folder owns.
    path: []u8,

    /// Makes a fresh folder whose name starts with `prefix`. Skips the test
    /// where the machine has no `/dev/shm`, as on macOS.
    pub fn make(alloc: std.mem.Allocator, io: std.Io, prefix: []const u8) !TmpfsDir {
        var shm = std.Io.Dir.openDirAbsolute(io, "/dev/shm", .{}) catch return error.SkipZigTest;
        defer shm.close(io);
        var random_bytes: [8]u8 = undefined;
        io.random(&random_bytes);
        const hex = std.fmt.bytesToHex(random_bytes, .lower);
        const path = try std.mem.concat(alloc, u8, &.{ "/dev/shm/", prefix, "-", &hex });
        errdefer alloc.free(path);
        const name = path["/dev/shm/".len..];
        shm.createDir(io, name, .default_dir) catch return error.SkipZigTest;
        // Cleanup on a failed open: the test already fails with that error.
        errdefer shm.deleteTree(io, name) catch {};
        return .{ .dir = try shm.openDir(io, name, .{ .iterate = true }), .path = path };
    }

    pub fn deinit(self: *TmpfsDir, alloc: std.mem.Allocator, io: std.Io) void {
        self.dir.close(io);
        // A defer cannot return the error; a folder left here holds only the test's small files.
        if (std.Io.Dir.openDirAbsolute(io, "/dev/shm", .{})) |shm| {
            var parent = shm;
            defer parent.close(io);
            // A folder left on tmpfs goes away at the next reboot.
            parent.deleteTree(io, self.path["/dev/shm/".len..]) catch {};
        } else |_| {}
        alloc.free(self.path);
    }

    /// Sets the access and modification times of `sub_path`, a file or a
    /// folder, to `ns` nanoseconds after 1970. Skips the test when the file
    /// system keeps another time, as one that clamps it does.
    pub fn setTimes(self: TmpfsDir, io: std.Io, sub_path: []const u8, ns: i96) !void {
        const at: std.Io.Timestamp = .{ .nanoseconds = ns };
        try self.dir.setTimestamps(io, sub_path, .{
            .follow_symlinks = false,
            .access_timestamp = .{ .new = at },
            .modify_timestamp = .{ .new = at },
        });
        const kept = try self.dir.statFile(io, sub_path, .{ .follow_symlinks = false });
        if (kept.mtime.nanoseconds != ns) return error.SkipZigTest;
    }
};

/// 10^16 seconds after 1970, in nanoseconds: a time a file system can report,
/// whose milliseconds do not fit an `i64`.
pub const far_future_ns: i96 = @as(i96, 10_000_000_000_000_000) * std.time.ns_per_s;
/// 10^16 seconds before 1970, in nanoseconds.
pub const far_past_ns: i96 = -far_future_ns;
