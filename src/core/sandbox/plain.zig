//! One-way copy engine for non-git folders (`fx sandbox` PR 5).
//!
//! Copies regular files up to 200 MiB (skipping build/dependency folders, TLC
//! state folders, symlinks, and special files), tracks per-file SHA-256 hashes
//! and exec bits in `state/<key>/sent.json`, caches local file hashes in
//! `state/<key>/plain-cache.json`, and streams changed files into a POSIX ustar
//! payload tar (`meta/{changed,deleted,dirs}.txt` + `files/<idx>`) so arbitrary
//! filenames (spaces, quotes, newlines, long paths) never touch CLI argv or tar
//! header path limits.
const std = @import("std");
const indexer = @import("../indexer/indexer.zig");
const collections = @import("../shared/collections.zig");
const io_mod = @import("../shared/io.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;

/// Exact 200 MiB limit for one-way copies of folders outside git.
pub const plain_limit_bytes: u64 = 200 * 1024 * 1024;
pub const max_plain_files: usize = 50_000;
pub const max_plain_dirs: usize = 50_000;
/// Cumulative `.gitignore` metadata caps for plain-folder scans (`vercel-labs/fx/221`),
/// enforced before rule parsing even when `.gitignore` files are excluded from copying.
pub const max_plain_ignore_bytes: u64 = 4 * 1024 * 1024;
pub const max_plain_ignore_patterns: usize = 64 * 1024;
pub const max_plain_ignore_files: usize = 1024;

pub const IgnoreBudget = struct {
    max_bytes: u64 = max_plain_ignore_bytes,
    max_patterns: usize = max_plain_ignore_patterns,
    max_files: usize = max_plain_ignore_files,
};
const max_sent_json_bytes: usize = 16 * 1024 * 1024;
const max_cache_json_bytes: usize = 16 * 1024 * 1024;
const racy_clean_window_ns: i64 = 2 * std.time.ns_per_s;
const tar_block_size: usize = 512;
const stream_buf_bytes: usize = 64 * 1024;

/// Build output and dependency folder/file names skipped in plain-folder copies.
pub const plain_skip_names = [_][]const u8{
    ".git",
    "node_modules",
    ".zig-cache",
    "zig-out",
    "__pycache__",
    ".venv",
    "venv",
    ".next",
    ".turbo",
    ".gradle",
    "target",
    ".DS_Store",
};

const refused_exact_roots = [_][]const u8{
    "/",
    "/Users",
    "/home",
    "/tmp",
    "/private",
    "/private/tmp",
    "/var",
    "/private/var",
    "/var/tmp",
    "/private/var/tmp",
    "/etc",
    "/private/etc",
    "/usr",
    "/bin",
    "/sbin",
    "/lib",
    "/lib64",
    "/opt",
    "/System",
    "/Library",
    "/Applications",
    "/Volumes",
    "/dev",
    "/proc",
    "/sys",
    "/boot",
    "/root",
    "/run",
    "/srv",
};

const refused_system_prefixes = [_][]const u8{
    "/etc",
    "/private/etc",
    "/System",
    "/dev",
    "/proc",
    "/sys",
    "/bin",
    "/sbin",
    "/boot",
    "/lib",
    "/lib64",
    "/usr",
};

pub const FileEntry = struct {
    path: []const u8,
    sha256: [64]u8,
    executable: bool,
    size: u64 = 0,
    mtime_ns: i64 = 0,
    inode: u64 = 0,
};

pub const PlainSnapshot = struct {
    root: []const u8,
    files: []const FileEntry,
    dirs: []const []const u8,
    digest: [64]u8,
    total_bytes: u64,
};

pub const InspectPlainResult = union(enum) {
    ok: PlainSnapshot,
    refused_root,
    too_large,
    too_many_files,
    scan_failed: []const u8,
};

pub const SentFile = struct {
    path: []const u8,
    sha256: [64]u8,
    executable: bool,
};

pub const SentRecord = struct {
    version: u32 = 1,
    generation: u64 = 0,
    digest: [64]u8,
    files: []const SentFile,
    dirs: []const []const u8 = &.{},
};

pub const HashCacheEntry = struct {
    path: []const u8,
    size: u64,
    mtime_ns: i64,
    inode: u64,
    sha256: [64]u8,
};

pub const HashCache = struct {
    saved_ns: i64 = 0,
    entries: []const HashCacheEntry = &.{},
};

pub const CopyPlan = struct {
    changed: []const FileEntry,
    deleted: []const []const u8,
    dirs: []const []const u8,
    full: bool,
    base_digest: []const u8,
};

fn trimRootPath(path: []const u8) []const u8 {
    if (path.len <= 1) return path;
    const trimmed = std.mem.trimEnd(u8, path, "/");
    return if (trimmed.len == 0) "/" else trimmed;
}

fn pathHasPrefix(path: []const u8, prefix: []const u8) bool {
    if (!std.mem.startsWith(u8, path, prefix)) return false;
    if (path.len == prefix.len) return true;
    return path[prefix.len] == '/';
}

/// Pure check for roots that `fx sandbox` refuses to copy outside git (M12).
/// Expects canonical absolute paths for `real_root`, `home`, and `tmpdir_opt`.
pub fn isRefusedRoot(real_root: []const u8, home: []const u8, tmpdir_opt: ?[]const u8) bool {
    const root = trimRootPath(real_root);
    if (root.len == 0) return true;

    for (refused_exact_roots) |bad| {
        if (std.mem.eql(u8, root, bad)) return true;
    }
    for (refused_system_prefixes) |prefix| {
        if (pathHasPrefix(root, prefix)) return true;
    }

    if (home.len > 0) {
        const clean_home = trimRootPath(home);
        if (std.mem.eql(u8, root, clean_home)) return true;
        if (std.Io.Dir.path.dirname(clean_home)) |home_parent| {
            if (home_parent.len > 0 and std.mem.eql(u8, root, trimRootPath(home_parent))) {
                return true;
            }
        }
    }

    if (tmpdir_opt) |tmp| {
        if (tmp.len > 0 and std.mem.eql(u8, root, trimRootPath(tmp))) return true;
    }
    return false;
}

/// Resolves `home` and `tmpdir_opt` symlinks (e.g. `/var` -> `/private/var` on macOS)
/// before running `isRefusedRoot`.
pub fn isRefusedRootResolved(
    arena: Allocator,
    real_root: []const u8,
    home: []const u8,
    tmpdir_opt: ?[]const u8,
) bool {
    if (isRefusedRoot(real_root, home, tmpdir_opt)) return true;
    const real_home = if (home.len > 0)
        (io_mod.realpathAlloc(arena, home) catch home)
    else
        home;
    const real_tmp: ?[]const u8 = if (tmpdir_opt) |t|
        (if (t.len > 0) (io_mod.realpathAlloc(arena, t) catch t) else null)
    else
        null;
    return isRefusedRoot(real_root, real_home, real_tmp);
}

/// Pure skip predicate for plain-folder scans (`PLAIN_SKIP` + TLC state folders).
pub fn shouldSkipEntry(parent_basename: []const u8, name: []const u8, is_dir: bool) bool {
    for (plain_skip_names) |skip| {
        if (std.mem.eql(u8, name, skip)) return true;
    }
    if (is_dir and std.mem.eql(u8, parent_basename, "states") and isTlcStateDirName(name)) {
        return true;
    }
    return false;
}

fn isTlcStateDirName(name: []const u8) bool {
    if (name.len < 9) return false;
    return std.ascii.isDigit(name[0]) and
        std.ascii.isDigit(name[1]) and
        name[2] == '-' and
        std.ascii.isDigit(name[3]) and
        std.ascii.isDigit(name[4]) and
        name[5] == '-' and
        std.ascii.isDigit(name[6]) and
        std.ascii.isDigit(name[7]) and
        name[8] == '-';
}

/// Encodes a relative path with POSIX `printf '%b'` octal escapes (`\0NNN`) for
/// whitespace, control chars, non-ASCII bytes, `\`, and `%`. Output contains
/// only printable non-whitespace ASCII bytes so space-delimited shell metadata
/// lines handle arbitrary filenames (spaces, tabs, quotes, newlines) losslessly.
pub fn encodeHelperPath(arena: Allocator, path: []const u8) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    for (path) |b| {
        if (b <= 0x20 or b >= 0x7f or b == '\\' or b == '%') {
            const esc = [5]u8{
                '\\',
                '0',
                '0' + ((b >> 6) & 7),
                '0' + ((b >> 3) & 7),
                '0' + (b & 7),
            };
            w.writeAll(&esc) catch return error.OutOfMemory;
        } else {
            w.writeByte(b) catch return error.OutOfMemory;
        }
    }
    return out.toOwnedSlice();
}

