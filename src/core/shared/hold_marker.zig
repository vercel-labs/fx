//! The marker file a test hold writes to tell its test that fx is held there.
//! A hold reads the marker's path from the environment, so the marker is
//! always a new file. fx never opens what already sits at that path: opening
//! a FIFO for writing would block fx until something reads it, and a stale
//! file or a symlink would be written through.
const std = @import("std");
const io_mod = @import("io.zig");

const private_file_permissions = std.Io.File.Permissions.fromMode(0o600);

/// The longest a test hold waits for its release file.
pub const max_hold_ms = 60_000;

/// Creates `path` with owner-only permissions, writes `contents`, and syncs
/// it. Fails with `error.PathAlreadyExists` when anything is at `path`.
pub fn write(path: []const u8, contents: []const u8) !void {
    var file = try std.Io.Dir.createFileAbsolute(io_mod.getIo(), path, .{
        .exclusive = true,
        .truncate = false,
        .permissions = private_file_permissions,
    });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), contents);
    try file.sync(io_mod.getIo());
}

/// Whether a hold's release file exists at absolute `path`.
pub fn pathExists(path: []const u8) bool {
    std.Io.Dir.accessAbsolute(io_mod.getIo(), path, .{}) catch return false;
    return true;
}

/// Writes `held` with `contents`, then waits until `release` exists, for at
/// most `max_hold_ms`. A marker that cannot be written skips the hold; the
/// test that set the controls then fails on the missing marker.
pub fn waitUntilRelease(held: []const u8, release: []const u8, contents: []const u8) void {
    write(held, contents) catch return;
    const deadline = io_mod.milliTimestamp() + max_hold_ms;
    // The release is a file the test writes from its own process, which gives
    // fx no event to wait on, so the hold looks for it each millisecond.
    while (!pathExists(release) and io_mod.milliTimestamp() < deadline) {
        io_mod.sleep(std.time.ns_per_ms);
    }
}

/// Writes `<held>.<n>` with the text `fmt` makes, for the n-th hold counted
/// in `counter`, then waits until `<release>` or `<release>.<n>` exists, for
/// at most `max_hold_ms`.
pub fn holdNumbered(counter: *std.atomic.Value(u32), held: []const u8, release: []const u8, comptime fmt: []const u8, args: anytype) void {
    const n = counter.fetchAdd(1, .seq_cst) + 1;
    var marker_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const marker = std.mem.print(&marker_buf, "{s}.{d}", .{ held, n }) catch return;
    var own_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const own_release = std.mem.print(&own_buf, "{s}.{d}", .{ release, n }) catch return;
    var contents_buf: [256]u8 = undefined;
    const contents = std.mem.print(&contents_buf, fmt, args) catch return;
    write(marker, contents) catch return;
    const deadline = io_mod.milliTimestamp() + max_hold_ms;
    while (!pathExists(release) and !pathExists(own_release) and io_mod.milliTimestamp() < deadline) {
        io_mod.sleep(std.time.ns_per_ms);
    }
}

/// Per-instance non-blocking gate that stays active until a release file
/// appears, the caller disables it, or `max_hold_ms` elapses.
pub const ReleaseHold = struct {
    state: State = .uninitialized,
    deadline_ms: i64 = 0,
    traced: bool = false,

    pub const State = enum {
        uninitialized,
        disabled,
        active,
    };

    /// Evaluates and lazily arms the hold, disabling it permanently when opt-in
    /// is absent, the deadline has elapsed, or `existsFn` reports the release file.
    pub fn shouldHoldWith(
        self: *ReleaseHold,
        release_path: ?[]const u8,
        has_test_gateway: bool,
        now_ms: i64,
        existsFn: *const fn ([]const u8) bool,
    ) bool {
        if (self.state == .disabled) return false;
        const path = if (has_test_gateway) release_path orelse {
            self.state = .disabled;
            return false;
        } else {
            self.state = .disabled;
            return false;
        };
        if (self.state == .uninitialized) {
            self.state = .active;
            self.deadline_ms = now_ms + max_hold_ms;
        }
        if (now_ms >= self.deadline_ms or existsFn(path)) {
            self.state = .disabled;
            return false;
        }
        return true;
    }

    /// Returns true once per active hold so callers trace entering the hold
    /// without emitting a duplicate trace line on every poll while held.
    pub fn claimHoldTrace(self: *ReleaseHold) bool {
        if (self.state != .active or self.traced) return false;
        self.traced = true;
        return true;
    }
};

test "a hold marker is never opened where a FIFO already sits" {
    const fifo_c = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(dir);
    const fifo = try std.Io.Dir.path.joinZ(std.testing.allocator, &.{ dir, "held" });
    defer std.testing.allocator.free(fifo);
    try std.testing.expectEqual(@as(c_int, 0), fifo_c.mkfifo(fifo, 0o600));
    // With a reader open, an open of the FIFO for writing returns instead of
    // blocking, so an open that does not refuse the FIFO fails this test
    // instead of hanging it.
    const reader = std.c.open(fifo, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true });
    try std.testing.expect(reader >= 0);
    defer _ = std.c.close(reader);

    try std.testing.expectError(error.PathAlreadyExists, write(fifo, "held"));
    var unread: [8]u8 = undefined;
    try std.testing.expect(std.c.read(reader, &unread, unread.len) <= 0);
}

test "a hold marker is written once and then refused" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(dir);
    const marker = try std.Io.Dir.path.join(std.testing.allocator, &.{ dir, "held.1" });
    defer std.testing.allocator.free(marker);

    try write(marker, "first");
    try std.testing.expectError(error.PathAlreadyExists, write(marker, "second"));
    var buffer: [16]u8 = undefined;
    try std.testing.expectEqualStrings("first", try tmp.dir.readFile(std.testing.io, "held.1", &buffer));
}
