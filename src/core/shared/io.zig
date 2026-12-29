const std = @import("std");
const builtin = @import("builtin");
const testing_fifo = @import("testing_fifo.zig");
const darwin_process_spawn = @import("darwin_process_spawn.zig");
const net_connect = @import("net_connect.zig");
const os_errors = @import("os_errors.zig");
const net_steps = @import("../net_steps/net_steps.zig");
const input_loop_guard = @import("input_loop_guard.zig");
const profile_paths = @import("profile_paths.zig");

pub const RawEnviron = [*:null]const ?[*:0]const u8;

// Process globals are installed before threads start and remain read-only.
var real_io: ?std.Io = null;

// The fallback is built once, by the first thread that needs it, because
// building it installs process storage: the Darwin process adapter,
// `net_connect.wrap`, `os_errors.wrap`, and `net_steps.wrap` each write one
// vtable there before returning it, so a second builder would race with the
// first. The other threads read the finished value after `fallback_phase`
// turns `ready`.
var fallback_io: std.Io = undefined;

const FallbackPhase = enum(u8) { empty, building, ready };
var fallback_phase: std.atomic.Value(FallbackPhase) = .init(.empty);

var global_environ: ?*const std.process.Environ.Map = null;
var global_environ_block: ?std.process.Environ.Block = null;
var global_raw_environ: ?RawEnviron = null;
// Set when another program owns the process environment and may change it,
// as Node.js does for the N-API addon: the environment is read from libc at
// each use and no pointer to it is kept.
var global_libc_environ: bool = false;

/// The `async_limit` of every process Io: the native binary's and the Node
/// addon's. std's default, one less than the CPU count, lets only that many
/// `io.async` calls run on workers, and runs each one past it inline on its
/// caller. `HostName.connect` starts one `io.async` for each address, so with
/// a low limit it tries a host's addresses one at a time and waits on an
/// unreachable address instead of returning the reachable one; on 2 CPUs it
/// does so with nothing else running. fx's own `io.concurrent` tasks count
/// against the same limit.
pub const process_async_limit: std.Io.Limit = .unlimited;

pub fn setIo(zio: std.Io) void {
    real_io = processIo(zio);
}

/// `zio` with fx's process spawn on Darwin and fx's TCP connect, with the
/// errno kept for `/trace` when a network read, write, receive, send, or DNS
/// lookup returns `error.Unexpected`, with each DNS lookup timed for
/// `/trace`, and with each task and group wait reported to the input loop
/// guard.
fn processIo(zio: std.Io) std.Io {
    return input_loop_guard.wrap(net_steps.wrap(os_errors.wrap(net_connect.wrap(process_io_for(builtin.target.os.tag, zio)))));
}

/// Tests only: `getIo` returns `zio`, as given, until `restoreIoForTest`
/// puts the returned value back. Unlike `setIo`, it skips the Darwin
/// process selection, so `zio` must come from `getIo` to keep it.
pub fn replaceIoForTest(zio: std.Io) ?std.Io {
    comptime std.debug.assert(builtin.is_test);
    const previous = real_io;
    real_io = zio;
    return previous;
}

pub fn restoreIoForTest(previous: ?std.Io) void {
    comptime std.debug.assert(builtin.is_test);
    real_io = previous;
}

/// Tests only: forgets the fallback Io, so the next `getIo` call builds it
/// again. A test starts several threads on that first call with it.
fn forgetFallbackIoForTest() void {
    comptime std.debug.assert(builtin.is_test);
    fallback_phase.store(.empty, .monotonic);
}

fn process_io_for(comptime os_tag: std.Target.Os.Tag, zio: std.Io) std.Io {
    return if (os_tag == .macos) darwin_process_spawn.wrap(zio) else zio;
}

// Thousands of call sites reach `getIo`, so it stays out of line: an inlined
// copy at each one costs more code than the call. The fallback is reached only
// before main installs the process Io and in tests.
pub noinline fn getIo() std.Io {
    if (real_io) |zio| return zio;
    return fallbackIo();
}

noinline fn fallbackIo() std.Io {
    while (true) {
        switch (fallback_phase.load(.acquire)) {
            .ready => return fallback_io,
            // Building installs one vtable and keeps no lock, so a waiter spins
            // for a few stores. It cannot wait on `std.Io.Mutex` here: the
            // fallback Io is that mutex's own `Io` parameter.
            .building => std.atomic.spinLoopHint(),
            .empty => {
                if (fallback_phase.cmpxchgStrong(.empty, .building, .acquire, .acquire) != null) continue;
                const io = buildFallbackIo();
                fallback_io = io;
                fallback_phase.store(.ready, .release);
                return io;
            },
        }
    }
}

fn buildFallbackIo() std.Io {
    if (comptime builtin.is_test) return processIo(std.testing.io);
    return processIo(std.Io.Threaded.global_single_threaded.io());
}

/// Opens an absolute directory path without following any path component.
/// The caller owns the returned directory handle.
pub fn openDirAbsoluteNoFollow(path: []const u8, options: std.Io.Dir.OpenOptions) !std.Io.Dir {
    if (!std.Io.Dir.path.isAbsolute(path)) return error.InvalidPath;
    var components = std.Io.Dir.path.componentIterator(path);
    const root = components.root() orelse return error.InvalidPath;
    var component = components.next() orelse {
        var root_options = options;
        root_options.follow_symlinks = false;
        return std.Io.Dir.openDirAbsolute(getIo(), root, root_options);
    };

    var dir = try std.Io.Dir.openDirAbsolute(getIo(), root, .{ .follow_symlinks = false });
    errdefer dir.close(getIo());
    while (components.next()) |next_component| {
        if (std.mem.eql(u8, component.name, ".") or std.mem.eql(u8, component.name, "..")) {
            return error.InvalidPath;
        }
        const next_dir = try dir.openDir(getIo(), component.name, .{ .follow_symlinks = false });
        dir.close(getIo());
        dir = next_dir;
        component = next_component;
    }
    if (std.mem.eql(u8, component.name, ".") or std.mem.eql(u8, component.name, "..")) {
        return error.InvalidPath;
    }
    var final_options = options;
    final_options.follow_symlinks = false;
    const result = try dir.openDir(getIo(), component.name, final_options);
    dir.close(getIo());
    return result;
}

test "Darwin process I/O replaces only processSpawn with stable storage" {
    const original = std.testing.io;
    const selected = process_io_for(.macos, original);
    const selected_again = process_io_for(.macos, original);

    try std.testing.expect(selected.userdata == original.userdata);
    try std.testing.expect(selected.vtable == selected_again.vtable);
    inline for (@typeInfo(std.Io.VTable).@"struct".field_names) |field_name| {
        if (comptime std.mem.eql(u8, field_name, "processSpawn")) {
            try std.testing.expect(@field(selected.vtable, field_name) != @field(original.vtable, field_name));
        } else {
            try std.testing.expectEqual(@field(original.vtable, field_name), @field(selected.vtable, field_name));
        }
    }
}

test "getIo applies Darwin process selection to the test fallback" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;

    const previous = real_io;
    real_io = null;
    defer real_io = previous;

    const selected = getIo();
    try std.testing.expect(selected.userdata == std.testing.io.userdata);
    try std.testing.expect(selected.vtable.processSpawn != std.testing.io.vtable.processSpawn);
}

test "getIo Darwin test fallback runs a child through the selected backend" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;

    const previous = real_io;
    real_io = null;
    defer real_io = previous;

    const alloc = std.testing.allocator;
    const io = getIo();
    const result = try std.process.run(alloc, io, .{
        .argv = &.{ "/usr/bin/printf", "get-io-spawn-ok" },
    });
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);

    switch (result.term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        else => return error.UnexpectedTermination,
    }
    try std.testing.expectEqualStrings("get-io-spawn-ok", result.stdout);
    try std.testing.expectEqualStrings("", result.stderr);
}

test "every thread on the first fallback getIo call gets the same complete vtable" {
    const Caller = struct {
        const thread_count = 4;

        const Result = struct {
            io: std.Io,
            vtable: std.Io.VTable,
        };

        fn run(start: *std.atomic.Value(bool), results: *[thread_count]Result, index: usize) void {
            while (!start.load(.acquire)) std.atomic.spinLoopHint();
            const io = getIo();
            // The copy is taken on the calling thread, so a caller that read a
            // half-written vtable records it here.
            results[index] = .{ .io = io, .vtable = io.vtable.* };
        }
    };

    const previous = real_io;
    real_io = null;
    defer real_io = previous;
    forgetFallbackIoForTest();

    var results: [Caller.thread_count]Caller.Result = undefined;
    var threads: [Caller.thread_count]std.Thread = undefined;
    var start = std.atomic.Value(bool).init(false);
    // Every thread joins once when this block ends, so a failing assertion
    // below cannot join one twice.
    {
        var spawned: usize = 0;
        defer {
            // A failed spawn must not leave the threads already started waiting.
            start.store(true, .release);
            for (threads[0..spawned]) |*thread| thread.join();
        }
        for (&threads, 0..) |*thread, index| {
            thread.* = try std.Thread.spawn(.{}, Caller.run, .{ &start, &results, index });
            spawned += 1;
        }
        start.store(true, .release);
    }

    const expected = getIo();
    for (results) |result| {
        try std.testing.expectEqual(std.testing.io.userdata, result.io.userdata);
        try std.testing.expectEqual(expected.vtable, result.io.vtable);
        try std.testing.expectEqualDeep(expected.vtable.*, result.vtable);
    }
}

test "process I/O connects TCP through net_connect, checks network errors, reports task waits, and keeps every other entry" {
    @setEvalBranchQuota(10_000);
    const original = std.testing.io;
    const selected = processIo(original);
    const spawn_selected = process_io_for(builtin.target.os.tag, original);

    try std.testing.expect(selected.userdata == original.userdata);
    try std.testing.expect(selected.vtable == processIo(original).vtable);
    const replaced = builtin.target.os.tag == .macos or builtin.target.os.tag == .linux;
    inline for (@typeInfo(std.Io.VTable).@"struct".field_names) |field_name| {
        if (comptime std.mem.eql(u8, field_name, "netConnectIp") or
            std.mem.eql(u8, field_name, "operate") or
            std.mem.eql(u8, field_name, "netLookup"))
        {
            try std.testing.expectEqual(replaced, @field(selected.vtable, field_name) != @field(original.vtable, field_name));
        } else if (comptime std.mem.eql(u8, field_name, "await") or
            std.mem.eql(u8, field_name, "cancel") or
            std.mem.eql(u8, field_name, "groupAwait") or
            std.mem.eql(u8, field_name, "groupCancel"))
        {
            try std.testing.expect(@field(selected.vtable, field_name) != @field(original.vtable, field_name));
        } else {
            try std.testing.expectEqual(@field(spawn_selected.vtable, field_name), @field(selected.vtable, field_name));
        }
    }
}

test "process I/O keeps the errno behind a network read that std reports as Unexpected" {
    if (builtin.target.os.tag != .macos and builtin.target.os.tag != .linux) return error.SkipZigTest;
    const io = processIo(std.testing.io);
    os_errors.reset(io);
    defer os_errors.reset(io);

    // recvmsg on a pipe fails with ENOTSOCK, which std's socket read has no
    // name for, so it returns error.Unexpected.
    var fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(std.c.pipe(&fds)));
    defer for (fds) |fd| {
        _ = std.c.close(fd);
    };
    const stream: std.Io.net.Stream = .{ .socket = .{ .handle = fds[0], .address = .{ .ip4 = .loopback(0) } } };
    var buffer: [16]u8 = undefined;
    var data = [_][]u8{&buffer};
    // Zig 0.17's `Stream.read` does not compile, so this reads through
    // `readWithControl`, which issues the same `net_read`.
    try std.testing.expectError(error.Unexpected, stream.readWithControl(io, &data, &.{}));

    var notes: [os_errors.capacity]os_errors.Note = undefined;
    try std.testing.expectEqual(@as(usize, 1), os_errors.snapshot(io, &notes));
    try std.testing.expectEqual(os_errors.Call.read, notes[0].call);
    if (std.options.unexpected_error_tracing) {
        // Debug builds cannot check the errno. Before std returns, it prints
        // the code and a stack trace, which can change errno, so
        // `errnoAfterUnexpected` gives 0 here on purpose. CI's unit tests
        // build ReleaseSafe on Linux and macOS, where this checks NOTSOCK.
        try std.testing.expectEqual(@as(u16, 0), notes[0].errno);
    } else {
        try std.testing.expectEqualStrings("NOTSOCK", notes[0].errnoName().?);
    }
}

test "process I/O times a DNS lookup as a net step and skips an IP address" {
    if (comptime !net_steps.supported) return error.SkipZigTest;
    const io = processIo(std.testing.io);
    net_steps.reset(io);
    defer net_steps.reset(io);

    var canonical: [std.Io.net.HostName.max_len]u8 = undefined;
    // localhost resolves from the hosts file, with no network.
    for ([_][]const u8{ "localhost", "127.0.0.1" }) |text| {
        var results: [8]std.Io.net.HostName.LookupResult = undefined;
        var queue: std.Io.Queue(std.Io.net.HostName.LookupResult) = .init(&results);
        const name: std.Io.net.HostName = try .init(text);
        try name.lookup(io, &queue, .{ .port = 443, .canonical_name_buffer = &canonical });
    }

    var steps: [net_steps.capacity]net_steps.Step = undefined;
    try std.testing.expectEqual(@as(usize, 1), net_steps.snapshot(io, &steps));
    try std.testing.expectEqual(net_steps.Kind.lookup, steps[0].kind);
    try std.testing.expectEqualStrings("localhost", steps[0].target());
    try std.testing.expectEqual(net_steps.Result.ok, steps[0].result);
    try std.testing.expect(steps[0].started_at_ms > 0);
}

test "non-Darwin process I/O keeps the original vtable" {
    const original = std.testing.io;
    const selected = process_io_for(.linux, original);

    try std.testing.expect(selected.userdata == original.userdata);
    try std.testing.expect(selected.vtable == original.vtable);
}

test "openDirAbsoluteNoFollow rejects unsafe path components" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(getIo(), "real/child");
    try writeTempFile(tmp.dir, "plain-file", "not a directory");
    tmp.dir.symLink(std.testing.io, "real", "linked", .{ .is_directory = true }) catch |err| {
        if (err == error.AccessDenied or err == error.FileSystem) return error.SkipZigTest;
        return err;
    };

    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const linked_child = try std.Io.Dir.path.join(alloc, &.{ root, "linked/child" });
    defer alloc.free(linked_child);
    const missing = try std.Io.Dir.path.join(alloc, &.{ root, "missing" });
    defer alloc.free(missing);
    const wrong_kind = try std.Io.Dir.path.join(alloc, &.{ root, "plain-file" });
    defer alloc.free(wrong_kind);

    if (openDirAbsoluteNoFollow(linked_child, .{})) |dir| {
        dir.close(getIo());
        return error.TestExpectedError;
    } else |err| switch (err) {
        error.NotDir, error.SymLinkLoop => {},
        else => return err,
    }
    try std.testing.expectError(error.FileNotFound, openDirAbsoluteNoFollow(missing, .{}));
    try std.testing.expectError(error.NotDir, openDirAbsoluteNoFollow(wrong_kind, .{}));
}

test "openExistingRegularFileWithPolicy returns NotDir when parent or ancestor is a regular file" {
    const alloc = std.testing.allocator;
    const io = getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    try tmp.dir.createDirPath(io, "dir");
    try tmp.dir.writeFile(io, .{ .sub_path = "dir/plain", .data = "ok" });
    try tmp.dir.writeFile(io, .{ .sub_path = "blocker", .data = "x" });

    const missing_path = try std.Io.Dir.path.join(alloc, &.{ root, "missing", "child" });
    defer alloc.free(missing_path);
    try std.testing.expectError(error.FileNotFound, openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), missing_path, .no_follow));
    try std.testing.expectError(error.FileNotFound, openExistingRegularFile(std.Io.Dir.cwd(), missing_path, .read_only));
    try std.testing.expectEqual(std.meta.Tag(FileRead).missing, std.meta.activeTag(readRegularFile(alloc, missing_path, 64)));

    const present_path = try std.Io.Dir.path.join(alloc, &.{ root, "dir", "plain" });
    defer alloc.free(present_path);
    {
        var file = try openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), present_path, .no_follow);
        defer file.close(io);
        const bytes = try readFileToEnd(alloc, &file, 64);
        defer alloc.free(bytes);
        try std.testing.expectEqualStrings("ok", bytes);
    }
    switch (readRegularFile(alloc, present_path, 64)) {
        .bytes => |bytes| {
            defer alloc.free(bytes);
            try std.testing.expectEqualStrings("ok", bytes);
        },
        else => return error.TestExpectedBytes,
    }

    const parent_blocked = try std.Io.Dir.path.join(alloc, &.{ root, "blocker", "child" });
    defer alloc.free(parent_blocked);
    try std.testing.expectError(error.NotDir, openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), parent_blocked, .no_follow));
    try std.testing.expectError(error.NotDir, openExistingRegularFile(std.Io.Dir.cwd(), parent_blocked, .read_only));
    try std.testing.expectEqual(std.meta.Tag(FileRead).unreadable, std.meta.activeTag(readRegularFile(alloc, parent_blocked, 64)));

    const ancestor_blocked = try std.Io.Dir.path.join(alloc, &.{ root, "blocker", "sub", "child" });
    defer alloc.free(ancestor_blocked);
    try std.testing.expectError(error.NotDir, openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), ancestor_blocked, .no_follow));
    try std.testing.expectError(error.NotDir, openExistingRegularFile(std.Io.Dir.cwd(), ancestor_blocked, .read_only));
    try std.testing.expectEqual(std.meta.Tag(FileRead).unreadable, std.meta.activeTag(readRegularFile(alloc, ancestor_blocked, 64)));
}

/// Stats `path` relative to `base`, returning `error.NotDir` when a parent or
/// ancestor is not a directory and `error.NameTooLong` when one name is too
/// long. Zig 0.17's POSIX `fstatat` path maps `ENOTDIR` to
/// `error.FileNotFound`, and its Linux `statx` path panics in Debug on
/// `ENAMETOOLONG`, so fx makes those calls itself on those targets.
pub fn statFile(
    base: std.Io.Dir,
    path: []const u8,
    options: std.Io.Dir.StatFileOptions,
) std.Io.Dir.StatFileError!std.Io.File.Stat {
    return statFileWithIo(getIo(), base, path, options);
}

/// Same as `statFile`, honoring cancellation on `io`.
pub fn statFileWithIo(
    io: std.Io,
    base: std.Io.Dir,
    path: []const u8,
    options: std.Io.Dir.StatFileOptions,
) std.Io.Dir.StatFileError!std.Io.File.Stat {
    if (comptime builtin.target.os.tag == .linux) {
        const statx = try linuxStatx(io, base.handle, path, options.follow_symlinks);
        return std.Io.Threaded.statFromLinux(&statx);
    }
    if (comptime builtin.target.os.tag != .windows and
        builtin.target.os.tag != .wasi and
        builtin.target.os.tag != .freestanding and
        builtin.link_libc)
    {
        const st = try posixStat(io, base.handle, path, options.follow_symlinks);
        return std.Io.Threaded.statFromPosix(&st);
    }
    return base.statFile(io, path, options);
}

/// Test only: answers the cancel check of `linuxStatx` and `posixStat` for `path` first, so a test that plans a
/// cancel or a failure at a stat reaches it where the stat skips the Io's own `dirStatFile`.
pub var stat_check_for_test: if (builtin.is_test) ?*const fn (path: []const u8) std.Io.Dir.StatFileError!void else void = if (builtin.is_test) null else {};

/// Linux's own stat of `path` relative to `dir_fd`, with the device that Zig's `File.Stat` leaves out.
/// Zig 0.17's Linux `statFile` takes ENAMETOOLONG for a programmer bug, a panic in Debug and
/// `error.Unexpected` otherwise, but a path shorter than PATH_MAX can still hold one name
/// longer than the 255 bytes Linux allows.
pub fn linuxStatx(
    io: std.Io,
    dir_fd: std.posix.fd_t,
    path: []const u8,
    follow_symlinks: bool,
) std.Io.Dir.StatFileError!std.os.linux.Statx {
    if (comptime builtin.is_test) if (stat_check_for_test) |check| try check(path);
    try io.checkCancel();
    const linux = std.os.linux;
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    const path_z = try std.Io.Threaded.pathToPosix(path, &buf);
    const flags: u32 = linux.AT.NO_AUTOMOUNT | @as(u32, if (!follow_symlinks) linux.AT.SYMLINK_NOFOLLOW else 0);
    while (true) {
        var statx = std.mem.zeroes(linux.Statx);
        switch (linux.errno(linux.statx(dir_fd, path_z, flags, std.Io.Threaded.linux_statx_request, &statx))) {
            .SUCCESS => return statx,
            .INTR => {
                try io.checkCancel();
                continue;
            },
            .NOMEM => return error.SystemResources,
            .ACCES => return error.AccessDenied,
            .NAMETOOLONG => return error.NameTooLong,
            .LOOP => return error.SymLinkLoop,
            .NOENT => return error.FileNotFound,
            .NOTDIR => return error.NotDir,
            .INVAL, .BADF, .FAULT => return error.Unexpected,
            else => |e| return std.posix.unexpectedErrno(e),
        }
    }
}

