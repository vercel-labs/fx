//! Safe writer for the `copy` key in `~/.fx/sandbox/config.json`.
//!
//! Takes `config.lock`, refuses symbolic links at `sandbox/` or `config.json`,
//! validates the existing file, appends the approved folder while keeping every
//! other key intact, and replaces `config.json` with an atomic rename
//! (`io_mod.durableReplaceVerified`, R3.4, R3.6).
const std = @import("std");
const config = @import("config.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;

/// Maximum wait for `config.lock` before reporting `.lock_busy`.
pub const lock_wait_ms: u64 = 60 * 1000;

/// Temp files left by an unfinished write older than this are deleted.
const stale_temp_age_s: i64 = 60 * 60;

const sandbox_name = "sandbox";
const config_name = "config.json";
const lock_name = "config.lock";
const temp_prefix = ".config.json.tmp.";

pub const Paths = struct {
    fx_home: []const u8,
    home: []const u8,
};

pub const WriteResult = union(enum) {
    ok,
    /// Refused because `config.json` is a symbolic link or invalid JSON/config.
    /// Text is allocated with `alloc`; caller frees.
    refused: []const u8,
    lock_busy,
    cancelled,
    /// I/O error; text is allocated with `alloc`; caller frees.
    io_failed: []const u8,

    pub fn deinit(self: WriteResult, alloc: Allocator) void {
        switch (self) {
            .refused => |msg| alloc.free(msg),
            .io_failed => |msg| alloc.free(msg),
            .ok, .lock_busy, .cancelled => {},
        }
    }
};

/// Appends `folder` (an absolute, normalized path) to `copy` in
/// `<fx_home>/sandbox/config.json`. Preserves every other key.
pub fn appendCopyFolder(
    alloc: Allocator,
    paths: Paths,
    folder: []const u8,
    cancel_flag: *const std.atomic.Value(bool),
) WriteResult {
    return appendWithLockLimit(alloc, paths, folder, cancel_flag, lock_wait_ms);
}

/// Outcome of atomically updating or clearing `"snapshot"` in `~/.fx/sandbox/config.json`.
/// Returned slices (including any previous `BaseSnapshot` fields) live in `arena`.
pub const SnapshotSwapResult = union(enum) {
    ok: ?config.BaseSnapshot,
    refused: []const u8,
    lock_busy,
    cancelled,
    io_failed: []const u8,
};

/// Atomically writes `snapshot` into `"snapshot"` in `<fx_home>/sandbox/config.json`
/// under `config.lock`, preserving every other key and refusing symlinks (R3.4, R3.6).
/// Returns the previous `"snapshot"` (if any) in `arena`.
pub fn setSnapshot(
    arena: Allocator,
    paths: Paths,
    snapshot: config.BaseSnapshot,
    cancel_flag: *const std.atomic.Value(bool),
) SnapshotSwapResult {
    return updateSnapshotLocked(arena, paths, snapshot, cancel_flag, lock_wait_ms);
}

/// Atomically removes `"snapshot"` from `<fx_home>/sandbox/config.json` under
/// `config.lock`, preserving every other key and refusing symlinks (R3.4, R3.6).
/// Returns the previous `"snapshot"` (if any) in `arena`.
pub fn clearSnapshot(
    arena: Allocator,
    paths: Paths,
    cancel_flag: *const std.atomic.Value(bool),
) SnapshotSwapResult {
    return updateSnapshotLocked(arena, paths, null, cancel_flag, lock_wait_ms);
}

fn updateSnapshotLocked(
    arena: Allocator,
    paths: Paths,
    next_snapshot: ?config.BaseSnapshot,
    cancel_flag: *const std.atomic.Value(bool),
    lock_limit_ms: u64,
) SnapshotSwapResult {
    const zio = io_mod.getIo();
    var home_dir = io_mod.openDirAbsoluteNoFollow(paths.fx_home, .{ .iterate = true }) catch |err| {
        return .{ .io_failed = arena.print("could not open {s}: {s}", .{ paths.fx_home, @errorName(err) }) catch "io error" };
    };
    defer home_dir.close(zio);

    var sandbox = io_mod.openOrCreateVerifiedPrivateDirFromDir(home_dir, sandbox_name) catch |err| {
        return switch (err) {
            error.NotDir, error.SymLinkLoop, error.DurablePathUnsafe => .{
                .refused = arena.print(symlink_text, .{sandbox_name}) catch "symlink refused",
            },
            else => .{
                .io_failed = arena.print("could not open {s}/{s}: {s}", .{ paths.fx_home, sandbox_name, @errorName(err) }) catch "io error",
            },
        };
    };
    defer sandbox.close();

    var lock = io_mod.acquireTimedAdvisoryLockCancellable(&sandbox, lock_name, lock_limit_ms, cancel_flag) catch |err| return switch (err) {
        error.LockBusy => .lock_busy,
        error.Cancelled => .cancelled,
        error.PrivateStatePermissionsUnsupported => .{
            .refused = arena.print(
                "{s}/{s}/{s} has unsafe permissions; remove it or set mode 0600, then try again.",
                .{ paths.fx_home, sandbox_name, lock_name },
            ) catch "unsafe permissions",
        },
        else => .{ .io_failed = arena.print("could not lock {s}: {s}", .{ lock_name, @errorName(err) }) catch "lock error" },
    };
    defer lock.release();

    const config_path = std.Io.Dir.path.join(arena, &.{ paths.fx_home, sandbox_name, config_name }) catch {
        return .{ .io_failed = "out of memory" };
    };
    if (isSymbolicLink(&sandbox)) {
        return .{ .refused = arena.print(symlink_text, .{config_path}) catch "symlink refused" };
    }

    const text = readConfigText(arena, &sandbox) catch |err| return switch (err) {
        error.SymLinkLoop, error.IsDir, error.DurablePathUnsafe => .{
            .refused = arena.print(symlink_text, .{config_path}) catch "symlink refused",
        },
        else => .{
            .io_failed = arena.print("could not read {s}: {s}", .{ config_path, @errorName(err) }) catch "read error",
        },
    };

    var previous: ?config.BaseSnapshot = null;
    if (text) |bytes| {
        var diagnostic: config.Diagnostic = .{};
        const current = config.parse(arena, bytes, paths.home, &diagnostic) catch |err| return switch (err) {
            error.OutOfMemory => .{ .io_failed = "out of memory" },
            error.InvalidSandboxConfig => .{
                .refused = arena.print("{s}: {s}", .{ config_path, diagnostic.message }) catch "invalid config",
            },
        };
        previous = current.snapshot;
        if (next_snapshot == null and previous == null) return .{ .ok = null };
    } else if (next_snapshot == null) {
        return .{ .ok = null };
    }

    const bytes = configWithSnapshot(arena, text, next_snapshot) catch |err| return switch (err) {
        error.OutOfMemory => .{ .io_failed = "out of memory" },
        error.InvalidSandboxConfig => .{
            .refused = arena.print("{s}: could not update snapshot", .{config_path}) catch "invalid config",
        },
    };

    var check: config.Diagnostic = .{};
    _ = config.parse(arena, bytes, paths.home, &check) catch |err| return switch (err) {
        error.OutOfMemory => .{ .io_failed = "out of memory" },
        error.InvalidSandboxConfig => .{
            .refused = arena.print("{s}: {s}", .{ config_path, check.message }) catch "invalid config",
        },
    };

    if (isSymbolicLink(&sandbox)) {
        return .{ .refused = arena.print(symlink_text, .{config_path}) catch "symlink refused" };
    }

    io_mod.durableReplaceVerified(arena, &sandbox, config_name, bytes) catch |err| {
        return .{ .io_failed = arena.print("could not write {s}: {s}", .{ config_path, @errorName(err) }) catch "write error" };
    };
    removeStaleTemps(&sandbox, temp_prefix, @divFloor(io_mod.milliTimestamp(), 1000));
    debug_trace.logf("sandbox", "event=snapshot_config_updated action={s}", .{if (next_snapshot != null) "set" else "clear"});
    return .{ .ok = previous };
}

fn configWithSnapshot(
    arena: Allocator,
    text: ?[]const u8,
    next_snapshot: ?config.BaseSnapshot,
) error{ OutOfMemory, InvalidSandboxConfig }![]const u8 {
    var root: std.json.Value = .{ .object = .empty };
    if (text) |bytes| {
        root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidSandboxConfig,
        };
    }
    if (root != .object) return error.InvalidSandboxConfig;

    if (next_snapshot) |snap| {
        var sobj: std.json.ObjectMap = .empty;
        try sobj.put(arena, "id", .{ .string = snap.id });
        try sobj.put(arena, "host_id", .{ .string = snap.host_id });
        try sobj.put(arena, "provider", .{ .string = snap.provider });
        try sobj.put(arena, "destination", .{ .string = snap.destination });
        if (snap.org_id) |o| try sobj.put(arena, "org_id", .{ .string = o });
        if (snap.project_id) |p| try sobj.put(arena, "project_id", .{ .string = p });
        if (snap.created_ms) |c| try sobj.put(arena, "created_ms", .{ .integer = c });
        if (snap.size_bytes) |sz| {
            if (sz <= std.math.maxInt(i64)) {
                try sobj.put(arena, "size_bytes", .{ .integer = @intCast(sz) });
            }
        }
        if (snap.pending_remove.len > 0) {
            var pend: std.json.Array = .init(arena);
            try pend.ensureTotalCapacity(snap.pending_remove.len);
            for (snap.pending_remove) |pid| {
                try pend.append(.{ .string = pid });
            }
            try sobj.put(arena, "pending_remove", .{ .array = pend });
        }
        try root.object.put(arena, "snapshot", .{ .object = sobj });
    } else {
        _ = root.object.orderedRemove("snapshot");
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    std.json.Stringify.value(root, .{ .whitespace = .indent_2 }, &out.writer) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.written();
}

const symlink_text = "{s} is a symbolic link; fx does not write through links. Replace it with a regular file, or add the folder to \"copy\" by hand.";

fn appendWithLockLimit(
    alloc: Allocator,
    paths: Paths,
    folder: []const u8,
    cancel_flag: *const std.atomic.Value(bool),
    lock_limit_ms: u64,
) WriteResult {
    const result = writeLocked(alloc, paths, folder, cancel_flag, lock_limit_ms);
    traceResult(result);
    return result;
}

fn traceResult(result: WriteResult) void {
    switch (result) {
        .ok => debug_trace.logf("sandbox", "event=copy_config_written", .{}),
        .lock_busy => debug_trace.logf("sandbox", "event=copy_config_write_failed reason=lock_busy", .{}),
        .cancelled => debug_trace.logf("sandbox", "event=copy_config_write_cancelled", .{}),
        .refused => debug_trace.logf("sandbox", "event=copy_config_write_refused", .{}),
        .io_failed => debug_trace.logf("sandbox", "event=copy_config_write_failed reason=io", .{}),
    }
}

fn writeLocked(
    alloc: Allocator,
    paths: Paths,
    folder: []const u8,
    cancel_flag: *const std.atomic.Value(bool),
    lock_limit_ms: u64,
) WriteResult {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const zio = io_mod.getIo();
    var home_dir = io_mod.openDirAbsoluteNoFollow(paths.fx_home, .{ .iterate = true }) catch |err| {
        return ioFailed(alloc, "could not open {s}: {s}", .{ paths.fx_home, @errorName(err) });
    };
    defer home_dir.close(zio);

    var sandbox = io_mod.openOrCreateVerifiedPrivateDirFromDir(home_dir, sandbox_name) catch |err| {
        return switch (err) {
            error.NotDir, error.SymLinkLoop, error.DurablePathUnsafe => refusedFmt(alloc, symlink_text, .{sandbox_name}),
            else => ioFailed(alloc, "could not open {s}/{s}: {s}", .{ paths.fx_home, sandbox_name, @errorName(err) }),
        };
    };
    defer sandbox.close();

    var lock = io_mod.acquireTimedAdvisoryLockCancellable(&sandbox, lock_name, lock_limit_ms, cancel_flag) catch |err| return switch (err) {
        error.LockBusy => .lock_busy,
        error.Cancelled => .cancelled,
        error.PrivateStatePermissionsUnsupported => refusedFmt(
            alloc,
            "{s}/{s}/{s} has unsafe permissions; remove it or set mode 0600, then try again.",
            .{ paths.fx_home, sandbox_name, lock_name },
        ),
        else => ioFailed(alloc, "could not lock {s}: {s}", .{ lock_name, @errorName(err) }),
    };
    defer lock.release();

    return writeUnderLock(alloc, arena, paths, folder, &sandbox);
}

fn writeUnderLock(
    alloc: Allocator,
    arena: Allocator,
    paths: Paths,
    folder: []const u8,
    sandbox: *io_mod.VerifiedDir,
) WriteResult {
    const config_path = std.Io.Dir.path.join(arena, &.{ paths.fx_home, sandbox_name, config_name }) catch {
        return ioFailed(alloc, "out of memory", .{});
    };
    if (isSymbolicLink(sandbox)) return refusedFmt(alloc, symlink_text, .{config_path});

    const text = readConfigText(arena, sandbox) catch |err| return switch (err) {
        error.SymLinkLoop, error.IsDir, error.DurablePathUnsafe => refusedFmt(alloc, symlink_text, .{config_path}),
        else => ioFailed(alloc, "could not read {s}: {s}", .{ config_path, @errorName(err) }),
    };

    if (text) |bytes| {
        var diagnostic: config.Diagnostic = .{};
        const current = config.parse(arena, bytes, paths.home, &diagnostic) catch |err| return switch (err) {
            error.OutOfMemory => ioFailed(alloc, "out of memory", .{}),
            error.InvalidSandboxConfig => refusedFmt(alloc, "{s}: {s}", .{ config_path, diagnostic.message }),
        };
        if (current.copy.all) return .ok;
        for (current.copy.folders) |existing| {
            if (std.mem.eql(u8, existing, folder)) return .ok;
        }
    }

    const bytes = configWithCopyFolder(arena, text, folder) catch |err| return switch (err) {
        error.OutOfMemory => ioFailed(alloc, "out of memory", .{}),
        error.InvalidSandboxConfig => refusedFmt(alloc, "{s}: could not update copy list", .{config_path}),
    };
    if (bytes.len > config.max_bytes) {
        return refusedFmt(alloc, "{s}: updated config exceeds 256 KiB limit", .{config_path});
    }

    var check: config.Diagnostic = .{};
    _ = config.parse(arena, bytes, paths.home, &check) catch |err| return switch (err) {
        error.OutOfMemory => ioFailed(alloc, "out of memory", .{}),
        error.InvalidSandboxConfig => refusedFmt(alloc, "{s}: {s}", .{ config_path, check.message }),
    };

    if (isSymbolicLink(sandbox)) return refusedFmt(alloc, symlink_text, .{config_path});

    io_mod.durableReplaceVerified(arena, sandbox, config_name, bytes) catch |err| {
        return ioFailed(alloc, "could not write {s}: {s}", .{ config_path, @errorName(err) });
    };
    removeStaleTemps(sandbox, temp_prefix, @divFloor(io_mod.milliTimestamp(), 1000));
    return .ok;
}

fn configWithCopyFolder(
    arena: Allocator,
    text: ?[]const u8,
    folder: []const u8,
) error{ OutOfMemory, InvalidSandboxConfig }![]const u8 {
    var root: std.json.Value = .{ .object = .empty };
    if (text) |bytes| {
        root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidSandboxConfig,
        };
    }
    if (root != .object) return error.InvalidSandboxConfig;

    var copy_list: std.json.Array = .init(arena);
    if (root.object.get("copy")) |existing| {
        switch (existing) {
            .string => |word| {
                if (std.mem.eql(u8, word, "all")) {
                    var out_all: std.Io.Writer.Allocating = .init(arena);
                    text_utils.writeJsonCompact(root, &out_all.writer) catch return error.OutOfMemory;
                    out_all.writer.writeByte('\n') catch return error.OutOfMemory;
                    return out_all.written();
                }
                return error.InvalidSandboxConfig;
            },
            .array => |items| {
                try copy_list.ensureTotalCapacity(items.items.len + 1);
                for (items.items) |item| {
                    try copy_list.append(item);
                }
            },
            else => return error.InvalidSandboxConfig,
        }
    }
    try copy_list.append(.{ .string = folder });
    try root.object.put(arena, "copy", .{ .array = copy_list });

    var out: std.Io.Writer.Allocating = .init(arena);
    text_utils.writeJsonCompact(root, &out.writer) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.written();
}