/// Inverse of `encodeHelperPath`. Returns `null` on malformed escapes or NUL bytes.
pub fn decodeHelperPath(arena: Allocator, encoded: []const u8) Allocator.Error!?[]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    var i: usize = 0;
    while (i < encoded.len) {
        const b = encoded[i];
        if (b == 0 or b == '\n' or b == '\r') return null;
        if (b == '\\') {
            if (i + 4 >= encoded.len or encoded[i + 1] != '0') return null;
            const d0 = encoded[i + 2];
            const d1 = encoded[i + 3];
            const d2 = encoded[i + 4];
            if (d0 < '0' or d0 > '3' or d1 < '0' or d1 > '7' or d2 < '0' or d2 > '7') return null;
            const val: u8 = (@as(u8, d0 - '0') << 6) | (@as(u8, d1 - '0') << 3) | @as(u8, d2 - '0');
            if (val == 0) return null;
            w.writeByte(val) catch return error.OutOfMemory;
            i += 5;
        } else {
            w.writeByte(b) catch return error.OutOfMemory;
            i += 1;
        }
    }
    return try out.toOwnedSlice();
}

fn isValidRelPath(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/') return false;
    if (std.mem.findScalar(u8, path, 0) != null) return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return false;
        if (std.mem.eql(u8, seg, ".git")) return false;
    }
    return true;
}

fn isHex64(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |c| {
        switch (c) {
            '0'...'9', 'a'...'f' => {},
            else => return false,
        }
    }
    return true;
}

fn hexLower32(bytes: *const [32]u8) [64]u8 {
    const alphabet = "0123456789abcdef";
    var out: [64]u8 = undefined;
    for (bytes.*, 0..) |b, i| {
        out[i * 2] = alphabet[b >> 4];
        out[i * 2 + 1] = alphabet[b & 0x0f];
    }
    return out;
}

/// Computes the canonical SHA-256 digest of a sorted plain-folder snapshot.
pub fn computeDigest(files: []const FileEntry, dirs: []const []const u8) [64]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("fx-plain-v1\x00");
    for (files) |f| {
        hasher.update("F\x00");
        hasher.update(f.path);
        hasher.update("\x00");
        hasher.update(&f.sha256);
        hasher.update(if (f.executable) "1\x00" else "0\x00");
    }
    for (dirs) |d| {
        hasher.update("D\x00");
        hasher.update(d);
        hasher.update("\x00");
    }
    var raw: [32]u8 = undefined;
    hasher.final(&raw);
    return hexLower32(&raw);
}

fn fileEntryLessThan(_: void, a: FileEntry, b: FileEntry) bool {
    return std.mem.order(u8, a.path, b.path) == .lt;
}

fn strLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// Pure delta/full copy planner. Allocates slices in `arena`.
pub fn planCopy(
    arena: Allocator,
    snapshot: PlainSnapshot,
    prev_sent: ?SentRecord,
    force: bool,
) Allocator.Error!CopyPlan {
    const full = force or prev_sent == null;

    var prev_files = collections.StringArrayMap(SentFile).empty;
    var prev_dirs = collections.StringArrayMap(void).empty;
    if (prev_sent) |sent| {
        for (sent.files) |sf| {
            try prev_files.put(arena, sf.path, sf);
        }
        for (sent.dirs) |sd| {
            try prev_dirs.put(arena, sd, {});
        }
    }

    var local_files = collections.StringArrayMap(void).empty;
    var changed: std.ArrayList(FileEntry) = .empty;
    for (snapshot.files) |f| {
        try local_files.put(arena, f.path, {});
        if (full) {
            try changed.append(arena, f);
        } else if (prev_files.get(f.path)) |old| {
            if (!std.mem.eql(u8, &old.sha256, &f.sha256) or old.executable != f.executable) {
                try changed.append(arena, f);
            }
        } else {
            try changed.append(arena, f);
        }
    }

    var deleted: std.ArrayList([]const u8) = .empty;
    if (prev_sent) |sent| {
        for (sent.files) |sf| {
            if (!local_files.contains(sf.path)) {
                try deleted.append(arena, sf.path);
            }
        }
    }
    sort_utils.sort([]const u8, deleted.items, {}, strLessThan);

    var dirs: std.ArrayList([]const u8) = .empty;
    for (snapshot.dirs) |d| {
        if (full or !prev_dirs.contains(d)) {
            try dirs.append(arena, d);
        }
    }

    const base_digest: []const u8 = if (full)
        "-"
    else
        try arena.dupe(u8, &prev_sent.?.digest);

    return .{
        .changed = try changed.toOwnedSlice(arena),
        .deleted = try deleted.toOwnedSlice(arena),
        .dirs = try dirs.toOwnedSlice(arena),
        .full = full,
        .base_digest = base_digest,
    };
}