/// The POSIX stat of `path` relative to `dir_fd`, with the device that Zig's `File.Stat` leaves out.
pub fn posixStat(
    io: std.Io,
    dir_fd: std.posix.fd_t,
    path: []const u8,
    follow_symlinks: bool,
) std.Io.Dir.StatFileError!std.posix.Stat {
    if (comptime builtin.is_test) if (stat_check_for_test) |check| try check(path);
    try io.checkCancel();
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    const path_z = try std.Io.Threaded.pathToPosix(path, &buf);
    const flags: u32 = if (!follow_symlinks) std.posix.AT.SYMLINK_NOFOLLOW else 0;
    const fstatat_sym = if (std.posix.lfs64_abi) std.posix.system.fstatat64 else std.posix.system.fstatat;
    while (true) {
        var st: std.posix.Stat = std.mem.zeroes(std.posix.Stat);
        switch (std.posix.errno(fstatat_sym(dir_fd, path_z, &st, flags))) {
            .SUCCESS => return st,
            .INTR => {
                try io.checkCancel();
                continue;
            },
            .NOMEM => return error.SystemResources,
            .ACCES => return error.AccessDenied,
            .PERM => return error.PermissionDenied,
            .NAMETOOLONG => return error.NameTooLong,
            .LOOP => return error.SymLinkLoop,
            .NOENT => return error.FileNotFound,
            .NOTDIR => return error.NotDir,
            .ILSEQ => return error.BadPathName,
            .INVAL, .BADF, .FAULT => return error.Unexpected,
            else => |e| return std.posix.unexpectedErrno(e),
        }
    }
}

test "statFile returns NotDir when parent or ancestor is a regular file" {
    const alloc = std.testing.allocator;
    const io = getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    try tmp.dir.createDirPath(io, "dir");
    var plain = try tmp.dir.createFile(io, "dir/plain", .{});
    plain.close(io);
    var blocker = try tmp.dir.createFile(io, "blocker", .{});
    blocker.close(io);
    try tmp.dir.symLink(io, "no-such-target", "dir/dangling", .{});

    const missing_path = try std.Io.Dir.path.join(alloc, &.{ root, "missing", "child" });
    defer alloc.free(missing_path);
    try std.testing.expectError(error.FileNotFound, statFile(std.Io.Dir.cwd(), missing_path, .{}));

    const present_path = try std.Io.Dir.path.join(alloc, &.{ root, "dir", "plain" });
    defer alloc.free(present_path);
    try std.testing.expectEqual(std.Io.File.Kind.file, (try statFile(std.Io.Dir.cwd(), present_path, .{})).kind);

    const parent_blocked = try std.Io.Dir.path.join(alloc, &.{ root, "blocker", "child" });
    defer alloc.free(parent_blocked);
    try std.testing.expectError(error.NotDir, statFile(std.Io.Dir.cwd(), parent_blocked, .{}));

    const ancestor_blocked = try std.Io.Dir.path.join(alloc, &.{ root, "blocker", "sub", "child" });
    defer alloc.free(ancestor_blocked);
    try std.testing.expectError(error.NotDir, statFile(std.Io.Dir.cwd(), ancestor_blocked, .{}));

    const trailing_file = try alloc.print("{s}/", .{present_path});
    defer alloc.free(trailing_file);
    try std.testing.expectError(error.NotDir, statFile(std.Io.Dir.cwd(), trailing_file, .{ .follow_symlinks = false }));

    const trailing_dir = try alloc.print("{s}/dir/", .{root});
    defer alloc.free(trailing_dir);
    try std.testing.expectEqual(std.Io.File.Kind.directory, (try statFile(std.Io.Dir.cwd(), trailing_dir, .{ .follow_symlinks = false })).kind);

    const dangling_path = try std.Io.Dir.path.join(alloc, &.{ root, "dir", "dangling" });
    defer alloc.free(dangling_path);
    try std.testing.expectEqual(std.Io.File.Kind.sym_link, (try statFile(std.Io.Dir.cwd(), dangling_path, .{ .follow_symlinks = false })).kind);
    try std.testing.expectError(error.FileNotFound, statFile(std.Io.Dir.cwd(), dangling_path, .{ .follow_symlinks = true }));

    // Execute-only (0111) parent directory still allows statFile without +r.
    if (comptime builtin.target.os.tag != .windows and builtin.target.os.tag != .wasi) {
        try tmp.dir.createDirPath(io, "exec_only");
        var secret = try tmp.dir.createFile(io, "exec_only/secret", .{});
        secret.close(io);
        const exec_dir = try std.Io.Dir.path.join(alloc, &.{ root, "exec_only" });
        defer alloc.free(exec_dir);
        try std.Io.Dir.cwd().setFilePermissions(io, exec_dir, std.Io.File.Permissions.fromMode(0o111), .{});
        // Restore write/read permissions for tmpDir cleanup; ignore if already gone.
        defer std.Io.Dir.cwd().setFilePermissions(io, exec_dir, std.Io.File.Permissions.fromMode(0o755), .{}) catch {};

        const exec_file = try std.Io.Dir.path.join(alloc, &.{ exec_dir, "secret" });
        defer alloc.free(exec_file);
        try std.testing.expectEqual(std.Io.File.Kind.file, (try statFile(std.Io.Dir.cwd(), exec_file, .{})).kind);

        const exec_missing = try std.Io.Dir.path.join(alloc, &.{ exec_dir, "missing" });
        defer alloc.free(exec_missing);
        try std.testing.expectError(error.FileNotFound, statFile(std.Io.Dir.cwd(), exec_missing, .{}));

        const exec_trailing = try alloc.print("{s}/", .{exec_dir});
        defer alloc.free(exec_trailing);
        try std.testing.expectEqual(std.Io.File.Kind.directory, (try statFile(std.Io.Dir.cwd(), exec_trailing, .{ .follow_symlinks = false })).kind);

        try std.testing.expectError(error.BadPathName, statFile(tmp.dir, "a\x00b", .{}));
        try std.testing.expectError(error.FileNotFound, statFile(tmp.dir, "", .{}));
        const overlong = try alloc.alloc(u8, std.posix.PATH_MAX + 1);
        defer alloc.free(overlong);
        @memset(overlong, 'a');
        try std.testing.expectError(error.NameTooLong, statFile(tmp.dir, overlong, .{}));
    }
}

test "statFileWithIo returns Canceled when its task is canceled" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var plain = try tmp.dir.createFile(io, "plain", .{});
    plain.close(io);

    const Worker = struct {
        fn run(
            task_io: std.Io,
            dir: std.Io.Dir,
            started: *std.Io.Event,
            gate: *std.Io.Event,
        ) std.Io.Dir.StatFileError!std.Io.File.Stat {
            started.set(task_io);
            gate.wait(task_io) catch |err| switch (err) {
                error.Canceled => task_io.recancel(),
            };
            return statFileWithIo(task_io, dir, "plain", .{});
        }
    };

    var started: std.Io.Event = .unset;
    var gate: std.Io.Event = .unset;
    var future = try io.concurrent(Worker.run, .{ io, tmp.dir, &started, &gate });
    started.waitUncancelable(io);
    try std.testing.expectError(error.Canceled, future.cancel(io));
}

test "statFile returns SymLinkLoop for a self-referencing symlink" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.symLink(io, "self_loop", "self_loop", .{});

    try std.testing.expectEqual(std.Io.File.Kind.sym_link, (try statFile(tmp.dir, "self_loop", .{ .follow_symlinks = false })).kind);
    try std.testing.expectError(error.SymLinkLoop, statFile(tmp.dir, "self_loop", .{ .follow_symlinks = true }));

    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const loop_abs = try std.Io.Dir.path.join(alloc, &.{ root, "self_loop" });
    defer alloc.free(loop_abs);
    try std.testing.expectError(error.SymLinkLoop, statFile(std.Io.Dir.cwd(), loop_abs, .{ .follow_symlinks = true }));
}

test "statFile returns NotDir on a relative open Dir handle" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const io = getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "dir");
    var plain = try tmp.dir.createFile(io, "dir/plain", .{});
    plain.close(io);
    var blocker = try tmp.dir.createFile(io, "blocker", .{});
    blocker.close(io);

    try std.testing.expectEqual(std.Io.File.Kind.file, (try statFile(tmp.dir, "dir/plain", .{})).kind);
    try std.testing.expectError(error.FileNotFound, statFile(tmp.dir, "missing/child", .{}));
    try std.testing.expectError(error.NotDir, statFile(tmp.dir, "blocker/child", .{}));
    try std.testing.expectError(error.NotDir, statFile(tmp.dir, "blocker/sub/child", .{}));
}

test "statFile enforces the exact PATH_MAX boundary with short components" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const buildPath = struct {
        fn build(a: std.mem.Allocator, total_len: usize) ![]u8 {
            const buf = try a.alloc(u8, total_len);
            buf[0] = 'm';
            buf[1] = '/';
            var i: usize = 2;
            while (i + 2 < total_len) : (i += 2) {
                buf[i] = 'a';
                buf[i + 1] = '/';
            }
            while (i < total_len) : (i += 1) {
                buf[i] = 'a';
            }
            return buf;
        }
    }.build;

    const max_valid = try buildPath(alloc, std.posix.PATH_MAX - 1);
    defer alloc.free(max_valid);
    try std.testing.expectEqual(@as(usize, std.posix.PATH_MAX - 1), max_valid.len);
    try std.testing.expectError(error.FileNotFound, statFile(tmp.dir, max_valid, .{}));

    const too_long = try buildPath(alloc, std.posix.PATH_MAX);
    defer alloc.free(too_long);
    try std.testing.expectEqual(@as(usize, std.posix.PATH_MAX), too_long.len);
    try std.testing.expectError(error.NameTooLong, statFile(tmp.dir, too_long, .{}));
}

test "statFile returns NameTooLong for one name past 255 bytes in a short path" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(getIo(), "dir", .default_dir);

    // Linux and macOS allow 255 bytes in one name, far fewer than PATH_MAX in a path.
    const long_name: [260]u8 = @splat('a');
    try std.testing.expectError(error.NameTooLong, statFile(tmp.dir, &long_name, .{}));
    try std.testing.expectError(error.NameTooLong, statFile(tmp.dir, "dir/" ++ long_name, .{ .follow_symlinks = false }));
}

/// Opens an existing regular file without following the final symlink and
/// without waiting on a special file that races the initial metadata check.
/// The caller owns the returned file.
pub fn openExistingRegularFile(
    dir: std.Io.Dir,
    sub_path: []const u8,
    mode: std.Io.Dir.OpenFileOptions.Mode,
) !std.Io.File {
    return openExistingRegularFileWithPolicy(dir, sub_path, .{
        .mode = mode,
        .final_symlink = .no_follow,
        .hardlinks = .reject,
    });
}

/// Opens a regular file for appending, creating it with owner-only mode when it is missing. A symbolic
/// link at that name is refused, never followed, and every write goes to the end of the file. A FIFO or
/// other non-regular file fails with `error.DurablePathUnsafe` at once, without waiting for a reader.
pub fn openAppendNoFollow(dir: std.Io.Dir, sub_path: []const u8) !std.Io.File {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.Unsupported;
    return openRegularFileForAppend(dir, sub_path, .no_follow);
}

/// Opens an existing read-only regular file according to `final_symlink`.
/// Hardlinks are accepted. Following a link does not authorize its target;
/// the caller owns that policy and the returned file.
pub fn openExistingReadOnlyRegularFile(
    dir: std.Io.Dir,
    sub_path: []const u8,
    final_symlink: FinalSymlinkPolicy,
) !std.Io.File {
    return openExistingRegularFileWithPolicy(dir, sub_path, .{
        .mode = .read_only,
        .final_symlink = final_symlink,
        .hardlinks = .allow,
    });
}

pub const FinalSymlinkPolicy = enum {
    no_follow,
    follow,
};

const HardlinkPolicy = enum {
    reject,
    allow,
};

const RegularFileOpenPolicy = struct {
    mode: std.Io.Dir.OpenFileOptions.Mode,
    final_symlink: FinalSymlinkPolicy,
    hardlinks: HardlinkPolicy,
};

pub const OpenedRegularFile = struct {
    file: std.Io.File,
    stat: std.Io.File.Stat,
};

/// Opens an existing regular file and returns both the verified handle and its
/// post-open stat, avoiding a duplicate `stat` call in callers that inspect
/// file size or metadata. The caller owns `file`.
pub fn openExistingRegularFileWithStat(
    dir: std.Io.Dir,
    sub_path: []const u8,
    mode: std.Io.Dir.OpenFileOptions.Mode,
) !OpenedRegularFile {
    return openExistingRegularFileWithPolicyStat(dir, sub_path, .{
        .mode = mode,
        .final_symlink = .no_follow,
        .hardlinks = .reject,
    });
}

/// Opens an existing read-only regular file according to `final_symlink` and
/// returns both the handle and its post-open stat. The caller owns `file`.
pub fn openExistingReadOnlyRegularFileWithStat(
    dir: std.Io.Dir,
    sub_path: []const u8,
    final_symlink: FinalSymlinkPolicy,
) !OpenedRegularFile {
    return openExistingRegularFileWithPolicyStat(dir, sub_path, .{
        .mode = .read_only,
        .final_symlink = final_symlink,
        .hardlinks = .allow,
    });
}

/// Opens a single-component leaf regular file read-only inside an already
/// verified private directory without a redundant pre-open `stat`: `O_NONBLOCK`
/// avoids waiting on a FIFO, `O_NOFOLLOW` refuses symlinks, and the post-open
/// `stat` enforces regular-file and hardlink policy. Caller owns `file`.
pub fn openPrivateReadOnlyRegularFileWithStat(
    dir: std.Io.Dir,
    leaf_name: []const u8,
    allow_hardlinks: bool,
) !OpenedRegularFile {
    std.debug.assert(std.mem.findScalar(u8, leaf_name, '/') == null);
    const policy: RegularFileOpenPolicy = .{
        .mode = .read_only,
        .final_symlink = .no_follow,
        .hardlinks = if (allow_hardlinks) .allow else .reject,
    };
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return openExistingRegularFileWithPolicyStat(dir, leaf_name, policy);
    }
    var flags: std.posix.O = .{
        .ACCMODE = .RDONLY,
        .NOFOLLOW = true,
        .NONBLOCK = true,
    };
    if (@hasField(std.posix.O, "CLOEXEC")) flags.CLOEXEC = true;
    if (@hasField(std.posix.O, "LARGEFILE")) flags.LARGEFILE = true;
    if (@hasField(std.posix.O, "NOCTTY")) flags.NOCTTY = true;

    const fd = openat(dir.handle, leaf_name, flags, 0) catch |err| switch (err) {
        error.NoDevice, error.SymLinkLoop, error.NotDir => return error.DurablePathUnsafe,
        else => return err,
    };
    var file = std.Io.File{
        .handle = fd,
        .flags = .{ .nonblocking = false },
    };
    errdefer file.close(getIo());
    const stat = try file.stat(getIo());
    try verifyOpenedRegularFileWithPolicy(stat, policy);
    return .{ .file = file, .stat = stat };
}

fn openExistingRegularFileWithPolicy(
    dir: std.Io.Dir,
    sub_path: []const u8,
    policy: RegularFileOpenPolicy,
) !std.Io.File {
    return (try openExistingRegularFileWithPolicyStat(dir, sub_path, policy)).file;
}

fn openExistingRegularFileWithPolicyStat(
    dir: std.Io.Dir,
    sub_path: []const u8,
    policy: RegularFileOpenPolicy,
) !OpenedRegularFile {
    const initial = try statFile(dir, sub_path, .{
        .follow_symlinks = policy.final_symlink == .follow,
    });
    // A lookup that races an atomic replacement can return the replaced file
    // after its last link is gone. Apply the opened-file policy, so a
    // read-only open accepts that snapshot as the check after the open does.
    try verifyOpenedRegularFileWithPolicy(initial, policy);

    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        var file = try dir.openFile(getIo(), sub_path, .{
            .mode = policy.mode,
            .allow_directory = false,
            .follow_symlinks = policy.final_symlink == .follow,
        });
        errdefer file.close(getIo());
        const stat = try file.stat(getIo());
        try verifyOpenedRegularFileWithPolicy(stat, policy);
        return .{ .file = file, .stat = stat };
    }

    var flags: std.posix.O = .{
        .ACCMODE = switch (policy.mode) {
            .read_only => .RDONLY,
            .write_only => .WRONLY,
            .read_write => .RDWR,
        },
        .NOFOLLOW = policy.final_symlink == .no_follow,
        .NONBLOCK = true,
    };
    if (@hasField(std.posix.O, "CLOEXEC")) flags.CLOEXEC = true;
    if (@hasField(std.posix.O, "LARGEFILE")) flags.LARGEFILE = true;
    if (@hasField(std.posix.O, "NOCTTY")) flags.NOCTTY = true;

    const fd = openat(dir.handle, sub_path, flags, 0) catch |err| switch (err) {
        error.NoDevice, error.SymLinkLoop, error.NotDir => return error.DurablePathUnsafe,
        else => return err,
    };
    var file = std.Io.File{
        .handle = fd,
        .flags = .{ .nonblocking = true },
    };
    errdefer file.close(getIo());
    const stat = try file.stat(getIo());
    try verifyOpenedRegularFileWithPolicy(stat, policy);
    // O_NONBLOCK has no effect on regular files in POSIX, so a read-only
    // regular file does not need two fcntl syscalls to clear it.
    if (policy.mode == .read_only) {
        file.flags.nonblocking = false;
    } else {
        try makeFileBlocking(&file);
    }
    return .{ .file = file, .stat = stat };
}

pub fn verifyOpenedRegularFile(
    stat: std.Io.File.Stat,
    mode: std.Io.Dir.OpenFileOptions.Mode,
) !void {
    return verifyOpenedRegularFileWithPolicy(stat, .{
        .mode = mode,
        .final_symlink = .no_follow,
        .hardlinks = .reject,
    });
}

fn verifyOpenedRegularFileWithPolicy(stat: std.Io.File.Stat, policy: RegularFileOpenPolicy) !void {
    if (stat.kind != .file) {
        return error.DurablePathUnsafe;
    }
    if (policy.hardlinks == .reject and stat.nlink > 1) {
        return error.DurablePathUnsafe;
    }
    if (policy.hardlinks == .reject and policy.mode != .read_only and stat.nlink != 1) {
        return error.DurablePathUnsafe;
    }
}

fn makeFileBlocking(file: *std.Io.File) !void {
    const current = while (true) {
        const rc = std.posix.system.fcntl(
            file.handle,
            std.posix.F.GETFL,
            @as(usize, 0),
        );
        switch (std.posix.errno(rc)) {
            .SUCCESS => break @as(usize, @intCast(rc)),
            .INTR => continue,
            else => return error.FileControlFailed,
        }
    };
    const nonblock = @as(usize, 1) << @bitOffsetOf(std.posix.O, "NONBLOCK");
    while (true) {
        const rc = std.posix.system.fcntl(
            file.handle,
            std.posix.F.SETFL,
            current & ~nonblock,
        );
        switch (std.posix.errno(rc)) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.FileControlFailed,
        }
    }
    file.flags.nonblocking = false;
}