fn isSymbolicLink(sandbox: *io_mod.VerifiedDir) bool {
    const stat = sandbox.dir.statFile(io_mod.getIo(), config_name, .{ .follow_symlinks = false }) catch return false;
    return stat.kind == .sym_link;
}

fn readConfigText(arena: Allocator, sandbox: *io_mod.VerifiedDir) !?[]const u8 {
    var file = io_mod.openExistingReadOnlyRegularFile(sandbox.dir, config_name, .no_follow) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io_mod.getIo());
    return try io_mod.readFileToEnd(arena, &file, config.max_bytes + 1);
}

fn removeStaleTemps(dir: *io_mod.VerifiedDir, prefix: []const u8, now_s: i64) void {
    const zio = io_mod.getIo();
    const cutoff_s = now_s - stale_temp_age_s;
    var entries = dir.dir.iterate();
    while (entries.next(zio) catch null) |entry| {
        if (!std.mem.startsWith(u8, entry.name, prefix)) continue;
        const stat = dir.dir.statFile(zio, entry.name, .{ .follow_symlinks = false }) catch continue;
        if (stat.kind != .file or stat.nlink != 1) continue;
        if (stat.mtime.toSeconds() > cutoff_s) continue;
        dir.dir.deleteFile(zio, entry.name) catch continue;
    }
}