/// Pure parser for `state/<key>/sent.json`. Returned slices live in `arena`.
/// Covered by fuzz target `sandbox_plain_manifest` (R3.2).
pub fn parseSentJson(arena: Allocator, text: []const u8) Allocator.Error!?SentRecord {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const obj = switch (root) {
        .object => |m| m,
        else => return null,
    };
    const gen_raw = switch (obj.get("generation") orelse return null) {
        .integer => |n| if (n >= 0) n else return null,
        else => return null,
    };
    const digest_s = switch (obj.get("digest") orelse return null) {
        .string => |s| if (isHex64(s)) s else return null,
        else => return null,
    };
    const files_obj = switch (obj.get("files") orelse return null) {
        .object => |m| m,
        else => return null,
    };

    var files: std.ArrayList(SentFile) = .empty;
    var it = files_obj.iterator();
    while (it.next()) |kv| {
        if (files.items.len >= max_plain_files) return null;
        const path = kv.key_ptr.*;
        if (!isValidRelPath(path)) return null;
        const arr = switch (kv.value_ptr.*) {
            .array => |a| a.items,
            else => return null,
        };
        if (arr.len != 2) return null;
        const hash_s = switch (arr[0]) {
            .string => |s| if (isHex64(s)) s else return null,
            else => return null,
        };
        const exec_int = switch (arr[1]) {
            .integer => |n| if (n == 0 or n == 1) n else return null,
            else => return null,
        };
        var sha_buf: [64]u8 = undefined;
        @memcpy(&sha_buf, hash_s);
        try files.append(arena, .{
            .path = try arena.dupe(u8, path),
            .sha256 = sha_buf,
            .executable = exec_int == 1,
        });
    }

    var dirs: std.ArrayList([]const u8) = .empty;
    if (obj.get("dirs")) |dirs_val| {
        const arr = switch (dirs_val) {
            .array => |a| a.items,
            else => return null,
        };
        for (arr) |item| {
            if (dirs.items.len >= max_plain_dirs) return null;
            const d = switch (item) {
                .string => |s| s,
                else => return null,
            };
            if (!isValidRelPath(d)) return null;
            try dirs.append(arena, try arena.dupe(u8, d));
        }
    }

    var digest_buf: [64]u8 = undefined;
    @memcpy(&digest_buf, digest_s);
    return .{
        .version = 1,
        .generation = @intCast(gen_raw),
        .digest = digest_buf,
        .files = try files.toOwnedSlice(arena),
        .dirs = try dirs.toOwnedSlice(arena),
    };
}

/// Pure parser for `state/<key>/plain-cache.json`. Returned slices live in `arena`.
/// Covered by fuzz target `sandbox_plain_manifest` (R3.2).
pub fn parseHashCacheJson(arena: Allocator, text: []const u8) Allocator.Error!?HashCache {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const obj = switch (root) {
        .object => |m| m,
        else => return null,
    };
    const saved_ns = switch (obj.get("saved_ns") orelse return null) {
        .integer => |n| n,
        else => return null,
    };
    const entries_obj = switch (obj.get("entries") orelse return null) {
        .object => |m| m,
        else => return null,
    };

    var entries: std.ArrayList(HashCacheEntry) = .empty;
    var it = entries_obj.iterator();
    while (it.next()) |kv| {
        if (entries.items.len >= max_plain_files) return null;
        const path = kv.key_ptr.*;
        if (!isValidRelPath(path)) return null;
        const arr = switch (kv.value_ptr.*) {
            .array => |a| a.items,
            else => return null,
        };
        if (arr.len != 4) return null;
        const size_i = switch (arr[0]) {
            .integer => |n| if (n >= 0) n else return null,
            else => return null,
        };
        const mtime_ns = switch (arr[1]) {
            .integer => |n| n,
            else => return null,
        };
        const inode_i = switch (arr[2]) {
            .integer => |n| if (n >= 0) n else return null,
            else => return null,
        };
        const hash_s = switch (arr[3]) {
            .string => |s| if (isHex64(s)) s else return null,
            else => return null,
        };
        var sha_buf: [64]u8 = undefined;
        @memcpy(&sha_buf, hash_s);
        try entries.append(arena, .{
            .path = try arena.dupe(u8, path),
            .size = @intCast(size_i),
            .mtime_ns = mtime_ns,
            .inode = @intCast(inode_i),
            .sha256 = sha_buf,
        });
    }

    return .{
        .saved_ns = saved_ns,
        .entries = try entries.toOwnedSlice(arena),
    };
}

pub fn readSentRecord(arena: Allocator, state_dir: *io_mod.VerifiedDir) Allocator.Error!?SentRecord {
    const zio = io_mod.getIo();
    var file = io_mod.openExistingReadOnlyRegularFile(state_dir.dir, "sent.json", .no_follow) catch return null;
    defer file.close(zio);
    const text = io_mod.readFileToEnd(arena, &file, max_sent_json_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return parseSentJson(arena, text);
}

pub fn writeSentRecord(alloc: Allocator, state_dir: *io_mod.VerifiedDir, snapshot: PlainSnapshot, generation: u64) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const w = &out.writer;
    try w.print("{{\"version\":1,\"generation\":{d},\"digest\":", .{generation});
    try text_utils.writeJsonCompact(&snapshot.digest, w);
    try w.writeAll(",\"files\":{");
    for (snapshot.files, 0..) |f, i| {
        if (i > 0) try w.writeByte(',');
        try text_utils.writeJsonCompact(f.path, w);
        try w.writeAll(":[");
        try text_utils.writeJsonCompact(&f.sha256, w);
        try w.print(",{d}]", .{@as(u8, if (f.executable) 1 else 0)});
    }
    try w.writeAll("},\"dirs\":[");
    for (snapshot.dirs, 0..) |d, i| {
        if (i > 0) try w.writeByte(',');
        try text_utils.writeJsonCompact(d, w);
    }
    try w.writeAll("]}\n");
    try io_mod.durableReplaceVerified(alloc, state_dir, "sent.json", out.written());
}

pub fn forgetSentRecord(state_dir: *io_mod.VerifiedDir) void {
    // Missing sent.json is already forgotten; other errors only force a full copy on next run.
    state_dir.dir.deleteFile(io_mod.getIo(), "sent.json") catch {};
}

fn readHashCache(arena: Allocator, state_dir: *io_mod.VerifiedDir) Allocator.Error!?HashCache {
    const zio = io_mod.getIo();
    var file = io_mod.openExistingReadOnlyRegularFile(state_dir.dir, "plain-cache.json", .no_follow) catch return null;
    defer file.close(zio);
    const text = io_mod.readFileToEnd(arena, &file, max_cache_json_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return parseHashCacheJson(arena, text);
}

fn writeHashCache(alloc: Allocator, state_dir: *io_mod.VerifiedDir, saved_ns: i64, files: []const FileEntry) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const w = &out.writer;
    try w.print("{{\"version\":1,\"saved_ns\":{d},\"entries\":{{", .{saved_ns});
    for (files, 0..) |f, i| {
        if (i > 0) try w.writeByte(',');
        try text_utils.writeJsonCompact(f.path, w);
        try w.print(":[{d},{d},{d},", .{ f.size, f.mtime_ns, f.inode });
        try text_utils.writeJsonCompact(&f.sha256, w);
        try w.writeByte(']');
    }
    try w.writeAll("}}\n");
    try io_mod.durableReplaceVerified(alloc, state_dir, "plain-cache.json", out.written());
}

fn clampNs(ns: i128) i64 {
    return std.math.cast(i64, ns) orelse if (ns < 0) std.math.minInt(i64) else std.math.maxInt(i64);
}

fn nowWallNs() i64 {
    return clampNs(std.Io.Timestamp.now(io_mod.getIo(), .real).nanoseconds);
}

fn trimIncludeSpec(raw: []const u8) []const u8 {
    return std.mem.trimEnd(u8, raw, "/");
}

/// Reports whether `rel` is explicitly granted by the user's trusted profile
/// `include` list (exact file/dir match or inside an explicitly included dir).
pub fn isExplicitlyIncluded(include_specs: []const []const u8, rel: []const u8) bool {
    for (include_specs) |raw_spec| {
        const spec = trimIncludeSpec(raw_spec);
        if (spec.len == 0) continue;
        if (std.mem.eql(u8, rel, spec)) return true;
        if (rel.len > spec.len and std.mem.startsWith(u8, rel, spec) and rel[spec.len] == '/') {
            return true;
        }
    }
    return false;
}