/// The open system call on `path`, with EINTR retried. `std.posix.openat` has
/// no case for EROFS, and macOS reports a Unix socket as errno 102, which
/// `std.c.E` does not name: both reached `unexpectedErrno` and came back as
/// `error.Unexpected`, so this maps the errno itself (see `openErrno`). A path
/// with a NUL byte is `error.BadPathName`, where `toPosixPath` would trap.
/// Errno 102 is EOPNOTSUPP on macOS, which `open` also returns for `O_SHLOCK`
/// or `O_EXLOCK` on a file system without locks; no caller passes those flags,
/// and one that does must read `NoDevice` as that too.
pub fn openat(dir_fd: std.posix.fd_t, path: []const u8, flags: std.posix.O, mode: std.posix.mode_t) std.posix.OpenError!std.posix.fd_t {
    if (std.mem.findScalar(u8, path, 0) != null) return error.BadPathName;
    const path_z = try std.posix.toPosixPath(path);
    while (true) {
        if (comptime builtin.target.os.tag == .linux) {
            const rc = std.os.linux.openat(dir_fd, &path_z, flags, mode);
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => return @intCast(rc),
                .INTR => continue,
                else => |err| return openErrno(err),
            }
        } else if (comptime builtin.target.os.tag == .macos) {
            const rc = std.c.openat(dir_fd, &path_z, flags, @as(c_uint, mode));
            if (rc != -1) return rc;
            const err = std.c.errno(rc);
            if (err == .INTR) continue;
            return openErrno(err);
        } else {
            return std.posix.openatZ(dir_fd, &path_z, flags, mode);
        }
    }
}

/// The error for a failed open, named as `std.posix.openatZ` names it, with
/// two additions. A macOS socket (errno 102) is `NoDevice`, as Linux reports a
/// socket (ENXIO), because a socket is not a regular file. EROFS keeps its
/// cause, and EFAULT is a typed error, not `unreachable`.
fn openErrno(err: anytype) std.posix.OpenError {
    if (comptime builtin.target.os.tag == .macos) {
        if (@backingInt(err) == 102) return error.NoDevice;
    }
    return switch (err) {
        .ROFS => error.ReadOnlyFileSystem,
        .FAULT, .INVAL, .ILSEQ => error.BadPathName,
        .ACCES => error.AccessDenied,
        .FBIG, .OVERFLOW => error.FileTooBig,
        .ISDIR => error.IsDir,
        .LOOP => error.SymLinkLoop,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NAMETOOLONG => error.NameTooLong,
        .NFILE => error.SystemFdQuotaExceeded,
        .NODEV, .NXIO => error.NoDevice,
        .NOENT, .SRCH => error.FileNotFound,
        .NOMEM => error.SystemResources,
        .NOSPC => error.NoSpaceLeft,
        .NOTDIR => error.NotDir,
        .PERM => error.PermissionDenied,
        .EXIST => error.PathAlreadyExists,
        .BUSY => error.DeviceBusy,
        .OPNOTSUPP => error.FileLocksUnsupported,
        .AGAIN => error.WouldBlock,
        .TXTBSY => error.FileBusy,
        else => |e| std.posix.unexpectedErrno(e),
    };
}

/// Owner-only: a trace log can carry request details.
const append_file_mode = 0o600;

/// Opens `sub_path` for appending, creating it when missing, and returns it only
/// when it is a regular file. A relative path is taken from `dir`. The open never
/// waits: `O_NONBLOCK` makes a FIFO with no reader fail with `ENXIO`, and a FIFO
/// with a reader opens and is then refused by the descriptor check. Every other
/// non-regular file is refused by that check too.
fn openRegularFileForAppend(
    dir: std.Io.Dir,
    sub_path: []const u8,
    final_symlink: FinalSymlinkPolicy,
) !std.Io.File {
    const zio = getIo();
    const policy: RegularFileOpenPolicy = .{
        .mode = .write_only,
        .final_symlink = final_symlink,
        .hardlinks = .allow,
    };

    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        if (final_symlink == .no_follow) {
            const link = dir.statFile(zio, sub_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            };
            if (link) |stat| {
                if (stat.kind == .sym_link) return error.DurablePathUnsafe;
            }
        }
        // Windows and WASI have no POSIX mode bits, so the default permissions apply.
        var file = try dir.createFile(zio, sub_path, .{ .truncate = false });
        errdefer file.close(zio);
        try verifyOpenedRegularFileWithPolicy(try file.stat(zio), policy);
        return file;
    }

    var flags: std.posix.O = .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .APPEND = true,
        .NOFOLLOW = final_symlink == .no_follow,
        .NONBLOCK = true,
    };
    if (@hasField(std.posix.O, "CLOEXEC")) flags.CLOEXEC = true;
    if (@hasField(std.posix.O, "LARGEFILE")) flags.LARGEFILE = true;
    if (@hasField(std.posix.O, "NOCTTY")) flags.NOCTTY = true;

    const fd = openat(dir.handle, sub_path, flags, append_file_mode) catch |err| switch (err) {
        error.NoDevice, error.SymLinkLoop, error.NotDir, error.IsDir => return error.DurablePathUnsafe,
        else => return err,
    };
    var file = std.Io.File{
        .handle = fd,
        .flags = .{ .nonblocking = true },
    };
    errdefer file.close(zio);
    try verifyOpenedRegularFileWithPolicy(try file.stat(zio), policy);
    try makeFileBlocking(&file);
    return file;
}

/// `openRegularFileForAppend` for a path taken from the current directory. The
/// path may be absolute or relative to it.
pub fn openRegularFileForAppendAbsolute(path: []const u8, final_symlink: FinalSymlinkPolicy) !std.Io.File {
    return openRegularFileForAppend(std.Io.Dir.cwd(), path, final_symlink);
}

test "append open creates a missing regular file and appends to an existing one" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const alloc = std.testing.allocator;

    var first = try openRegularFileForAppend(tmp.dir, "trace.log", .follow);
    try first.writeStreamingAll(getIo(), "one ");
    first.close(getIo());

    var second = try openRegularFileForAppend(tmp.dir, "trace.log", .follow);
    try second.writeStreamingAll(getIo(), "two");
    second.close(getIo());

    var read = try tmp.dir.openFile(getIo(), "trace.log", .{});
    defer read.close(getIo());
    const bytes = try readFileToEnd(alloc, &read, 64);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("one two", bytes);
}

test "append open refuses a FIFO with no reader without blocking" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return error.SkipZigTest;
    }
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const fifo = try std.Io.Dir.path.join(alloc, &.{ root, "trace.fifo" });
    defer alloc.free(fifo);
    const fifo_z = try alloc.allocSentinel(u8, fifo.len, 0);
    defer alloc.free(fifo_z);
    @memcpy(fifo_z, fifo);
    try std.testing.expectEqual(@as(c_int, 0), fifo_c.mkfifo(fifo_z, 0o600));

    try std.testing.expectError(error.DurablePathUnsafe, openRegularFileForAppendAbsolute(fifo, .follow));
}

test "append open refuses a FIFO that has a reader, after the open" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return error.SkipZigTest;
    }
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const fifo = try std.Io.Dir.path.join(alloc, &.{ root, "trace.fifo" });
    defer alloc.free(fifo);
    const fifo_z = try alloc.allocSentinel(u8, fifo.len, 0);
    defer alloc.free(fifo_z);
    @memcpy(fifo_z, fifo);
    try std.testing.expectEqual(@as(c_int, 0), fifo_c.mkfifo(fifo_z, 0o600));

    // A reader is open, so the write open succeeds and the descriptor check decides.
    const reader_fd = try std.posix.openat(std.Io.Dir.cwd().handle, fifo, .{ .ACCMODE = .RDONLY, .NONBLOCK = true }, 0);
    var reader: std.Io.File = .{ .handle = reader_fd, .flags = .{ .nonblocking = true } };
    defer reader.close(getIo());
    try std.testing.expectError(error.DurablePathUnsafe, openRegularFileForAppendAbsolute(fifo, .follow));
}

test "append open refuses a symlink to a FIFO under either policy, and refuses a directory" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return error.SkipZigTest;
    }
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const fifo = try std.Io.Dir.path.join(alloc, &.{ root, "trace.fifo" });
    defer alloc.free(fifo);
    const fifo_z = try alloc.allocSentinel(u8, fifo.len, 0);
    defer alloc.free(fifo_z);
    @memcpy(fifo_z, fifo);
    try std.testing.expectEqual(@as(c_int, 0), fifo_c.mkfifo(fifo_z, 0o600));
    try tmp.dir.symLink(std.testing.io, fifo, "trace-link", .{});
    const link = try std.Io.Dir.path.join(alloc, &.{ root, "trace-link" });
    defer alloc.free(link);

    try std.testing.expectError(error.DurablePathUnsafe, openRegularFileForAppendAbsolute(link, .follow));
    try std.testing.expectError(error.DurablePathUnsafe, openRegularFileForAppendAbsolute(link, .no_follow));
    try tmp.dir.createDirPath(getIo(), "trace-dir");
    const dir_path = try std.Io.Dir.path.join(alloc, &.{ root, "trace-dir" });
    defer alloc.free(dir_path);
    try std.testing.expectError(error.DurablePathUnsafe, openRegularFileForAppendAbsolute(dir_path, .follow));
}

test "append open follows a symlink to a regular file, but not under no_follow" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return error.SkipZigTest;
    }
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try tmp.dir.writeFile(getIo(), .{ .sub_path = "target.log", .data = "" });
    try tmp.dir.symLink(std.testing.io, "target.log", "link.log", .{});
    const link = try std.Io.Dir.path.join(alloc, &.{ root, "link.log" });
    defer alloc.free(link);

    var file = try openRegularFileForAppendAbsolute(link, .follow);
    try file.writeStreamingAll(getIo(), "through link");
    file.close(getIo());
    try std.testing.expectError(error.DurablePathUnsafe, openRegularFileForAppendAbsolute(link, .no_follow));

    var target = try tmp.dir.openFile(getIo(), "target.log", .{});
    defer target.close(getIo());
    const bytes = try readFileToEnd(alloc, &target, 64);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("through link", bytes);
}

test "openAppendNoFollow refuses a FIFO at once and never waits for a reader" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return error.SkipZigTest;
    }
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const fifo = try std.Io.Dir.path.join(alloc, &.{ root, "journal.fifo" });
    defer alloc.free(fifo);
    const fifo_z = try alloc.dupeSentinel(u8, fifo, 0);
    defer alloc.free(fifo_z);
    try testing_fifo.makeFifo(fifo_z.ptr);

    var guard: testing_fifo.ReaderGuard = .{};
    try guard.start(fifo_z.ptr);
    defer guard.finish();
    const opened = openAppendNoFollow(tmp.dir, "journal.fifo");
    if (guard.fired.load(.seq_cst)) return error.FifoOpenBlocked;
    try std.testing.expectError(error.DurablePathUnsafe, opened);
}

test "openAppendNoFollow creates a missing file with mode 0600 and appends to it" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return error.SkipZigTest;
    }
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var first = try openAppendNoFollow(tmp.dir, "journal.jsonl");
    try first.writeStreamingAll(getIo(), "one\n");
    first.close(getIo());

    var second = try openAppendNoFollow(tmp.dir, "journal.jsonl");
    try second.writeStreamingAll(getIo(), "two\n");
    second.close(getIo());

    const stat = try tmp.dir.statFile(getIo(), "journal.jsonl", .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    var read = try tmp.dir.openFile(getIo(), "journal.jsonl", .{});
    defer read.close(getIo());
    const bytes = try readFileToEnd(alloc, &read, 64);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("one\ntwo\n", bytes);
}

test "read-only regular files remain valid when atomic replacement unlinks the descriptor" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return error.SkipZigTest;
    }
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(getIo(), .{ .sub_path = "target", .data = "old" });

    var file = try openExistingRegularFile(tmp.dir, "target", .read_only);
    defer file.close(getIo());
    try tmp.dir.writeFile(getIo(), .{ .sub_path = "replacement", .data = "new" });
    try tmp.dir.rename("replacement", tmp.dir, "target", getIo());

    const stat = try file.stat(getIo());
    try std.testing.expectEqual(@as(u64, 0), stat.nlink);
    try verifyOpenedRegularFile(stat, .read_only);
    try std.testing.expectError(
        error.DurablePathUnsafe,
        verifyOpenedRegularFile(stat, .read_write),
    );
    const bytes = try readFileToEnd(alloc, &file, 16);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("old", bytes);
}

test "read-only opens accept a file that a concurrent atomic replacement unlinks" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return error.SkipZigTest;
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(getIo(), .{ .sub_path = "target", .data = "v" });
    const Replacer = struct {
        dir: std.Io.Dir,
        stop: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            while (!self.stop.load(.acquire)) {
                self.dir.writeFile(getIo(), .{ .sub_path = "next", .data = "v" }) catch return;
                self.dir.rename("next", self.dir, "target", getIo()) catch return;
            }
        }
    };
    var replacer: Replacer = .{ .dir = tmp.dir };
    const thread = try std.Thread.spawn(.{}, Replacer.run, .{&replacer});
    defer {
        replacer.stop.store(true, .release);
        thread.join();
    }
    // Some lookups see the replaced file after its last link is gone.
    for (0..5000) |_| {
        var file = try openExistingRegularFile(tmp.dir, "target", .read_only);
        file.close(getIo());
    }
}

test "read-only regular file policy accepts hardlinks while durable policy rejects" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(getIo(), .{ .sub_path = "target", .data = "metadata" });
    try std.testing.expectEqual(
        @as(c_int, 0),
        std.c.linkat(tmp.dir.handle, "target", tmp.dir.handle, "alias", 0),
    );

    try std.testing.expectError(
        error.DurablePathUnsafe,
        openExistingRegularFile(tmp.dir, "target", .read_only),
    );
    var file = try openExistingReadOnlyRegularFile(tmp.dir, "target", .no_follow);
    defer file.close(getIo());
    const bytes = try readFileToEnd(alloc, &file, 64);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("metadata", bytes);
}

test "opened file path evidence rejects a deleted handle" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(getIo(), .{ .sub_path = "target", .data = "metadata" });

    var file = try openExistingReadOnlyRegularFile(tmp.dir, "target", .no_follow);
    defer file.close(getIo());
    try tmp.dir.deleteFile(getIo(), "target");
    try std.testing.expectError(error.HandlePathUnavailable, openedFilePathAlloc(alloc, file));
}

test "a failed open names EROFS, a device, a loop, a directory and a fault, and keeps the rest as std gives them" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const E = if (builtin.target.os.tag == .linux) std.os.linux.E else std.c.E;
    try std.testing.expectEqual(error.ReadOnlyFileSystem, openErrno(E.ROFS));
    try std.testing.expectEqual(error.NoDevice, openErrno(E.NXIO));
    try std.testing.expectEqual(error.NoDevice, openErrno(E.NODEV));
    try std.testing.expectEqual(error.SymLinkLoop, openErrno(E.LOOP));
    try std.testing.expectEqual(error.NotDir, openErrno(E.NOTDIR));
    try std.testing.expectEqual(error.IsDir, openErrno(E.ISDIR));
    try std.testing.expectEqual(error.AccessDenied, openErrno(E.ACCES));
    try std.testing.expectEqual(error.BadPathName, openErrno(E.FAULT));
    try std.testing.expectEqual(error.FileNotFound, openErrno(E.NOENT));
    try std.testing.expectEqual(error.PathAlreadyExists, openErrno(E.EXIST));
    if (comptime builtin.target.os.tag == .macos) {
        try std.testing.expectEqual(error.NoDevice, openErrno(@as(E, @fromBackingInt(@intCast(102)))));
    }
}

test "a Unix socket at a durable path is DurablePathUnsafe for read-only, read-write, and append opens" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const sys = std.posix.system;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rc = sys.socket(sys.AF.UNIX, sys.SOCK.STREAM, 0);
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(rc));
    const sock: std.posix.fd_t = @intCast(rc);
    defer _ = sys.close(sock);
    // The path is relative to the working folder, so it fits macOS's 104-byte socket name.
    var addr: sys.sockaddr.un = .{ .path = @splat(0) };
    _ = try std.mem.print(addr.path[0 .. addr.path.len - 1], ".zig-cache/tmp/{s}/sock", .{&tmp.sub_path});
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(sys.bind(sock, @ptrCast(&addr), @sizeOf(sys.sockaddr.un))));
    try std.testing.expectError(error.DurablePathUnsafe, openExistingRegularFile(tmp.dir, "sock", .read_only));
    try std.testing.expectError(error.DurablePathUnsafe, openExistingRegularFile(tmp.dir, "sock", .read_write));
    try std.testing.expectError(error.DurablePathUnsafe, openAppendNoFollow(tmp.dir, "sock"));
}

test "openat refuses a path with a NUL byte as BadPathName instead of trapping" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectError(
        error.BadPathName,
        openat(tmp.dir.handle, "a\x00b", .{ .ACCMODE = .RDONLY }, 0),
    );
}

pub fn setEnvironMap(m: *const std.process.Environ.Map) void {
    global_environ = m;
    global_environ_block = null;
    global_raw_environ = null;
    global_libc_environ = false;
}

fn setEnvironBlock(block: std.process.Environ.Block) void {
    global_environ = null;
    global_environ_block = block;
    global_raw_environ = null;
    global_libc_environ = false;
}

/// Installs the environment `main` received. libc never frees that array,
/// so it stays readable even after the process changes its environment.
pub fn setRawEnviron(raw: RawEnviron) void {
    global_environ = null;
    global_environ_block = null;
    global_raw_environ = raw;
    global_libc_environ = false;
}

/// Reads the environment from libc at each use, for a library loaded into a
/// process whose host can change the environment at any time. Growing the
/// environment lets libc move its array and free the old one, so no pointer
/// to it is kept between uses.
pub fn setLibcEnviron() void {
    global_environ = null;
    global_environ_block = null;
    global_raw_environ = null;
    global_libc_environ = true;
}

/// Test-only: removes the installed environment, returning to the state a
/// test binary starts in. `getenv` then finds nothing, as with an empty map,
/// but child processes inherit the test runner's environment instead of none.
/// A fixture that installs its own environment calls this on teardown, so a
/// later test sees the same environment whichever tests ran before it.
pub fn resetEnvironForTest() void {
    if (comptime !builtin.is_test) @compileError("resetEnvironForTest is test-only");
    global_environ = null;
    global_environ_block = null;
    global_raw_environ = null;
    global_libc_environ = false;
}

pub fn getenv(key: []const u8) ?[]const u8 {
    if (global_environ) |m| return m.get(key);
    if (global_environ_block) |block| return getenvFromBlock(block, key);
    if (global_raw_environ) |raw| return getenvFromLibc(key) orelse getenvFromRaw(raw, key);
    if (global_libc_environ) {
        if (getenvFromLibc(key)) |value| return value;
        // getenvFromLibc copies the key into a 128-byte buffer.
        if (key.len < 128) return null;
        return getenvFromRaw(liveLibcEnviron() orelse return null, key);
    }
    return null;
}

/// The text of an `FX_*` override, by `overrideText`, or null when it is
/// unset. Every reader of an override's text goes through it. Borrows
/// process environment storage.
pub fn envOverrideText(name: []const u8) ?[]const u8 {
    return overrideText(getenv(name) orelse return null);
}

/// An override's text: `raw` trimmed, or null when it is blank. A blank
/// override names no value, so it never applies and is never refused. A host
/// that hands in such a value another way, such as libfx's native `model`
/// option, reads it by this rule too.
pub fn overrideText(raw: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    return if (trimmed.len > 0) trimmed else null;
}

/// The value of `key` when it is an absolute path, else null. A test control
/// reads its file path with this: the absolute file calls take no other kind,
/// and a relative path would crash fx or put a file in the workspace.
pub fn getenvAbsolutePath(key: []const u8) ?[]const u8 {
    return absolutePath(getenv(key));
}

/// `value` when it is an absolute path, else null.
pub fn absolutePath(value: ?[]const u8) ?[]const u8 {
    const path = value orelse return null;
    return if (std.Io.Dir.path.isAbsolute(path)) path else null;
}

