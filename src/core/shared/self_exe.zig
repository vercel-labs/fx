const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("io.zig");
const debug_trace = @import("debug_trace.zig");

const Allocator = std.mem.Allocator;

const linux_self_exe = "/proc/self/exe";

/// Returns an owned path that re-execs this process. Linux uses
/// `/proc/self/exe` so replacing the on-disk binary does not break later spawns.
pub fn pathForReexec(alloc: Allocator) ![]u8 {
    if (try testProductExe(alloc)) |path| return path;
    return productionPathForReexec(alloc);
}

fn productionPathForReexec(alloc: Allocator) ![]u8 {
    if (comptime builtin.target.os.tag == .linux) return alloc.dupe(u8, linux_self_exe);
    return std.process.executablePathAlloc(io_mod.getIo(), alloc);
}

/// Returns an owned path another process can use to launch fx. Linux prefers
/// the on-disk path, falling back to `/proc/<pid>/exe` after replacement.
pub fn pathForPeerReexec(alloc: Allocator) ![]u8 {
    if (try testProductExe(alloc)) |path| return path;
    return productionPathForPeerReexec(alloc);
}

/// The path every program and hook that fx starts gets as `FX_BIN`, so it
/// reaches this same build: `pathForPeerReexec`, resolved on first use and
/// kept for the life of the process. Null when fx cannot name its own
/// executable, and on WASI, which starts no programs.
pub fn programPath() ?[]const u8 {
    if (comptime builtin.target.os.tag == .wasi) return null;
    const io = io_mod.getIo();
    program_path.mutex.lockUncancelable(io);
    defer program_path.mutex.unlock(io);
    if (!program_path.resolved) {
        program_path.resolved = true;
        var fixed = std.heap.FixedBufferAllocator.init(&program_path.buffer);
        if (pathForPeerReexec(fixed.allocator())) |path| {
            program_path.path = path;
        } else |err| {
            debug_trace.logf("self_exe", "no path for programs reason={s}", .{@errorName(err)});
        }
    }
    return program_path.path;
}

/// `programPath`'s value, resolved once and then only read.
var program_path: struct {
    mutex: std.Io.Mutex = .init,
    resolved: bool = false,
    path: ?[]const u8 = null,
    // pathForPeerReexec allocates two copies of the path, so twice the path size fits any path fx can hold.
    buffer: [2 * std.Io.Dir.max_path_bytes]u8 = undefined,
} = .{};

fn productionPathForPeerReexec(alloc: Allocator) ![]u8 {
    if (comptime builtin.target.os.tag == .linux) {
        const pid = std.c.getpid();
        if (std.process.executablePathAlloc(io_mod.getIo(), alloc)) |resolved| {
            defer alloc.free(resolved);
            if (onDiskPathIsExecutable(resolved)) return alloc.dupe(u8, resolved);
            debug_trace.logf(
                "self_exe",
                "peer re-exec falling back to /proc/{d}/exe on-disk={s}",
                .{ pid, resolved },
            );
        } else |err| {
            debug_trace.logf(
                "self_exe",
                "peer re-exec falling back to /proc/{d}/exe reason={s}",
                .{ pid, @errorName(err) },
            );
        }
        return alloc.print("/proc/{d}/exe", .{pid});
    }
    const path_z = try std.process.executablePathAlloc(io_mod.getIo(), alloc);
    defer alloc.free(path_z);
    return alloc.dupe(u8, path_z);
}

/// The fx installed where this one started, in `out`: the path a command
/// that runs fx should name, or a restart into the installed build should
/// start. Unlike `pathForPeerReexec`, which keeps this build, it names
/// whatever is installed at the path now.
pub fn installedPath(out: []u8) std.process.ExecutablePathError![]const u8 {
    const len = try std.process.executablePath(io_mod.getIo(), out);
    return withoutDeletedSuffix(out[0..len]);
}

/// `installedPath`, owned by the caller.
pub fn installedPathAlloc(alloc: Allocator) (std.process.ExecutablePathError || Allocator.Error)![]u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    return alloc.dupe(u8, try installedPath(&buf));
}

const linux_deleted_suffix = " (deleted)";

/// Once an update renamed the new fx over this one's file, Linux names this
/// one "<path> (deleted)", and `<path>` names the new fx. A binary whose own
/// name ends that way keeps it: the file at the whole path is this one.
fn withoutDeletedSuffix(path: []const u8) []const u8 {
    if (comptime builtin.target.os.tag != .linux) return path;
    if (!std.mem.endsWith(u8, path, linux_deleted_suffix)) return path;
    if (sameFile(path, linux_self_exe) catch false) return path;
    return path[0 .. path.len - linux_deleted_suffix.len];
}

fn onDiskPathIsExecutable(path: []const u8) bool {
    if (!std.Io.Dir.path.isAbsolute(path)) return false;
    var file = std.Io.Dir.cwd().openFile(io_mod.getIo(), path, .{}) catch return false;
    file.close(io_mod.getIo());
    return true;
}

fn sameFile(left: []const u8, right: []const u8) !bool {
    var left_file = try std.Io.Dir.cwd().openFile(io_mod.getIo(), left, .{});
    defer left_file.close(io_mod.getIo());
    var right_file = try std.Io.Dir.cwd().openFile(io_mod.getIo(), right, .{});
    defer right_file.close(io_mod.getIo());
    const left_stat = try left_file.stat(io_mod.getIo());
    const right_stat = try right_file.stat(io_mod.getIo());
    return left_stat.inode == right_stat.inode;
}