/// Reports whether a skipped or `.gitignore`-excluded directory `dir_rel` must
/// still be descended (in excluded mode) to reach an explicitly trusted `include`
/// entry inside it.
fn hasExplicitIncludeUnder(include_specs: []const []const u8, dir_rel: []const u8) bool {
    for (include_specs) |raw_spec| {
        const spec = trimIncludeSpec(raw_spec);
        if (spec.len == 0) continue;
        if (std.mem.eql(u8, spec, dir_rel)) return true;
        if (spec.len > dir_rel.len and std.mem.startsWith(u8, spec, dir_rel) and spec[dir_rel.len] == '/') {
            return true;
        }
        if (dir_rel.len > spec.len and std.mem.startsWith(u8, dir_rel, spec) and dir_rel[spec.len] == '/') {
            return true;
        }
    }
    return false;
}

const ScanState = struct {
    gpa: Allocator,
    arena: Allocator,
    zio: std.Io,
    include_specs: []const []const u8 = &.{},
    ignore_budget: IgnoreBudget = .{},
    ignore_files_seen: usize = 0,
    ignore_bytes_seen: u64 = 0,
    ignore_patterns_seen: usize = 0,
    files: std.ArrayList(FileEntry) = .empty,
    dirs: std.ArrayList([]const u8) = .empty,
    total_bytes: u64 = 0,
    cache_saved_ns: i64 = 0,
    cache_map: collections.StringArrayMap(HashCacheEntry) = .empty,
    scan_error: []const u8 = "ScanFailed",
    read_buf: [stream_buf_bytes]u8 = undefined,

    const WalkOutcome = enum { ok, too_large, too_many_files };

    fn walkDir(
        self: *ScanState,
        dir: std.Io.Dir,
        rel_prefix: []const u8,
        dir_basename: []const u8,
        parent_lists: []const *const indexer.IgnorePatternList,
        parent_excluded: bool,
    ) !WalkOutcome {
        // Apply the shared indexer's `.gitignore` semantics (bounded, no-follow,
        // root + nested rules). Parse each directory's rules into a directory-local
        // arena so sibling directories' rule storage is freed on return, and enforce
        // cumulative byte/file/pattern caps even when `.gitignore` is excluded from
        // copying (`vercel-labs/fx/186`, `vercel-labs/fx/221`).
        var dir_ignore_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer dir_ignore_arena.deinit();
        const dir_alloc = dir_ignore_arena.allocator();

        var lists = parent_lists;
        if (!parent_excluded) {
            const has_gitignore = blk: {
                const st = dir.statFile(self.zio, ".gitignore", .{ .follow_symlinks = false }) catch |err| switch (err) {
                    error.FileNotFound => break :blk false,
                    else => {
                        self.scan_error = try self.arena.print("cannot read .gitignore ({s})", .{@errorName(err)});
                        return error.ScanFailed;
                    },
                };
                if (st.kind != .file) {
                    self.scan_error = "cannot read .gitignore (not a regular file)";
                    return error.ScanFailed;
                }
                if (self.ignore_files_seen >= self.ignore_budget.max_files) {
                    self.scan_error = try self.arena.print(
                        ".gitignore file count exceeds plain-folder limit ({d})",
                        .{self.ignore_budget.max_files},
                    );
                    return error.ScanFailed;
                }
                if (st.size > self.ignore_budget.max_bytes or
                    self.ignore_bytes_seen > self.ignore_budget.max_bytes - st.size)
                {
                    self.scan_error = try self.arena.print(
                        ".gitignore metadata exceeds plain-folder byte limit ({d} bytes)",
                        .{self.ignore_budget.max_bytes},
                    );
                    return error.ScanFailed;
                }
                self.ignore_files_seen += 1;
                self.ignore_bytes_seen += st.size;
                break :blk true;
            };
            if (has_gitignore) {
                switch (try indexer.loadDirectoryIgnore(dir_alloc, dir, rel_prefix)) {
                    .list => |list| {
                        if (list.patterns.len > self.ignore_budget.max_patterns or
                            self.ignore_patterns_seen > self.ignore_budget.max_patterns - list.patterns.len)
                        {
                            self.scan_error = try self.arena.print(
                                ".gitignore rules exceed plain-folder pattern limit ({d})",
                                .{self.ignore_budget.max_patterns},
                            );
                            return error.ScanFailed;
                        }
                        self.ignore_patterns_seen += list.patterns.len;
                        const extended = try dir_alloc.alloc(*const indexer.IgnorePatternList, lists.len + 1);
                        @memcpy(extended[0..lists.len], lists);
                        extended[lists.len] = list;
                        lists = extended;
                    },
                    .absent => {},
                    .unavailable => |reason| {
                        self.scan_error = try self.arena.print("cannot read .gitignore ({s})", .{reason});
                        return error.ScanFailed;
                    },
                }
            }
        }

        var it = dir.iterate();
        while (it.next(self.zio) catch return error.ScanFailed) |entry| {
            const name = entry.name;
            if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            if (std.mem.findScalar(u8, name, 0) != null) continue;

            // Fast-path skip symlinks and special files without opening them.
            var kind = entry.kind;
            if (kind == .sym_link or kind == .named_pipe or kind == .unix_domain_socket or
                kind == .block_device or kind == .character_device)
            {
                continue;
            }
            if (kind == .unknown) {
                const st = dir.statFile(self.zio, name, .{ .follow_symlinks = false }) catch continue;
                kind = st.kind;
            }

            if (kind == .directory) {
                if (std.mem.eql(u8, name, ".git")) continue;
                const rel = if (rel_prefix.len == 0)
                    try self.arena.dupe(u8, name)
                else
                    try self.arena.print("{s}/{s}", .{ rel_prefix, name });

                const skip_dir = shouldSkipEntry(dir_basename, name, true);
                const ignored_dir = parent_excluded or indexer.decideIgnore(lists, rel, true, false) == .excluded;
                const child_excluded = skip_dir or ignored_dir;
                if (child_excluded and !hasExplicitIncludeUnder(self.include_specs, rel)) continue;

                var sub = dir.openDir(self.zio, name, .{
                    .iterate = true,
                    .follow_symlinks = false,
                }) catch continue;
                defer sub.close(self.zio);

                if (!child_excluded or isExplicitlyIncluded(self.include_specs, rel)) {
                    if (self.dirs.items.len >= max_plain_dirs) return .too_many_files;
                    try self.dirs.append(self.arena, rel);
                }
                const sub_res = try self.walkDir(sub, rel, name, lists, child_excluded);
                if (sub_res != .ok) return sub_res;
                continue;
            }

            if (kind != .file) continue;
            if (std.mem.eql(u8, name, ".git")) continue;
            const rel = if (rel_prefix.len == 0)
                try self.arena.dupe(u8, name)
            else
                try self.arena.print("{s}/{s}", .{ rel_prefix, name });

            const skip_file = shouldSkipEntry(dir_basename, name, false);
            const ignored_file = parent_excluded or indexer.decideIgnore(lists, rel, false, false) == .excluded;
            if ((skip_file or ignored_file) and !isExplicitlyIncluded(self.include_specs, rel)) continue;

            if (self.files.items.len >= max_plain_files) return .too_many_files;

            const st = dir.statFile(self.zio, name, .{ .follow_symlinks = false }) catch continue;
            if (st.kind != .file) continue;

            const file_size: u64 = st.size;
            if (file_size > plain_limit_bytes or self.total_bytes > plain_limit_bytes - file_size) {
                return .too_large;
            }

            const mtime_ns = clampNs(st.mtime.nanoseconds);
            const inode: u64 = @intCast(st.inode);
            const executable = (st.permissions.toMode() & 0o111) != 0;

            var sha256: [64]u8 = undefined;
            var actual_size: u64 = file_size;
            var cache_hit = false;

            if (self.cache_map.get(rel)) |cached| {
                // Trust cached hash only when (size, mtime_ns, inode) match AND the file's
                // mtime is strictly older than the cache save window (racy-clean protection).
                if (cached.size == file_size and
                    cached.mtime_ns == mtime_ns and
                    cached.inode == inode and
                    self.cache_saved_ns > racy_clean_window_ns and
                    mtime_ns < self.cache_saved_ns - racy_clean_window_ns)
                {
                    sha256 = cached.sha256;
                    cache_hit = true;
                }
            }

            if (!cache_hit) {
                var file = io_mod.openExistingReadOnlyRegularFile(dir, name, .no_follow) catch continue;
                defer file.close(self.zio);
                const opened_st = file.stat(self.zio) catch continue;
                if (opened_st.kind != .file) continue;

                var hasher = std.crypto.hash.sha2.Sha256.init(.{});
                var read_total: u64 = 0;
                var reader = file.reader(self.zio, &self.read_buf);
                while (true) {
                    const chunk = reader.interface.peekGreedy(1) catch |err| switch (err) {
                        error.EndOfStream => break,
                        else => return error.ScanFailed,
                    };
                    if (chunk.len == 0) break;
                    if (chunk.len > plain_limit_bytes or
                        self.total_bytes + read_total > plain_limit_bytes - chunk.len)
                    {
                        return .too_large;
                    }
                    hasher.update(chunk);
                    read_total += chunk.len;
                    reader.interface.toss(chunk.len);
                }
                var digest: [32]u8 = undefined;
                hasher.final(&digest);
                sha256 = hexLower32(&digest);
                actual_size = read_total;
            }

            self.total_bytes += actual_size;
            try self.files.append(self.arena, .{
                .path = rel,
                .sha256 = sha256,
                .executable = executable,
                .size = actual_size,
                .mtime_ns = mtime_ns,
                .inode = inode,
            });
        }
        return .ok;
    }
};

