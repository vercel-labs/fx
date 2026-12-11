//! Local state for `fx sandbox`: host-id, sandbox identity `(worktree, owner)`,
//! `state/<key>/box.json`, and advisory file lock (`flock`).
//!
//! Folders are created private (0700) and files are replaced atomically (0600, R3.4).
const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const text_utils = @import("../shared/text_utils.zig");
const list_parse = @import("list_parse.zig");

const Allocator = std.mem.Allocator;

pub const default_owner = "shell";
pub const host_id_len: usize = 16;
pub const host_key_len: usize = 8;
pub const host_prefix_len: usize = 4 + host_key_len + 1; // "fxs-" + 8 hex + "-"
pub const state_key_len: usize = 16;
pub const box_name_len: usize = host_prefix_len + 12; // "fxs-" + 8 hex + "-" + 12 hex = 25 chars
pub const sweep_interval_ms: i64 = 10 * 60 * 1000;
const max_box_json_bytes: usize = 64 * 1024;
const max_base_json_bytes: usize = 16 * 1024;
const max_host_id_bytes: usize = 64;
const max_sweep_stamp_bytes: usize = 64;
pub const CopiedRecord = struct {
    version: u32 = 1,
    generation: u64 = 0,
    sha: []const u8,
    tree: []const u8,
    includes_hash: []const u8 = "",
};

const max_copied_json_bytes: usize = 64 * 1024;

pub const BoxRecord = struct {
    version: u32 = 1,
    name: []const u8,
    owner: []const u8,
    root: []const u8,
    kind: []const u8 = "git",
    created_ms: i64,
    used_ms: i64,
    helper_sha: []const u8 = "",
};

/// Process-stable owner identifier `fx:<pid>@<start_ms>` for `FX_SANDBOX_OWNER`.
var process_owner_state: struct {
    mutex: std.Io.Mutex = .init,
    initialized: bool = false,
    len: usize = 0,
    buf: [64]u8 = @splat(0),
} = .{};

pub fn processOwnerId() []const u8 {
    if (comptime builtin.target.os.tag == .wasi) return default_owner;
    const zio = io_mod.getIo();
    process_owner_state.mutex.lockUncancelable(zio);
    defer process_owner_state.mutex.unlock(zio);
    if (!process_owner_state.initialized) {
        const pid: i64 = @intCast(std.c.getpid());
        const start_ms = io_mod.milliTimestamp();
        const slice = std.mem.print(&process_owner_state.buf, "fx:{d}@{d}", .{ pid, start_ms }) catch default_owner;
        process_owner_state.len = slice.len;
        process_owner_state.initialized = true;
    }
    return process_owner_state.buf[0..process_owner_state.len];
}

/// Resolves the sandbox owner from `FX_SANDBOX_OWNER`, defaulting to `"shell"`.
pub fn resolveOwner(env_value: ?[]const u8) []const u8 {
    if (env_value) |val| {
        if (val.len > 0) return val;
    }
    return default_owner;
}

/// Computes the 16-hex-char state key: first 8 bytes of SHA-256("<host_id>\n<owner>\n<real_root>").
pub fn computeStateKey(host_id: []const u8, owner: []const u8, real_root: []const u8) [state_key_len]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(host_id);
    hasher.update("\n");
    hasher.update(owner);
    hasher.update("\n");
    hasher.update(real_root);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return hexLower(8, digest[0..8]);
}

/// Pure host-keyed name prefix: `"fxs-" ++ host_id[0..8] ++ "-"`.
/// Every list, remove, and sweep filters by this prefix on both the CLI and
/// client side so fx never touches `fxa-*`, `fxc-base-*`, or another host's sandboxes.
pub fn hostPrefix(host_id: *const [host_id_len]u8) [host_prefix_len]u8 {
    var prefix: [host_prefix_len]u8 = undefined;
    @memcpy(prefix[0..4], "fxs-");
    @memcpy(prefix[4..12], host_id[0..host_key_len]);
    prefix[12] = '-';
    return prefix;
}