/// The real path of the home folder, owned by the caller. Null when `home` is
/// missing, relative, or cannot be resolved.
pub fn realHomeAlloc(alloc: std.mem.Allocator, home: ?[]const u8) error{OutOfMemory}!?[]const u8 {
    const path = absolutePath(home) orelse return null;
    return realpathAlloc(alloc, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

/// The environment array libc holds now, valid only until the process next
/// changes its environment.
fn liveLibcEnviron() ?RawEnviron {
    if (comptime !builtin.link_libc) return null;
    return @ptrCast(std.c.environ);
}

/// What fx tells the user when `homeDir` returns null, after a prefix such as
/// `fx mcp: `.
pub const no_home_dir_reason = "HOME is not set to an absolute path";

/// The home directory fx keeps its own files under: `HOME` when it is an
/// absolute path, otherwise `FX_HOME`'s parent, or null when `FX_HOME` is
/// unset too. An empty or relative `HOME` counts as unset, so fx never builds
/// profile paths relative to the current folder. Child processes still
/// inherit `HOME` unchanged.
pub fn homeDir() ?[]const u8 {
    // With HOME unset, FX_HOME alone names fx's files, so its parent serves.
    const home = getenv("HOME") orelse return profile_paths.fxHomeParent();
    if (!std.Io.Dir.path.isAbsolute(home)) return profile_paths.fxHomeParent();
    return home;
}

pub fn e2eFailIfDurableMutationAttempted() void {
    const enabled = getenv("FX_TEST_FAIL_ON_DURABLE_MUTATION") orelse return;
    if (!std.mem.eql(u8, enabled, "1")) return;
    std.process.exit(86);
}

pub fn environMap() ?*const std.process.Environ.Map {
    return global_environ;
}

pub const CloneEnvironMapError = std.mem.Allocator.Error ||
    std.process.Environ.CreateMapError ||
    error{EnvironmentUnavailable};

pub fn cloneEnvironMap(
    alloc: std.mem.Allocator,
) CloneEnvironMapError!std.process.Environ.Map {
    if (global_environ) |map| return map.clone(alloc);
    if (global_environ_block) |block| {
        return std.process.Environ.createMap(.{ .block = block }, alloc);
    }
    if (global_raw_environ) |raw| return mapFromRaw(alloc, raw);
    if (global_libc_environ) return mapFromRaw(alloc, liveLibcEnviron() orelse return error.EnvironmentUnavailable);
    if (comptime builtin.is_test) return std.process.Environ.createMap(std.testing.environ, alloc);
    return error.EnvironmentUnavailable;
}

/// A copy of `raw`, owned by the caller.
fn mapFromRaw(alloc: std.mem.Allocator, raw: RawEnviron) CloneEnvironMapError!std.process.Environ.Map {
    var len: usize = 0;
    while (raw[len] != null) : (len += 1) {}
    const entries: []const [*:0]const u8 = @ptrCast(raw[0..len]);
    var map = std.process.Environ.Map.init(alloc);
    errdefer map.deinit();
    try map.putPosixBlock(.{ .slice = entries });
    return map;
}

fn getenvFromBlock(block: std.process.Environ.Block, key: []const u8) ?[]const u8 {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .freestanding or builtin.target.os.tag == .other) {
        return null;
    }
    if (comptime (builtin.target.os.tag == .wasi or builtin.target.os.tag == .emscripten) and !builtin.link_libc) {
        return null;
    }

    const view = block.view();
    for (view.slice) |entry_z| {
        const entry = std.mem.sliceTo(entry_z, 0);
        if (entry.len <= key.len or entry[key.len] != '=') continue;
        if (std.mem.eql(u8, entry[0..key.len], key)) return entry[key.len + 1 ..];
    }
    return null;
}

fn getenvFromRaw(raw: RawEnviron, key: []const u8) ?[]const u8 {
    @setRuntimeSafety(false);
    var i: usize = 0;
    while (raw[i]) |entry_z| : (i += 1) {
        const entry = std.mem.sliceTo(entry_z, 0);
        if (entry.len <= key.len or entry[key.len] != '=') continue;
        if (std.mem.eql(u8, entry[0..key.len], key)) return entry[key.len + 1 ..];
    }
    return null;
}

fn getenvFromLibc(key: []const u8) ?[]const u8 {
    if (comptime !builtin.link_libc) return null;
    if (key.len >= 128) return null;

    var key_buf: [128]u8 = undefined;
    @memcpy(key_buf[0..key.len], key);
    key_buf[key.len] = 0;
    const value_z = std.c.getenv(key_buf[0..key.len :0].ptr) orelse return null;
    return std.mem.sliceTo(value_z, 0);
}

pub var test_after_reader_init: if (builtin.is_test) ?*const fn (*std.Io.File.Reader) void else void =
    if (builtin.is_test) null else {};

var test_max_positional_read_bytes: if (builtin.is_test) ?usize else void =
    if (builtin.is_test) null else {};

fn readPositionalStep(file: *std.Io.File, zio: std.Io, dest: []u8, offset: u64) !usize {
    const slice = if (comptime builtin.is_test) blk: {
        if (test_max_positional_read_bytes) |cap| break :blk dest[0..@min(dest.len, cap)];
        break :blk dest;
    } else dest;
    return file.readPositional(zio, &.{slice}, offset);
}

/// Bytes that `readFileToEnd` asks for in one step, which is also the size of
/// its file reader's buffer.
const read_chunk_bytes: usize = 8192;

/// Reads all of `file` into memory, owned by `alloc`. A file of `max_bytes` or
/// more bytes is `error.StreamTooLong`.
pub fn readFileToEnd(alloc: std.mem.Allocator, file: *std.Io.File, max_bytes: usize) ![]u8 {
    var reader_err: ?anyerror = null;
    return readFileToEndWithReaderErr(alloc, file, max_bytes, &reader_err);
}

/// `readFileToEnd`, except that a read a cancel ended fails with `error.Canceled`, not `error.ReadFailed`.
pub fn readFileToEndPassingCancel(alloc: std.mem.Allocator, file: *std.Io.File, max_bytes: usize) ![]u8 {
    var reader_err: ?anyerror = null;
    return readFileToEndWithReaderErr(alloc, file, max_bytes, &reader_err) catch |err| {
        if (err == error.ReadFailed) if (reader_err) |read_err| if (read_err == error.Canceled) return error.Canceled;
        return err;
    };
}

/// `readFileToEnd`, and on `error.ReadFailed` it stores the file reader's own
/// error in `reader_err`. A failed read reports only `ReadFailed`, so a caller
/// that tells a revoked terminal from a read error needs the stored one.
pub fn readFileToEndWithReaderErr(
    alloc: std.mem.Allocator,
    file: *std.Io.File,
    max_bytes: usize,
    reader_err: *?anyerror,
) ![]u8 {
    const zio = getIo();
    var read_buf: [read_chunk_bytes]u8 = undefined;
    var r = file.reader(zio, &read_buf);
    // The reader's buffer, `read_buf`, keeps file bytes past the last step, and a file can hold a
    // secret, such as a saved login. A test hook may give the reader a buffer of its own to look at.
    defer std.crypto.secureZero(u8, r.interface.buffer);
    if (comptime builtin.is_test) {
        if (test_after_reader_init) |hook| hook(&r);
    }
    // A file of exactly `max_bytes` is too long. The loop reads with
    // `readSliceShort`, not `appendRemaining`: that one sends through
    // `Writer.Allocating.sendFile`, which keeps one `stat` size and overflows
    // `size - pos` when the file grows during the read. A short step means the
    // stream ended, so the loop stops there.
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(alloc);
    while (true) {
        const remaining = max_bytes - content.items.len;
        if (remaining == 0) return error.StreamTooLong;
        const grow_by = @min(remaining, read_chunk_bytes);
        try content.ensureUnusedCapacity(alloc, grow_by);
        const dest = content.unusedCapacitySlice()[0..grow_by];
        const n = r.interface.readSliceShort(dest) catch |err| {
            reader_err.* = r.err;
            return err;
        };
        content.items.len += n;
        if (n < grow_by) break;
    }
    return content.toOwnedSlice(alloc);
}

/// Reads all of a verified regular `file` whose post-open `known_size` is
/// already known, avoiding the extra `stat` that `readFileToEnd` pays for
/// streams while still looping on short positional reads until EOF (`n == 0`).
/// A file of `max_bytes` or more bytes is `error.StreamTooLong`. Caller owns
/// the returned bytes.
pub fn readOpenedRegularFileToEnd(
    alloc: std.mem.Allocator,
    file: *std.Io.File,
    known_size: u64,
    max_bytes: usize,
) ![]u8 {
    if (known_size >= max_bytes) return error.StreamTooLong;
    if (comptime builtin.is_test) {
        if (test_after_reader_init != null) return readFileToEnd(alloc, file, max_bytes);
    }
    const zio = getIo();
    if (known_size < read_chunk_bytes) {
        var stack_buf: [read_chunk_bytes]u8 = undefined;
        defer std.crypto.secureZero(u8, &stack_buf);
        const cap: usize = @min(max_bytes, stack_buf.len);
        var filled: usize = 0;
        while (filled < cap) {
            const n = try readPositionalStep(file, zio, stack_buf[filled..cap], filled);
            if (n == 0) return alloc.dupe(u8, stack_buf[0..filled]);
            filled += n;
        }
        if (filled >= max_bytes) return error.StreamTooLong;
        // File grew past `stack_buf.len`: copy what we read and continue.
        var content: std.ArrayList(u8) = .empty;
        defer content.deinit(alloc);
        try content.appendSlice(alloc, stack_buf[0..filled]);
        while (true) {
            const remaining = max_bytes - content.items.len;
            if (remaining == 0) return error.StreamTooLong;
            const grow_by = @min(remaining, read_chunk_bytes);
            try content.ensureUnusedCapacity(alloc, grow_by);
            const dest = content.unusedCapacitySlice()[0..grow_by];
            const n = try readPositionalStep(file, zio, dest, content.items.len);
            if (n == 0) break;
            content.items.len += n;
        }
        return content.toOwnedSlice(alloc);
    }

    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(alloc);
    const initial_cap: usize = @min(max_bytes, @as(usize, @intCast(known_size)) + 1);
    try content.ensureTotalCapacity(alloc, initial_cap);
    while (true) {
        const remaining = max_bytes - content.items.len;
        if (remaining == 0) return error.StreamTooLong;
        const grow_by = @min(remaining, @max(read_chunk_bytes, initial_cap -| content.items.len));
        try content.ensureUnusedCapacity(alloc, grow_by);
        const dest = content.unusedCapacitySlice()[0..grow_by];
        const n = try readPositionalStep(file, zio, dest, content.items.len);
        if (n == 0) break;
        content.items.len += n;
    }
    return content.toOwnedSlice(alloc);
}

fn readFileToEndZ(alloc: std.mem.Allocator, file: *std.Io.File, max_bytes: usize) ![:0]u8 {
    const data = try readFileToEnd(alloc, file, max_bytes);
    errdefer alloc.free(data);
    const result = try alloc.realloc(data, data.len + 1);
    result[data.len] = 0;
    return result[0..data.len :0];
}

/// What reading a file at a path found. `unreadable` covers a failed open or
/// read, and any path that is not a regular file, such as a FIFO, a device, or
/// a directory.
pub const FileRead = union(enum) {
    missing,
    unreadable,
    too_large,
    bytes: []const u8,
};

/// Reads the regular file at the absolute `path`, up to `max_bytes`, and returns
/// its bytes in `alloc`. A file of exactly `max_bytes` is too large, as with
/// `readFileToEnd`. The open is `openExistingReadOnlyRegularFile`, which refuses
/// a FIFO or another special file before it opens the path, and checks the
/// opened file again. A symbolic link is followed, as the crash and shutdown
/// readers did before. An allocation failure reads as unreadable.
pub fn readRegularFile(alloc: std.mem.Allocator, path: []const u8, max_bytes: usize) FileRead {
    var file = openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), path, .follow) catch |err| return switch (err) {
        error.FileNotFound => .missing,
        else => .unreadable,
    };
    defer file.close(getIo());
    const bytes = readFileToEnd(alloc, &file, max_bytes) catch |err| return switch (err) {
        error.StreamTooLong => .too_large,
        else => .unreadable,
    };
    return .{ .bytes = bytes };
}

// Called from hundreds of sites; one out-of-line copy keeps each call small.
pub noinline fn milliTimestamp() i64 {
    const ts = std.Io.Timestamp.now(getIo(), .real);
    return @intCast(@divFloor(ts.nanoseconds, 1_000_000));
}

pub noinline fn nanoTimestamp() i128 {
    const ts = std.Io.Timestamp.now(getIo(), .real);
    return @intCast(ts.nanoseconds);
}

/// A file time in milliseconds on the real clock, held at the ends of `i64`.
/// A file system can report any time, also one whose milliseconds do not fit
/// an `i64`, so a time far in the past stays the oldest and one far in the
/// future stays the newest when files are sorted by it (RULES S6).
pub fn fileTimeMs(time: std.Io.Timestamp) i64 {
    const ms = @divFloor(time.nanoseconds, std.time.ns_per_ms);
    return std.math.cast(i64, ms) orelse if (ms < 0) std.math.minInt(i64) else std.math.maxInt(i64);
}

test "a file time holds at the ends of i64 on both sides" {
    const at = struct {
        fn ns(value: i96) std.Io.Timestamp {
            return .{ .nanoseconds = value };
        }
    };
    try std.testing.expectEqual(@as(i64, 0), fileTimeMs(at.ns(0)));
    try std.testing.expectEqual(@as(i64, 1_800_000_000_000), fileTimeMs(at.ns(1_800_000_000_000 * std.time.ns_per_ms + 999_999)));
    try std.testing.expectEqual(@as(i64, -1), fileTimeMs(at.ns(-1)));
    const far_ns = @as(i96, 10_000_000_000_000_000) * std.time.ns_per_s;
    try std.testing.expectEqual(std.math.maxInt(i64), fileTimeMs(at.ns(far_ns)));
    try std.testing.expectEqual(std.math.minInt(i64), fileTimeMs(at.ns(-far_ns)));
    try std.testing.expectEqual(std.math.maxInt(i64), fileTimeMs(at.ns(std.math.maxInt(i96))));
    try std.testing.expectEqual(std.math.minInt(i64), fileTimeMs(at.ns(std.math.minInt(i96))));
}

/// The deadline `duration_ms` after `now_ms`, held at the largest time
/// instead of overflowing.
pub fn addMillis(now_ms: i64, duration_ms: i64) i64 {
    return std.math.add(i64, now_ms, duration_ms) catch std.math.maxInt(i64);
}

/// How long before `now_ms`, on the real clock, a file was last changed at
/// `modified`, in milliseconds, held at the ends of `i64`. A file system can
/// report any time, also one whose milliseconds do not fit an `i64`, so the
/// difference is taken in nanoseconds, where it always fits (RULES S6). A time
/// after `now_ms` gives a negative age.
pub fn fileAgeMs(now_ms: i64, modified: std.Io.Timestamp) i64 {
    const age_ns = @as(i128, now_ms) * std.time.ns_per_ms - modified.nanoseconds;
    const age_ms = @divFloor(age_ns, std.time.ns_per_ms);
    return std.math.cast(i64, age_ms) orelse if (age_ms < 0) std.math.minInt(i64) else std.math.maxInt(i64);
}

test "a file's age holds at the ends of i64 for any time the file system gives" {
    const now_ms: i64 = 1_800_000_000_000;
    const at = struct {
        fn ns(value: i96) std.Io.Timestamp {
            return .{ .nanoseconds = value };
        }
    };
    try std.testing.expectEqual(@as(i64, 0), fileAgeMs(now_ms, at.ns(@as(i96, now_ms) * std.time.ns_per_ms)));
    try std.testing.expectEqual(@as(i64, 60_000), fileAgeMs(now_ms, at.ns(@as(i96, now_ms - 60_000) * std.time.ns_per_ms)));
    try std.testing.expectEqual(@as(i64, -1), fileAgeMs(now_ms, at.ns(@as(i96, now_ms) * std.time.ns_per_ms + 1)));
    try std.testing.expectEqual(now_ms, fileAgeMs(now_ms, at.ns(0)));
    const far_ns = @as(i96, 10_000_000_000_000_000) * std.time.ns_per_s;
    try std.testing.expectEqual(std.math.minInt(i64), fileAgeMs(now_ms, at.ns(far_ns)));
    try std.testing.expectEqual(std.math.maxInt(i64), fileAgeMs(now_ms, at.ns(-far_ns)));
    try std.testing.expectEqual(std.math.minInt(i64), fileAgeMs(std.math.minInt(i64), at.ns(std.math.maxInt(i96))));
    try std.testing.expectEqual(std.math.maxInt(i64), fileAgeMs(std.math.maxInt(i64), at.ns(std.math.minInt(i96))));
}

/// Milliseconds on the awake clock, which every process on the machine shares
/// and which stops while the machine sleeps (mach uptime on macOS). For
/// timeouts one process sets and another reads.
pub fn awakeMilliTimestamp() i64 {
    const ts = std.Io.Timestamp.now(getIo(), .awake);
    return @intCast(@divFloor(ts.nanoseconds, 1_000_000));
}

pub fn writeFileAtomic(alloc: std.mem.Allocator, path: []const u8, text: []const u8) !void {
    e2eFailIfDurableMutationAttempted();
    const maybe_existing_permissions = existingFilePermissions(path);
    if (maybe_existing_permissions) |existing_permissions| {
        if (existing_permissions.toMode() & 0o222 == 0) return error.AccessDenied;
    }
    const permissions = maybe_existing_permissions orelse .default_file;
    const temp_path = try alloc.print("{s}.tmp.{d}", .{ path, nanoTimestamp() });
    defer alloc.free(temp_path);

    var cleanup_temp = true;
    defer if (cleanup_temp) std.Io.Dir.deleteFileAbsolute(getIo(), temp_path) catch {};

    {
        var file = try std.Io.Dir.createFileAbsolute(getIo(), temp_path, .{ .truncate = true, .permissions = permissions });
        defer file.close(getIo());
        try file.writeStreamingAll(getIo(), text);
        try file.sync(getIo());
    }

    try std.Io.Dir.renameAbsolute(temp_path, path, getIo());
    cleanup_temp = false;
}

const private_dir_permissions = std.Io.File.Permissions.fromMode(0o700);
const private_file_permissions = std.Io.File.Permissions.fromMode(0o600);

pub const VerifiedDir = struct {
    dir: std.Io.Dir,

    pub fn close(self: *VerifiedDir) void {
        self.dir.close(getIo());
        self.* = undefined;
    }
};

fn defaultSyncFile(_: ?*anyopaque, file: std.Io.File) anyerror!void {
    try file.sync(getIo());
}

fn defaultSyncDir(_: ?*anyopaque, dir: std.Io.Dir) anyerror!void {
    try syncVerifiedDir(dir);
}

pub const DurableOps = struct {
    ctx: ?*anyopaque = null,
    sync_file: *const fn (?*anyopaque, std.Io.File) anyerror!void = defaultSyncFile,
    sync_dir: *const fn (?*anyopaque, std.Io.Dir) anyerror!void = defaultSyncDir,
    /// When set, a replace that fails before its rename also records the
    /// error that stopped it, which `DurableReplacePreRenameFailed` omits.
    pre_rename_cause: ?*?anyerror = null,
};

fn defaultTryLock(_: ?*anyopaque, file: std.Io.File) anyerror!bool {
    return file.tryLock(getIo(), .exclusive);
}

fn defaultLockNow(_: ?*anyopaque) i64 {
    return milliTimestamp();
}

fn defaultLockSleep(_: ?*anyopaque, millis: u64) void {
    sleep(lockSleepNanos(millis));
}

fn lockSleepNanos(millis: u64) u64 {
    return millis *| std.time.ns_per_ms;
}

test "a lock sleep of the largest millisecond count saturates instead of overflowing" {
    try std.testing.expectEqual(std.math.maxInt(u64), lockSleepNanos(std.math.maxInt(u64)));
}

pub const LockOps = struct {
    ctx: ?*anyopaque = null,
    try_lock: *const fn (?*anyopaque, std.Io.File) anyerror!bool = defaultTryLock,
    now_ms: *const fn (?*anyopaque) i64 = defaultLockNow,
    sleep_ms: *const fn (?*anyopaque, u64) void = defaultLockSleep,
};

pub const TimedAdvisoryLock = struct {
    file: std.Io.File,

    pub fn release(self: *TimedAdvisoryLock) void {
        self.file.unlock(getIo());
        self.file.close(getIo());
        self.* = undefined;
    }
};

fn validateRelativeLeaf(name: []const u8) !void {
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) {
        return error.DurablePathUnsafe;
    }
    if (std.mem.findAny(u8, name, "/\\") != null) return error.DurablePathUnsafe;
}

fn verifyPrivateRegularFile(file: std.Io.File) !void {
    const stat = try file.stat(getIo());
    if (stat.kind != .file or stat.nlink != 1) return error.DurablePathUnsafe;
    if (stat.permissions.toMode() & 0o777 != 0o600) return error.PrivateStatePermissionsUnsupported;
}

/// Refuses a folder that is not a real folder only its owner can enter (0700).
pub fn verifyPrivateDirectory(dir: std.Io.Dir) !void {
    const stat = try dir.stat(getIo());
    if (stat.kind != .directory) return error.DurablePathUnsafe;
    if (stat.permissions.toMode() & 0o777 != 0o700) return error.PrivateStatePermissionsUnsupported;
}

/// The handle must come from an `openDir` that requested iteration. Linux returns an
/// `O_PATH` descriptor otherwise, and `fsync` rejects those with `EBADF`.
pub fn syncVerifiedDir(dir: std.Io.Dir) !void {
    if (comptime builtin.target.os.tag == .windows) return error.OperationUnsupported;
    while (true) {
        const rc = std.c.fsync(dir.handle);
        if (rc == 0) return;
        switch (std.c.errno(rc)) {
            .INTR => continue,
            .INVAL, .OPNOTSUPP => return error.OperationUnsupported,
            .NOSPC => return error.NoSpaceLeft,
            .DQUOT => return error.DiskQuota,
            .ROFS => return error.ReadOnlyFileSystem,
            else => return error.DirectorySyncFailed,
        }
    }
}