/// Scans a plain (non-git) folder safely without following symlinks, enforcing
/// the refused-root policy (M12), root and nested `.gitignore` rules (overridden
/// only by trusted profile `include_specs`), build-directory skips, and the
/// exact 200 MiB size limit (M11). Returned snapshot slices live in `arena`.
pub fn inspectPlainDir(
    alloc: Allocator,
    arena: Allocator,
    real_root: []const u8,
    home: []const u8,
    include_specs: []const []const u8,
    state_dir_opt: ?*io_mod.VerifiedDir,
) Allocator.Error!InspectPlainResult {
    return inspectPlainDirWithBudget(alloc, arena, real_root, home, include_specs, state_dir_opt, .{});
}

fn inspectPlainDirWithBudget(
    alloc: Allocator,
    arena: Allocator,
    real_root: []const u8,
    home: []const u8,
    include_specs: []const []const u8,
    state_dir_opt: ?*io_mod.VerifiedDir,
    ignore_budget: IgnoreBudget,
) Allocator.Error!InspectPlainResult {
    if (isRefusedRootResolved(arena, real_root, home, io_mod.getenv("TMPDIR"))) {
        return .refused_root;
    }

    const zio = io_mod.getIo();
    var root_dir = io_mod.openDirAbsoluteNoFollow(real_root, .{ .iterate = true }) catch |err| {
        return .{ .scan_failed = @errorName(err) };
    };
    defer root_dir.close(zio);

    var scan = ScanState{
        .gpa = alloc,
        .arena = arena,
        .zio = zio,
        .include_specs = include_specs,
        .ignore_budget = ignore_budget,
    };

    if (state_dir_opt) |sdir| {
        if (try readHashCache(arena, sdir)) |cache| {
            scan.cache_saved_ns = cache.saved_ns;
            for (cache.entries) |e| {
                try scan.cache_map.put(arena, e.path, e);
            }
        }
    }

    const root_base = std.Io.Dir.path.basename(real_root);
    const outcome = scan.walkDir(root_dir, "", root_base, &.{}, false) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .scan_failed = scan.scan_error },
    };
    switch (outcome) {
        .ok => {},
        .too_large => return .too_large,
        .too_many_files => return .too_many_files,
    }

    sort_utils.sort(FileEntry, scan.files.items, {}, fileEntryLessThan);
    sort_utils.sort([]const u8, scan.dirs.items, {}, strLessThan);

    const files = try scan.files.toOwnedSlice(arena);
    const dirs = try scan.dirs.toOwnedSlice(arena);
    const digest = computeDigest(files, dirs);

    if (state_dir_opt) |sdir| {
        // Best-effort stat-cache update; failure only causes re-hashing on the next run.
        writeHashCache(alloc, sdir, nowWallNs(), files) catch {};
    }

    return .{ .ok = .{
        .root = try arena.dupe(u8, real_root),
        .files = files,
        .dirs = dirs,
        .digest = digest,
        .total_bytes = scan.total_bytes,
    } };
}

fn writeOctal(dst: []u8, value: u64) void {
    if (dst.len == 0) return;
    dst[dst.len - 1] = 0;
    var v = value;
    var i: usize = dst.len - 1;
    while (i > 0) {
        i -= 1;
        dst[i] = @as(u8, @intCast('0' + (v & 7)));
        v >>= 3;
    }
}

fn writeTarHeader(out_file: *std.Io.File, zio: std.Io, name: []const u8, mode: u64, size: u64) !void {
    if (name.len == 0 or name.len > 100) return error.InvalidArgument;
    var header: [tar_block_size]u8 = @splat(0);
    @memcpy(header[0..name.len], name);
    writeOctal(header[100..108], mode);
    writeOctal(header[108..116], 0);
    writeOctal(header[116..124], 0);
    writeOctal(header[124..136], size);
    writeOctal(header[136..148], 0);
    @memset(header[148..156], ' ');
    header[156] = '0';
    @memcpy(header[257..263], "ustar\x00");
    @memcpy(header[263..265], "00");

    var checksum: u64 = 0;
    for (header) |b| checksum += b;
    writeOctal(header[148..155], checksum);
    header[155] = ' ';

    try out_file.writeStreamingAll(zio, &header);
}

fn writeTarPadding(out_file: *std.Io.File, zio: std.Io, data_len: u64) !void {
    const rem: usize = @intCast(data_len % tar_block_size);
    if (rem != 0) {
        const pad: [tar_block_size]u8 = @splat(0);
        try out_file.writeStreamingAll(zio, pad[0 .. tar_block_size - rem]);
    }
}

fn writeTarBytesEntry(out_file: *std.Io.File, zio: std.Io, name: []const u8, mode: u64, data: []const u8) !void {
    try writeTarHeader(out_file, zio, name, mode, data.len);
    if (data.len > 0) try out_file.writeStreamingAll(zio, data);
    try writeTarPadding(out_file, zio, data.len);
}