/// Pure Vercel sandbox name: `"fxs-" ++ host_id[0..8] ++ "-" ++ key[0..12]` (25 chars).
pub fn computeBoxName(host_id: *const [host_id_len]u8, key: [state_key_len]u8) [box_name_len]u8 {
    const prefix = hostPrefix(host_id);
    var name: [box_name_len]u8 = undefined;
    @memcpy(name[0..host_prefix_len], &prefix);
    @memcpy(name[host_prefix_len..box_name_len], key[0..12]);
    return name;
}

/// Computes the 12-hex-char content hash of the embedded helper script.
pub fn helperSha12(script: []const u8) [12]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(script);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return hexLower(6, digest[0..6]);
}

/// Generates a fresh 128-bit random nonce as 32 lowercase hex chars.
pub fn generateNonce() [32]u8 {
    var raw: [16]u8 = undefined;
    io_mod.getIo().random(&raw);
    return hexLower(16, &raw);
}

fn hexLower(comptime n: usize, bytes: *const [n]u8) [n * 2]u8 {
    const alphabet = "0123456789abcdef";
    var out: [n * 2]u8 = undefined;
    for (bytes.*, 0..) |b, i| {
        out[i * 2] = alphabet[b >> 4];
        out[i * 2 + 1] = alphabet[b & 0x0f];
    }
    return out;
}

fn isLowerHex(s: []const u8) bool {
    for (s) |c| {
        switch (c) {
            '0'...'9', 'a'...'f' => {},
            else => return false,
        }
    }
    return true;
}

fn openFxHomeDir(fx_home: []const u8) !std.Io.Dir {
    const zio = io_mod.getIo();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&path_buf);
    const resolved = io_mod.realpathAlloc(fixed.allocator(), fx_home) catch fx_home;
    return io_mod.openDirAbsoluteNoFollow(resolved, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => {
            try std.Io.Dir.cwd().createDirPath(zio, fx_home);
            fixed.reset();
            const created = io_mod.realpathAlloc(fixed.allocator(), fx_home) catch fx_home;
            return io_mod.openDirAbsoluteNoFollow(created, .{ .iterate = true });
        },
        else => return err,
    };
}

/// Reads or creates `<fx_home>/sandbox/host-id` (16 lowercase hex chars) under
/// an exclusive advisory lock so concurrent first runs agree on one host-id and
/// one sandbox name.
pub fn ensureHostId(alloc: Allocator, fx_home: []const u8) ![host_id_len]u8 {
    const zio = io_mod.getIo();
    var home_dir = try openFxHomeDir(fx_home);
    defer home_dir.close(zio);
    var sandbox_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(home_dir, "sandbox");
    defer sandbox_dir.close();

    // Fast path: existing valid host-id needs no lock.
    if (readHostIdFromDir(alloc, zio, sandbox_dir.dir)) |id| return id;

    // Slow path: serialize initial creation across concurrent processes.
    const lock_file = try sandbox_dir.dir.createFile(zio, "host-id.lock", .{
        .read = true,
        .truncate = false,
        .permissions = .fromMode(0o600),
    });
    defer lock_file.close(zio);
    try lock_file.lock(zio, .exclusive);
    defer lock_file.unlock(zio);

    if (readHostIdFromDir(alloc, zio, sandbox_dir.dir)) |id| return id;

    var raw: [8]u8 = undefined;
    zio.random(&raw);
    const id = hexLower(8, &raw);
    var line: [host_id_len + 1]u8 = undefined;
    @memcpy(line[0..host_id_len], &id);
    line[host_id_len] = '\n';
    try io_mod.durableReplaceVerified(alloc, &sandbox_dir, "host-id", &line);
    return id;
}