fn refusedFmt(alloc: Allocator, comptime fmt: []const u8, args: anytype) WriteResult {
    const msg = alloc.print(fmt, args) catch return .lock_busy;
    return .{ .refused = msg };
}

fn ioFailed(alloc: Allocator, comptime fmt: []const u8, args: anytype) WriteResult {
    const msg = alloc.print(fmt, args) catch return .lock_busy;
    return .{ .io_failed = msg };
}

const testing = std.testing;

fn makeFxHome(alloc: Allocator, dir: std.Io.Dir) ![]u8 {
    try dir.createDirPath(testing.io, "fxhome");
    return io_mod.dirRealpathAlloc(alloc, dir, "fxhome");
}

fn readConfig(alloc: Allocator, dir: std.Io.Dir) ![]u8 {
    var file = try dir.openFile(testing.io, "fxhome/sandbox/config.json", .{});
    defer file.close(testing.io);
    return io_mod.readFileToEnd(alloc, &file, config.max_bytes);
}

test "copy_writer creates sandbox/config.json with copy when missing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx_home = try makeFxHome(testing.allocator, tmp.dir);
    defer testing.allocator.free(fx_home);

    var cancel = std.atomic.Value(bool).init(false);
    const res = appendCopyFolder(testing.allocator, .{ .fx_home = fx_home, .home = "/Users/example" }, "/Users/example/code/app", &cancel);
    defer res.deinit(testing.allocator);
    try testing.expectEqual(std.meta.Tag(WriteResult).ok, std.meta.activeTag(res));

    const text = try readConfig(testing.allocator, tmp.dir);
    defer testing.allocator.free(text);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var diag: config.Diagnostic = .{};
    const parsed = try config.parse(arena_state.allocator(), text, "/Users/example", &diag);
    try testing.expect(!parsed.copy.all);
    try testing.expectEqual(@as(usize, 1), parsed.copy.folders.len);
    try testing.expectEqualStrings("/Users/example/code/app", parsed.copy.folders[0]);
}