fn openRelativeRegularFileNoFollow(zio: std.Io, root_dir: std.Io.Dir, rel_path: []const u8) !std.Io.File {
    var parent_dir = root_dir;
    var owned_parent = false;
    defer if (owned_parent) parent_dir.close(zio);

    const base_name = if (std.Io.Dir.path.dirname(rel_path)) |parent_rel| blk: {
        var it = std.mem.splitScalar(u8, parent_rel, '/');
        while (it.next()) |seg| {
            if (seg.len == 0) continue;
            const next_dir = try parent_dir.openDir(zio, seg, .{ .follow_symlinks = false });
            if (owned_parent) parent_dir.close(zio);
            parent_dir = next_dir;
            owned_parent = true;
        }
        break :blk std.Io.Dir.path.basename(rel_path);
    } else rel_path;

    return io_mod.openExistingReadOnlyRegularFile(parent_dir, base_name, .no_follow);
}

/// Streams the plain-folder upload payload tar (`meta/{changed,deleted,dirs}.txt`
/// plus `files/<idx>`) directly to `dest_tar_path` (mode 0600) with bounded RAM.
pub fn writePlainPayloadTar(
    arena: Allocator,
    local_root: []const u8,
    plan: CopyPlan,
    dest_tar_path: []const u8,
) !void {
    const zio = io_mod.getIo();

    var changed_meta: std.Io.Writer.Allocating = .init(arena);
    for (plan.changed, 0..) |f, idx| {
        const enc = try encodeHelperPath(arena, f.path);
        changed_meta.writer.print("{d} {s} {d} {s}\n", .{
            idx,
            &f.sha256,
            @as(u8, if (f.executable) 1 else 0),
            enc,
        }) catch return error.OutOfMemory;
    }

    var deleted_meta: std.Io.Writer.Allocating = .init(arena);
    for (plan.deleted) |rel| {
        const enc = try encodeHelperPath(arena, rel);
        deleted_meta.writer.print("{s}\n", .{enc}) catch return error.OutOfMemory;
    }

    var dirs_meta: std.Io.Writer.Allocating = .init(arena);
    for (plan.dirs) |rel| {
        const enc = try encodeHelperPath(arena, rel);
        dirs_meta.writer.print("{s}\n", .{enc}) catch return error.OutOfMemory;
    }

    var root_dir = try io_mod.openDirAbsoluteNoFollow(local_root, .{ .iterate = false });
    defer root_dir.close(zio);

    var out_file = try std.Io.Dir.createFileAbsolute(zio, dest_tar_path, .{
        .truncate = true,
        .permissions = .fromMode(0o600),
    });
    defer out_file.close(zio);

    try writeTarBytesEntry(&out_file, zio, "meta/changed.txt", 0o600, changed_meta.written());
    try writeTarBytesEntry(&out_file, zio, "meta/deleted.txt", 0o600, deleted_meta.written());
    try writeTarBytesEntry(&out_file, zio, "meta/dirs.txt", 0o600, dirs_meta.written());

    var read_buf: [stream_buf_bytes]u8 = undefined;
    var name_buf: [32]u8 = undefined;
    for (plan.changed, 0..) |f, idx| {
        var src = try openRelativeRegularFileNoFollow(zio, root_dir, f.path);
        defer src.close(zio);
        const st = try src.stat(zio);
        if (st.kind != .file) return error.NotRegularFile;
        const size: u64 = st.size;
        if (size != f.size) return error.FileChangedDuringCopy;

        const entry_name = std.mem.print(&name_buf, "files/{d}", .{idx}) catch return error.InvalidArgument;
        const mode: u64 = if (f.executable) 0o755 else 0o644;
        try writeTarHeader(&out_file, zio, entry_name, mode, size);

        var copied: u64 = 0;
        var reader = src.reader(zio, &read_buf);
        while (copied < size) {
            const chunk = reader.interface.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => return error.FileChangedDuringCopy,
                else => return err,
            };
            if (chunk.len == 0) return error.FileChangedDuringCopy;
            const take: usize = @intCast(@min(@as(u64, chunk.len), size - copied));
            try out_file.writeStreamingAll(zio, chunk[0..take]);
            copied += take;
            reader.interface.toss(take);
        }
        try writeTarPadding(&out_file, zio, size);
    }

    const trailer: [tar_block_size * 2]u8 = @splat(0);
    try out_file.writeStreamingAll(zio, &trailer);
}

test "isRefusedRoot rejects system dirs, home, home parent, and tmp, and allows project folders" {
    const home = "/Users/example";
    const tmp = "/var/folders/xx/yy/T";
    try std.testing.expect(isRefusedRoot("/", home, tmp));
    try std.testing.expect(isRefusedRoot("/Users", home, tmp));
    try std.testing.expect(isRefusedRoot("/Users/example", home, tmp));
    try std.testing.expect(isRefusedRoot("/Users/example/", home, tmp));
    try std.testing.expect(isRefusedRoot("/home", home, tmp));
    try std.testing.expect(isRefusedRoot("/tmp", home, tmp));
    try std.testing.expect(isRefusedRoot("/private", home, tmp));
    try std.testing.expect(isRefusedRoot("/private/tmp", home, tmp));
    try std.testing.expect(isRefusedRoot("/var", home, tmp));
    try std.testing.expect(isRefusedRoot("/private/var", home, tmp));
    try std.testing.expect(isRefusedRoot("/etc", home, tmp));
    try std.testing.expect(isRefusedRoot("/etc/ssh", home, tmp));
    try std.testing.expect(isRefusedRoot("/System/Library", home, tmp));
    try std.testing.expect(isRefusedRoot("/usr/local", home, tmp));
    try std.testing.expect(isRefusedRoot(tmp, home, tmp));

    // Legitimate project folders (including under home or inside a temp subdir) are allowed.
    try std.testing.expect(!isRefusedRoot("/Users/example/project", home, tmp));
    try std.testing.expect(!isRefusedRoot("/tmp/my-project", home, tmp));
    try std.testing.expect(!isRefusedRoot("/private/tmp/fx-test-123/workspace", home, tmp));
    try std.testing.expect(!isRefusedRoot("/var/folders/xx/yy/T/fx-proj", home, tmp));
}

test "shouldSkipEntry skips build/dependency folders, .DS_Store, and TLC state dirs" {
    for (plain_skip_names) |name| {
        try std.testing.expect(shouldSkipEntry("root", name, true));
    }
    try std.testing.expect(shouldSkipEntry("root", ".DS_Store", false));
    try std.testing.expect(shouldSkipEntry("states", "26-12-10-12-34-56", true));
    try std.testing.expect(!shouldSkipEntry("states", "keep-dir", true));
    try std.testing.expect(!shouldSkipEntry("other", "26-12-10-12-34-56", true));
    try std.testing.expect(!shouldSkipEntry("states", "26-12-10-12-34-56", false));
    try std.testing.expect(!shouldSkipEntry("root", "src", true));
}