fn readHostIdFromDir(alloc: Allocator, zio: std.Io, dir: std.Io.Dir) ?[host_id_len]u8 {
    var file = io_mod.openExistingReadOnlyRegularFile(dir, "host-id", .no_follow) catch return null;
    defer file.close(zio);
    const raw = io_mod.readFileToEnd(alloc, &file, max_host_id_bytes) catch return null;
    defer alloc.free(raw);
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == host_id_len and isLowerHex(trimmed)) {
        var out: [host_id_len]u8 = undefined;
        @memcpy(&out, trimmed);
        return out;
    }
    return null;
}

/// Opens or creates `<fx_home>/sandbox/state/<key>` as a private verified directory.
pub fn openStateDir(fx_home: []const u8, key: []const u8) !io_mod.VerifiedDir {
    const zio = io_mod.getIo();
    var home_dir = try openFxHomeDir(fx_home);
    defer home_dir.close(zio);
    var sandbox_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(home_dir, "sandbox");
    defer sandbox_dir.close();
    var states_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(sandbox_dir.dir, "state");
    defer states_dir.close();
    return io_mod.openOrCreateVerifiedPrivateDirFromDir(states_dir.dir, key);
}

/// Advisory file lock (`flock`) on `state/<key>/lock`. Supports shared mode
/// during remote command execution and exclusive mode during create/state writes.
pub const StateLock = struct {
    file: std.Io.File,

    pub fn acquire(state_dir: *io_mod.VerifiedDir, exclusive: bool) !StateLock {
        const zio = io_mod.getIo();
        const file = try state_dir.dir.createFile(zio, "lock", .{
            .read = true,
            .truncate = false,
            .permissions = .fromMode(0o600),
        });
        errdefer file.close(zio);
        try file.lock(zio, if (exclusive) .exclusive else .shared);
        return .{ .file = file };
    }

    pub fn switchMode(self: *StateLock, exclusive: bool) !void {
        const zio = io_mod.getIo();
        try self.file.lock(zio, if (exclusive) .exclusive else .shared);
    }

    pub fn release(self: *StateLock) void {
        const zio = io_mod.getIo();
        self.file.unlock(zio);
        self.file.close(zio);
        self.* = undefined;
    }
};

/// Reads `box.json` from `state_dir`, returning `null` if absent or malformed.
/// Returned slices live in `arena`.
pub fn readBoxRecord(arena: Allocator, state_dir: *io_mod.VerifiedDir) Allocator.Error!?BoxRecord {
    const zio = io_mod.getIo();
    var file = io_mod.openExistingReadOnlyRegularFile(state_dir.dir, "box.json", .no_follow) catch return null;
    defer file.close(zio);
    const text = io_mod.readFileToEnd(arena, &file, max_box_json_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return parseBoxJson(arena, text);
}

/// Pure parser for `box.json`. Returned slices live in `arena`.
pub fn parseBoxJson(arena: Allocator, text: []const u8) Allocator.Error!?BoxRecord {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const obj = switch (root) {
        .object => |fields| fields,
        else => return null,
    };
    const name = switch (obj.get("name") orelse return null) {
        .string => |s| if (s.len > 0) s else return null,
        else => return null,
    };
    const owner = switch (obj.get("owner") orelse return null) {
        .string => |s| s,
        else => return null,
    };
    const root_path = switch (obj.get("root") orelse return null) {
        .string => |s| s,
        else => return null,
    };
    const created_ms = switch (obj.get("created_ms") orelse return null) {
        .integer => |n| n,
        else => return null,
    };
    const used_ms = switch (obj.get("used_ms") orelse return null) {
        .integer => |n| n,
        else => return null,
    };
    const kind = if (obj.get("kind")) |v| switch (v) {
        .string => |s| s,
        else => "git",
    } else "git";
    const helper_sha = if (obj.get("helper_sha")) |v| switch (v) {
        .string => |s| s,
        else => "",
    } else "";
    return .{
        .name = try arena.dupe(u8, name),
        .owner = try arena.dupe(u8, owner),
        .root = try arena.dupe(u8, root_path),
        .kind = try arena.dupe(u8, kind),
        .created_ms = created_ms,
        .used_ms = used_ms,
        .helper_sha = try arena.dupe(u8, helper_sha),
    };
}

/// Writes `box.json` atomically into `state_dir`.
pub fn writeBoxRecord(alloc: Allocator, state_dir: *io_mod.VerifiedDir, record: BoxRecord) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll("{\"version\":1,\"name\":");
    try text_utils.writeJsonCompact(record.name, w);
    try w.writeAll(",\"owner\":");
    try text_utils.writeJsonCompact(record.owner, w);
    try w.writeAll(",\"root\":");
    try text_utils.writeJsonCompact(record.root, w);
    try w.writeAll(",\"kind\":");
    try text_utils.writeJsonCompact(record.kind, w);
    try w.print(",\"created_ms\":{d},\"used_ms\":{d},\"helper_sha\":", .{ record.created_ms, record.used_ms });
    try text_utils.writeJsonCompact(record.helper_sha, w);
    try w.writeAll("}\n");
    try io_mod.durableReplaceVerified(alloc, state_dir, "box.json", out.written());
}