test "copy_writer appends folder to existing copy and keeps all other keys" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx_home = try makeFxHome(testing.allocator, tmp.dir);
    defer testing.allocator.free(fx_home);

    try tmp.dir.createDirPath(testing.io, "fxhome/sandbox");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "fxhome/sandbox/config.json",
        .data =
        \\{
        \\  "grace_ms": 9000,
        \\  "vcpus": 4,
        \\  "env": ["FOO_BAR"],
        \\  "rules": [{"command": "zig build*", "runner": "remote"}],
        \\  "workspaces": {"/Users/example/repo": "local"},
        \\  "include": {"/Users/example/repo": [".env"]},
        \\  "bring_back": {"/Users/example/repo": ["zig-out/bin"]},
        \\  "copy": ["/Users/example/first"]
        \\}
        ,
    });

    var cancel = std.atomic.Value(bool).init(false);
    const res = appendCopyFolder(testing.allocator, .{ .fx_home = fx_home, .home = "/Users/example" }, "/Users/example/second", &cancel);
    defer res.deinit(testing.allocator);
    try testing.expectEqual(std.meta.Tag(WriteResult).ok, std.meta.activeTag(res));

    const text = try readConfig(testing.allocator, tmp.dir);
    defer testing.allocator.free(text);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var diag: config.Diagnostic = .{};
    const parsed = try config.parse(arena_state.allocator(), text, "/Users/example", &diag);
    try testing.expectEqual(@as(u32, 9000), parsed.grace_ms);
    try testing.expectEqual(@as(?u8, 4), parsed.vcpus);
    try testing.expectEqual(@as(usize, 1), parsed.env.len);
    try testing.expectEqualStrings("FOO_BAR", parsed.env[0]);
    try testing.expectEqual(@as(usize, 1), parsed.rules.len);
    try testing.expectEqual(@as(usize, 1), parsed.workspaces.len);
    try testing.expectEqual(@as(usize, 1), parsed.include.len);
    try testing.expectEqual(@as(usize, 1), parsed.bring_back.len);
    try testing.expectEqual(@as(usize, 2), parsed.copy.folders.len);
    try testing.expectEqualStrings("/Users/example/first", parsed.copy.folders[0]);
    try testing.expectEqualStrings("/Users/example/second", parsed.copy.folders[1]);
}