/// For a test that needs the installed fx binary. `zig build test` installs it first, and
/// `zig build install-test` does not, so the test says what to build instead of failing on
/// a missing file.
pub fn requireInstalledForTest() !void {
    if (comptime !builtin.is_test) return;
    const path = @import("test_paths").product_exe;
    var file = std.Io.Dir.cwd().openFile(io_mod.getIo(), path, .{}) catch |err| {
        std.debug.print("build fx first: run `zig build` (no fx binary at {s}: {s})\n", .{ path, @errorName(err) });
        return err;
    };
    file.close(io_mod.getIo());
}

/// Returns an owned absolute path to the installed fx binary that
/// `zig build test` launches, or null outside tests.
fn testProductExe(alloc: Allocator) !?[]u8 {
    if (comptime !builtin.is_test) return null;
    return try io_mod.realpathAlloc(alloc, @import("test_paths").product_exe);
}

test "programs get one absolute path to fx, the same on every call" {
    try requireInstalledForTest();
    const first = programPath() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.Io.Dir.path.isAbsolute(first));
    const expected = try pathForPeerReexec(std.testing.allocator);
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, first);
    // Resolved once: a later call returns the same bytes, not a new copy.
    try std.testing.expectEqual(first.ptr, programPath().?.ptr);
}

test "linux re-exec paths name the live inode, not the replaced on-disk file" {
    if (builtin.target.os.tag != .linux) return;
    const alloc = std.testing.allocator;

    // Bypass the test override to cover the Linux production branch.
    const same_process = try productionPathForReexec(alloc);
    defer alloc.free(same_process);
    try std.testing.expectEqualStrings(linux_self_exe, same_process);

    const peer = try productionPathForPeerReexec(alloc);
    defer alloc.free(peer);

    const resolved = std.process.executablePathAlloc(io_mod.getIo(), alloc) catch null;
    defer if (resolved) |owned| alloc.free(owned);
    if (resolved) |on_disk| {
        try std.testing.expect(!std.mem.eql(u8, on_disk, same_process));
        try std.testing.expect(try sameFile(same_process, on_disk));
        if (onDiskPathIsExecutable(on_disk)) {
            try std.testing.expectEqualStrings(on_disk, peer);
        } else {
            const expected_peer = try alloc.print("/proc/{d}/exe", .{std.c.getpid()});
            defer alloc.free(expected_peer);
            try std.testing.expectEqualStrings(expected_peer, peer);
        }
    }
}

test "peer re-exec path prefers a name that outlives this process" {
    if (builtin.target.os.tag != .linux) return;
    const alloc = std.testing.allocator;
    const path = try productionPathForPeerReexec(alloc);
    defer alloc.free(path);
    // Fall back to procfs only after the durable on-disk name disappears.
    if (std.mem.startsWith(u8, path, "/proc/")) {
        const resolved = std.process.executablePathAlloc(io_mod.getIo(), alloc) catch return;
        defer alloc.free(resolved);
        try std.testing.expect(!onDiskPathIsExecutable(resolved));
        return;
    }
    try std.testing.expect(onDiskPathIsExecutable(path));
}

test "on-disk probe rejects a replaced binary so the peer path falls back" {
    if (builtin.target.os.tag != .linux) return;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir_path);
    const victim = try std.Io.Dir.path.join(alloc, &.{ dir_path, "fx-probe" });
    defer alloc.free(victim);

    {
        var file = try std.Io.Dir.cwd().createFile(io_mod.getIo(), victim, .{});
        file.close(io_mod.getIo());
    }
    try std.testing.expect(onDiskPathIsExecutable(victim));

    try std.Io.Dir.cwd().deleteFile(io_mod.getIo(), victim);
    try std.testing.expect(!onDiskPathIsExecutable(victim));

    // Peer paths must be absolute.
    try std.testing.expect(!onDiskPathIsExecutable("fx"));
}

test "the installed path is this fx's own, with no deleted mark" {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try installedPath(&buf);
    try std.testing.expect(std.Io.Dir.path.isAbsolute(path));
    try std.testing.expect(!std.mem.endsWith(u8, path, linux_deleted_suffix));
    const owned = try installedPathAlloc(std.testing.allocator);
    defer std.testing.allocator.free(owned);
    try std.testing.expectEqualStrings(path, owned);
}

test "a path that Linux marks deleted names the fx installed there, unless that file is this one" {
    if (builtin.target.os.tag != .linux) return;
    const alloc = std.testing.allocator;
    try std.testing.expectEqualStrings("/opt/fx/bin/fx", withoutDeletedSuffix("/opt/fx/bin/fx"));
    try std.testing.expectEqualStrings("/no/such/fx", withoutDeletedSuffix("/no/such/fx (deleted)"));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir_path);
    // Another file that happens to have the name: the mark is the kernel's.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "other (deleted)", .data = "" });
    const other = try std.Io.Dir.path.join(alloc, &.{ dir_path, "other (deleted)" });
    defer alloc.free(other);
    try std.testing.expectEqualStrings(other[0 .. other.len - linux_deleted_suffix.len], withoutDeletedSuffix(other));
    // A binary whose own name ends that way: the file at the whole path is this one.
    const running = try std.process.executablePathAlloc(io_mod.getIo(), alloc);
    defer alloc.free(running);
    try tmp.dir.symLink(std.testing.io, running, "fx (deleted)", .{});
    const own = try std.Io.Dir.path.join(alloc, &.{ dir_path, "fx (deleted)" });
    defer alloc.free(own);
    try std.testing.expectEqualStrings(own, withoutDeletedSuffix(own));
}