/// Reads `copied.json` from `state_dir`, returning `null` if absent or malformed.
/// Returned slices live in `arena`.
pub fn readCopiedRecord(arena: Allocator, state_dir: *io_mod.VerifiedDir) Allocator.Error!?CopiedRecord {
    const zio = io_mod.getIo();
    var file = io_mod.openExistingReadOnlyRegularFile(state_dir.dir, "copied.json", .no_follow) catch return null;
    defer file.close(zio);
    const text = io_mod.readFileToEnd(arena, &file, max_copied_json_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return parseCopiedJson(arena, text);
}

/// Pure parser for `copied.json`. Returned slices live in `arena`.
pub fn parseCopiedJson(arena: Allocator, text: []const u8) Allocator.Error!?CopiedRecord {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const obj = switch (root) {
        .object => |fields| fields,
        else => return null,
    };
    const gen_raw = switch (obj.get("generation") orelse return null) {
        .integer => |n| if (n >= 0) n else return null,
        else => return null,
    };
    const sha = switch (obj.get("sha") orelse return null) {
        .string => |s| if (s.len > 0) s else return null,
        else => return null,
    };
    const tree = switch (obj.get("tree") orelse return null) {
        .string => |s| if (s.len > 0) s else return null,
        else => return null,
    };
    const includes_hash = if (obj.get("includes_hash")) |v| switch (v) {
        .string => |s| s,
        else => "",
    } else "";
    return .{
        .generation = @intCast(gen_raw),
        .sha = try arena.dupe(u8, sha),
        .tree = try arena.dupe(u8, tree),
        .includes_hash = try arena.dupe(u8, includes_hash),
    };
}

/// Writes `copied.json` atomically into `state_dir`.
pub fn writeCopiedRecord(alloc: Allocator, state_dir: *io_mod.VerifiedDir, record: CopiedRecord) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const w = &out.writer;
    try w.print("{{\"version\":1,\"generation\":{d},\"sha\":", .{record.generation});
    try text_utils.writeJsonCompact(record.sha, w);
    try w.writeAll(",\"tree\":");
    try text_utils.writeJsonCompact(record.tree, w);
    try w.writeAll(",\"includes_hash\":");
    try text_utils.writeJsonCompact(record.includes_hash, w);
    try w.writeAll("}\n");
    try io_mod.durableReplaceVerified(alloc, state_dir, "copied.json", out.written());
}

/// Removes `copied.json` from `state_dir` if present.
pub fn forgetCopiedRecord(state_dir: *io_mod.VerifiedDir) void {
    // Missing copied.json is already forgotten; other errors only force a copy check on next run.
    state_dir.dir.deleteFile(io_mod.getIo(), "copied.json") catch {};
}

/// Computes a 16-hex-char digest of a list of included paths.
pub fn hashStringList(items: []const []const u8) [16]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    for (items) |item| {
        hasher.update(item);
        hasher.update("\x00");
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return hexLower(8, digest[0..8]);
}