fn openOrCreateVerifiedPrivateChild(parent: std.Io.Dir, name: []const u8) !VerifiedDir {
    e2eFailIfDurableMutationAttempted();
    try validateRelativeLeaf(name);
    const zio = getIo();

    var created = false;
    var dir = parent.openDir(zio, name, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.FileNotFound => blk: {
            parent.createDir(zio, name, private_dir_permissions) catch |create_err| switch (create_err) {
                error.PathAlreadyExists => {},
                else => return create_err,
            };
            created = true;
            break :blk try parent.openDir(zio, name, .{
                .iterate = true,
                .follow_symlinks = false,
            });
        },
        error.SymLinkLoop, error.NotDir => return error.DurablePathUnsafe,
        else => return err,
    };
    errdefer dir.close(zio);

    dir.setPermissions(zio, private_dir_permissions) catch return error.PrivateStatePermissionsUnsupported;
    try verifyPrivateDirectory(dir);
    if (created) try syncVerifiedDir(parent);
    return .{ .dir = dir };
}

/// Opens an existing private folder, checked as
/// `openOrCreateVerifiedPrivateDir` checks it, without creating it: null
/// when it is missing.
pub fn openVerifiedPrivateDirIfPresent(parent: *VerifiedDir, name: []const u8) !?VerifiedDir {
    try validateRelativeLeaf(name);
    var dir = parent.dir.openDir(getIo(), name, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.SymLinkLoop, error.NotDir => return error.DurablePathUnsafe,
        else => return err,
    };
    errdefer dir.close(getIo());
    try verifyPrivateDirectory(dir);
    return .{ .dir = dir };
}

/// Opens an existing folder that need not be private: a real folder, never
/// through a symlink, whatever its mode, as an old release left a profile's
/// folders readable by others. Null when it is missing.
pub fn openRealDirIfPresent(parent: *VerifiedDir, name: []const u8) !?VerifiedDir {
    try validateRelativeLeaf(name);
    var dir = parent.dir.openDir(getIo(), name, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.SymLinkLoop, error.NotDir => return error.DurablePathUnsafe,
        else => return err,
    };
    errdefer dir.close(getIo());
    if ((try dir.stat(getIo())).kind != .directory) return error.DurablePathUnsafe;
    return .{ .dir = dir };
}

pub fn openOrCreateVerifiedPrivateDir(parent: *VerifiedDir, name: []const u8) !VerifiedDir {
    return openOrCreateVerifiedPrivateChild(parent.dir, name);
}

pub fn openOrCreateVerifiedPrivateDirFromDir(parent: std.Io.Dir, name: []const u8) !VerifiedDir {
    return openOrCreateVerifiedPrivateChild(parent, name);
}

fn validateReplaceTarget(dir: std.Io.Dir, name: []const u8) !void {
    const stat = dir.statFile(getIo(), name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        error.SymLinkLoop, error.NotDir => return error.DurablePathUnsafe,
        else => return err,
    };
    if (stat.kind != .file or stat.nlink != 1) return error.DurablePathUnsafe;
    if (stat.permissions.toMode() & 0o222 == 0) return error.AccessDenied;
}

fn cleanupVerifiedTemp(dir: std.Io.Dir, name: []const u8) void {
    const stat = dir.statFile(getIo(), name, .{ .follow_symlinks = false }) catch return;
    if (stat.kind != .file or stat.nlink != 1) return;
    dir.deleteFile(getIo(), name) catch {};
}

pub fn durableReplaceVerified(
    alloc: std.mem.Allocator,
    dir: *VerifiedDir,
    name: []const u8,
    bytes: []const u8,
) !void {
    return durableReplaceVerifiedWithOps(alloc, dir, name, bytes, .{});
}

fn preRenameFailed(ops: DurableOps, cause: anyerror) error{DurableReplacePreRenameFailed} {
    if (ops.pre_rename_cause) |slot| slot.* = cause;
    return error.DurableReplacePreRenameFailed;
}

pub fn durableReplaceVerifiedWithOps(
    alloc: std.mem.Allocator,
    dir: *VerifiedDir,
    name: []const u8,
    bytes: []const u8,
    ops: DurableOps,
) !void {
    e2eFailIfDurableMutationAttempted();
    try validateRelativeLeaf(name);
    validateReplaceTarget(dir.dir, name) catch |err| switch (err) {
        error.DurablePathUnsafe, error.AccessDenied => return err,
        else => return preRenameFailed(ops, err),
    };

    var random_bytes: [16]u8 = undefined;
    getIo().random(&random_bytes);
    const suffix = std.fmt.bytesToHex(random_bytes, .lower);
    const temp_name = try alloc.print(".{s}.tmp.{s}", .{ name, suffix });
    defer alloc.free(temp_name);

    var temp_exists = false;
    defer if (temp_exists) cleanupVerifiedTemp(dir.dir, temp_name);

    var file = dir.dir.createFile(getIo(), temp_name, .{
        .read = true,
        .truncate = false,
        .exclusive = true,
        .permissions = private_file_permissions,
        .resolve_beneath = true,
    }) catch |err| return preRenameFailed(ops, err);
    temp_exists = true;
    defer file.close(getIo());

    file.setPermissions(getIo(), private_file_permissions) catch return error.PrivateStatePermissionsUnsupported;
    verifyPrivateRegularFile(file) catch |err| switch (err) {
        error.DurablePathUnsafe, error.PrivateStatePermissionsUnsupported => return err,
        else => return preRenameFailed(ops, err),
    };
    file.writeStreamingAll(getIo(), bytes) catch |err| return preRenameFailed(ops, err);
    ops.sync_file(ops.ctx, file) catch |err| return preRenameFailed(ops, err);
    dir.dir.rename(temp_name, dir.dir, name, getIo()) catch |err| return preRenameFailed(ops, err);
    temp_exists = false;

    const final_stat = dir.dir.statFile(getIo(), name, .{ .follow_symlinks = false }) catch {
        return error.DurableReplacePostRenameFailed;
    };
    if (final_stat.kind != .file or final_stat.nlink != 1 or
        final_stat.permissions.toMode() & 0o777 != 0o600)
    {
        return error.DurableReplacePostRenameFailed;
    }
    ops.sync_dir(ops.ctx, dir.dir) catch return error.DurableReplacePostRenameFailed;
}

/// What an existing lock file's mode must be. A missing one is always
/// created private.
const LockFileMode = enum {
    /// 0600, as fx makes every lock file.
    private,
    /// Writable by its owner only, readable by anyone: a lock an older fx
    /// release left readable by others.
    owner_writable,
};

/// The group and other write bits.
const others_write_bits = 0o022;

/// Whether a group or other write bit is set: the one rule for state an
/// older fx release left readable by others, which fx reads only while no
/// one else can change it (D61 in `tests/tla/session_manager/system-design.md`).
pub fn othersCanWrite(permissions: std.Io.File.Permissions) bool {
    return permissions.toMode() & others_write_bits != 0;
}

/// `permissions` with the bits `othersCanWrite` checks cleared.
pub fn withoutOthersWrite(permissions: std.Io.File.Permissions) std.Io.File.Permissions {
    const mode = permissions.toMode();
    return .fromMode(mode & ~@as(@TypeOf(mode), others_write_bits));
}

/// A regular file only its owner can write, though others may read it.
fn verifyOwnerWritableRegularFile(file: std.Io.File) !void {
    const stat = try file.stat(getIo());
    if (stat.kind != .file or stat.nlink != 1) return error.DurablePathUnsafe;
    if (othersCanWrite(stat.permissions)) return error.PrivateStatePermissionsUnsupported;
}

fn openOrCreatePrivateLockFile(dir: *VerifiedDir, name: []const u8, existing: LockFileMode) !std.Io.File {
    try validateRelativeLeaf(name);
    const zio = getIo();

    var file = dir.dir.openFile(zio, name, .{
        .mode = .read_write,
        .allow_directory = false,
        .follow_symlinks = false,
        .resolve_beneath = true,
    }) catch |err| switch (err) {
        error.FileNotFound => blk: {
            const created = dir.dir.createFile(zio, name, .{
                .read = true,
                .truncate = false,
                .exclusive = true,
                .permissions = private_file_permissions,
                .resolve_beneath = true,
            }) catch |create_err| switch (create_err) {
                error.PathAlreadyExists => break :blk try dir.dir.openFile(zio, name, .{
                    .mode = .read_write,
                    .allow_directory = false,
                    .follow_symlinks = false,
                    .resolve_beneath = true,
                }),
                else => return create_err,
            };
            created.setPermissions(zio, private_file_permissions) catch {
                created.close(zio);
                return error.PrivateStatePermissionsUnsupported;
            };
            syncVerifiedDir(dir.dir) catch {
                created.close(zio);
                return error.DirectorySyncFailed;
            };
            break :blk created;
        },
        error.SymLinkLoop, error.IsDir, error.NotDir => return error.DurablePathUnsafe,
        else => return err,
    };
    errdefer file.close(zio);
    switch (existing) {
        .private => try verifyPrivateRegularFile(file),
        .owner_writable => try verifyOwnerWritableRegularFile(file),
    }
    return file;
}

pub fn acquireTimedAdvisoryLock(
    dir: *VerifiedDir,
    name: []const u8,
    deadline_ms: u64,
) !TimedAdvisoryLock {
    return acquireTimedAdvisoryLockControlled(dir, name, deadline_ms, null, .{});
}

/// `acquireTimedAdvisoryLock` on a lock file an older fx release made,
/// which may be readable by others, as such a release left its session
/// folders (D61 in `tests/tla/session_manager/system-design.md`). The file
/// keeps its mode; one others can write is refused.
pub fn acquireTimedAdvisoryLockOnOlderFile(
    dir: *VerifiedDir,
    name: []const u8,
    deadline_ms: u64,
) !TimedAdvisoryLock {
    return acquireTimedAdvisoryLockFile(dir, name, deadline_ms, null, .{}, .owner_writable);
}

pub fn acquireTimedAdvisoryLockWithOps(
    dir: *VerifiedDir,
    name: []const u8,
    deadline_ms: u64,
    ops: LockOps,
) !TimedAdvisoryLock {
    return acquireTimedAdvisoryLockControlled(dir, name, deadline_ms, null, ops);
}

pub fn acquireTimedAdvisoryLockCancellable(
    dir: *VerifiedDir,
    name: []const u8,
    deadline_ms: u64,
    cancel_flag: *const std.atomic.Value(bool),
) !TimedAdvisoryLock {
    return acquireTimedAdvisoryLockControlled(
        dir,
        name,
        deadline_ms,
        cancel_flag,
        .{},
    );
}

pub fn acquireTimedAdvisoryLockCancellableWithOps(
    dir: *VerifiedDir,
    name: []const u8,
    deadline_ms: u64,
    cancel_flag: *const std.atomic.Value(bool),
    ops: LockOps,
) !TimedAdvisoryLock {
    return acquireTimedAdvisoryLockControlled(
        dir,
        name,
        deadline_ms,
        cancel_flag,
        ops,
    );
}

fn acquireTimedAdvisoryLockControlled(
    dir: *VerifiedDir,
    name: []const u8,
    deadline_ms: u64,
    cancel_flag: ?*const std.atomic.Value(bool),
    ops: LockOps,
) !TimedAdvisoryLock {
    return acquireTimedAdvisoryLockFile(dir, name, deadline_ms, cancel_flag, ops, .private);
}

fn acquireTimedAdvisoryLockFile(
    dir: *VerifiedDir,
    name: []const u8,
    deadline_ms: u64,
    cancel_flag: ?*const std.atomic.Value(bool),
    ops: LockOps,
    existing: LockFileMode,
) !TimedAdvisoryLock {
    const file = try openOrCreatePrivateLockFile(dir, name, existing);
    errdefer file.close(getIo());

    const started = ops.now_ms(ops.ctx);
    const deadline: i64 = started + @as(i64, @intCast(deadline_ms));
    while (true) {
        if (cancel_flag) |flag| {
            if (flag.load(.acquire)) return error.Cancelled;
        }
        const locked = ops.try_lock(ops.ctx, file) catch |err| switch (err) {
            error.FileLocksUnsupported => return error.LockUnsupported,
            else => return err,
        };
        if (locked) return .{ .file = file };
        if (ops.now_ms(ops.ctx) >= deadline) return error.LockBusy;
        if (builtin.is_test) noteLockSleep();
        ops.sleep_ms(ops.ctx, @min(@as(u64, 10), deadline_ms));
    }
}

/// Test only: how many times a timed lock wait went to sleep because another holder had the lock.
var lock_sleeps: if (builtin.is_test) std.atomic.Value(u32) else void = if (builtin.is_test) .init(0) else {};

fn noteLockSleep() void {
    _ = lock_sleeps.fetchAdd(1, .acq_rel);
    getIo().futexWake(u32, &lock_sleeps.raw, std.math.maxInt(u32));
}

/// Test only: how many times a timed lock wait went to sleep, for `lockSleptSince`.
pub fn lockSleeps() u32 {
    if (!builtin.is_test) @compileError("lockSleeps is for tests");
    return lock_sleeps.load(.acquire);
}

/// Test only: waits until a timed lock wait went to sleep after `lockSleeps` was `count`, at most `limit_ms`; whether
/// one did.
pub fn lockSleptSince(count: u32, limit_ms: i64) bool {
    if (!builtin.is_test) @compileError("lockSleptSince is for tests");
    const deadline = milliTimestamp() + limit_ms;
    while (true) {
        const now = lock_sleeps.load(.acquire);
        if (now != count) return true;
        const left = deadline - milliTimestamp();
        if (left <= 0) return false;
        // A timeout or a cancel only goes back to the check.
        getIo().futexWaitTimeout(u32, &lock_sleeps.raw, now, .{ .duration = .{ .raw = .fromMilliseconds(left), .clock = .awake } }) catch {};
    }
}

pub fn copyFileAtomic(alloc: std.mem.Allocator, source_path: []const u8, dest_path: []const u8) !void {
    const zio = getIo();
    var source = openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), source_path, .follow) catch |err| return switch (err) {
        error.DurablePathUnsafe => error.NotRegularFile,
        else => err,
    };
    defer source.close(zio);

    const stat = try source.stat(zio);
    if (existingFilePermissions(dest_path)) |existing_permissions| {
        if (existing_permissions.toMode() & 0o222 == 0) return error.AccessDenied;
    }

    const temp_path = try alloc.print("{s}.tmp.{d}", .{ dest_path, nanoTimestamp() });
    defer alloc.free(temp_path);

    var cleanup_temp = true;
    defer if (cleanup_temp) std.Io.Dir.deleteFileAbsolute(zio, temp_path) catch {};

    {
        var dest = try std.Io.Dir.createFileAbsolute(zio, temp_path, .{ .truncate = true, .permissions = stat.permissions });
        defer dest.close(zio);

        var read_buf: [8192]u8 = undefined;
        var reader = source.readerStreaming(zio, &read_buf);
        var transfer_buf: [64 * 1024]u8 = undefined;
        while (true) {
            const n = try reader.interface.readSliceShort(&transfer_buf);
            try dest.writeStreamingAll(zio, transfer_buf[0..n]);
            if (n < transfer_buf.len) break;
        }
        try dest.sync(zio);
    }

    try std.Io.Dir.renameAbsolute(temp_path, dest_path, zio);
    cleanup_temp = false;
}

fn existingFilePermissions(path: []const u8) ?std.Io.File.Permissions {
    const stat = std.Io.Dir.cwd().statFile(getIo(), path, .{}) catch return null;
    if (stat.kind != .file) return null;
    return stat.permissions;
}

pub fn sleep(ns: u64) void {
    getIo().sleep(.{ .nanoseconds = @intCast(ns) }, .real) catch {};
}

/// How long a closer waits for a lock before it skips what it holds, so fx's
/// close path always reaches its exit (`session_adapter.closeOpenTurns`,
/// `request_recovery.closeActive`).
pub const close_wait_ms: u64 = 1_000;

/// Tries `mutex` until `ms` milliseconds have passed on the awake clock, polling
/// about every 5 ms, and reports whether it got the lock. The bound is that
/// clock, not a count of polls: a sleep that runs long only makes the next
/// check come later, and a sleep that fails only makes the next try come sooner.
pub fn lockWithin(mutex: *std.Io.Mutex, ms: u64) bool {
    const started_ms = awakeMilliTimestamp();
    const budget_ms: i64 = @intCast(ms);
    while (!mutex.tryLock()) {
        if (awakeMilliTimestamp() - started_ms >= budget_ms) return false;
        // Dropped on purpose: the clock check above ends the wait, so a failed
        // sleep cannot stretch it (RULES S6).
        getIo().sleep(.fromNanoseconds(5 * std.time.ns_per_ms), .awake) catch {};
    }
    return true;
}

test "lockWithin takes a free mutex at once" {
    var mutex: std.Io.Mutex = .init;
    try std.testing.expect(lockWithin(&mutex, 1000));
    mutex.unlock(getIo());
}

const HeldByOtherThread = struct {
    mutex: *std.Io.Mutex,
    locked_ready: std.Io.Event = .unset,
    release: std.Io.Event = .unset,

    fn hold(self: *@This()) void {
        self.mutex.lockUncancelable(getIo());
        self.locked_ready.set(getIo());
        self.release.waitUncancelable(getIo());
        self.mutex.unlock(getIo());
    }
};

test "lockWithin gives up on a mutex another thread holds once ms has passed on the awake clock" {
    var mutex: std.Io.Mutex = .init;
    var holder = HeldByOtherThread{ .mutex = &mutex };
    const thread = try std.Thread.spawn(.{}, HeldByOtherThread.hold, .{&holder});
    holder.locked_ready.waitUncancelable(getIo());
    const budget_ms: u64 = 100;
    const started_ms = awakeMilliTimestamp();
    const got = lockWithin(&mutex, budget_ms);
    const elapsed_ms = awakeMilliTimestamp() - started_ms;
    holder.release.set(getIo());
    thread.join();
    try std.testing.expect(!got);
    try std.testing.expect(elapsed_ms >= budget_ms);
    try std.testing.expect(elapsed_ms < budget_ms + 2000);
}

/// Reads terminal attributes. Every errno is an error, including the EBADF
/// that `std.posix.tcgetattr` treats as unreachable.
pub fn tcgetattr(fd: std.posix.fd_t) std.posix.TermiosGetError!std.posix.termios {
    var term = std.mem.zeroes(std.posix.termios);
    while (true) switch (tcgetattrErrno(fd, &term)) {
        .SUCCESS => return term,
        .INTR => continue,
        else => |err| return tcgetattrError(err),
    };
}

/// Whether a failed `tcgetattr` or `tcsetattr` says the descriptor is no
/// terminal, or no terminal any more: EBADF, ENOTTY, and ENOENT, which macOS
/// answers for the terminal of a window that closed (a tmux window's kill).
fn isNoTerminal(err: std.posix.E) bool {
    return switch (err) {
        .BADF, .NOTTY, .NOENT => true,
        else => false,
    };
}

/// The error of a failed `tcgetattr`.
fn tcgetattrError(err: std.posix.E) std.posix.TermiosGetError {
    if (isNoTerminal(err)) return error.NotATerminal;
    return std.posix.unexpectedErrno(err);
}

/// Linux issues the kernel ioctl: libc there writes a larger termios than Zig's.
fn tcgetattrErrno(fd: std.posix.fd_t, term: *std.posix.termios) std.posix.E {
    if (builtin.target.os.tag == .linux) return std.os.linux.errno(std.os.linux.tcgetattr(fd, term));
    return std.posix.errno(std.c.tcgetattr(fd, term));
}

/// Sets terminal attributes. Like `tcgetattr`, every failure is an error,
/// including the EBADF and EINVAL that `std.posix` treats as unreachable.
pub fn tcsetattr(
    fd: std.posix.fd_t,
    action: std.posix.TCSA,
    term: std.posix.termios,
) std.posix.TermiosSetError!void {
    while (true) switch (tcsetattrErrno(fd, action, &term)) {
        .SUCCESS => return,
        .INTR => continue,
        else => |err| return tcsetattrError(err),
    };
}

/// The error of a failed `tcsetattr`.
fn tcsetattrError(err: std.posix.E) std.posix.TermiosSetError {
    if (isNoTerminal(err)) return error.NotATerminal;
    return switch (err) {
        .IO => error.ProcessOrphaned,
        .INVAL => error.Unexpected,
        else => std.posix.unexpectedErrno(err),
    };
}