test "copy_writer skips duplicate folder including ~/ equivalent" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx_home = try makeFxHome(testing.allocator, tmp.dir);
    defer testing.allocator.free(fx_home);

    try tmp.dir.createDirPath(testing.io, "fxhome/sandbox");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "fxhome/sandbox/config.json",
        .data = "{\"copy\":[\"~/code/app\"]}\n",
    });

    var cancel = std.atomic.Value(bool).init(false);
    const res = appendCopyFolder(testing.allocator, .{ .fx_home = fx_home, .home = "/Users/example" }, "/Users/example/code/app", &cancel);
    defer res.deinit(testing.allocator);
    try testing.expectEqual(std.meta.Tag(WriteResult).ok, std.meta.activeTag(res));

    const text = try readConfig(testing.allocator, tmp.dir);
    defer testing.allocator.free(text);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var diag: config.Diagnostic = .{};
    const parsed = try config.parse(arena_state.allocator(), text, "/Users/example", &diag);
    try testing.expectEqual(@as(usize, 1), parsed.copy.folders.len);
}

test "copy_writer keeps copy all untouched" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx_home = try makeFxHome(testing.allocator, tmp.dir);
    defer testing.allocator.free(fx_home);

    try tmp.dir.createDirPath(testing.io, "fxhome/sandbox");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "fxhome/sandbox/config.json",
        .data = "{\"copy\":\"all\",\"vcpus\":2}\n",
    });

    var cancel = std.atomic.Value(bool).init(false);
    const res = appendCopyFolder(testing.allocator, .{ .fx_home = fx_home, .home = "/Users/example" }, "/Users/example/code/app", &cancel);
    defer res.deinit(testing.allocator);
    try testing.expectEqual(std.meta.Tag(WriteResult).ok, std.meta.activeTag(res));

    const text = try readConfig(testing.allocator, tmp.dir);
    defer testing.allocator.free(text);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var diag: config.Diagnostic = .{};
    const parsed = try config.parse(arena_state.allocator(), text, "/Users/example", &diag);
    try testing.expect(parsed.copy.all);
    try testing.expectEqual(@as(?u8, 2), parsed.vcpus);
}