/// Checks whether `root` is inside a git worktree by looking for `.git` up the
/// directory chain (no subprocess needed).
pub fn isGitWorktree(root: []const u8) bool {
    const zio = io_mod.getIo();
    var current = root;
    while (current.len > 0) {
        var dir = std.Io.Dir.openDirAbsolute(zio, current, .{}) catch return false;
        defer dir.close(zio);
        if (dir.access(zio, ".git", .{})) |_| {
            return true;
        } else |_| {}
        const parent = std.Io.Dir.path.dirname(current) orelse return false;
        if (std.mem.eql(u8, parent, current)) return false;
        current = parent;
    }
    return false;
}

pub const LocalStateEntry = struct {
    key: []const u8,
    record: BoxRecord,
    owner_alive: bool,
    worktree_exists: bool,
    busy: bool,
};

pub const BaseRecord = struct {
    snapshot: []const u8,
    created_ms: ?i64 = null,
};

/// Reads `<fx_home>/sandbox/host-id` without creating any directories or files.
pub fn readHostIdIfPresent(alloc: Allocator, fx_home: []const u8) ?[host_id_len]u8 {
    if (fx_home.len == 0) return null;
    const zio = io_mod.getIo();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&path_buf);
    const resolved = io_mod.realpathAlloc(fixed.allocator(), fx_home) catch fx_home;
    var home_dir = io_mod.openDirAbsoluteNoFollow(resolved, .{ .iterate = false }) catch return null;
    defer home_dir.close(zio);
    var home_root: io_mod.VerifiedDir = .{ .dir = home_dir };
    var sandbox_dir = (io_mod.openRealDirIfPresent(&home_root, "sandbox") catch return null) orelse return null;
    defer sandbox_dir.close();
    return readHostIdFromDir(alloc, zio, sandbox_dir.dir);
}

/// Pure parser for `"fx:<pid>@<start_ms>"` owner strings. Returns `null` for
/// `"shell"` or any non-`fx:` owner string.
pub fn parseFxOwnerPid(owner: []const u8) ?std.posix.pid_t {
    if (!std.mem.startsWith(u8, owner, "fx:")) return null;
    const after = owner[3..];
    const at = std.mem.findScalar(u8, after, '@') orelse return null;
    if (at == 0) return null;
    const pid = std.fmt.parseInt(std.posix.pid_t, after[0..at], 10) catch return null;
    if (pid <= 1) return null;
    return pid;
}

/// Checks whether the owner process of a sandbox is still alive. Non-`fx:` owners
/// (`"shell"`, custom names) return `true`. On uncertain OS errors, fails safe
/// to `true` so a live owner's sandbox is never swept.
pub fn isOwnerAlive(owner: []const u8) bool {
    if (comptime builtin.target.os.tag == .wasi) return true;
    const pid = parseFxOwnerPid(owner) orelse return true;
    const rc = std.c.kill(pid, @fromBackingInt(@intCast(0)));
    if (rc == 0) return true;
    return switch (std.c.errno(rc)) {
        .SRCH => false,
        else => true,
    };
}

/// Checks whether a sandbox's local worktree directory still exists. Fails safe
/// to `true` on transient errors other than `FileNotFound` / `NotDir`.
pub fn worktreeExists(root: []const u8) bool {
    if (root.len == 0 or root[0] != '/') return false;
    const zio = io_mod.getIo();
    var dir = std.Io.Dir.openDirAbsolute(zio, root, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return true,
    };
    dir.close(zio);
    return true;
}

/// Non-blocking check for whether another process currently holds `state/<key>/lock`
/// (shared or exclusive), indicating an active command, sync, or shell session.
pub fn isStateLockHeld(state_dir: *io_mod.VerifiedDir) bool {
    const zio = io_mod.getIo();
    var file = state_dir.dir.openFile(zio, "lock", .{ .mode = .read_write }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return true,
    };
    defer file.close(zio);
    const acquired = file.tryLock(zio, .exclusive) catch return true;
    if (acquired) {
        file.unlock(zio);
        return false;
    }
    return true;
}