test "a closed window's terminal is no terminal for tcgetattr and tcsetattr, so nothing prints an unexpected errno" {
    try std.testing.expectEqual(error.NotATerminal, tcsetattrError(.NOENT));
    try std.testing.expectEqual(error.NotATerminal, tcsetattrError(.NOTTY));
    try std.testing.expectEqual(error.ProcessOrphaned, tcsetattrError(.IO));
    try std.testing.expectEqual(error.NotATerminal, tcgetattrError(.NOENT));
    try std.testing.expectEqual(error.NotATerminal, tcgetattrError(.BADF));
    try std.testing.expectEqual(error.NotATerminal, tcgetattrError(.NOTTY));
}

fn tcsetattrErrno(fd: std.posix.fd_t, action: std.posix.TCSA, term: *const std.posix.termios) std.posix.E {
    if (builtin.target.os.tag == .linux) return std.os.linux.errno(std.os.linux.tcsetattr(fd, action, term));
    return std.posix.errno(std.c.tcsetattr(fd, action, term));
}

/// Sets terminal `fd` to `term` at once and drops the input it has not read
/// yet, as TCSAFLUSH does, without TCSAFLUSH's wait for the output already
/// written to reach the terminal. A terminal that reads nothing, such as a
/// stalled window or a slow link, holds that wait for as long as it reads
/// nothing on macOS, whose pty queues the output, and with it fx's exit.
/// The output stays queued, in order, for when it reads again.
/// Every change of fx's own terminal mode that drops unread input goes
/// through here.
pub fn setTerminalMode(fd: std.posix.fd_t, term: std.posix.termios) std.posix.TermiosSetError!void {
    // A descriptor that cannot drop its input cannot take the mode either,
    // and `tcsetattr` reports that.
    while (dropUnreadInputErrno(fd) == .INTR) {}
    return tcsetattr(fd, .NOW, term);
}

/// The queue selector of `tcflush(3)` that drops received input not read yet.
const tciflush: c_int = if (builtin.target.os.tag == .linux) 0 else 1;
extern "c" fn tcflush(fd: c_int, queue_selector: c_int) c_int;

/// Drops the input that waits on the terminal `fd`, unread, and returns
/// whether the terminal took the drop. Only fx ask's exit uses it, for the
/// rest of a paste that must not reach the shell.
/// Async-signal-safe: one ioctl or tcflush(3).
pub fn dropQueuedInput(fd: std.posix.fd_t) bool {
    while (true) switch (dropUnreadInputErrno(fd)) {
        .SUCCESS => return true,
        .INTR => continue,
        else => return false,
    };
}

fn dropUnreadInputErrno(fd: std.posix.fd_t) std.posix.E {
    if (builtin.target.os.tag == .linux) return std.os.linux.errno(std.os.linux.ioctl(fd, std.os.linux.T.CFLSH, @intCast(tciflush)));
    return std.posix.errno(tcflush(fd, tciflush));
}

test "setting the terminal mode drops the input not read yet, as TCSAFLUSH did" {
    const test_pty = @import("test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;
    const pty = try test_pty.TestPty.open();
    defer pty.close();
    var raw = try tcgetattr(pty.slave);
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    try tcsetattr(pty.slave, .NOW, raw);
    try std.testing.expectEqual(@as(isize, 3), std.c.write(pty.master, "abc", 3));
    var fds = [_]std.posix.pollfd{.{ .fd = pty.slave, .events = std.posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&fds, 5000));

    try setTerminalMode(pty.slave, raw);
    fds[0].revents = 0;
    try std.testing.expectEqual(@as(usize, 0), try std.posix.poll(&fds, 0));
}

test "setting the terminal mode never waits for output the terminal has not read, and keeps it" {
    const test_pty = @import("test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;
    const pty = try test_pty.TestPty.open();
    defer pty.close();
    const original = try tcgetattr(pty.slave);
    var raw = original;
    raw.oflag.OPOST = false;
    try tcsetattr(pty.slave, .NOW, raw);
    // Nothing reads the master: write until the terminal takes no more.
    const nonblocking = @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true }));
    for ([_]std.posix.fd_t{ pty.slave, pty.master }) |fd| {
        const flags = std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0));
        try std.testing.expect(flags >= 0);
        try std.testing.expectEqual(@as(c_int, 0), std.c.fcntl(fd, std.c.F.SETFL, flags | nonblocking));
    }
    const chunk: [512]u8 = @splat('x');
    var queued: usize = 0;
    while (true) {
        const n = std.c.write(pty.slave, &chunk, chunk.len);
        if (n <= 0) break;
        queued += @intCast(n);
    }
    try std.testing.expect(queued > 0);

    // TCSAFLUSH waited here until something read all of it.
    try setTerminalMode(pty.slave, original);

    var buf: [4096]u8 = undefined;
    var read_back: usize = 0;
    while (read_back < queued) {
        var fds = [_]std.posix.pollfd{.{ .fd = pty.master, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&fds, 5000) == 0) break;
        const n = std.c.read(pty.master, &buf, buf.len);
        if (n <= 0) break;
        read_back += @intCast(n);
    }
    try std.testing.expectEqual(queued, read_back);
}

test "terminal attributes of a regular file report not a terminal" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "plain", .{});
    defer file.close(std.testing.io);
    try std.testing.expectError(error.NotATerminal, tcgetattr(file.handle));
    try std.testing.expectError(
        error.NotATerminal,
        tcsetattr(file.handle, .NOW, std.mem.zeroes(std.posix.termios)),
    );
}

test "terminal attributes of a closed descriptor are an error, not a panic" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "plain", .{});
    defer file.close(std.testing.io);
    // Closed, near the top of the file limit where opens rarely land; dup() if F_DUPFD fails.
    const floor: c_int = @intCast(@min((try std.posix.getrlimit(.NOFILE)).cur -| 1, 900));
    var closed = std.c.fcntl(file.handle, std.posix.F.DUPFD, floor);
    if (closed < 0) closed = std.c.dup(file.handle);
    try std.testing.expect(closed >= 0);
    try std.testing.expectEqual(@as(c_int, 0), std.c.close(closed));

    try std.testing.expectError(error.NotATerminal, tcgetattr(closed));
    try std.testing.expectError(
        error.NotATerminal,
        tcsetattr(closed, .NOW, std.mem.zeroes(std.posix.termios)),
    );
}

test "terminal attributes with an invalid action are an error, not a panic" {
    // macOS libc refuses the action with EINVAL before any ioctl. On Linux
    // the action selects the ioctl itself, so there is no safe invalid one.
    if (comptime !builtin.target.os.tag.isDarwin()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "plain", .{});
    defer file.close(std.testing.io);
    try std.testing.expectError(
        error.Unexpected,
        tcsetattr(file.handle, @fromBackingInt(99), std.mem.zeroes(std.posix.termios)),
    );
}

pub fn makeDirRecursive(path: []const u8) !void {
    const zio = getIo();
    if (std.Io.Dir.path.isAbsolute(path)) {
        std.Io.Dir.createDirAbsolute(zio, path, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => {
                if (std.Io.Dir.path.dirname(path)) |parent| try makeDirRecursive(parent);
                // Another thread or process may have created it since the first attempt.
                std.Io.Dir.createDirAbsolute(zio, path, .default_dir) catch |retry_err| switch (retry_err) {
                    error.PathAlreadyExists => {},
                    else => return retry_err,
                };
            },
        };
    } else {
        std.Io.Dir.cwd().createDirPath(zio, path) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
    }
}

const folder_race_threads = 8;
const folder_race_rounds = 200;

const FolderRacer = struct {
    path: []const u8,
    go: *const std.atomic.Value(bool),
    err: ?anyerror = null,

    fn run(self: *FolderRacer) void {
        while (!self.go.load(.acquire)) std.atomic.spinLoopHint();
        makeDirRecursive(self.path) catch |err| {
            self.err = err;
        };
    }
};

/// Runs `makeDirRecursive(path)` on several threads at once. Every thread is
/// joined before this returns, and the first error any thread got is returned.
fn makeDirRecursiveRace(path: []const u8) !void {
    var go = std.atomic.Value(bool).init(false);
    var racers: [folder_race_threads]FolderRacer = undefined;
    var threads: [folder_race_threads]std.Thread = undefined;
    var started: usize = 0;
    defer {
        go.store(true, .release);
        for (threads[0..started]) |thread| thread.join();
    }
    for (&racers, &threads) |*racer, *thread| {
        racer.* = .{ .path = path, .go = &go };
        thread.* = try std.Thread.spawn(.{}, FolderRacer.run, .{racer});
        started += 1;
    }
    go.store(true, .release);
    for (threads[0..started]) |thread| thread.join();
    started = 0;
    for (racers) |racer| {
        if (racer.err) |err| return err;
    }
}

test "makeDirRecursive: threads that create one deep folder at once all succeed" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    for (0..folder_race_rounds) |round| {
        const deep = try alloc.print("{s}/round-{d}/a/b/c/d", .{ root, round });
        defer alloc.free(deep);
        try makeDirRecursiveRace(deep);
        var dir = try std.Io.Dir.openDirAbsolute(getIo(), deep, .{});
        dir.close(getIo());
    }
}

/// The real path of the folder absolute `path` names, when this process can
/// open it now; null otherwise. Caller owns the result.
pub fn realFolderAlloc(alloc: std.mem.Allocator, path: []const u8) error{OutOfMemory}!?[]u8 {
    if (!std.Io.Dir.path.isAbsolute(path)) return null;
    var dir = std.Io.Dir.openDirAbsolute(getIo(), path, .{}) catch return null;
    dir.close(getIo());
    return realpathAlloc(alloc, path) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        // Gone or unreadable since the open: it names no folder now.
        else => null,
    };
}

test "realFolderAlloc resolves a link to the folder it names, and names no folder for a file or a relative path" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(getIo(), "real", .default_dir);
    try tmp.dir.symLink(getIo(), "real", "link", .{ .is_directory = true });
    (try tmp.dir.createFile(getIo(), "file", .{})).close(getIo());
    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const real = try std.Io.Dir.path.join(alloc, &.{ root, "real" });
    defer alloc.free(real);
    const link = try std.Io.Dir.path.join(alloc, &.{ root, "link" });
    defer alloc.free(link);
    const file = try std.Io.Dir.path.join(alloc, &.{ root, "file" });
    defer alloc.free(file);

    const through_link = (try realFolderAlloc(alloc, link)).?;
    defer alloc.free(through_link);
    try std.testing.expectEqualStrings(real, through_link);
    try std.testing.expect((try realFolderAlloc(alloc, file)) == null);
    try std.testing.expect((try realFolderAlloc(alloc, "real")) == null);
}

pub fn realpathAlloc(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    const path_z = try std.Io.Threaded.pathToPosix(path, &buf);
    var result_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const ptr = std.c.realpath(path_z, &result_buf) orelse {
        return switch (std.posix.errno(-1)) {
            .NOENT => error.FileNotFound,
            .NOTDIR => error.NotDir,
            .LOOP => error.SymLinkLoop,
            .ACCES => error.AccessDenied,
            .PERM => error.PermissionDenied,
            .NAMETOOLONG => error.NameTooLong,
            .INVAL => error.BadPathName,
            .IO => error.InputOutput,
            .NOMEM => error.OutOfMemory,
            else => |err| std.posix.unexpectedErrno(err),
        };
    };
    const resolved = std.mem.sliceTo(ptr, 0);
    return alloc.dupe(u8, resolved);
}

/// `path`, an existing place with no symlink on it such as a `realpathAlloc`
/// result, with its folder written as the file system stores it. On macOS one
/// folder opens by more than one spelling: through a firmlink, such as
/// `/System/Volumes/Data/Users` for `/Users`, and with a non-ASCII name in
/// another Unicode form. libc `realpath` keeps the firmlinked spelling; an open
/// folder's handle names the one path the file system stores, so two paths to
/// one place compare equal. Only a folder is opened, for events alone, so the
/// open needs no read access and cannot wait on or act on a file, FIFO, or
/// device: the nearest folder on the path that opens gives its stored path,
/// and the rest of the path stays as given below it. A path with no such
/// folder, and any path on another system, comes back as given. The caller
/// owns the result.
pub fn onDiskPathAlloc(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    if (comptime builtin.target.os.tag == .macos) {
        // The nearest folder on the path that opens, with the rest of the path as given below it.
        var folder = path;
        while (true) {
            if (try storedFolderPathAlloc(alloc, folder)) |stored| {
                if (folder.len == path.len) return stored;
                defer alloc.free(stored);
                const rest = std.mem.trimStart(u8, path[folder.len..], "/");
                return std.mem.concat(alloc, u8, &.{ std.mem.trimEnd(u8, stored, "/"), "/", rest });
            }
            const parent = std.Io.Dir.path.dirname(folder) orelse break;
            if (parent.len >= folder.len) break;
            folder = parent;
        }
    }
    return alloc.dupe(u8, path);
}

/// The stored path of the folder at `path`, or null when it is not a folder fx can open.
fn storedFolderPathAlloc(alloc: std.mem.Allocator, path: []const u8) !?[]u8 {
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    const path_z = std.Io.Threaded.pathToPosix(path, &buf) catch return null;
    const fd = std.c.open(path_z, .{ .EVTONLY = true, .DIRECTORY = true, .NOFOLLOW = true, .NONBLOCK = true, .NOCTTY = true, .CLOEXEC = true });
    if (fd < 0) return null;
    defer _ = std.c.close(fd);
    return handlePathAlloc(alloc, fd) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

fn handlePathAlloc(alloc: std.mem.Allocator, handle: std.Io.File.Handle) ![]u8 {
    if (comptime builtin.target.os.tag == .macos or builtin.target.os.tag == .ios) {
        // F_GETPATH (macOS fcntl command 50): resolve filesystem path for an fd.
        var path_buf: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
        const rc = std.c.fcntl(handle, @as(c_int, 50), @intFromPtr(&path_buf));
        if (rc == -1) return error.HandlePathUnavailable;
        return alloc.dupe(u8, std.mem.sliceTo(&path_buf, 0));
    } else if (comptime builtin.target.os.tag == .linux) {
        var fd_path_buf: [64:0]u8 = undefined;
        _ = std.mem.printSentinel(&fd_path_buf, "/proc/self/fd/{d}", .{handle}, 0) catch return error.HandlePathUnavailable;
        var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const rc = std.c.readlink(&fd_path_buf, &link_buf, link_buf.len);
        if (rc < 0) return error.HandlePathUnavailable;
        return alloc.dupe(u8, link_buf[0..@intCast(rc)]);
    } else {
        return error.HandlePathUnavailable;
    }
}

/// Returns absolute path evidence reported by an already-open regular file
/// handle. The caller owns the returned path. Deleted or otherwise
/// unresolvable handles fail closed.
pub fn openedFilePathAlloc(alloc: std.mem.Allocator, file: std.Io.File) ![]u8 {
    const stat = try file.stat(getIo());
    if (stat.kind != .file or stat.nlink == 0) return error.HandlePathUnavailable;
    const path = try handlePathAlloc(alloc, file.handle);
    errdefer alloc.free(path);
    if (!std.Io.Dir.path.isAbsolute(path)) return error.HandlePathUnavailable;
    if (comptime builtin.target.os.tag == .linux) {
        if (std.mem.endsWith(u8, path, " (deleted)")) return error.HandlePathUnavailable;
    }
    return path;
}

pub fn dirRealpathAlloc(alloc: std.mem.Allocator, dir: std.Io.Dir, sub_path: []const u8) ![]u8 {
    if (comptime builtin.target.os.tag == .macos or builtin.target.os.tag == .ios) {
        const dir_path = handlePathAlloc(alloc, dir.handle) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.FileNotFound,
        };
        if (sub_path.len == 0 or std.mem.eql(u8, sub_path, ".")) return dir_path;
        defer alloc.free(dir_path);
        const joined = try std.Io.Dir.path.join(alloc, &.{ dir_path, sub_path });
        defer alloc.free(joined);
        return realpathAlloc(alloc, joined);
    } else if (comptime builtin.target.os.tag == .linux) {
        const dir_path = handlePathAlloc(alloc, dir.handle) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.FileNotFound,
        };
        if (std.mem.endsWith(u8, dir_path, " (deleted)")) {
            alloc.free(dir_path);
            return error.FileNotFound;
        }
        if (sub_path.len == 0 or std.mem.eql(u8, sub_path, ".")) return dir_path;
        defer alloc.free(dir_path);
        const joined = try std.Io.Dir.path.join(alloc, &.{ dir_path, sub_path });
        defer alloc.free(joined);
        return realpathAlloc(alloc, joined);
    } else if (comptime builtin.target.os.tag == .wasi) {
        if (std.Io.Dir.path.isAbsolute(sub_path)) return alloc.dupe(u8, sub_path);
        return std.Io.Dir.path.resolveAlloc(alloc, &.{sub_path});
    } else {
        @compileError("dirRealpathAlloc not implemented for this OS");
    }
}

fn writeTempFile(dir: std.Io.Dir, name: []const u8, content: []const u8) !void {
    var file = try dir.createFile(getIo(), name, .{ .truncate = true });
    defer file.close(getIo());
    try file.writeStreamingAll(getIo(), content);
}

fn readTempFile(alloc: std.mem.Allocator, dir: std.Io.Dir, name: []const u8, max_bytes: usize) ![]u8 {
    var file = try dir.openFile(getIo(), name, .{});
    defer file.close(getIo());
    return readFileToEnd(alloc, &file, max_bytes);
}

test "getenv returns null before setEnvironMap" {
    const previous = global_environ;
    global_environ = null;
    defer global_environ = previous;

    try std.testing.expect(getenv("FX_IO_TEST") == null);
}

test "getenv returns set value after setEnvironMap" {
    const previous = global_environ;
    global_environ = null;
    defer global_environ = previous;

    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();
    try environ.put("FX_IO_TEST", "present");

    setEnvironMap(&environ);
    try std.testing.expectEqualStrings("present", getenv("FX_IO_TEST").?);
    global_environ = null;
}

test "homeDir accepts only an absolute HOME" {
    const previous = global_environ;
    defer global_environ = previous;

    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();
    setEnvironMap(&environ);
    try std.testing.expect(homeDir() == null);

    for ([_][]const u8{ "", "relative/home", "./home", "~" }) |value| {
        try environ.put("HOME", value);
        try std.testing.expect(homeDir() == null);
        // The raw value stays available to code that passes it on.
        try std.testing.expectEqualStrings(value, getenv("HOME").?);
    }

    try environ.put("HOME", "/Users/example");
    try std.testing.expectEqualStrings("/Users/example", homeDir().?);
}

test "environMap returns borrowed process environment map" {
    const previous = global_environ;
    global_environ = null;
    defer global_environ = previous;

    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();
    try environ.put("FX_CORE2_IO_TEST", "present");

    setEnvironMap(&environ);
    const borrowed = environMap().?;
    try std.testing.expectEqualStrings("present", borrowed.get("FX_CORE2_IO_TEST").?);
    global_environ = null;
}

test "cloneEnvironMap falls back to the test runner environment" {
    const previous_map = global_environ;
    const previous_block = global_environ_block;
    const previous_raw = global_raw_environ;
    global_environ = null;
    global_environ_block = null;
    global_raw_environ = null;
    defer {
        global_environ = previous_map;
        global_environ_block = previous_block;
        global_raw_environ = previous_raw;
    }

    var expected = try std.process.Environ.createMap(std.testing.environ, std.testing.allocator);
    defer expected.deinit();
    var cloned = try cloneEnvironMap(std.testing.allocator);
    defer cloned.deinit();
    try std.testing.expectEqualStrings(expected.get("PATH").?, cloned.get("PATH").?);
}

test "resetEnvironForTest gives child processes the test runner environment again" {
    const previous_map = global_environ;
    const previous_block = global_environ_block;
    const previous_raw = global_raw_environ;
    const previous_libc = global_libc_environ;
    defer {
        global_environ = previous_map;
        global_environ_block = previous_block;
        global_raw_environ = previous_raw;
        global_libc_environ = previous_libc;
    }

    var empty = std.process.Environ.Map.init(std.testing.allocator);
    defer empty.deinit();
    setEnvironMap(&empty);
    resetEnvironForTest();

    try std.testing.expect(environMap() == null);
    try std.testing.expect(getenv("PATH") == null);
    var expected = try std.process.Environ.createMap(std.testing.environ, std.testing.allocator);
    defer expected.deinit();
    var cloned = try cloneEnvironMap(std.testing.allocator);
    defer cloned.deinit();
    try std.testing.expectEqual(expected.count(), cloned.count());
    try std.testing.expectEqualStrings(expected.get("PATH").?, cloned.get("PATH").?);
}