test "copy_writer refuses a symbolic link at config.json without modifying target" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx_home = try makeFxHome(testing.allocator, tmp.dir);
    defer testing.allocator.free(fx_home);

    try tmp.dir.createDirPath(testing.io, "fxhome/sandbox");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "target.json", .data = "{\"vcpus\":2}\n" });
    const target_path = try io_mod.dirRealpathAlloc(testing.allocator, tmp.dir, "target.json");
    defer testing.allocator.free(target_path);
    try tmp.dir.symLink(testing.io, target_path, "fxhome/sandbox/config.json", .{});

    var cancel = std.atomic.Value(bool).init(false);
    const res = appendCopyFolder(testing.allocator, .{ .fx_home = fx_home, .home = "/Users/example" }, "/Users/example/code/app", &cancel);
    defer res.deinit(testing.allocator);
    switch (res) {
        .refused => |msg| try testing.expect(std.mem.find(u8, msg, "symbolic link") != null),
        else => return error.TestExpectedRefused,
    }

    var target_file = try tmp.dir.openFile(testing.io, "target.json", .{});
    defer target_file.close(testing.io);
    const target_text = try io_mod.readFileToEnd(testing.allocator, &target_file, 1024);
    defer testing.allocator.free(target_text);
    try testing.expectEqualStrings("{\"vcpus\":2}\n", target_text);
}