pub const StateListError = error{
    StateDirUnsafe,
    OutOfMemory,
};

/// Lists every valid local `state/<key>/box.json` record under `<fx_home>/sandbox/state`,
/// sorted deterministically by `created_ms` then `name`. Returns `error.StateDirUnsafe`
/// if `<fx_home>/sandbox` or `<fx_home>/sandbox/state` is a symlink or unsafe path.
/// Allocated slices live in `arena`.
pub fn listLocalStates(arena: Allocator, fx_home: []const u8) StateListError![]LocalStateEntry {
    if (fx_home.len == 0) return &.{};
    const zio = io_mod.getIo();
    const resolved = io_mod.realpathAlloc(arena, fx_home) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => fx_home,
    };
    var home_dir = io_mod.openDirAbsoluteNoFollow(resolved, .{ .iterate = false }) catch return &.{};
    defer home_dir.close(zio);
    var home_root: io_mod.VerifiedDir = .{ .dir = home_dir };
    var sandbox_dir = (io_mod.openRealDirIfPresent(&home_root, "sandbox") catch return error.StateDirUnsafe) orelse return &.{};
    defer sandbox_dir.close();
    var states_dir = (io_mod.openRealDirIfPresent(&sandbox_dir, "state") catch return error.StateDirUnsafe) orelse return &.{};
    defer states_dir.close();

    var entries: std.ArrayList(LocalStateEntry) = .empty;
    var it = states_dir.dir.iterate();
    while (it.next(zio) catch null) |dent| {
        if (dent.kind != .directory) continue;
        if (!isSafeStateKey(dent.name)) continue;
        var entry_dir = (io_mod.openRealDirIfPresent(&states_dir, dent.name) catch continue) orelse continue;
        defer entry_dir.close();
        const rec = (try readBoxRecord(arena, &entry_dir)) orelse continue;
        try entries.append(arena, .{
            .key = try arena.dupe(u8, dent.name),
            .record = rec,
            .owner_alive = isOwnerAlive(rec.owner),
            .worktree_exists = worktreeExists(rec.root),
            .busy = isStateLockHeld(&entry_dir),
        });
    }

    sort_utils.sort(LocalStateEntry, entries.items, {}, struct {
        fn lessThan(_: void, a: LocalStateEntry, b: LocalStateEntry) bool {
            if (a.record.created_ms != b.record.created_ms) {
                return a.record.created_ms < b.record.created_ms;
            }
            return std.mem.order(u8, a.record.name, b.record.name) == .lt;
        }
    }.lessThan);

    return entries.toOwnedSlice(arena);
}

fn isSafeStateKey(key: []const u8) bool {
    return key.len == state_key_len and isLowerHex(key);
}

/// Deletes `<fx_home>/sandbox/state/<key>` safely without following symlinks.
pub fn deleteStateDir(fx_home: []const u8, key: []const u8) void {
    if (fx_home.len == 0 or !isSafeStateKey(key)) return;
    const zio = io_mod.getIo();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&path_buf);
    const resolved = io_mod.realpathAlloc(fixed.allocator(), fx_home) catch fx_home;
    var home_dir = io_mod.openDirAbsoluteNoFollow(resolved, .{ .iterate = false }) catch return;
    defer home_dir.close(zio);
    var home_root: io_mod.VerifiedDir = .{ .dir = home_dir };
    var sandbox_dir = (io_mod.openRealDirIfPresent(&home_root, "sandbox") catch return) orelse return;
    defer sandbox_dir.close();
    var states_dir = (io_mod.openRealDirIfPresent(&sandbox_dir, "state") catch return) orelse return;
    defer states_dir.close();
    // Best-effort cleanup after sandbox removal; missing dir is already clean.
    states_dir.dir.deleteTree(zio, key) catch {};
}