test "encodeHelperPath and decodeHelperPath round-trip spaces, quotes, backslashes, and newlines" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const samples = [_][]const u8{
        "simple.txt",
        "dir with spaces/my 'quoted' \"file\".txt",
        "multi\nline\n0\\end\n",
        "  leading and trailing\t%s  ",
        "utf8/caf\xc3\xa9.txt",
    };
    for (samples) |sample| {
        const enc = try encodeHelperPath(arena, sample);
        // Encoded string must contain no whitespace, control chars, or percent signs.
        for (enc) |c| {
            try std.testing.expect(c > 0x20 and c < 0x7f and c != '%');
        }
        const dec = (try decodeHelperPath(arena, enc)).?;
        try std.testing.expectEqualStrings(sample, dec);
    }

    try std.testing.expectEqual(@as(?[]u8, null), try decodeHelperPath(arena, "bad\\0000"));
    try std.testing.expectEqual(@as(?[]u8, null), try decodeHelperPath(arena, "bad\\09"));
}

test "planCopy computes incremental changed, exec-bit-changed, deleted, new dirs, and force plans" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const h1: [64]u8 = @splat('a');
    const h2: [64]u8 = @splat('b');
    const h3: [64]u8 = @splat('c');

    const prev_files = [_]SentFile{
        .{ .path = "keep.txt", .sha256 = h1, .executable = false },
        .{ .path = "mod.txt", .sha256 = h1, .executable = false },
        .{ .path = "chmod.sh", .sha256 = h2, .executable = false },
        .{ .path = "gone.txt", .sha256 = h2, .executable = false },
    };
    const prev_dirs = [_][]const u8{"d1"};
    const prev = SentRecord{
        .generation = 2,
        .digest = @splat('1'),
        .files = &prev_files,
        .dirs = &prev_dirs,
    };

    const cur_files = [_]FileEntry{
        .{ .path = "chmod.sh", .sha256 = h2, .executable = true },
        .{ .path = "keep.txt", .sha256 = h1, .executable = false },
        .{ .path = "mod.txt", .sha256 = h3, .executable = false },
        .{ .path = "new.txt", .sha256 = h3, .executable = false },
    };
    const cur_dirs = [_][]const u8{ "d1", "d2" };
    const snap = PlainSnapshot{
        .root = "/Users/example/proj",
        .files = &cur_files,
        .dirs = &cur_dirs,
        .digest = computeDigest(&cur_files, &cur_dirs),
        .total_bytes = 100,
    };

    const inc = try planCopy(arena, snap, prev, false);
    try std.testing.expect(!inc.full);
    try std.testing.expectEqualStrings(&prev.digest, inc.base_digest);
    try std.testing.expectEqual(@as(usize, 3), inc.changed.len);
    try std.testing.expectEqualStrings("chmod.sh", inc.changed[0].path);
    try std.testing.expectEqualStrings("mod.txt", inc.changed[1].path);
    try std.testing.expectEqualStrings("new.txt", inc.changed[2].path);
    try std.testing.expectEqual(@as(usize, 1), inc.deleted.len);
    try std.testing.expectEqualStrings("gone.txt", inc.deleted[0]);
    try std.testing.expectEqual(@as(usize, 1), inc.dirs.len);
    try std.testing.expectEqualStrings("d2", inc.dirs[0]);

    const forced = try planCopy(arena, snap, prev, true);
    try std.testing.expect(forced.full);
    try std.testing.expectEqualStrings("-", forced.base_digest);
    try std.testing.expectEqual(@as(usize, 4), forced.changed.len);
    try std.testing.expectEqual(@as(usize, 1), forced.deleted.len);
    try std.testing.expectEqual(@as(usize, 2), forced.dirs.len);
}

test "inspectPlainDir skips build dirs and symlinks, keeps empty dirs, and writes valid sent.json" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const zio = io_mod.getIo();

    try tmp.dir.createDirPath(zio, "proj/empty_sub");
    try tmp.dir.createDirPath(zio, "proj/node_modules");
    try tmp.dir.createDirPath(zio, "proj/states/26-12-10-01-02-03");
    try tmp.dir.createDirPath(zio, "proj/states/keep");
    try tmp.dir.writeFile(zio, .{ .sub_path = "proj/a.txt", .data = "hello\n" });
    try tmp.dir.writeFile(zio, .{ .sub_path = "proj/node_modules/x.js", .data = "skip" });
    try tmp.dir.writeFile(zio, .{ .sub_path = "proj/states/26-12-10-01-02-03/s.bin", .data = "skip" });
    try tmp.dir.writeFile(zio, .{ .sub_path = "proj/states/keep/k.txt", .data = "keep" });
    try tmp.dir.writeFile(zio, .{ .sub_path = "outside.txt", .data = "secret" });

    const root_real = try io_mod.dirRealpathAlloc(arena, tmp.dir, "proj");
    const outside_real = try io_mod.dirRealpathAlloc(arena, tmp.dir, "outside.txt");
    try tmp.dir.symLink(zio, outside_real, "proj/escape.link", .{});

    const tmp_real = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    var tmp_iter_dir = try io_mod.openDirAbsoluteNoFollow(tmp_real, .{ .iterate = true });
    defer tmp_iter_dir.close(zio);
    var state_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp_iter_dir, "state");
    defer state_dir.close();

    const res = try inspectPlainDir(std.testing.allocator, arena, root_real, "/Users/example", &.{}, &state_dir);
    const snap = switch (res) {
        .ok => |s| s,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 2), snap.files.len);
    try std.testing.expectEqualStrings("a.txt", snap.files[0].path);
    try std.testing.expectEqualStrings("states/keep/k.txt", snap.files[1].path);
    try std.testing.expectEqual(@as(u64, 10), snap.total_bytes);

    var saw_empty_sub = false;
    for (snap.dirs) |d| {
        if (std.mem.eql(u8, d, "empty_sub")) saw_empty_sub = true;
        try std.testing.expect(!std.mem.eql(u8, d, "node_modules"));
    }
    try std.testing.expect(saw_empty_sub);

    try writeSentRecord(std.testing.allocator, &state_dir, snap, 3);
    const loaded = (try readSentRecord(arena, &state_dir)).?;
    try std.testing.expectEqual(@as(u64, 3), loaded.generation);
    try std.testing.expectEqualStrings(&snap.digest, &loaded.digest);
    try std.testing.expectEqual(@as(usize, 2), loaded.files.len);
    try std.testing.expectEqual(snap.dirs.len, loaded.dirs.len);

    forgetSentRecord(&state_dir);
    try std.testing.expectEqual(@as(?SentRecord, null), try readSentRecord(arena, &state_dir));
}