test "copy_writer refuses invalid existing config.json without overwriting it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx_home = try makeFxHome(testing.allocator, tmp.dir);
    defer testing.allocator.free(fx_home);

    try tmp.dir.createDirPath(testing.io, "fxhome/sandbox");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "fxhome/sandbox/config.json",
        .data = "{\"unknown_bad\":true}\n",
    });

    var cancel = std.atomic.Value(bool).init(false);
    const res = appendCopyFolder(testing.allocator, .{ .fx_home = fx_home, .home = "/Users/example" }, "/Users/example/code/app", &cancel);
    defer res.deinit(testing.allocator);
    try testing.expectEqual(std.meta.Tag(WriteResult).refused, std.meta.activeTag(res));

    const text = try readConfig(testing.allocator, tmp.dir);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("{\"unknown_bad\":true}\n", text);
}

test "copy_writer respects config.lock and cancel flag" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx_home = try makeFxHome(testing.allocator, tmp.dir);
    defer testing.allocator.free(fx_home);

    var home_dir = try io_mod.openDirAbsoluteNoFollow(fx_home, .{ .iterate = true });
    defer home_dir.close(testing.io);
    var sandbox = try io_mod.openOrCreateVerifiedPrivateDirFromDir(home_dir, sandbox_name);
    defer sandbox.close();

    var held = try io_mod.acquireTimedAdvisoryLock(&sandbox, lock_name, 1000);
    defer held.release();

    var cancel_false = std.atomic.Value(bool).init(false);
    const busy = appendWithLockLimit(testing.allocator, .{ .fx_home = fx_home, .home = "/Users/example" }, "/Users/example/code/app", &cancel_false, 20);
    defer busy.deinit(testing.allocator);
    try testing.expectEqual(std.meta.Tag(WriteResult).lock_busy, std.meta.activeTag(busy));

    var cancel_true = std.atomic.Value(bool).init(true);
    const cancelled = appendWithLockLimit(testing.allocator, .{ .fx_home = fx_home, .home = "/Users/example" }, "/Users/example/code/app", &cancel_true, 1000);
    defer cancelled.deinit(testing.allocator);
    try testing.expectEqual(std.meta.Tag(WriteResult).cancelled, std.meta.activeTag(cancelled));
}