/// Non-blocking single-runner lock on `<fx_home>/sandbox/sweep.lock`.
pub const SweepLock = struct {
    sandbox_dir: io_mod.VerifiedDir,
    file: std.Io.File,

    pub fn tryAcquire(fx_home: []const u8) ?SweepLock {
        if (fx_home.len == 0) return null;
        const zio = io_mod.getIo();
        var home_dir = openFxHomeDir(fx_home) catch return null;
        defer home_dir.close(zio);
        var sandbox_dir = io_mod.openOrCreateVerifiedPrivateDirFromDir(home_dir, "sandbox") catch return null;
        errdefer sandbox_dir.close();
        const file = sandbox_dir.dir.createFile(zio, "sweep.lock", .{
            .read = true,
            .truncate = false,
            .permissions = .fromMode(0o600),
        }) catch return null;
        errdefer file.close(zio);
        const locked = file.tryLock(zio, .exclusive) catch return null;
        if (!locked) {
            file.close(zio);
            sandbox_dir.close();
            return null;
        }
        return .{ .sandbox_dir = sandbox_dir, .file = file };
    }

    pub fn isSweepDue(self: *SweepLock, alloc: Allocator, now_ms: i64) bool {
        const zio = io_mod.getIo();
        var file = io_mod.openExistingReadOnlyRegularFile(self.sandbox_dir.dir, "sweep.stamp", .no_follow) catch return true;
        defer file.close(zio);
        const raw = io_mod.readFileToEnd(alloc, &file, max_sweep_stamp_bytes) catch return true;
        defer alloc.free(raw);
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        const last_ms = std.fmt.parseInt(i64, trimmed, 10) catch return true;
        return (now_ms - last_ms) >= sweep_interval_ms;
    }

    pub fn touchStamp(self: *SweepLock, alloc: Allocator, now_ms: i64) void {
        var buf: [32]u8 = undefined;
        const line = std.mem.print(&buf, "{d}\n", .{now_ms}) catch return;
        // Updating the sweep throttle timestamp is best-effort; worst case next create sweeps again.
        io_mod.durableReplaceVerified(alloc, &self.sandbox_dir, "sweep.stamp", line) catch {};
    }

    pub fn release(self: *SweepLock) void {
        const zio = io_mod.getIo();
        self.file.unlock(zio);
        self.file.close(zio);
        self.sandbox_dir.close();
        self.* = undefined;
    }
};

/// Reads `<fx_home>/sandbox/base.json` if present (written by `fx sandbox base` in PR 7).
/// Returned slices live in `arena`.
pub fn readBaseRecord(arena: Allocator, fx_home: []const u8) Allocator.Error!?BaseRecord {
    if (fx_home.len == 0) return null;
    const zio = io_mod.getIo();
    const resolved = io_mod.realpathAlloc(arena, fx_home) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => fx_home,
    };
    var home_dir = io_mod.openDirAbsoluteNoFollow(resolved, .{ .iterate = false }) catch return null;
    defer home_dir.close(zio);
    var home_root: io_mod.VerifiedDir = .{ .dir = home_dir };
    var sandbox_dir = (io_mod.openRealDirIfPresent(&home_root, "sandbox") catch return null) orelse return null;
    defer sandbox_dir.close();
    var file = io_mod.openExistingReadOnlyRegularFile(sandbox_dir.dir, "base.json", .no_follow) catch return null;
    defer file.close(zio);
    const text = io_mod.readFileToEnd(arena, &file, max_base_json_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const obj = switch (root) {
        .object => |fields| fields,
        else => return null,
    };
    const snap = switch (obj.get("snapshot") orelse return null) {
        .string => |s| if (s.len > 0) s else return null,
        else => return null,
    };
    const created_ms: ?i64 = if (obj.get("created_ms")) |v| switch (v) {
        .integer => |n| n,
        else => null,
    } else null;
    return .{
        .snapshot = try arena.dupe(u8, snap),
        .created_ms = created_ms,
    };
}

