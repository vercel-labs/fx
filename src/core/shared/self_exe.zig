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
/// the on-disk path while it names this fx, falling back to `/proc/<pid>/exe`
/// after replacement.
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
            if (onDiskPathIsThisFx(resolved)) return alloc.dupe(u8, resolved);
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

/// Whether the on-disk `path` names this running fx, so a process that starts
/// it runs this same build. Once an update replaced this fx, the path Linux
/// gives ends in " (deleted)" and names nothing, or some other file.
fn onDiskPathIsThisFx(path: []const u8) bool {
    if (!std.Io.Dir.path.isAbsolute(path)) return false;
    return sameFile(path, linux_self_exe) catch false;
}

/// What tells one file from another: the device of its filesystem, its inode
/// there, and whether it is a regular file.
const FileIdentity = struct {
    dev_major: u32,
    dev_minor: u32,
    inode: u64,
    regular: bool,
};

/// Whether two identities name one regular file: the same inode on the same
/// device, since each filesystem numbers its own inodes.
fn sameRegularFile(left: FileIdentity, right: FileIdentity) bool {
    return left.regular and right.regular and left.inode == right.inode and
        left.dev_major == right.dev_major and left.dev_minor == right.dev_minor;
}

/// Whether both paths name one regular file.
fn sameFile(left: []const u8, right: []const u8) !bool {
    return sameRegularFile(try fileIdentity(left), try fileIdentity(right));
}

/// The identity of the file that `path` names, through any symlinks. It looks
/// only at what the path names and never opens it: an open waits forever on a
/// named pipe that no one writes, and fx may run a file that it may not read
/// (mode 0111). Only Linux names fx's own file by such a path.
fn fileIdentity(path: []const u8) !FileIdentity {
    if (comptime builtin.target.os.tag != .linux) return error.Unsupported;
    const linux = std.os.linux;
    var path_z: [std.Io.Dir.max_path_bytes + 1]u8 = undefined;
    if (path.len >= path_z.len) return error.NameTooLong;
    @memcpy(path_z[0..path.len], path);
    path_z[path.len] = 0;
    while (true) {
        var statx = std.mem.zeroes(linux.Statx);
        switch (linux.errno(linux.statx(linux.AT.FDCWD, path_z[0..path.len :0], 0, .{ .TYPE = true, .INO = true }, &statx))) {
            .SUCCESS => {
                if (!statx.mask.TYPE or !statx.mask.INO) return error.Unexpected;
                return .{
                    .dev_major = statx.dev_major,
                    .dev_minor = statx.dev_minor,
                    .inode = statx.ino,
                    .regular = linux.S.ISREG(statx.mode),
                };
            },
            .INTR => {},
            .NOENT, .NOTDIR, .LOOP => return error.FileNotFound,
            .ACCES => return error.AccessDenied,
            .NAMETOOLONG => return error.NameTooLong,
            .NOMEM => return error.SystemResources,
            else => return error.Unexpected,
        }
    }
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
        if (onDiskPathIsThisFx(on_disk)) {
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
        try std.testing.expect(!onDiskPathIsThisFx(resolved));
        return;
    }
    try std.testing.expect(onDiskPathIsThisFx(path));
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

    // A name of this fx's own file.
    const running = try std.process.executablePathAlloc(io_mod.getIo(), alloc);
    defer alloc.free(running);
    try tmp.dir.symLink(std.testing.io, running, "fx-probe", .{});
    try std.testing.expect(onDiskPathIsThisFx(victim));

    // An update puts another file at the name.
    try std.Io.Dir.cwd().deleteFile(io_mod.getIo(), victim);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "fx-probe", .data = "" });
    try std.testing.expect(!onDiskPathIsThisFx(victim));

    try std.Io.Dir.cwd().deleteFile(io_mod.getIo(), victim);
    try std.testing.expect(!onDiskPathIsThisFx(victim));

    // Peer paths must be absolute.
    try std.testing.expect(!onDiskPathIsThisFx("fx"));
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

test "a binary named with the mark that an update replaced loses only the kernel's mark" {
    if (builtin.target.os.tag != .linux) return;
    const alloc = std.testing.allocator;
    try std.testing.expectEqualStrings("/no/such/fx (deleted)", withoutDeletedSuffix("/no/such/fx (deleted) (deleted)"));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir_path);
    // The new fx that the update installed under the binary's own name.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "fx (deleted)", .data = "" });
    const marked = try std.Io.Dir.path.join(alloc, &.{ dir_path, "fx (deleted) (deleted)" });
    defer alloc.free(marked);
    try std.testing.expectEqualStrings(marked[0 .. marked.len - linux_deleted_suffix.len], withoutDeletedSuffix(marked));
}

/// A named pipe at `path`, for a test.
fn makePipeForTest(path: [:0]const u8) !void {
    const rc = std.os.linux.mknodat(std.os.linux.AT.FDCWD, path, std.os.linux.S.IFIFO | 0o600, 0);
    if (std.os.linux.errno(rc) != .SUCCESS) return error.TestUnexpectedResult;
}

/// The writer that a reader of the pipe at `path` waits for. The moment
/// anything opens the pipe to read, it opens the write end, which lets that
/// reader go on, and says so. It never blocks, so a check that opens the pipe
/// fails its test instead of waiting forever, and it ends when `done` is set.
const PipeWriterWatch = struct {
    path: [:0]const u8,
    done: std.atomic.Value(bool) = .init(false),
    released_a_reader: std.atomic.Value(bool) = .init(false),

    fn run(watch: *PipeWriterWatch) void {
        while (!watch.done.load(.acquire)) {
            // With no reader, a writer's open that does not block fails at once.
            const rc = std.os.linux.open(watch.path, .{ .ACCMODE = .WRONLY, .NONBLOCK = true, .CLOEXEC = true }, 0);
            if (std.os.linux.errno(rc) == .SUCCESS) {
                _ = std.os.linux.close(@intCast(rc));
                watch.released_a_reader.store(true, .release);
                return;
            }
            std.atomic.spinLoopHint();
        }
    }
};