test "copy_writer reports plain message for unsafe config.lock permissions" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx_home = try makeFxHome(testing.allocator, tmp.dir);
    defer testing.allocator.free(fx_home);

    try tmp.dir.createDirPath(testing.io, "fxhome/sandbox");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "fxhome/sandbox/config.lock", .data = "" });
    const lock_path = try std.Io.Dir.path.join(testing.allocator, &.{ fx_home, "sandbox", "config.lock" });
    defer testing.allocator.free(lock_path);
    var lock_file = try std.Io.Dir.openFileAbsolute(testing.io, lock_path, .{});
    defer lock_file.close(testing.io);
    try lock_file.setPermissions(testing.io, .fromMode(0o644));

    var cancel = std.atomic.Value(bool).init(false);
    const res = appendCopyFolder(testing.allocator, .{ .fx_home = fx_home, .home = "/Users/example" }, "/Users/example/code/app", &cancel);
    defer res.deinit(testing.allocator);
    switch (res) {
        .refused => |msg| {
            try testing.expect(std.mem.find(u8, msg, "config.lock") != null);
            try testing.expect(std.mem.find(u8, msg, "PrivateStatePermissionsUnsupported") == null);
            try testing.expect(std.mem.find(u8, msg, "0600") != null);
        },
        else => return error.TestExpectedRefused,
    }
}

test "copy_writer setSnapshot and clearSnapshot preserve other keys and return previous snapshot" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx_home = try makeFxHome(testing.allocator, tmp.dir);
    defer testing.allocator.free(fx_home);

    try tmp.dir.createDirPath(testing.io, "fxhome/sandbox");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "fxhome/sandbox/config.json",
        .data = "{\"provider\":\"vercel\",\"copy\":[\"/Users/example/code\"],\"vcpus\":4}\n",
    });

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var cancel = std.atomic.Value(bool).init(false);
    const snap1: config.BaseSnapshot = .{
        .id = "snap_one111",
        .host_id = "0123456789abcdef",
        .provider = "vercel",
        .destination = "team_1/prj_1",
        .org_id = "team_1",
        .project_id = "prj_1",
        .created_ms = 1000,
        .size_bytes = 1024,
    };
    const r1 = setSnapshot(arena, .{ .fx_home = fx_home, .home = "/Users/example" }, snap1, &cancel);
    switch (r1) {
        .ok => |prev| try testing.expect(prev == null),
        else => return error.TestUnexpectedResult,
    }

    const snap2: config.BaseSnapshot = .{
        .id = "snap_two222",
        .host_id = "0123456789abcdef",
        .provider = "vercel",
        .destination = "team_1/prj_1",
        .org_id = "team_1",
        .project_id = "prj_1",
        .created_ms = 2000,
    };
    const r2 = setSnapshot(arena, .{ .fx_home = fx_home, .home = "/Users/example" }, snap2, &cancel);
    switch (r2) {
        .ok => |prev| {
            const p = prev orelse return error.TestUnexpectedResult;
            try testing.expectEqualStrings("snap_one111", p.id);
        },
        else => return error.TestUnexpectedResult,
    }

    const text_after_set = try readConfig(testing.allocator, tmp.dir);
    defer testing.allocator.free(text_after_set);
    var diag: config.Diagnostic = .{};
    const parsed_set = try config.parse(arena, text_after_set, "/Users/example", &diag);
    try testing.expectEqual(@as(?u8, 4), parsed_set.vcpus);
    try testing.expectEqual(@as(usize, 1), parsed_set.copy.folders.len);
    try testing.expectEqualStrings("snap_two222", parsed_set.snapshot.?.id);

    const r3 = clearSnapshot(arena, .{ .fx_home = fx_home, .home = "/Users/example" }, &cancel);
    switch (r3) {
        .ok => |prev| {
            const p = prev orelse return error.TestUnexpectedResult;
            try testing.expectEqualStrings("snap_two222", p.id);
        },
        else => return error.TestUnexpectedResult,
    }

    const text_after_clear = try readConfig(testing.allocator, tmp.dir);
    defer testing.allocator.free(text_after_clear);
    const parsed_clear = try config.parse(arena, text_after_clear, "/Users/example", &diag);
    try testing.expect(parsed_clear.snapshot == null);
    try testing.expectEqual(@as(?u8, 4), parsed_clear.vcpus);
}