test "inspectPlainDir applies root and nested .gitignore, honors trusted include, and fails closed on symlinked .gitignore" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const zio = io_mod.getIo();

    try tmp.dir.createDirPath(zio, "proj/sub");
    try tmp.dir.createDirPath(zio, "proj/secrets");
    try tmp.dir.writeFile(zio, .{ .sub_path = "proj/.gitignore", .data = ".env\n*.key\n!keep.key\nsecrets/\n" });
    try tmp.dir.writeFile(zio, .{ .sub_path = "proj/.env", .data = "ROOT_SECRET=1\n" });
    try tmp.dir.writeFile(zio, .{ .sub_path = "proj/priv.key", .data = "KEY_SECRET=1\n" });
    try tmp.dir.writeFile(zio, .{ .sub_path = "proj/keep.key", .data = "NEGATED_OK=1\n" });
    try tmp.dir.writeFile(zio, .{ .sub_path = "proj/main.txt", .data = "MAIN_OK=1\n" });
    try tmp.dir.writeFile(zio, .{ .sub_path = "proj/sub/.gitignore", .data = "local.env\n" });
    try tmp.dir.writeFile(zio, .{ .sub_path = "proj/sub/local.env", .data = "NESTED_SECRET=1\n" });
    try tmp.dir.writeFile(zio, .{ .sub_path = "proj/sub/code.txt", .data = "SUB_OK=1\n" });
    try tmp.dir.writeFile(zio, .{ .sub_path = "proj/secrets/private.pem", .data = "PEM_SECRET=1\n" });
    try tmp.dir.writeFile(zio, .{ .sub_path = "proj/secrets/allowed.env", .data = "ALLOWED_OK=1\n" });

    const root_real = try io_mod.dirRealpathAlloc(arena, tmp.dir, "proj");

    // Without trusted includes, all ignored files (.env, priv.key, sub/local.env, secrets/*) are excluded.
    const default_res = try inspectPlainDir(std.testing.allocator, arena, root_real, "/Users/example", &.{}, null);
    const default_snap = switch (default_res) {
        .ok => |s| s,
        else => return error.TestUnexpectedResult,
    };
    const expected_default = [_][]const u8{ ".gitignore", "keep.key", "main.txt", "sub/.gitignore", "sub/code.txt" };
    try std.testing.expectEqual(expected_default.len, default_snap.files.len);
    for (expected_default, default_snap.files) |want, got| {
        try std.testing.expectEqualStrings(want, got.path);
    }

    // With explicit trusted include, only the named ignored file is added; sibling secrets remain excluded.
    const inc_specs = [_][]const u8{"secrets/allowed.env"};
    const inc_res = try inspectPlainDir(std.testing.allocator, arena, root_real, "/Users/example", &inc_specs, null);
    const inc_snap = switch (inc_res) {
        .ok => |s| s,
        else => return error.TestUnexpectedResult,
    };
    const expected_inc = [_][]const u8{ ".gitignore", "keep.key", "main.txt", "secrets/allowed.env", "sub/.gitignore", "sub/code.txt" };
    try std.testing.expectEqual(expected_inc.len, inc_snap.files.len);
    for (expected_inc, inc_snap.files) |want, got| {
        try std.testing.expectEqualStrings(want, got.path);
    }

    // A symlinked .gitignore fails closed rather than silently uploading ignored files.
    try tmp.dir.createDirPath(zio, "symproj");
    try tmp.dir.writeFile(zio, .{ .sub_path = "outside_ignore", .data = ".env\n" });
    try tmp.dir.writeFile(zio, .{ .sub_path = "symproj/.env", .data = "SECRET=1\n" });
    const outside_real = try io_mod.dirRealpathAlloc(arena, tmp.dir, "outside_ignore");
    try tmp.dir.symLink(zio, outside_real, "symproj/.gitignore", .{});
    const sym_root = try io_mod.dirRealpathAlloc(arena, tmp.dir, "symproj");
    const sym_res = try inspectPlainDir(std.testing.allocator, arena, sym_root, "/Users/example", &.{}, null);
    try std.testing.expect(sym_res == .scan_failed);
}

test "inspectPlainDir caps cumulative .gitignore bytes, patterns, and files even when .gitignore is ignored (fx/221)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const zio = io_mod.getIo();

    // Root excludes `.gitignore` itself so the metadata is skipped from copying,
    // while sibling subdirs each hold valid repetitive rules.
    try tmp.dir.createDirPath(zio, "proj/a");
    try tmp.dir.createDirPath(zio, "proj/b");
    try tmp.dir.createDirPath(zio, "proj/c");
    try tmp.dir.writeFile(zio, .{ .sub_path = "proj/.gitignore", .data = ".gitignore\n" });
    try tmp.dir.writeFile(zio, .{ .sub_path = "proj/a/.gitignore", .data = "x1\nx2\nx3\nx4\nx5\n" });
    try tmp.dir.writeFile(zio, .{ .sub_path = "proj/b/.gitignore", .data = "y1\ny2\ny3\ny4\ny5\n" });
    try tmp.dir.writeFile(zio, .{ .sub_path = "proj/c/.gitignore", .data = "z1\nz2\nz3\nz4\nz5\n" });
    try tmp.dir.writeFile(zio, .{ .sub_path = "proj/a/keep.txt", .data = "ok\n" });
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, "proj");

    // 1. Within budget: succeeds, omits ignored `.gitignore` files, and releases sibling arenas cleanly.
    const ok_res = try inspectPlainDirWithBudget(
        std.testing.allocator,
        arena,
        root,
        "/Users/example",
        &.{},
        null,
        .{ .max_bytes = 256, .max_patterns = 32, .max_files = 8 },
    );
    switch (ok_res) {
        .ok => |snap| {
            try std.testing.expectEqual(@as(usize, 1), snap.files.len);
            try std.testing.expectEqualStrings("a/keep.txt", snap.files[0].path);
        },
        else => return error.TestUnexpectedResult,
    }

    // 2. Exceeding cumulative byte budget fails closed with a plain message.
    const byte_res = try inspectPlainDirWithBudget(
        std.testing.allocator,
        arena,
        root,
        "/Users/example",
        &.{},
        null,
        .{ .max_bytes = 30, .max_patterns = 64, .max_files = 8 },
    );
    switch (byte_res) {
        .scan_failed => |msg| try std.testing.expect(std.mem.find(u8, msg, "byte limit") != null),
        else => return error.TestUnexpectedResult,
    }

    // 3. Exceeding cumulative pattern budget fails closed even when under byte budget.
    const pat_res = try inspectPlainDirWithBudget(
        std.testing.allocator,
        arena,
        root,
        "/Users/example",
        &.{},
        null,
        .{ .max_bytes = 4096, .max_patterns = 10, .max_files = 8 },
    );
    switch (pat_res) {
        .scan_failed => |msg| try std.testing.expect(std.mem.find(u8, msg, "pattern limit") != null),
        else => return error.TestUnexpectedResult,
    }

    // 4. Exceeding cumulative file-count budget fails closed.
    const file_res = try inspectPlainDirWithBudget(
        std.testing.allocator,
        arena,
        root,
        "/Users/example",
        &.{},
        null,
        .{ .max_bytes = 4096, .max_patterns = 64, .max_files = 2 },
    );
    switch (file_res) {
        .scan_failed => |msg| try std.testing.expect(std.mem.find(u8, msg, "file count") != null),
        else => return error.TestUnexpectedResult,
    }
}

fn fuzzSandboxPlainManifest(_: void, smith: *std.testing.Smith) !void {
    var buf: [4096]u8 = undefined;
    const len = smith.slice(&buf);
    const data = buf[0..len];
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    if (try parseSentJson(arena, data)) |sent| {
        try std.testing.expect(sent.files.len <= max_plain_files);
        try std.testing.expect(sent.dirs.len <= max_plain_dirs);
    }
    if (try parseHashCacheJson(arena, data)) |cache| {
        try std.testing.expect(cache.entries.len <= max_plain_files);
    }
    _ = try decodeHelperPath(arena, data);
}

test "sandbox_plain_manifest parses sent.json, plain-cache.json, and helper paths safely on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzSandboxPlainManifest, .{ .corpus = &@import("fuzz_corpus").sandbox_plain_manifest.* });
}