test "cloneEnvironMap owns an independent copy of map environment state" {
    const previous_map = global_environ;
    const previous_block = global_environ_block;
    const previous_raw = global_raw_environ;
    defer {
        global_environ = previous_map;
        global_environ_block = previous_block;
        global_raw_environ = previous_raw;
    }

    var source = std.process.Environ.Map.init(std.testing.allocator);
    defer source.deinit();
    try source.put("PATH", "/map/bin");
    setEnvironMap(&source);

    var cloned = try cloneEnvironMap(std.testing.allocator);
    defer cloned.deinit();
    try source.put("PATH", "/changed");
    try std.testing.expectEqualStrings("/map/bin", cloned.get("PATH").?);
}

test "cloneEnvironMap copies installed block environment state" {
    const previous_map = global_environ;
    const previous_block = global_environ_block;
    const previous_raw = global_raw_environ;
    defer {
        global_environ = previous_map;
        global_environ_block = previous_block;
        global_raw_environ = previous_raw;
    }

    var source = std.process.Environ.Map.init(std.testing.allocator);
    defer source.deinit();
    try source.put("HOME", "/block/home");
    const block = try source.createPosixBlock(std.testing.allocator, .{});
    defer block.deinit(std.testing.allocator);
    setEnvironBlock(block);

    var cloned = try cloneEnvironMap(std.testing.allocator);
    defer cloned.deinit();
    try std.testing.expectEqualStrings("/block/home", cloned.get("HOME").?);
}

test "cloneEnvironMap copies installed raw environment state" {
    const previous_map = global_environ;
    const previous_block = global_environ_block;
    const previous_raw = global_raw_environ;
    defer {
        global_environ = previous_map;
        global_environ_block = previous_block;
        global_raw_environ = previous_raw;
    }

    const raw_entries = [_:null]?[*:0]const u8{
        "PATH=/raw/bin",
        "HOME=/raw/home",
    };
    setRawEnviron(@ptrCast(&raw_entries));

    var cloned = try cloneEnvironMap(std.testing.allocator);
    defer cloned.deinit();
    try std.testing.expectEqualStrings("/raw/bin", cloned.get("PATH").?);
    try std.testing.expectEqualStrings("/raw/home", cloned.get("HOME").?);
}

test "libc environment lookups follow a host that grows the environment" {
    if (comptime !builtin.link_libc) return error.SkipZigTest;
    const libc = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    const previous_map = global_environ;
    const previous_block = global_environ_block;
    const previous_raw = global_raw_environ;
    const previous_libc = global_libc_environ;
    defer {
        global_environ = previous_map;
        global_environ_block = previous_block;
        global_raw_environ = previous_raw;
        global_libc_environ = previous_libc;
    }
    setLibcEnviron();

    const count = 200;
    var names: [count][32:0]u8 = undefined;
    var set: usize = 0;
    defer for (names[0..set]) |*name| {
        _ = libc.unsetenv(name);
    };
    // Enough new names that libc moves its array, as a host's writes do.
    while (set < count) : (set += 1) {
        const written = try std.mem.print(names[set][0..31], "FX_IO_LIVE_ENV_{d}", .{set});
        names[set][written.len] = 0;
        try std.testing.expectEqual(@as(c_int, 0), libc.setenv(&names[set], "live", 1));
    }

    try std.testing.expectEqualStrings("live", getenv("FX_IO_LIVE_ENV_0").?);
    try std.testing.expectEqualStrings("live", getenv("FX_IO_LIVE_ENV_199").?);
    try std.testing.expect(getenv("FX_IO_LIVE_ENV_MISSING") == null);

    var cloned = try cloneEnvironMap(std.testing.allocator);
    defer cloned.deinit();
    try std.testing.expectEqualStrings("live", cloned.get("FX_IO_LIVE_ENV_150").?);
}

test "only an absolute path counts as a path from the environment" {
    try std.testing.expectEqualStrings("/tmp/held", absolutePath("/tmp/held").?);
    try std.testing.expect(absolutePath(null) == null);
    try std.testing.expect(absolutePath("") == null);
    try std.testing.expect(absolutePath("held") == null);
    try std.testing.expect(absolutePath("./held") == null);
    try std.testing.expect(absolutePath("../held") == null);
}

test "readFileToEnd: file under cap returns full content" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(tmp.dir, "under.txt", "0123456789");

    const data = try readTempFile(alloc, tmp.dir, "under.txt", 100);
    defer alloc.free(data);
    try std.testing.expectEqual(@as(usize, 10), data.len);
    try std.testing.expectEqualStrings("0123456789", data);
}

test "readFileToEnd: file at exact cap returns error.StreamTooLong" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(tmp.dir, "exact.txt", "0123456789");

    if (readTempFile(alloc, tmp.dir, "exact.txt", 10)) |data| {
        defer alloc.free(data);
        try std.testing.expect(false);
    } else |err| {
        try std.testing.expectEqual(error.StreamTooLong, err);
    }
}

const fifo_c = struct {
    extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
};

test "readRegularFile reads a regular file under the cap and reports one at the cap as too large" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "small", .data = "hello" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "at-cap", .data = "abcd" });
    const dir = try dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(dir);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const small = try std.Io.Dir.path.join(arena.allocator(), &.{ dir, "small" });
    const at_cap = try std.Io.Dir.path.join(arena.allocator(), &.{ dir, "at-cap" });

    switch (readRegularFile(arena.allocator(), small, 16)) {
        .bytes => |bytes| try std.testing.expectEqualStrings("hello", bytes),
        else => return error.TestExpectedBytes,
    }
    try std.testing.expect(std.meta.activeTag(readRegularFile(arena.allocator(), at_cap, 4)) == .too_large);
}

test "readRegularFile reports a missing path as missing and a directory as unreadable" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "folder");
    const dir = try dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(dir);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const missing = try std.Io.Dir.path.join(arena.allocator(), &.{ dir, "absent" });
    const folder = try std.Io.Dir.path.join(arena.allocator(), &.{ dir, "folder" });

    try std.testing.expect(std.meta.activeTag(readRegularFile(arena.allocator(), missing, 16)) == .missing);
    try std.testing.expect(std.meta.activeTag(readRegularFile(arena.allocator(), folder, 16)) == .unreadable);
}

test "readRegularFile refuses a FIFO at once instead of waiting for a writer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(dir);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fifo = try std.Io.Dir.path.join(arena.allocator(), &.{ dir, "fifo" });
    const fifo_z = try arena.allocator().allocSentinel(u8, fifo.len, 0);
    @memcpy(fifo_z, fifo);
    try std.testing.expectEqual(@as(c_int, 0), fifo_c.mkfifo(fifo_z, 0o600));

    try std.testing.expect(std.meta.activeTag(readRegularFile(arena.allocator(), fifo, 1024)) == .unreadable);
}

test "readFileToEnd: file over cap returns error.StreamTooLong" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(tmp.dir, "over.txt", "0123456789");

    if (readTempFile(alloc, tmp.dir, "over.txt", 9)) |data| {
        defer alloc.free(data);
        try std.testing.expect(false);
    } else |err| {
        try std.testing.expectEqual(error.StreamTooLong, err);
    }
}

test "readFileToEndZ returns null-terminated slice" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(tmp.dir, "sentinel.txt", "hello");

    var file = try tmp.dir.openFile(getIo(), "sentinel.txt", .{});
    defer file.close(getIo());
    const data = try readFileToEndZ(alloc, &file, 100);
    defer alloc.free(data);
    try std.testing.expectEqual(@as(usize, 5), data.len);
    try std.testing.expectEqualStrings("hello", data);
    try std.testing.expectEqual(@as(u8, 0), data.ptr[data.len]);
}

test "timestamp wrappers return plausible real-clock values" {
    try std.testing.expect(milliTimestamp() > 0);
    try std.testing.expect(nanoTimestamp() > 0);
}

test "writeFileAtomic replaces file content and leaves no temp file behind" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const file_path = try std.Io.Dir.path.join(alloc, &.{ root, "state.json" });
    defer alloc.free(file_path);

    try writeFileAtomic(alloc, file_path, "first");
    try writeFileAtomic(alloc, file_path, "second");

    var file = try std.Io.Dir.openFileAbsolute(getIo(), file_path, .{});
    defer file.close(getIo());
    const content = try readFileToEnd(alloc, &file, 128);
    defer alloc.free(content);
    try std.testing.expectEqualStrings("second", content);

    var check_dir = try std.Io.Dir.openDirAbsolute(getIo(), root, .{ .iterate = true });
    defer check_dir.close(getIo());
    var iter = check_dir.iterate();
    var count: usize = 0;
    while (try iter.next(getIo())) |entry| {
        try std.testing.expect(std.mem.find(u8, entry.name, ".tmp.") == null);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), count);
}

test "writeFileAtomic preserves existing file permissions" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const file_path = try std.Io.Dir.path.join(alloc, &.{ root, "script.sh" });
    defer alloc.free(file_path);

    try writeFileAtomic(alloc, file_path, "first");
    try std.Io.Dir.cwd().setFilePermissions(getIo(), file_path, std.Io.File.Permissions.fromMode(0o755), .{});
    try writeFileAtomic(alloc, file_path, "second");

    const stat = try std.Io.Dir.cwd().statFile(getIo(), file_path, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o755), stat.permissions.toMode() & 0o777);
}

test "copyFileAtomic copies through temp file and cleans up" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const source_path = try std.Io.Dir.path.join(alloc, &.{ root, "source.txt" });
    defer alloc.free(source_path);
    const dest_path = try std.Io.Dir.path.join(alloc, &.{ root, "dest.txt" });
    defer alloc.free(dest_path);

    try writeFileAtomic(alloc, source_path, "source");
    try copyFileAtomic(alloc, source_path, dest_path);

    var file = try std.Io.Dir.openFileAbsolute(getIo(), dest_path, .{});
    defer file.close(getIo());
    const content = try readFileToEnd(alloc, &file, 128);
    defer alloc.free(content);
    try std.testing.expectEqualStrings("source", content);

    var check_dir = try std.Io.Dir.openDirAbsolute(getIo(), root, .{ .iterate = true });
    defer check_dir.close(getIo());
    var iter = check_dir.iterate();
    while (try iter.next(getIo())) |entry| {
        try std.testing.expect(std.mem.find(u8, entry.name, ".tmp.") == null);
    }
}

test "copyFileAtomic refuses a FIFO source at once instead of waiting for a writer" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const fifo = try std.Io.Dir.path.joinZ(alloc, &.{ root, "source.fifo" });
    defer alloc.free(fifo);
    try testing_fifo.makeFifo(fifo.ptr);
    const dest_path = try std.Io.Dir.path.join(alloc, &.{ root, "dest.txt" });
    defer alloc.free(dest_path);

    var guard: testing_fifo.WriterGuard = .{};
    try guard.start(fifo.ptr);
    defer guard.finish();

    const result = copyFileAtomic(alloc, fifo, dest_path);
    if (guard.fired.load(.seq_cst)) return error.FifoOpenBlocked;
    try std.testing.expectError(error.NotRegularFile, result);
}

test "copyFileAtomic failed replacement leaves existing destination intact" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const source_path = try std.Io.Dir.path.join(alloc, &.{ root, "source.txt" });
    defer alloc.free(source_path);
    const dest_dir = try std.Io.Dir.path.join(alloc, &.{ root, "dest" });
    defer alloc.free(dest_dir);

    try writeFileAtomic(alloc, source_path, "source");
    try std.Io.Dir.cwd().createDirPath(getIo(), dest_dir);
    if (copyFileAtomic(alloc, source_path, dest_dir)) {
        return error.TestExpectedError;
    } else |_| {}

    var check_dir = try std.Io.Dir.openDirAbsolute(getIo(), root, .{ .iterate = true });
    defer check_dir.close(getIo());
    var iter = check_dir.iterate();
    while (try iter.next(getIo())) |entry| {
        try std.testing.expect(std.mem.find(u8, entry.name, ".tmp.") == null);
    }
}

test "dirRealpathAlloc resolves tmp file" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(tmp.dir, "resolved.txt", "content");

    const resolved = try dirRealpathAlloc(alloc, tmp.dir, "resolved.txt");
    defer alloc.free(resolved);
    try std.testing.expect(std.Io.Dir.path.isAbsolute(resolved));
    try std.testing.expect(std.mem.endsWith(u8, resolved, std.Io.Dir.path.sep_str ++ "resolved.txt"));
}

test "realpathAlloc on nonexistent path returns FileNotFound" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const missing = try std.Io.Dir.path.join(alloc, &.{ root, "missing-realpath-target" });
    defer alloc.free(missing);

    try std.testing.expectError(error.FileNotFound, realpathAlloc(alloc, missing));
}

test "realpathAlloc distinguishes non-directory and symlink-loop paths" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(tmp.dir, "file", "content");
    try tmp.dir.symLink(getIo(), "loop", "loop", .{});
    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const not_dir = try std.Io.Dir.path.join(alloc, &.{ root, "file/child" });
    defer alloc.free(not_dir);
    const loop = try std.Io.Dir.path.join(alloc, &.{ root, "loop/child" });
    defer alloc.free(loop);

    try std.testing.expectError(error.NotDir, realpathAlloc(alloc, not_dir));
    try std.testing.expectError(error.SymLinkLoop, realpathAlloc(alloc, loop));
}

test "realpathAlloc and storedFolderPathAlloc reject embedded NUL bytes" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aa = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try dirRealpathAlloc(aa, tmp.dir, ".");
    const pad: [std.posix.PATH_MAX]u8 = @splat('a');
    const bad_paths = [_][]const u8{
        try aa.print("{s}\x00/missing", .{root}),
        try aa.print("{s}\x00", .{root}),
        try aa.print("\x00{s}", .{root}),
        "\x00",
        try aa.print("{s}\x00{s}", .{ root, pad }),
        try aa.print("/{s}\x00", .{pad}),
    };
    for (bad_paths) |path| {
        const res = realpathAlloc(alloc, path);
        defer if (res) |resolved| alloc.free(resolved) else |_| {};
        try std.testing.expectError(error.BadPathName, res);
    }
    try std.testing.expectError(error.NameTooLong, realpathAlloc(alloc, &pad));
    try std.testing.expectError(error.BadPathName, dirRealpathAlloc(alloc, tmp.dir, ".\x00/x"));
    try std.testing.expect((try realHomeAlloc(alloc, bad_paths[0])) == null);

    const resolved = try realpathAlloc(alloc, root);
    defer alloc.free(resolved);
    try std.testing.expectEqualStrings(root, resolved);

    if (comptime builtin.target.os.tag == .macos) {
        const stored_bad = try storedFolderPathAlloc(alloc, bad_paths[0]);
        defer if (stored_bad) |path| alloc.free(path);
        try std.testing.expect(stored_bad == null);
        try std.testing.expect((try storedFolderPathAlloc(alloc, &pad)) == null);
        const stored_ok = (try storedFolderPathAlloc(alloc, root)).?;
        defer alloc.free(stored_ok);
        try std.testing.expectEqualStrings(root, stored_ok);
    }
}

test "realpathAlloc and storedFolderPathAlloc reject random embedded NUL paths" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aa = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try dirRealpathAlloc(aa, tmp.dir, ".");
    var prng = std.Random.DefaultPrng.init(0x4e55_4c50);
    const rng = prng.random();
    const alphabet = "abcdefghijklmnopqrstuvwxyz0123456789";
    var buf: std.ArrayList(u8) = .empty;

    for (0..128) |_| {
        var seg: [8]u8 = undefined;
        const name = seg[0 .. 1 + rng.uintLessThan(usize, seg.len)];
        for (name) |*c| c.* = alphabet[rng.uintLessThan(usize, alphabet.len)];
        const use_sub = rng.boolean();
        if (use_sub) try tmp.dir.createDirPath(getIo(), name);
        const base = if (use_sub) try aa.print("{s}/{s}", .{ root, name }) else root;
        buf.clearRetainingCapacity();
        try buf.appendSlice(aa, base);
        if (rng.boolean()) {
            if (rng.boolean()) try buf.appendSlice(aa, "/tail");
            for (0..1 + rng.uintLessThan(usize, 3)) |j| {
                const pos = if (j == 0 and rng.boolean()) base.len else rng.uintLessThan(usize, buf.items.len + 1);
                try buf.insert(aa, pos, 0);
            }
        }
        const path = buf.items;
        const has_nul = std.mem.findScalar(u8, path, 0) != null;
        const res = realpathAlloc(alloc, path);
        defer if (res) |resolved| alloc.free(resolved) else |_| {};
        if (has_nul) {
            try std.testing.expectError(error.BadPathName, res);
        } else {
            try std.testing.expectEqualStrings(base, try res);
        }
        if (comptime builtin.target.os.tag == .macos) {
            const stored = try storedFolderPathAlloc(alloc, path);
            defer if (stored) |s| alloc.free(s);
            if (has_nul) {
                try std.testing.expect(stored == null);
            } else {
                try std.testing.expectEqualStrings(base, stored.?);
            }
        }
    }
}

const DurableFailureState = struct {
    fail_temp_sync: bool = false,
    fail_parent_sync: bool = false,
    lock_attempts: usize = 0,
    now_ms: i64 = 0,
};

fn testDurableSyncFile(ctx: ?*anyopaque, file: std.Io.File) anyerror!void {
    const state: *DurableFailureState = @ptrCast(@alignCast(ctx.?));
    if (state.fail_temp_sync) return error.InjectedSyncFailure;
    try file.sync(getIo());
}

fn testDurableSyncDir(ctx: ?*anyopaque, dir: std.Io.Dir) anyerror!void {
    const state: *DurableFailureState = @ptrCast(@alignCast(ctx.?));
    if (state.fail_parent_sync) return error.InjectedSyncFailure;
    try syncVerifiedDir(dir);
}

fn testLockAlwaysBusy(ctx: ?*anyopaque, _: std.Io.File) anyerror!bool {
    const state: *DurableFailureState = @ptrCast(@alignCast(ctx.?));
    state.lock_attempts += 1;
    return false;
}

fn testLockUnsupported(_: ?*anyopaque, _: std.Io.File) anyerror!bool {
    return error.FileLocksUnsupported;
}

fn testLockNow(ctx: ?*anyopaque) i64 {
    const state: *DurableFailureState = @ptrCast(@alignCast(ctx.?));
    return state.now_ms;
}

fn testLockSleep(ctx: ?*anyopaque, millis: u64) void {
    const state: *DurableFailureState = @ptrCast(@alignCast(ctx.?));
    state.now_ms += @intCast(millis);
}