test "computeStateKey, hostPrefix, and computeBoxName are pure, valid, and isolate hosts and owners" {
    const host_a: [host_id_len]u8 = "0123456789abcdef".*;
    const host_b: [host_id_len]u8 = "fedcba9876543210".*;

    const prefix_a = hostPrefix(&host_a);
    const prefix_b = hostPrefix(&host_b);
    try std.testing.expectEqualStrings("fxs-01234567-", &prefix_a);
    try std.testing.expectEqualStrings("fxs-fedcba98-", &prefix_b);
    try std.testing.expect(!std.mem.eql(u8, &prefix_a, &prefix_b));

    const k1 = computeStateKey(&host_a, "shell", "/Users/example/repo");
    const k2 = computeStateKey(&host_a, "fx:123@456", "/Users/example/repo");
    const k3 = computeStateKey(&host_a, "shell", "/Users/example/repo");
    try std.testing.expectEqualStrings(&k1, &k3);
    try std.testing.expect(!std.mem.eql(u8, &k1, &k2));

    const name_a = computeBoxName(&host_a, k1);
    const name_b = computeBoxName(&host_b, computeStateKey(&host_b, "shell", "/Users/example/repo"));
    try std.testing.expectEqual(@as(usize, 25), name_a.len);
    try std.testing.expect(list_parse.isValidSandboxName(&name_a));
    try std.testing.expect(list_parse.isOwnSandboxName(&prefix_a, &name_a));
    try std.testing.expect(!list_parse.isOwnSandboxName(&prefix_a, &name_b));
    try std.testing.expect(!list_parse.isOwnSandboxName(&prefix_a, "fxa-0123456789ab"));
    try std.testing.expect(!list_parse.isOwnSandboxName(&prefix_a, "fxc-base-20261210"));
    try std.testing.expect(!list_parse.isOwnSandboxName(&prefix_a, "fxs-0123456789ab"));
    try std.testing.expectEqualStrings(&prefix_a, name_a[0..host_prefix_len]);
    try std.testing.expectEqualStrings(k1[0..12], name_a[host_prefix_len..box_name_len]);
}

test "parseFxOwnerPid distinguishes fx process owners from shell and custom owners" {
    try std.testing.expectEqual(@as(?std.posix.pid_t, 4242), parseFxOwnerPid("fx:4242@1700000000000"));
    try std.testing.expectEqual(@as(?std.posix.pid_t, null), parseFxOwnerPid("shell"));
    try std.testing.expectEqual(@as(?std.posix.pid_t, null), parseFxOwnerPid("custom-owner"));
    try std.testing.expectEqual(@as(?std.posix.pid_t, null), parseFxOwnerPid("fx:1@100"));
    try std.testing.expectEqual(@as(?std.posix.pid_t, null), parseFxOwnerPid("fx:bad@100"));
}

test "box.json round-trips through writeBoxRecord and readBoxRecord" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx_home = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    const host_id = try ensureHostId(std.testing.allocator, fx_home);
    const host_id2 = try ensureHostId(std.testing.allocator, fx_home);
    try std.testing.expectEqualStrings(&host_id, &host_id2);

    const key = computeStateKey(&host_id, "shell", "/Users/example/repo");
    const box_name = computeBoxName(&host_id, key);
    var state_dir = try openStateDir(fx_home, &key);
    defer state_dir.close();

    var lock = try StateLock.acquire(&state_dir, true);
    defer lock.release();

    try writeBoxRecord(std.testing.allocator, &state_dir, .{
        .name = &box_name,
        .owner = "shell",
        .root = "/Users/example/repo",
        .kind = "git",
        .created_ms = 1000,
        .used_ms = 2000,
        .helper_sha = "abcdef012345",
    });

    const loaded = (try readBoxRecord(arena, &state_dir)).?;
    try std.testing.expectEqualStrings(&box_name, loaded.name);
    try std.testing.expectEqualStrings("shell", loaded.owner);
    try std.testing.expectEqualStrings("/Users/example/repo", loaded.root);
    try std.testing.expectEqual(@as(i64, 1000), loaded.created_ms);
    try std.testing.expectEqual(@as(i64, 2000), loaded.used_ms);
    try std.testing.expectEqualStrings("abcdef012345", loaded.helper_sha);
}