test "naming the installed fx never opens a named pipe at the marked path, and drops the mark" {
    if (builtin.target.os.tag != .linux) return;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir_path);
    const pipe = try std.Io.Dir.path.joinZ(alloc, &.{ dir_path, "fx (deleted)" });
    defer alloc.free(pipe);
    try makePipeForTest(pipe);

    var watch: PipeWriterWatch = .{ .path = pipe };
    // An owned task, awaited below (RULES.md R3.9).
    var task = try std.testing.io.concurrent(PipeWriterWatch.run, .{&watch});
    const named = withoutDeletedSuffix(pipe);
    watch.done.store(true, .release);
    task.await(std.testing.io);
    try std.testing.expect(!watch.released_a_reader.load(.acquire));
    try std.testing.expectEqualStrings(pipe[0 .. pipe.len - linux_deleted_suffix.len], named);
}

test "the peer path check never opens a named pipe at the marked path" {
    if (builtin.target.os.tag != .linux) return;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir_path);
    const pipe = try std.Io.Dir.path.joinZ(alloc, &.{ dir_path, "fx (deleted)" });
    defer alloc.free(pipe);
    try makePipeForTest(pipe);

    var watch: PipeWriterWatch = .{ .path = pipe };
    // An owned task, awaited below (RULES.md R3.9).
    var task = try std.testing.io.concurrent(PipeWriterWatch.run, .{&watch});
    const taken = onDiskPathIsThisFx(pipe);
    watch.done.store(true, .release);
    task.await(std.testing.io);
    try std.testing.expect(!watch.released_a_reader.load(.acquire));
    try std.testing.expect(!taken);
}

test "the peer path check takes this fx's own file, and no other file at the name" {
    if (builtin.target.os.tag != .linux) return;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir_path);
    // What an update can leave at the name the kernel gives the replaced fx.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "other (deleted)", .data = "", .flags = .{ .permissions = .fromMode(0o755) } });
    const other = try std.Io.Dir.path.join(alloc, &.{ dir_path, "other (deleted)" });
    defer alloc.free(other);
    try std.testing.expect(!onDiskPathIsThisFx(other));
    const running = try std.process.executablePathAlloc(io_mod.getIo(), alloc);
    defer alloc.free(running);
    try tmp.dir.symLink(std.testing.io, running, "fx", .{});
    const own = try std.Io.Dir.path.join(alloc, &.{ dir_path, "fx" });
    defer alloc.free(own);
    try std.testing.expect(onDiskPathIsThisFx(own));
}

test "two names of a file fx may run but not read are one file" {
    if (builtin.target.os.tag != .linux) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "fx", .data = "" });
    try tmp.dir.hardLink("fx", tmp.dir, "fx (deleted)", io, .{});
    try tmp.dir.setFilePermissions(io, "fx", .fromMode(0o111), .{});
    // A process that may read any file, such as root, cannot show this.
    if (tmp.dir.openFile(io, "fx", .{})) |file| {
        file.close(io);
        return error.SkipZigTest;
    } else |_| {}
    const dir_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir_path);
    const left = try std.Io.Dir.path.join(alloc, &.{ dir_path, "fx" });
    defer alloc.free(left);
    const right = try std.Io.Dir.path.join(alloc, &.{ dir_path, "fx (deleted)" });
    defer alloc.free(right);
    try std.testing.expect(try sameFile(left, right));
}

test "one file is one inode on one device, and a regular file" {
    const fx: FileIdentity = .{ .dev_major = 8, .dev_minor = 1, .inode = 1234, .regular = true };
    try std.testing.expect(sameRegularFile(fx, fx));
    // Another filesystem numbers its own inodes, so another file there can have this inode.
    try std.testing.expect(!sameRegularFile(fx, .{ .dev_major = 0, .dev_minor = 45, .inode = 1234, .regular = true }));
    try std.testing.expect(!sameRegularFile(fx, .{ .dev_major = 8, .dev_minor = 2, .inode = 1234, .regular = true }));
    try std.testing.expect(!sameRegularFile(fx, .{ .dev_major = 8, .dev_minor = 1, .inode = 1235, .regular = true }));
    // A named pipe or a folder is never the fx that runs.
    try std.testing.expect(!sameRegularFile(fx, .{ .dev_major = 8, .dev_minor = 1, .inode = 1234, .regular = false }));
    try std.testing.expect(!sameRegularFile(.{ .dev_major = 8, .dev_minor = 1, .inode = 1234, .regular = false }, fx));
}

test "a path whose last part is longer than a file name may be is no fx, and fx goes on" {
    if (builtin.target.os.tag != .linux) return;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir_path);
    // Short as a whole, but its last part is past the 255 bytes Linux allows
    // a name, as a 250-byte fx file name gets once Linux marks it deleted.
    const long_name: [260]u8 = @splat('a');
    const path = try std.Io.Dir.path.join(alloc, &.{ dir_path, &long_name });
    defer alloc.free(path);
    try std.testing.expectError(error.NameTooLong, sameFile(path, linux_self_exe));
    try std.testing.expect(!onDiskPathIsThisFx(path));
    const marked = try std.mem.concat(alloc, u8, &.{ path, linux_deleted_suffix });
    defer alloc.free(marked);
    try std.testing.expectEqualStrings(path, withoutDeletedSuffix(marked));
}