test "durable replace reports pre-rename failure without changing target" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir = VerifiedDir{ .dir = try tmp.dir.openDir(getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer dir.close();
    try durableReplaceVerified(alloc, &dir, "settings.json", "old");

    var state = DurableFailureState{ .fail_temp_sync = true };
    const ops = DurableOps{ .ctx = &state, .sync_file = testDurableSyncFile };
    try std.testing.expectError(
        error.DurableReplacePreRenameFailed,
        durableReplaceVerifiedWithOps(alloc, &dir, "settings.json", "new", ops),
    );

    var file = try dir.dir.openFile(getIo(), "settings.json", .{ .follow_symlinks = false });
    defer file.close(getIo());
    const bytes = try readFileToEnd(alloc, &file, 16);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("old", bytes);
}

test "durable replace can record what stopped it before the rename" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir = VerifiedDir{ .dir = try tmp.dir.openDir(getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer dir.close();
    var state = DurableFailureState{ .fail_temp_sync = true };
    var cause: ?anyerror = null;
    const ops = DurableOps{ .ctx = &state, .sync_file = testDurableSyncFile, .pre_rename_cause = &cause };
    try std.testing.expectError(
        error.DurableReplacePreRenameFailed,
        durableReplaceVerifiedWithOps(alloc, &dir, "marker", "new", ops),
    );
    try std.testing.expectEqual(@as(?anyerror, error.InjectedSyncFailure), cause);
    try std.testing.expectError(error.FileNotFound, dir.dir.statFile(getIo(), "marker", .{ .follow_symlinks = false }));

    // A replace that succeeds records nothing.
    cause = null;
    try durableReplaceVerifiedWithOps(alloc, &dir, "marker", "new", .{ .pre_rename_cause = &cause });
    try std.testing.expectEqual(@as(?anyerror, null), cause);
}

test "durable replace reports post-rename sync failure as indeterminate" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir = VerifiedDir{ .dir = try tmp.dir.openDir(getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer dir.close();
    try durableReplaceVerified(alloc, &dir, "settings.json", "old");

    var state = DurableFailureState{ .fail_parent_sync = true };
    const ops = DurableOps{ .ctx = &state, .sync_dir = testDurableSyncDir };
    try std.testing.expectError(
        error.DurableReplacePostRenameFailed,
        durableReplaceVerifiedWithOps(alloc, &dir, "settings.json", "new", ops),
    );

    var file = try dir.dir.openFile(getIo(), "settings.json", .{ .follow_symlinks = false });
    defer file.close(getIo());
    const bytes = try readFileToEnd(alloc, &file, 16);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("new", bytes);
}

test "private durable file mode is exactly 0600" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir = VerifiedDir{ .dir = try tmp.dir.openDir(getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer dir.close();
    try durableReplaceVerified(alloc, &dir, "settings.json", "{}\n");

    const stat = try dir.dir.statFile(getIo(), "settings.json", .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
}

test "private durable directory mode is exactly 0700" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var parent = VerifiedDir{ .dir = try tmp.dir.openDir(getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer parent.close();
    var child = try openOrCreateVerifiedPrivateDir(&parent, "state");
    defer child.close();

    const stat = try child.dir.stat(getIo());
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), stat.permissions.toMode() & 0o777);
}

test "caller-owned directory can create a verified private child" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var parent = try tmp.dir.openDir(getIo(), ".", .{ .iterate = true, .follow_symlinks = false });
    defer parent.close(getIo());
    var child = try openOrCreateVerifiedPrivateDirFromDir(parent, "state");
    defer child.close();

    const stat = try child.dir.stat(getIo());
    try std.testing.expectEqual(std.Io.File.Kind.directory, stat.kind);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), stat.permissions.toMode() & 0o777);
}

test "caller-owned directory rejects unsafe private children" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(getIo(), .{ .sub_path = "file", .data = "not a directory" });
    try std.testing.expectError(
        error.DurablePathUnsafe,
        openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "file"),
    );

    try tmp.dir.createDir(getIo(), "target", .default_dir);
    tmp.dir.symLink(getIo(), "target", "link", .{ .is_directory = true }) catch |err| {
        if (err == error.AccessDenied) return error.SkipZigTest;
        return err;
    };
    try std.testing.expectError(
        error.DurablePathUnsafe,
        openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "link"),
    );
}

test "a folder that need not be private opens whatever its mode, but never through a symlink" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var parent: VerifiedDir = .{ .dir = try tmp.dir.openDir(getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer parent.close();

    try tmp.dir.createDir(getIo(), "readable", .fromMode(0o755));
    try tmp.dir.setFilePermissions(getIo(), "readable", .fromMode(0o755), .{});
    var readable = (try openRealDirIfPresent(&parent, "readable")).?;
    readable.close();
    try std.testing.expect((try openRealDirIfPresent(&parent, "missing")) == null);

    try tmp.dir.writeFile(getIo(), .{ .sub_path = "file", .data = "not a directory" });
    try std.testing.expectError(error.DurablePathUnsafe, openRealDirIfPresent(&parent, "file"));
    tmp.dir.symLink(getIo(), "readable", "link", .{ .is_directory = true }) catch |err| {
        if (err == error.AccessDenied) return error.SkipZigTest;
        return err;
    };
    try std.testing.expectError(error.DurablePathUnsafe, openRealDirIfPresent(&parent, "link"));
}

test "a lock on an older release's file takes one others can read, keeps its mode, and refuses one others can write" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = VerifiedDir{ .dir = try tmp.dir.openDir(getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer dir.close();

    try tmp.dir.writeFile(getIo(), .{ .sub_path = "readable.lock", .data = "" });
    var readable = try tmp.dir.openFile(getIo(), "readable.lock", .{});
    try readable.setPermissions(getIo(), .fromMode(0o644));
    readable.close(getIo());
    // The private lock refuses it, as before.
    try std.testing.expectError(error.PrivateStatePermissionsUnsupported, acquireTimedAdvisoryLock(&dir, "readable.lock", 0));
    var lock = try acquireTimedAdvisoryLockOnOlderFile(&dir, "readable.lock", 0);
    lock.release();
    const kept = try tmp.dir.statFile(getIo(), "readable.lock", .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(u32, 0o644), @as(u32, @intCast(kept.permissions.toMode() & 0o777)));

    try tmp.dir.writeFile(getIo(), .{ .sub_path = "shared.lock", .data = "" });
    var shared = try tmp.dir.openFile(getIo(), "shared.lock", .{});
    try shared.setPermissions(getIo(), .fromMode(0o666));
    shared.close(getIo());
    try std.testing.expectError(error.PrivateStatePermissionsUnsupported, acquireTimedAdvisoryLockOnOlderFile(&dir, "shared.lock", 0));

    // A missing one is made private.
    var made = try acquireTimedAdvisoryLockOnOlderFile(&dir, "new.lock", 0);
    made.release();
    const created = try tmp.dir.statFile(getIo(), "new.lock", .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(created.permissions.toMode() & 0o777)));
}

test "timed advisory lock returns busy after deadline" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir = VerifiedDir{ .dir = try tmp.dir.openDir(getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer dir.close();
    var state = DurableFailureState{};
    const ops = LockOps{
        .ctx = &state,
        .try_lock = testLockAlwaysBusy,
        .now_ms = testLockNow,
        .sleep_ms = testLockSleep,
    };

    try std.testing.expectError(
        error.LockBusy,
        acquireTimedAdvisoryLockWithOps(&dir, "settings.lock", 25, ops),
    );
    try std.testing.expect(state.lock_attempts > 1);
}

test "cancellable timed advisory lock stops between busy attempts" {
    const CancelState = struct {
        cancel: *std.atomic.Value(bool),
        now_ms: i64 = 0,

        fn tryLock(_: ?*anyopaque, _: std.Io.File) anyerror!bool {
            return false;
        }

        fn now(raw: ?*anyopaque) i64 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            return self.now_ms;
        }

        fn sleep(raw: ?*anyopaque, millis: u64) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.now_ms += @intCast(millis);
            self.cancel.store(true, .release);
        }
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = VerifiedDir{ .dir = try tmp.dir.openDir(
        getIo(),
        ".",
        .{ .iterate = true, .follow_symlinks = false },
    ) };
    defer dir.close();
    var cancel = std.atomic.Value(bool).init(false);
    var state = CancelState{ .cancel = &cancel };

    try std.testing.expectError(
        error.Cancelled,
        acquireTimedAdvisoryLockCancellableWithOps(
            &dir,
            "credentials.lock",
            2_000,
            &cancel,
            .{
                .ctx = &state,
                .try_lock = CancelState.tryLock,
                .now_ms = CancelState.now,
                .sleep_ms = CancelState.sleep,
            },
        ),
    );
    try std.testing.expectEqual(@as(i64, 10), state.now_ms);
}

test "timed advisory lock reports unsupported without unlocked fallback" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir = VerifiedDir{ .dir = try tmp.dir.openDir(getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer dir.close();
    const ops = LockOps{ .try_lock = testLockUnsupported };

    try std.testing.expectError(
        error.LockUnsupported,
        acquireTimedAdvisoryLockWithOps(&dir, "settings.lock", 25, ops),
    );
}

test "readFileToEnd reads a file that grows between size check and data read without panicking" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const initial: [100]u8 = @splat('A');
    const appended: [200]u8 = @splat('B');
    try writeTempFile(tmp.dir, "growing.bin", &initial);

    const HookState = struct {
        var dir: std.Io.Dir = undefined;
        var err: ?anyerror = null;

        fn append(r: *std.Io.File.Reader) void {
            // Streaming readers intentionally report error.Streaming on getSize;
            // positional readers cache the initial stat size here and underflow.
            _ = r.getSize() catch {};
            var writer_file = dir.openFile(getIo(), "growing.bin", .{ .mode = .write_only }) catch |e| {
                err = e;
                return;
            };
            defer writer_file.close(getIo());
            const end_pos = writer_file.length(getIo()) catch |e| {
                err = e;
                return;
            };
            writer_file.writePositionalAll(getIo(), &appended, end_pos) catch |e| {
                err = e;
            };
        }
    };
    HookState.dir = tmp.dir;
    HookState.err = null;
    test_after_reader_init = HookState.append;
    defer test_after_reader_init = null;

    var reader_file = try tmp.dir.openFile(getIo(), "growing.bin", .{});
    defer reader_file.close(getIo());
    const data = try readFileToEnd(alloc, &reader_file, 4096);
    defer alloc.free(data);
    try std.testing.expectEqual(@as(?anyerror, null), HookState.err);
    try std.testing.expectEqual(@as(usize, initial.len + appended.len), data.len);
    try std.testing.expectEqualSlices(u8, &initial, data[0..initial.len]);
    try std.testing.expectEqualSlices(u8, &appended, data[initial.len..]);

    // If growth crosses max_bytes, the exact cap error is preserved without panicking.
    try writeTempFile(tmp.dir, "growing.bin", &initial);
    var capped_file = try tmp.dir.openFile(getIo(), "growing.bin", .{});
    defer capped_file.close(getIo());
    try std.testing.expectError(error.StreamTooLong, readFileToEnd(alloc, &capped_file, 250));
    try std.testing.expectEqual(@as(?anyerror, null), HookState.err);
}

/// Tests only: the file reader's own buffer is a stack array that no test can see once
/// `readFileToEnd` returns, so this hook gives the reader this one instead.
const SeenReadBuffer = struct {
    var buffer: [read_chunk_bytes]u8 = undefined;

    /// Starts each read with an empty buffer, so one read's bytes never count against the next.
    fn swap(r: *std.Io.File.Reader) void {
        @memset(&buffer, 0);
        r.interface.buffer = &buffer;
    }

    fn holds(needle: []const u8) bool {
        return std.mem.find(u8, &buffer, needle) != null;
    }
};

// A read fills the caller's slice first and the reader's buffer with the rest of what the file
// gives, so the needle lands in the buffer only when it starts past the slice.
const read_buffer_needle = "SECRET_MARK_read_buffer";
const read_buffer_filler: [read_chunk_bytes]u8 = @splat('x');

test "readFileToEnd leaves no byte past its limit in the reader's buffer when the file is too long (RULES S3)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(tmp.dir, "login.json", "8 bytes " ++ read_buffer_needle ++ "\n");
    test_after_reader_init = SeenReadBuffer.swap;
    defer test_after_reader_init = null;

    // The one step asks for 8 bytes, so the needle after them goes to the reader's buffer.
    var file = try tmp.dir.openFile(getIo(), "login.json", .{});
    defer file.close(getIo());
    try std.testing.expectError(error.StreamTooLong, readFileToEnd(std.testing.allocator, &file, 8));
    try std.testing.expect(!SeenReadBuffer.holds(read_buffer_needle));
}

test "readFileToEnd leaves none of a file's bytes in the reader's buffer after a whole read (RULES S3)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // The first step takes the filler, so the needle after it goes to the reader's buffer.
    const content = read_buffer_filler ++ read_buffer_needle ++ "\n";
    try writeTempFile(tmp.dir, "login.json", content);
    test_after_reader_init = SeenReadBuffer.swap;
    defer test_after_reader_init = null;

    var file = try tmp.dir.openFile(getIo(), "login.json", .{});
    defer file.close(getIo());
    const data = try readFileToEnd(std.testing.allocator, &file, 1024 * 1024);
    defer std.testing.allocator.free(data);
    try std.testing.expectEqualStrings(content, data);
    try std.testing.expect(!SeenReadBuffer.holds(read_buffer_needle));
}

test "readFileToEnd reads from offset 0 after writing through the same handle" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var file = try tmp.dir.createFile(getIo(), "same.txt", .{ .read = true });
    defer file.close(getIo());
    try file.writeStreamingAll(getIo(), "hello");

    const data = try readFileToEnd(alloc, &file, 64);
    defer alloc.free(data);
    try std.testing.expectEqualStrings("hello", data);
}

test "readFileToEnd preserves appendRemaining max_bytes boundary at 0, cap, and cap+1" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTempFile(tmp.dir, "empty.txt", "");
    try std.testing.expectError(error.StreamTooLong, readTempFile(alloc, tmp.dir, "empty.txt", 0));

    try writeTempFile(tmp.dir, "ten.txt", "0123456789");
    try std.testing.expectError(error.StreamTooLong, readTempFile(alloc, tmp.dir, "ten.txt", 10));
    try std.testing.expectError(error.StreamTooLong, readTempFile(alloc, tmp.dir, "ten.txt", 9));
    const ok = try readTempFile(alloc, tmp.dir, "ten.txt", 11);
    defer alloc.free(ok);
    try std.testing.expectEqualStrings("0123456789", ok);
}

test "readFileToEnd reads a Linux /proc file whose reported size is 0" {
    if (comptime builtin.target.os.tag != .linux) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var file = try std.Io.Dir.openFileAbsolute(getIo(), "/proc/self/status", .{});
    defer file.close(getIo());
    try std.testing.expectEqual(@as(u64, 0), (try file.stat(getIo())).size);

    const data = try readFileToEnd(alloc, &file, 1 << 20);
    defer alloc.free(data);
    try std.testing.expect(std.mem.startsWith(u8, data, "Name:"));
}

test "readFileToEnd reads files of 8191, 8192 and 8193 bytes whole" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cases = [_]struct { name: []const u8, size: usize }{
        .{ .name = "block-minus-one.bin", .size = 8191 },
        .{ .name = "block.bin", .size = 8192 },
        .{ .name = "block-plus-one.bin", .size = 8193 },
    };
    for (cases) |case| {
        const bytes = try alloc.alloc(u8, case.size);
        defer alloc.free(bytes);
        for (bytes, 0..) |*byte, i| byte.* = @intCast(i % 251);
        try writeTempFile(tmp.dir, case.name, bytes);
        const data = try readTempFile(alloc, tmp.dir, case.name, 1 << 20);
        defer alloc.free(data);
        try std.testing.expectEqualSlices(u8, bytes, data);
    }
}

test "readFileToEnd reads a file of about three blocks" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = try alloc.alloc(u8, 3 * 8192 + 17);
    defer alloc.free(bytes);
    for (bytes, 0..) |*byte, i| byte.* = @intCast(i % 251);
    try writeTempFile(tmp.dir, "three-blocks.bin", bytes);
    const data = try readTempFile(alloc, tmp.dir, "three-blocks.bin", 1 << 20);
    defer alloc.free(data);
    try std.testing.expectEqualSlices(u8, bytes, data);
}

test "readFileToEnd returns an empty file under a positive cap" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(tmp.dir, "empty.txt", "");
    const data = try readTempFile(alloc, tmp.dir, "empty.txt", 64);
    defer alloc.free(data);
    try std.testing.expectEqual(@as(usize, 0), data.len);
}

test "readFileToEnd reads an unseekable pipe after its write end closes" {
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer _ = std.c.close(pipe[0]);
    var read_end: std.Io.File = .{ .handle = pipe[0], .flags = .{ .nonblocking = false } };
    var write_end: std.Io.File = .{ .handle = pipe[1], .flags = .{ .nonblocking = false } };
    const payload: [9000]u8 = @splat('p');
    try write_end.writeStreamingAll(getIo(), &payload);
    _ = std.c.close(pipe[1]);

    const data = try readFileToEnd(std.testing.allocator, &read_end, 1 << 20);
    defer std.testing.allocator.free(data);
    try std.testing.expectEqualSlices(u8, &payload, data);
}

test "readFileToEnd makes no second reservation after a short read" {
    const testing_allocator = @import("testing_allocator.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bytes: [8000]u8 = @splat('d');
    try writeTempFile(tmp.dir, "near-chunk.bin", &bytes);
    var file = try tmp.dir.openFile(getIo(), "near-chunk.bin", .{});
    defer file.close(getIo());
    // Counts allocations on `no_resize`, so no allocation grows or shrinks in
    // place on any platform: the first step's reservation is one allocation and
    // the owned copy at the end is the other. A second reservation after the
    // short read would be a third.
    const CountAllocs = struct {
        allocs: usize = 0,

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
        }
        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.allocs += 1;
            return testing_allocator.no_resize.rawAlloc(len, alignment, ret_addr);
        }
        fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
            return false;
        }
        fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
            return null;
        }
        fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            testing_allocator.no_resize.rawFree(memory, alignment, ret_addr);
        }
    };
    var counting: CountAllocs = .{};
    const data = try readFileToEnd(counting.allocator(), &file, 64 * 1024);
    defer counting.allocator().free(data);
    try std.testing.expectEqualSlices(u8, &bytes, data);
    try std.testing.expectEqual(@as(usize, 2), counting.allocs);
}

/// Holds each standard stream the parent left closed open on /dev/null,
/// read-only, so no file fx opens later takes its number. A write meant for a
/// closed stdout then fails, instead of landing in that file, such as the
/// session store's lock, and a read of a closed stdin ends at once. Call it
/// before fx opens anything.
pub fn reserveClosedStandardStreams() void {
    if (comptime !builtin.link_libc or builtin.target.os.tag == .windows) return;
    for ([_]std.c.fd_t{ 0, 1, 2 }) |fd| {
        if (std.c.fcntl(fd, std.c.F.GETFD) != -1) continue;
        // `open` returns the lowest free number, which is `fd` once the
        // closed streams below it are held.
        const held = std.c.open("/dev/null", .{ .ACCMODE = .RDONLY });
        if (held < 0) return;
        if (held != fd) {
            _ = std.c.dup2(held, fd);
            _ = std.c.close(held);
        }
    }
}

test "an async call on a process Io runs on a worker while fx's own tasks hold every CPU" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{ .async_limit = process_async_limit });
    defer threaded.deinit();
    const io = threaded.io();

    // As many held tasks as the CPU count, past std's default limit of one
    // less, as fx's helper tasks can be while a request connects.
    var release: std.Io.Event = .unset;
    const Hold = struct {
        fn run(gate: *std.Io.Event, held_io: std.Io) void {
            gate.wait(held_io) catch {};
        }
    };
    var held: [64]std.Io.Future(void) = undefined;
    const count = @min(std.Thread.getCpuCount() catch 1, held.len);
    var started: usize = 0;
    defer {
        release.set(io);
        for (held[0..started]) |*future| future.await(io);
    }
    while (started < count) : (started += 1) {
        held[started] = try io.concurrent(Hold.run, .{ &release, io });
    }

    const Probe = struct {
        fn run() std.Thread.Id {
            return std.Thread.getCurrentId();
        }
    };
    var probe = io.async(Probe.run, .{});
    try std.testing.expect(probe.await(io) != std.Thread.getCurrentId());
}

test "readOpenedRegularFileToEnd loops across short positional reads until EOF" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Small file (< read_chunk_bytes) with short positional reads.
    const small_body = "0123456789abcdef";
    try writeTempFile(tmp.dir, "small.bin", small_body);
    {
        var file = try tmp.dir.openFile(getIo(), "small.bin", .{});
        defer file.close(getIo());
        test_max_positional_read_bytes = 3;
        defer test_max_positional_read_bytes = null;
        const got = try readOpenedRegularFileToEnd(alloc, &file, small_body.len, small_body.len + 1);
        defer alloc.free(got);
        try std.testing.expectEqualStrings(small_body, got);
        try std.testing.expectError(
            error.StreamTooLong,
            readOpenedRegularFileToEnd(alloc, &file, small_body.len - 2, small_body.len),
        );
    }

    // Large file (>= read_chunk_bytes) with short positional reads.
    const large_body = try alloc.alloc(u8, read_chunk_bytes + 513);
    defer alloc.free(large_body);
    for (large_body, 0..) |*b, idx| b.* = @intCast((idx * 31) % 251);
    try writeTempFile(tmp.dir, "large.bin", large_body);
    {
        var file = try tmp.dir.openFile(getIo(), "large.bin", .{});
        defer file.close(getIo());
        test_max_positional_read_bytes = 1024;
        defer test_max_positional_read_bytes = null;
        const got = try readOpenedRegularFileToEnd(alloc, &file, large_body.len, large_body.len + 1);
        defer alloc.free(got);
        try std.testing.expectEqualSlices(u8, large_body, got);
        try std.testing.expectError(
            error.StreamTooLong,
            readOpenedRegularFileToEnd(alloc, &file, large_body.len - 10, large_body.len),
        );
    }
}

test "dirRealpathAlloc on Linux rejects an unlinked open directory" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(getIo(), "unlinked");
    var sub = try tmp.dir.openDir(getIo(), "unlinked", .{ .iterate = true, .follow_symlinks = false });
    defer sub.close(getIo());
    try tmp.dir.deleteDir(getIo(), "unlinked");
    try std.testing.expectError(error.FileNotFound, dirRealpathAlloc(alloc, sub, "."));
    try std.testing.expectError(error.FileNotFound, dirRealpathAlloc(alloc, sub, ""));
}
