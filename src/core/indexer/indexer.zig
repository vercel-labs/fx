//! Native workspace indexer: which files and folders exist under a set of
//! roots, decided by git's ignore rules read as data. It never starts a
//! process, so a repository's configuration cannot make it run a program.
//! Outside code imports only this file; `scripts/check-indexer-boundary.sh`
//! enforces that, the import allowlist and the no-process rule in CI.

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const git_config = @import("git_config.zig");
const git_index = @import("git_index.zig");
const layout = @import("layout.zig");
const scan_mod = @import("scan.zig");
const snapshot_mod = @import("snapshot.zig");
const tree_mod = @import("tree.zig");
const bounded_read = @import("bounded_read.zig");
const ignore = @import("ignore.zig");

const Allocator = std.mem.Allocator;

pub const Entry = scan_mod.Entry;
pub const FileFilter = scan_mod.FileFilter;
pub const StopClock = scan_mod.StopClock;
pub const ScanResult = scan_mod.Result;
pub const ScanError = scan_mod.Error;
pub const default_skipped_names = scan_mod.default_skipped_names;
pub const default_max_visited_files = scan_mod.default_max_visited_files;
/// The environment variables that locate git config. A saved listing is valid
/// only under the values it was built with.
pub const config_environment_names = git_config.environment_names;
/// git's own reading of a config boolean: null (a key with no `=`) is true,
/// any non-zero integer is true, and a value git rejects is null.
pub const parseConfigBool = git_config.parseBool;

/// Lists the files and folders under the absolute `root`: inside a git
/// repository exactly what git shows, elsewhere everything except `.gitignore`
/// matches and `options.skipped_names`. See `scan.zig` for the rules. `alloc`
/// must be safe to use from several threads.
pub const scan = scan_mod.scan;
pub const listImmediateFiles = scan_mod.listImmediateFiles;

pub const Tree = tree_mod.Tree;
/// Whether a tree from `scan` or a snapshot still describes its root under
/// the same skipped names, checked through its folder and source stamps
/// without reading any folder. With a subtree, only folders at or below it
/// are checked. A stamp recorded within the granularity margin of its scan is
/// never trusted, so a change in the same clock tick always forces a scan.
pub const isCurrent = tree_mod.isCurrent;

/// Loads the saved trees for exactly `roots` from the absolute path the
/// caller chose, or null when missing or not admissible.
pub const loadSnapshot = snapshot_mod.load;
/// Saves trees atomically to the absolute path; an all-empty save deletes it.
/// Pass only full (unfiltered, unbounded) scans; a tree from `scan` with
/// `file_filter` or `max_depth` set is partial and must not be saved as a
/// snapshot.
pub const saveSnapshot = snapshot_mod.save;

const RepoFilters = struct {
    /// Absolute git directory of the repository containing the root, found
    /// the way git discovers one, or null outside a repository.
    git_dir: ?[]const u8,
    /// Absolute worktree root holding `.git`, or null outside a repository.
    worktree_root: ?[]const u8 = null,
    /// Absolute shared git directory holding `config`, or null outside a repository.
    common_dir: ?[]const u8 = null,
    /// Filter driver names with a `clean`, `smudge` or `process` command.
    /// Empty when `has_null_byte` is true because the config could not be parsed as data.
    names: []const []const u8,
    /// Whether repository config failed to parse as data solely because at
    /// least one file contained a null byte.
    has_null_byte: bool = false,

    /// Frees memory owned by the allocator passed to `repoFilters`.
    pub fn deinit(self: RepoFilters, alloc: Allocator) void {
        if (self.git_dir) |git_dir| alloc.free(git_dir);
        if (self.worktree_root) |worktree_root| alloc.free(worktree_root);
        if (self.common_dir) |common_dir| alloc.free(common_dir);
        for (self.names) |name| alloc.free(name);
        alloc.free(self.names);
    }
};

/// The two ignore sources that a remote run copies into the sandbox (V5), as bytes.
/// Repository-scoped `core.excludesFile` and `.git/info/exclude` are confined to the
/// workspace root; any containment, config, or read failure returns `.unavailable = true`
/// with both byte slices null.
pub const IgnoreFiles = struct {
    excludes_file: ?[]const u8 = null,
    info_exclude: ?[]const u8 = null,
    unavailable: bool = false,
};

const IgnoreSource = enum { git_dir, common_dir, config, excludes_file, info_exclude };
const IgnorePolicy = enum { contained, user_follow };
const IgnoreOutcome = enum { loaded, missing, unavailable };
const IgnoreResultOutcome = enum { ok, unavailable };
const IgnoreReason = enum {
    ok,
    no_repo,
    enclosing_repo,
    root_unavailable,
    git_entry_unsafe,
    git_entry_unavailable,
    invalid_git_file,
    git_dir_uncontained,
    common_dir_uncontained,
    config_unavailable,
    excludes_file_unavailable,
    info_exclude_unavailable,
};

fn traceIgnoreSource(source: IgnoreSource, policy: IgnorePolicy, outcome: IgnoreOutcome) void {
    const fmt = "schema=1 source={t} policy={t} outcome={t}";
    debug_trace.eventf("indexer", "ignore_source_read", .{}, fmt, .{ source, policy, outcome });
}

fn finishIgnoreFiles(result: IgnoreFiles, reason: IgnoreReason) IgnoreFiles {
    const out: IgnoreResultOutcome = if (result.unavailable) .unavailable else .ok;
    const fmt = "schema=1 outcome={t} reason={t} excludes_loaded={} info_loaded={}";
    const args = .{ out, reason, result.excludes_file != null, result.info_exclude != null };
    debug_trace.eventf("indexer", "ignore_files_resolved", .{}, fmt, args);
    return result;
}

fn openIgnoreDir(source: IgnoreSource, root: []const u8, root_dir: std.Io.Dir, path: []const u8) ?std.Io.Dir {
    const out = bounded_read.openContainedDir(root, root_dir, path);
    traceIgnoreSource(source, .contained, if (out == .dir) .loaded else .unavailable);
    return if (out == .dir) out.dir else null;
}

fn recordIgnoreSource(source: IgnoreSource, policy: IgnorePolicy, out: anytype, slot: *?[]const u8) bool {
    const kind: IgnoreOutcome = switch (out) {
        .content => |content| blk: {
            slot.* = content;
            break :blk .loaded;
        },
        .missing => .missing,
        .unavailable => .unavailable,
    };
    traceIgnoreSource(source, policy, kind);
    return kind != .unavailable;
}

/// Returns true when `path` is not absolute, `root` is `/`, `path` steps into an entry
/// beneath `root` during lexical traversal, or `path` resolves to `root` or below it.
fn isWorkspaceLocalPath(root: []const u8, path: []const u8) bool {
    if (!std.Io.Dir.path.isAbsolute(path) or root.len <= 1) return true;
    var m: usize, var extra: usize, var it = .{ 0, 0, std.mem.tokenizeScalar(u8, path, '/') };
    while (it.next()) |seg| if (std.mem.eql(u8, seg, "..")) {
        if (extra > 0) extra -= 1 else m = std.mem.findScalarLast(u8, root[0..m], '/') orelse 0;
    } else if (!std.mem.eql(u8, seg, ".")) {
        if (extra == 0 and m == root.len) return true;
        if (extra == 0 and std.mem.eql(u8, seg, std.mem.sliceTo(root[m + 1 ..], '/'))) m += 1 + seg.len else extra += 1;
    };
    return extra == 0 and m == root.len;
}

/// Reads `core.excludesFile` and `.git/info/exclude` for a remote run, keeping repository
/// config, `.git/info/exclude`, repository-scoped `core.excludesFile`, and any workspace-local
/// `core.excludesFile` strictly inside `workspace_root` without following symlinks; only
/// external system and user `core.excludesFile` paths follow symlinks. Read only; bytes belong to `arena`.
pub fn ignoreFiles(arena: Allocator, workspace_root: []const u8) Allocator.Error!IgnoreFiles {
    const io = io_mod.getIo();
    const fail: IgnoreFiles = .{ .unavailable = true };
    const cap = ignore.max_pattern_file_bytes;
    const root_dir = io_mod.openDirAbsoluteNoFollow(workspace_root, .{}) catch
        return finishIgnoreFiles(fail, .root_unavailable);
    defer root_dir.close(io);
    if (root_dir.statFile(io, ".git", .{ .follow_symlinks = false })) |dot| {
        if (dot.kind != .directory and dot.kind != .file) return finishIgnoreFiles(fail, .git_entry_unsafe);
    } else |err| return switch (err) {
        error.FileNotFound => finishIgnoreFiles(.{}, .no_repo),
        else => finishIgnoreFiles(fail, .git_entry_unavailable),
    };
    const found = (layout.discover(arena, workspace_root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidGitFile => return finishIgnoreFiles(fail, .invalid_git_file),
    }) orelse return finishIgnoreFiles(.{}, .no_repo);
    if (found.prefix.len > 0) return finishIgnoreFiles(.{}, .enclosing_repo);
    const root = found.worktree_root;
    const git_dir = openIgnoreDir(.git_dir, root, root_dir, found.git_dir) orelse
        return finishIgnoreFiles(fail, .git_dir_uncontained);
    defer git_dir.close(io);
    const same_common = std.mem.eql(u8, found.common_dir, found.git_dir);
    const common_dir = if (same_common) git_dir else openIgnoreDir(.common_dir, root, root_dir, found.common_dir) orelse
        return finishIgnoreFiles(fail, .common_dir_uncontained);
    defer if (!same_common) common_dir.close(io);
    const context = try git_config.Context.fromEnvironment(arena, found);
    const loaded = try git_config.loadAllContained(arena, &context, root, root_dir);
    const settings = try git_config.ignoreSettings(arena, loaded, &context);
    const bad_cfg = loaded.unavailable.len > 0 or settings.invalid.len > 0;
    traceIgnoreSource(.config, .contained, if (bad_cfg) .unavailable else .loaded);
    if (bad_cfg) return finishIgnoreFiles(fail, .config_unavailable);
    var result: IgnoreFiles = .{};
    if (settings.excludes_file) |path| {
        const contained = bounded_read.containedRelative(root, path);
        if (contained == null and settings.excludes_file_follows_symlinks and !isWorkspaceLocalPath(root, path)) {
            if (std.mem.findScalar(u8, path, 0) != null) {
                traceIgnoreSource(.excludes_file, .user_follow, .unavailable);
                return finishIgnoreFiles(fail, .excludes_file_unavailable);
            }
            const out = try bounded_read.readUserAbsolute(arena, path, cap);
            if (!recordIgnoreSource(.excludes_file, .user_follow, out, &result.excludes_file))
                return finishIgnoreFiles(fail, .excludes_file_unavailable);
        } else if (contained) |rel| {
            const out = try bounded_read.readContainedRel(arena, root_dir, rel, cap);
            if (!recordIgnoreSource(.excludes_file, .contained, out, &result.excludes_file))
                return finishIgnoreFiles(fail, .excludes_file_unavailable);
        } else {
            traceIgnoreSource(.excludes_file, .contained, .unavailable);
            return finishIgnoreFiles(fail, .excludes_file_unavailable);
        }
    }
    const info_out = try bounded_read.readContainedRel(arena, common_dir, "info/exclude", cap);
    if (!recordIgnoreSource(.info_exclude, .contained, info_out, &result.info_exclude))
        return finishIgnoreFiles(fail, .info_exclude_unavailable);
    return finishIgnoreFiles(result, .ok);
}

const TrackedFilesReason = enum {
    root_unavailable,
    git_entry_unsafe,
    git_entry_unavailable,
    invalid_git_file,
    no_repo,
    git_dir_uncontained,
    index_unavailable,
};

/// Tracked non-gitlink file paths relative to the workspace root, read without
/// following symlinks. Memory belongs to the arena passed to `trackedFiles`.
const TrackedFiles = struct {
    paths: std.StringHashMapUnmanaged(void) = .empty,

    pub fn contains(self: *const TrackedFiles, rel_path: []const u8) bool {
        return self.paths.contains(rel_path);
    }
};

const TrackedFilesOutcome = union(enum) {
    readable: TrackedFiles,
    unreadable: TrackedFilesReason,
};

fn checkDotGitEntry(dir: std.Io.Dir) ?TrackedFilesReason {
    const dot = dir.statFile(io_mod.getIo(), ".git", .{ .follow_symlinks = false }) catch |err| return switch (err) {
        error.FileNotFound => null,
        else => .git_entry_unavailable,
    };
    return if (dot.kind == .directory or dot.kind == .file) null else .git_entry_unsafe;
}

/// Reads tracked non-gitlink file paths for the absolute `workspace_root` without
/// following symlinks, adjusted by the repository subdirectory prefix when present.
/// A valid, contained repository with no `.git/index` yet returns `.readable` with an
/// empty set. Scratch and result memory (including the index bytes) belong to `arena`.
pub fn trackedFiles(arena: Allocator, workspace_root: []const u8) Allocator.Error!TrackedFilesOutcome {
    const io = io_mod.getIo();
    if (!std.Io.Dir.path.isAbsolute(workspace_root)) return .{ .unreadable = .root_unavailable };
    var root_dir = io_mod.openDirAbsoluteNoFollow(workspace_root, .{}) catch
        return .{ .unreadable = .root_unavailable };
    defer root_dir.close(io);
    if (checkDotGitEntry(root_dir)) |reason| return .{ .unreadable = reason };

    const found = (layout.discover(arena, workspace_root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidGitFile => return .{ .unreadable = .invalid_git_file },
    }) orelse return .{ .unreadable = .no_repo };

    var owned_wt: ?std.Io.Dir = null;
    defer if (owned_wt) |*d| d.close(io);
    const wt_dir = if (found.prefix.len == 0) root_dir else blk: {
        const opened = io_mod.openDirAbsoluteNoFollow(found.worktree_root, .{}) catch
            return .{ .unreadable = .root_unavailable };
        owned_wt = opened;
        if (checkDotGitEntry(opened)) |reason| return .{ .unreadable = reason };
        break :blk opened;
    };
    var git_dir = switch (bounded_read.openContainedDir(found.worktree_root, wt_dir, found.git_dir)) {
        .dir => |dir| dir,
        .same, .missing, .unavailable => return .{ .unreadable = .git_dir_uncontained },
    };
    defer git_dir.close(io);

    var context = try git_config.Context.fromEnvironment(arena, found);
    context.no_system = true;
    context.global_override = "/dev/null";
    const loaded = try git_config.loadAllContained(arena, &context, found.worktree_root, wt_dir);
    const settings = try git_config.ignoreSettings(arena, loaded, &context);
    const clean_cfg = loaded.unavailable.len == 0 and settings.invalid.len == 0;
    const hash: git_index.HashFormat = if (clean_cfg and settings.object_format == .sha256) .sha256 else .sha1;

    const index = switch (try git_index.readContained(arena, arena, git_dir, hash, git_index.max_index_bytes)) {
        .missing => return .{ .readable = .{} },
        .unavailable => return .{ .unreadable = .index_unavailable },
        .index => |parsed| parsed,
    };

    var paths: std.StringHashMapUnmanaged(void) = .empty;
    try paths.ensureTotalCapacity(arena, @intCast(index.entries.len));
    for (index.entries) |entry| {
        if (entry.gitlink) continue;
        const rel = if (found.prefix.len == 0)
            entry.path
        else if (entry.path.len > found.prefix.len and
            std.mem.startsWith(u8, entry.path, found.prefix) and
            entry.path[found.prefix.len] == '/')
            entry.path[found.prefix.len + 1 ..]
        else
            continue;
        paths.putAssumeCapacity(rel, {});
    }
    return .{ .readable = .{ .paths = paths } };
}

const RepoFiltersError = error{ OutOfMemory, RepoConfigUnavailable };

/// Finds the repository containing the absolute `workspace_root` and every
/// filter driver its own config defines: `config`, `config.worktree` and the
/// files they include, counting every `includeIf` as included so no condition
/// can hide a driver. A repository config file that cannot be read within
/// bounds, a malformed one, or an invalid `.git` file fails closed with
/// `error.RepoConfigUnavailable`.
pub fn repoFilters(alloc: Allocator, workspace_root: []const u8) RepoFiltersError!RepoFilters {
    if (!std.Io.Dir.path.isAbsolute(workspace_root)) return error.RepoConfigUnavailable;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const found = layout.discover(arena, workspace_root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidGitFile => {
            debug_trace.logf("indexer", "filter names unavailable reason=invalid_git_file root={s}", .{workspace_root});
            return error.RepoConfigUnavailable;
        },
    };
    const context = try git_config.Context.fromEnvironment(arena, found);
    const loaded = try git_config.loadRepositoryEveryInclude(arena, &context);
    var has_null_byte = false;
    if (loaded.unavailable.len > 0) {
        var all_null_byte = true;
        for (loaded.unavailable) |source| {
            if (!std.mem.eql(u8, source.reason, git_config.null_byte_reason)) all_null_byte = false;
            if (debug_trace.isScopeEnabled("indexer")) {
                debug_trace.logf("indexer", "filter names unavailable reason={s} path={s}", .{ source.reason, source.path });
            }
        }
        if (!all_null_byte) return error.RepoConfigUnavailable;
        has_null_byte = true;
    }

    const git_dir: ?[]const u8 = if (found) |repository| try alloc.dupe(u8, repository.git_dir) else null;
    errdefer if (git_dir) |path| alloc.free(path);
    const worktree_root: ?[]const u8 = if (found) |repository| try alloc.dupe(u8, repository.worktree_root) else null;
    errdefer if (worktree_root) |path| alloc.free(path);
    const common_dir: ?[]const u8 = if (found) |repository| try alloc.dupe(u8, repository.common_dir) else null;
    errdefer if (common_dir) |path| alloc.free(path);
    if (has_null_byte) {
        return .{
            .git_dir = git_dir,
            .worktree_root = worktree_root,
            .common_dir = common_dir,
            .names = &.{},
            .has_null_byte = true,
        };
    }

    const names = try git_config.filterDriverNames(arena, loaded);
    const owned = try alloc.alloc([]const u8, names.len);
    var copied: usize = 0;
    errdefer {
        for (owned[0..copied]) |name| alloc.free(name);
        alloc.free(owned);
    }
    for (names) |name| {
        owned[copied] = try alloc.dupe(u8, name);
        copied += 1;
    }
    return .{
        .git_dir = git_dir,
        .worktree_root = worktree_root,
        .common_dir = common_dir,
        .names = owned,
        .has_null_byte = false,
    };
}

test {
    _ = @import("bounded_read.zig");
    _ = @import("wildmatch.zig");
    _ = @import("ignore.zig");
    _ = @import("sources.zig");
    _ = git_index;
    _ = tree_mod;
    _ = snapshot_mod;
    _ = scan_mod;
    _ = layout;
    _ = git_config;
}

fn writeTestFile(dir: std.Io.Dir, path: []const u8, content: []const u8) !void {
    if (std.Io.Dir.path.dirname(path)) |parent| try dir.createDirPath(std.testing.io, parent);
    try dir.writeFile(std.testing.io, .{ .sub_path = path, .data = content });
}

fn makeTestRepo(dir: std.Io.Dir, name: []const u8) !void {
    var buffer: [64]u8 = undefined;
    try writeTestFile(dir, try std.mem.print(&buffer, "{s}/.git/HEAD", .{name}), "ref: refs/heads/main\n");
    try dir.createDirPath(std.testing.io, try std.mem.print(&buffer, "{s}/.git/objects", .{name}));
    try dir.createDirPath(std.testing.io, try std.mem.print(&buffer, "{s}/.git/refs", .{name}));
}

test "repoFilters returns the repository and its drivers and fails closed on unreadable config" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try makeTestRepo(tmp.dir, "repo");
    try writeTestFile(tmp.dir, "repo/.git/config", "[includeIf \"gitdir:/nowhere/\"]\npath = extra\n");
    try writeTestFile(tmp.dir, "repo/.git/extra", "[filter \"x\"]\nclean = /tmp/run-me\n");
    try tmp.dir.createDirPath(std.testing.io, "repo/src");
    try makeTestRepo(tmp.dir, "bad");
    try tmp.dir.createDirPath(std.testing.io, "bad/.git/config");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    const repo_src = try std.Io.Dir.path.join(alloc, &.{ root, "repo/src" });
    defer alloc.free(repo_src);
    const filters = try repoFilters(alloc, repo_src);
    defer filters.deinit(alloc);
    const expected_git_dir = try std.Io.Dir.path.join(alloc, &.{ root, "repo/.git" });
    defer alloc.free(expected_git_dir);
    try std.testing.expectEqualStrings(expected_git_dir, filters.git_dir.?);
    try std.testing.expectEqual(@as(usize, 1), filters.names.len);
    try std.testing.expectEqualStrings("x", filters.names[0]);

    const bad = try std.Io.Dir.path.join(alloc, &.{ root, "bad" });
    defer alloc.free(bad);
    try std.testing.expectError(error.RepoConfigUnavailable, repoFilters(alloc, bad));
    try std.testing.expectError(error.RepoConfigUnavailable, repoFilters(alloc, "relative"));
}

test "git config null byte sets has_null_byte with git_dir unless mixed with other failure" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    try makeTestRepo(tmp.dir, "only-nul");
    try writeTestFile(tmp.dir, "only-nul/.git/config", "[filter \"z\x00\"]\n\tclean = /bin/true\n");
    try writeTestFile(tmp.dir, "only-nul/.git/config.worktree", "# comment\x00\n");
    const only_nul = try std.Io.Dir.path.join(alloc, &.{ root, "only-nul" });
    defer alloc.free(only_nul);
    const only_nul_filters = try repoFilters(alloc, only_nul);
    defer only_nul_filters.deinit(alloc);
    const expected_git_dir = try std.Io.Dir.path.join(alloc, &.{ only_nul, ".git" });
    defer alloc.free(expected_git_dir);
    try std.testing.expect(only_nul_filters.has_null_byte);
    try std.testing.expectEqual(@as(usize, 0), only_nul_filters.names.len);
    try std.testing.expectEqualStrings(expected_git_dir, only_nul_filters.git_dir.?);
    try std.testing.expectEqualStrings(only_nul, only_nul_filters.worktree_root.?);
    try std.testing.expectEqualStrings(expected_git_dir, only_nul_filters.common_dir.?);

    try makeTestRepo(tmp.dir, "mixed-inc");
    try writeTestFile(tmp.dir, "mixed-inc/.git/config", "[include]\n\tpath = a\n[include]\n\tpath = b\n");
    try writeTestFile(tmp.dir, "mixed-inc/.git/a", "[core]\n\tx = y\x00\n");
    try writeTestFile(tmp.dir, "target.inc", "[core]\n\tbare = false\n");
    try tmp.dir.symLink(std.testing.io, "../../target.inc", "mixed-inc/.git/b", .{});
    const mixed_inc = try std.Io.Dir.path.join(alloc, &.{ root, "mixed-inc" });
    defer alloc.free(mixed_inc);
    try std.testing.expectError(error.RepoConfigUnavailable, repoFilters(alloc, mixed_inc));

    try makeTestRepo(tmp.dir, "mixed-wt");
    try writeTestFile(tmp.dir, "mixed-wt/.git/config", "[filter \"z\x00\"]\n\tclean = /bin/true\n");
    try tmp.dir.symLink(std.testing.io, "../../target.inc", "mixed-wt/.git/config.worktree", .{});
    const mixed_wt = try std.Io.Dir.path.join(alloc, &.{ root, "mixed-wt" });
    defer alloc.free(mixed_wt);
    try std.testing.expectError(error.RepoConfigUnavailable, repoFilters(alloc, mixed_wt));
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
const TestEnvMap = std.meta.Child(@typeInfo(@TypeOf(io_mod.setEnvironMap)).@"fn".param_types[0].?);
const IgnoreEv = enum { gd, gu, dl, du, cf, cu, xm, xf, xuu, xl, xu, il, im, iu };
const ignore_ev_text = [_][]const u8{
    "git_dir policy=contained outcome=loaded",              "git_dir policy=contained outcome=unavailable",
    "common_dir policy=contained outcome=loaded",           "common_dir policy=contained outcome=unavailable",
    "config policy=contained outcome=loaded",               "config policy=contained outcome=unavailable",
    "excludes_file policy=user_follow outcome=missing",     "excludes_file policy=user_follow outcome=loaded",
    "excludes_file policy=user_follow outcome=unavailable", "excludes_file policy=contained outcome=loaded",
    "excludes_file policy=contained outcome=unavailable",   "info_exclude policy=contained outcome=loaded",
    "info_exclude policy=contained outcome=missing",        "info_exclude policy=contained outcome=unavailable",
};
const IgnoreCase = struct {
    target: []const u8 = "repo",
    scope: enum { repo, global, system } = .repo,
    ex: ?[]const u8 = null,
    file: ?[2][]const u8 = null,
    link: ?[2][]const u8 = null,
    info: bool = false,
    fifo: bool = false,
};

const IgnoreFx = struct {
    tmp: std.testing.TmpDir,
    root: []const u8,
    env: TestEnvMap,
    tr: debug_trace.TestTraceFile,
    seen: usize = 0,
    fn init(a: Allocator) !IgnoreFx {
        const inc = "[include]\npath = ../../out/ext.cfg\n";
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const d = tmp.dir;
        for ([_][]const u8{ "repo", "p" }) |r| try makeTestRepo(d, r);
        for ([_][]const u8{ "out/s", "oi/exclude", "home/s", "eg/info/exclude", "p/.git/info/exclude" }) |p| {
            try writeTestFile(d, p, "SENTINEL_OUT\n");
        }
        for ([_][]const u8{ "eg/HEAD", "b/.ig/HEAD", "bd/HEAD" }) |p| try writeTestFile(d, p, "ref: refs/heads/main\n");
        for ([_][]const u8{ "eg/objects", "eg/refs", "b/.ig/objects", "b/.ig/refs", "bd/objects", "bd/refs" }) |p| {
            try d.createDirPath(std.testing.io, p);
        }
        for ([_][]const u8{ "p/c", "p/cg/.git", "repo/.sg/objects", "repo/.sg/refs", "xdg" }) |p| {
            try d.createDirPath(std.testing.io, p);
        }
        for ([_][2][]const u8{
            .{ "out/ext.cfg", "[core]\n\tx = y\n" }, .{ "home/gt", "G_OK\n" },
            .{ "eg/config", "[broken\n" },           .{ "b/.ig/info/exclude", "INF\n" },
            .{ "bd/.git", "gitdir: .\n" },           .{ "repo/my.ignore", "IGN\n" },
            .{ "repo/ok", "OK\n" },                  .{ "repo/a/b", "AB\n" },
            .{ "repo/b", "B\n" },                    .{ "repo/.git/s.cfg", inc },
            .{ "repo/.git/config.worktree", inc },   .{ "repo/.sg/info/exclude", "SG\n" },
        }) |f| try writeTestFile(d, f[0], f[1]);
        for ([_][2][]const u8{
            .{ "gt", "home/gl" }, .{ "../out/s", "repo/lf" }, .{ "../out", "repo/ld" }, .{ "repo", "lr" },
        }) |l| try d.symLink(std.testing.io, l[0], l[1], .{});
        const root = try io_mod.dirRealpathAlloc(a, d, ".");
        var env = TestEnvMap.init(a);
        try env.put("HOME", try std.Io.Dir.path.join(a, &.{ root, "home" }));
        try env.put("XDG_CONFIG_HOME", try std.Io.Dir.path.join(a, &.{ root, "xdg" }));
        try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
        try env.put("GIT_CONFIG_NOSYSTEM", "1");
        const tr = try debug_trace.TestTraceFile.start(std.testing.allocator, "t.log", "indexer");
        return .{ .tmp = tmp, .root = root, .env = env, .tr = tr };
    }
    fn deinit(self: *IgnoreFx) void {
        io_mod.resetEnvironForTest();
        self.tr.deinit(std.testing.allocator);
        self.tmp.cleanup();
    }
    fn call(self: *IgnoreFx, a: Allocator, path: []const u8) !struct { IgnoreFiles, []const u8 } {
        io_mod.setEnvironMap(&self.env);
        const got = try ignoreFiles(a, path);
        const all = try self.tr.read(std.testing.allocator, 256 * 1024);
        defer std.testing.allocator.free(all);
        var out: std.Io.Writer.Allocating = .init(a);
        var it = std.mem.splitScalar(u8, all[self.seen..], '\n');
        while (it.next()) |ln| if (std.mem.find(u8, ln, "event=ignore_")) |p| try out.writer.print("{s}\n", .{ln[p..]});
        self.seen = all.len;
        return .{ got, out.written() };
    }
};

fn runIgnoreCase(c: IgnoreCase, evs: []const IgnoreEv, rsn: IgnoreReason, want: IgnoreFiles) !void {
    const pjoin = std.Io.Dir.path.join;
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var fx = try IgnoreFx.init(a);
    defer fx.deinit();
    if (c.info) try writeTestFile(fx.tmp.dir, "repo/.git/info/exclude", "INF\n");
    if (c.file) |f| try writeTestFile(fx.tmp.dir, f[0], f[1]);
    if (c.link) |l| {
        if (std.Io.Dir.path.dirname(l[1])) |p| try fx.tmp.dir.createDirPath(std.testing.io, p);
        try fx.tmp.dir.symLink(std.testing.io, l[0], l[1], .{});
    }
    if (c.fifo and mkfifo(try std.Io.Dir.path.joinZ(a, &.{ fx.root, "b/.git" }), 0o600) != 0) return;
    if (c.ex) |raw| {
        const s1 = try std.mem.replaceOwned(u8, a, raw, "@O", try pjoin(a, &.{ fx.root, "out" }));
        const val = try std.mem.replaceOwned(u8, a, s1, "@R", try pjoin(a, &.{ fx.root, "repo" }));
        const dst = ([_][]const u8{ "repo/.git/config", "g.cfg", "s.cfg" })[@backingInt(c.scope)];
        try writeTestFile(fx.tmp.dir, dst, try a.print("[core]\nexcludesfile = {s}\n", .{val}));
        if (c.scope != .repo) {
            const k: []const u8 = if (c.scope == .global) "GIT_CONFIG_GLOBAL" else "GIT_CONFIG_SYSTEM";
            try fx.env.put(k, try pjoin(a, &.{ fx.root, dst }));
            if (c.scope == .system) _ = fx.env.swapRemove("GIT_CONFIG_NOSYSTEM");
        }
    }
    const tgt = if (std.mem.eql(u8, c.target, "rel")) "rel" else try pjoin(a, &.{ fx.root, c.target });
    const got, const ev = try fx.call(a, tgt);
    try std.testing.expectEqualDeep(want, got);
    var exp: std.Io.Writer.Allocating = .init(a);
    for (evs) |e| {
        try exp.writer.print("event=ignore_source_read schema=1 source={s}\n", .{ignore_ev_text[@backingInt(e)]});
    }
    const os: []const u8 = if (want.unavailable) "unavailable" else "ok";
    const rf = "event=ignore_files_resolved schema=1 outcome={s} reason={t} excludes_loaded={} info_loaded={}\n";
    try exp.writer.print(rf, .{ os, rsn, want.excludes_file != null, want.info_exclude != null });
    try std.testing.expectEqualStrings(exp.written(), ev);
}

test "ignoreFiles contains reads within workspace root" {
    const bad: IgnoreFiles = .{ .unavailable = true };
    const rc = "repo/.git/config";
    const ri = "repo/.git/info/exclude";
    const inc = "[include]\npath = ../../out/ext.cfg\n";
    const inf_l = [2][]const u8{ "../../../out/s", ri };
    const wi: IgnoreFiles = .{ .info_exclude = "INF\n" };
    const sg: IgnoreFiles = .{ .info_exclude = "SG\n" };
    const bc: IgnoreCase = .{ .scope = .global, .ex = "~/gl", .info = true, .file = .{ rc, "[broken\n" } };
    for ([_][]const u8{ "my.ignore", "./my.ignore" }) |ex| {
        const w: IgnoreFiles = .{ .excludes_file = "IGN\n", .info_exclude = "INF\n" };
        try runIgnoreCase(.{ .ex = ex, .info = true }, &.{ .gd, .cf, .xl, .il }, .ok, w);
    }
    for ([_][]const u8{ "../out/s", "a/../b", "@O/s", "~/s", "lf", "ld/s", "my.ignore/" }) |ex| {
        try runIgnoreCase(.{ .ex = ex, .info = true }, &.{ .gd, .cf, .xu }, .excludes_file_unavailable, bad);
    }
    const local_bad = [_][]const u8{
        "lf",         "@R/lf",  "ld/s",   "@R/a/../lf",    "~/../repo/lf",
        "../repo/lf", "@R/lf/", "@R//lf", ".//lf",         ".",
        "@R",         "@R/",    "@R/.",   "a/../../out/s", "@R/a/../../out/s",
    };
    for (local_bad) |ex| {
        try runIgnoreCase(.{ .scope = .global, .ex = ex }, &.{ .gd, .cf, .xu }, .excludes_file_unavailable, bad);
        try runIgnoreCase(.{ .scope = .system, .ex = ex }, &.{ .gd, .cf, .xu }, .excludes_file_unavailable, bad);
    }
    for ([_][]const u8{ "my.ignore", "./my.ignore", "@R/my.ignore" }) |ex| {
        try runIgnoreCase(.{ .scope = .global, .ex = ex }, &.{ .gd, .cf, .xl, .im }, .ok, .{ .excludes_file = "IGN\n" });
        try runIgnoreCase(.{ .scope = .system, .ex = ex }, &.{ .gd, .cf, .xl, .im }, .ok, .{ .excludes_file = "IGN\n" });
    }
    for ([_][]const u8{ "../home/gl", "./../home/gl", "~/gl", "@O/../home/gl" }) |ex| {
        try runIgnoreCase(.{ .scope = .global, .ex = ex }, &.{ .gd, .cf, .xf, .im }, .ok, .{ .excludes_file = "G_OK\n" });
        try runIgnoreCase(.{ .scope = .system, .ex = ex }, &.{ .gd, .cf, .xf, .im }, .ok, .{ .excludes_file = "G_OK\n" });
    }
    const rows = [_]struct { IgnoreCase, []const IgnoreEv, IgnoreReason, IgnoreFiles }{
        .{ .{ .scope = .global, .ex = "~/gl" }, &.{ .gd, .cf, .xf, .im }, .ok, .{ .excludes_file = "G_OK\n" } },
        .{ .{ .link = inf_l }, &.{ .gd, .cf, .xm, .iu }, .info_exclude_unavailable, bad },
        .{ .{ .link = .{ "../../oi", "repo/.git/info" } }, &.{ .gd, .cf, .xm, .iu }, .info_exclude_unavailable, bad },
        .{ .{ .target = "b", .link = .{ "../eg", "b/.git" } }, &.{}, .git_entry_unsafe, bad },
        .{ .{ .target = "b", .link = .{ "../no", "b/.git" } }, &.{}, .git_entry_unsafe, bad },
        .{ .{ .target = "b", .fifo = true }, &.{}, .git_entry_unsafe, bad },
        .{ .{ .target = "b", .file = .{ "b/.git", "gitdir: ../eg\n" } }, &.{.gu}, .git_dir_uncontained, bad },
        .{ .{ .target = "bd" }, &.{.gu}, .git_dir_uncontained, bad },
        .{ .{ .target = "b", .file = .{ "b/.git", "gitdir: .ig\n" } }, &.{ .gd, .cf, .xm, .il }, .ok, wi },
        .{ .{ .file = .{ "repo/.git/commondir", "../../eg\n" } }, &.{ .gd, .du }, .common_dir_uncontained, bad },
        .{ .{ .file = .{ "repo/.git/commondir", "../.sg\n" } }, &.{ .gd, .dl, .cf, .xm, .il }, .ok, sg },
        .{ .{ .target = "p/c" }, &.{}, .no_repo, .{} },
        .{ .{ .target = "p/cg" }, &.{}, .enclosing_repo, .{} },
        .{ .{ .ex = "my.ignore", .link = inf_l }, &.{ .gd, .cf, .xl, .iu }, .info_exclude_unavailable, bad },
        .{ bc, &.{ .gd, .cu }, .config_unavailable, bad },
        .{ .{ .file = .{ rc, inc } }, &.{ .gd, .cu }, .config_unavailable, bad },
        .{ .{ .file = .{ rc, "[include]\npath = s.cfg\n" } }, &.{ .gd, .cu }, .config_unavailable, bad },
        .{ .{ .file = .{ rc, "[extensions]\nworktreeConfig = true\n" } }, &.{ .gd, .cu }, .config_unavailable, bad },
        .{ .{ .target = "lr" }, &.{}, .root_unavailable, bad },
        .{ .{ .target = "rel" }, &.{}, .root_unavailable, bad },
    };
    for (rows) |r| try runIgnoreCase(r[0], r[1], r[2], r[3]);

    // Global [include] stays user_follow; repo [include] and .worktree stay contained.
    {
        var st = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer st.deinit();
        const a = st.allocator();
        var ctx = try IgnoreFx.init(a);
        defer ctx.deinit();
        const repo = try std.Io.Dir.path.join(a, &.{ ctx.root, "repo" });
        try writeTestFile(ctx.tmp.dir, "gi.cfg", "[core]\nexcludesfile = lf\n");
        try writeTestFile(ctx.tmp.dir, "g.cfg", "[include]\npath = gi.cfg\n");
        try ctx.env.put("GIT_CONFIG_GLOBAL", try std.Io.Dir.path.join(a, &.{ ctx.root, "g.cfg" }));
        const g_bad, const g_bad_ev = try ctx.call(a, repo);
        try std.testing.expectEqualDeep(bad, g_bad);
        try std.testing.expect(std.mem.find(u8, g_bad_ev, "excludes_file policy=contained outcome=unavailable") != null);

        try writeTestFile(ctx.tmp.dir, "gi.cfg", "[core]\nexcludesfile = ../home/gl\n");
        const g_got, const g_ev = try ctx.call(a, repo);
        try std.testing.expectEqualDeep(IgnoreFiles{ .excludes_file = "G_OK\n" }, g_got);
        try std.testing.expect(std.mem.find(u8, g_ev, "excludes_file policy=user_follow outcome=loaded") != null);

        // Missing workspace-local file under global scope uses contained policy.
        try writeTestFile(ctx.tmp.dir, "gi.cfg", "[core]\nexcludesfile = missing\n");
        const m_got, const m_ev = try ctx.call(a, repo);
        try std.testing.expectEqualDeep(IgnoreFiles{}, m_got);
        try std.testing.expect(std.mem.find(u8, m_ev, "excludes_file policy=contained outcome=missing") != null);

        // Sibling directory sharing root prefix stays external under user scope.
        try writeTestFile(ctx.tmp.dir, "repo2/t", "SIB\n");
        try ctx.tmp.dir.symLink(std.testing.io, "t", "repo2/ext", .{});
        try writeTestFile(ctx.tmp.dir, "gi.cfg", "[core]\nexcludesfile = ../repo2/ext\n");
        const s_got, const s_ev = try ctx.call(a, repo);
        try std.testing.expectEqualDeep(IgnoreFiles{ .excludes_file = "SIB\n" }, s_got);
        try std.testing.expect(std.mem.find(u8, s_ev, "excludes_file policy=user_follow outcome=loaded") != null);

        try ctx.env.put("GIT_CONFIG_GLOBAL", "/dev/null");
        try writeTestFile(ctx.tmp.dir, "repo/.git/inc.cfg", "[core]\nexcludesfile = lf\n");
        try writeTestFile(ctx.tmp.dir, rc, "[include]\npath = inc.cfg\n");
        const r_got, const r_ev = try ctx.call(a, repo);
        try std.testing.expectEqualDeep(bad, r_got);
        try std.testing.expect(std.mem.find(u8, r_ev, "excludes_file policy=contained outcome=unavailable") != null);

        try writeTestFile(ctx.tmp.dir, "repo/.git/config.worktree", "[core]\nexcludesfile = lf\n");
        try writeTestFile(ctx.tmp.dir, rc, "[extensions]\nworktreeConfig = true\n");
        const w_got, const w_ev = try ctx.call(a, repo);
        try std.testing.expectEqualDeep(bad, w_got);
        try std.testing.expect(std.mem.find(u8, w_ev, "excludes_file policy=contained outcome=unavailable") != null);

        // NUL byte in user excludes path fails closed with user_follow unavailable.
        try writeTestFile(ctx.tmp.dir, rc, "");
        try ctx.env.put("HOME", try std.Io.Dir.path.join(a, &.{ ctx.root, "home\x00bad" }));
        try ctx.env.put("XDG_CONFIG_HOME", "");
        const n_got, const n_ev = try ctx.call(a, repo);
        try std.testing.expectEqualDeep(bad, n_got);
        try std.testing.expect(std.mem.find(u8, n_ev, ignore_ev_text[@backingInt(IgnoreEv.xuu)]) != null);

        // Direct boundary checks for `isWorkspaceLocalPath`, including `/` and sibling prefixes.
        for ([_]struct { []const u8, []const u8, bool }{
            .{ "/", "/etc/ignore", true },                .{ "/", "/", true },
            .{ "/w/repo", "rel", true },                  .{ "/w/repo", "/w/repo", true },
            .{ "/w/repo", "/w/repo/", true },             .{ "/w/repo", "/w/repo/.", true },
            .{ "/w/repo", "/w/repo//x", true },           .{ "/w/repo", "/w/repo/../repo/x", true },
            .{ "/w/repo", "/w/repo/sub/../../x", true },  .{ "/w/repo", "/w/repo/../repo/sub/../../x", true },
            .{ "/w/repo", "/w/../../../w/repo/x", true }, .{ "/w/repo", "/w/repo/..", false },
            .{ "/w/repo", "/w/repo/../ext", false },      .{ "/w/repo", "/w/repo/./../ext", false },
            .{ "/w/repo", "/w/repo2/ext", false },        .{ "/w/repo2", "/w/repo/ext", false },
        }) |c| try std.testing.expectEqual(c[2], isWorkspaceLocalPath(c[0], c[1]));
    }
}

test "ignoreFiles fixed-seed randomized paths stay contained" {
    const pjoin = std.Io.Dir.path.join;
    const find = std.mem.find;
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var ctx = try IgnoreFx.init(a);
    defer ctx.deinit();
    const repo, const gcfg, const scfg = .{
        try pjoin(a, &.{ ctx.root, "repo" }),
        try pjoin(a, &.{ ctx.root, "g.cfg" }),
        try pjoin(a, &.{ ctx.root, "s.cfg" }),
    };
    const out_d = try pjoin(a, &.{ ctx.root, "out/" });
    const repo_d = try pjoin(a, &.{ ctx.root, "repo/" });
    const toks = [_][]const u8{
        "", ".", "./", "..", "../out/s", "../home/gl", "../repo/", "ok", "a", "b", "lf", "ld", "/", "//", "~/", out_d, repo_d,
    };
    const oracle = struct {
        fn touchesRepo(alloc: Allocator, repo_path: []const u8, path: []const u8) !bool {
            if (!std.Io.Dir.path.isAbsolute(path) or std.mem.findScalar(u8, path, 0) != null) return true;
            var cur: []const u8 = "/";
            var it = std.mem.tokenizeScalar(u8, path, '/');
            while (it.next()) |seg| {
                const next = try std.Io.Dir.path.resolveAlloc(alloc, &.{ cur, seg });
                if (!std.mem.eql(u8, seg, ".") and !std.mem.eql(u8, seg, "..") and std.mem.eql(u8, cur, repo_path)) return true;
                cur = next;
            }
            if (repo_path.len == 1) return cur.len > 0 and cur[0] == '/';
            return std.mem.startsWith(u8, cur, repo_path) and (cur.len == repo_path.len or cur[repo_path.len] == '/');
        }
        fn classify(alloc: Allocator, root: []const u8, repo_path: []const u8, raw: []const u8, is_user: bool) !struct { IgnoreFiles, bool } {
            if (raw.len == 0) return .{ .{}, false };
            const path = if (std.mem.startsWith(u8, raw, "~/"))
                try std.Io.Dir.path.join(alloc, &.{ root, "home", raw[2..] })
            else if (std.Io.Dir.path.isAbsolute(raw))
                raw
            else
                try std.Io.Dir.path.join(alloc, &.{ repo_path, raw });
            if (bounded_read.containedRelative(repo_path, path)) |rel| {
                var rdir = try io_mod.openDirAbsoluteNoFollow(repo_path, .{});
                defer rdir.close(io_mod.getIo());
                return .{ switch (try bounded_read.readContainedRel(alloc, rdir, rel, ignore.max_pattern_file_bytes)) {
                    .content => |bytes| .{ .excludes_file = bytes },
                    .missing => .{},
                    .unavailable => .{ .unavailable = true },
                }, false };
            }
            if (!is_user or try touchesRepo(alloc, repo_path, path)) return .{ .{ .unavailable = true }, false };
            return .{ switch (try bounded_read.readUserAbsolute(alloc, path, ignore.max_pattern_file_bytes)) {
                .content => |bytes| .{ .excludes_file = bytes },
                .missing => .{},
                .unavailable => .{ .unavailable = true },
            }, true };
        }
    };
    var prng = std.Random.DefaultPrng.init(0x243f6a8885a308d3);
    const rng = prng.random();
    for (0..320) |trial| {
        var rb: [512]u8 = undefined;
        var w = std.Io.Writer.fixed(&rb);
        for (0..rng.intRangeAtMost(usize, 1, 3)) |_| try w.writeAll(toks[rng.uintLessThan(usize, toks.len)]);
        const raw = w.buffered();
        const mode = rng.uintLessThan(u8, 4); // 0 = local, 1 = worktree, 2 = global, 3 = system
        const is_user = mode >= 2;
        const ln = try a.print("[core]\nexcludesfile = {s}\n", .{raw});
        if (mode == 0) {
            try writeTestFile(ctx.tmp.dir, "repo/.git/config", ln);
            try writeTestFile(ctx.tmp.dir, "repo/.git/config.worktree", "");
        } else if (mode == 1) {
            try writeTestFile(ctx.tmp.dir, "repo/.git/config", "[extensions]\nworktreeConfig = true\n");
            try writeTestFile(ctx.tmp.dir, "repo/.git/config.worktree", ln);
        } else {
            try writeTestFile(ctx.tmp.dir, "repo/.git/config", "");
            try writeTestFile(ctx.tmp.dir, "repo/.git/config.worktree", "");
        }
        try writeTestFile(ctx.tmp.dir, "g.cfg", if (mode == 2) ln else "");
        try ctx.env.put("GIT_CONFIG_GLOBAL", if (mode == 2) gcfg else "/dev/null");
        if (mode == 3) {
            try writeTestFile(ctx.tmp.dir, "s.cfg", ln);
            try ctx.env.put("GIT_CONFIG_SYSTEM", scfg);
            _ = ctx.env.swapRemove("GIT_CONFIG_NOSYSTEM");
        } else {
            _ = ctx.env.swapRemove("GIT_CONFIG_SYSTEM");
            try ctx.env.put("GIT_CONFIG_NOSYSTEM", "1");
        }
        const got, const ev = try ctx.call(a, repo);
        const want, const expect_follow = if (is_user or std.mem.startsWith(u8, raw, repo_d))
            try oracle.classify(a, ctx.root, repo, raw, is_user)
        else
            .{ classifyIgnoreFuzz(raw), false };
        if (!expect_follow) {
            for ([_]?[]const u8{ got.excludes_file, got.info_exclude }) |m| {
                if (m) |p| try std.testing.expect(find(u8, p, "SENTINEL_OUT") == null);
            }
            try std.testing.expect(find(u8, ev, "policy=user_follow") == null);
        } else {
            try std.testing.expect(find(u8, ev, "policy=user_follow") != null);
        }
        std.testing.expectEqualDeep(want, got) catch |err| {
            std.debug.print("seed=0x243f6a8885a308d3 trial={d} mode={d} raw={s}\n", .{ trial, mode, raw });
            return err;
        };
        const trim = std.mem.trimEnd(u8, ev, "\n");
        const last = if (std.mem.findScalarLast(u8, trim, '\n')) |i| trim[i + 1 ..] else trim;
        const out_s: []const u8 = if (got.unavailable) "unavailable" else "ok";
        const head = try a.print("event=ignore_files_resolved schema=1 outcome={s} reason=", .{out_s});
        const tail = try a.print(" excludes_loaded={} info_loaded={}", .{ got.excludes_file != null, got.info_exclude != null });
        try std.testing.expect(std.mem.startsWith(u8, last, head) and std.mem.endsWith(u8, last, tail));
        if (find(u8, ev, "source=config")) |ci| try std.testing.expect((find(u8, ev, "source=git_dir") orelse ci) < ci);
        try std.testing.expect(find(u8, ev, "policy=uncontained") == null);
    }
}

test "trackedFiles reads contained sha1 and sha256 indexes and rejects unsafe repositories" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const d = tmp.dir;
    const root = try io_mod.dirRealpathAlloc(arena, d, ".");
    const pjoin = std.Io.Dir.path.join;

    // Fresh repo without .git/index is readable with 0 entries.
    try makeTestRepo(d, "fresh");
    switch (try trackedFiles(arena, try pjoin(arena, &.{ root, "fresh" }))) {
        .readable => |tf| try std.testing.expect(!tf.contains("a.txt")),
        .unreadable => return error.TestUnexpectedResult,
    }

    // Normal repo with regular file, symlink, gitlink, and subdirectory prefix adjustment.
    try makeTestRepo(d, "repo");
    const idx = try git_index.buildForTest(arena, 2, .sha1, &.{
        .{ .path = "a.txt" },
        .{ .path = "link.txt", .mode = 0o120000 },
        .{ .path = "sub/b.txt" },
        .{ .path = "subx/c.txt" },
        .{ .path = "mod", .mode = 0o160000 },
    }, "");
    try writeTestFile(d, "repo/.git/index", idx);
    try d.createDirPath(std.testing.io, "repo/sub");
    switch (try trackedFiles(arena, try pjoin(arena, &.{ root, "repo" }))) {
        .readable => |tf| {
            try std.testing.expect(tf.contains("a.txt"));
            try std.testing.expect(tf.contains("link.txt"));
            try std.testing.expect(tf.contains("sub/b.txt"));
            try std.testing.expect(!tf.contains("mod"));
            try std.testing.expect(!tf.contains(".env"));
        },
        .unreadable => return error.TestUnexpectedResult,
    }
    switch (try trackedFiles(arena, try pjoin(arena, &.{ root, "repo/sub" }))) {
        .readable => |tf| {
            try std.testing.expect(tf.contains("b.txt"));
            try std.testing.expect(!tf.contains("a.txt"));
            try std.testing.expect(!tf.contains("c.txt"));
        },
        .unreadable => return error.TestUnexpectedResult,
    }

    // Broken .git/config in a SHA-1 repo still parses the SHA-1 index.
    try makeTestRepo(d, "badcfg");
    try writeTestFile(d, "badcfg/.git/config", "[broken\n");
    try writeTestFile(d, "badcfg/.git/index", idx);
    switch (try trackedFiles(arena, try pjoin(arena, &.{ root, "badcfg" }))) {
        .readable => |tf| try std.testing.expect(tf.contains("a.txt")),
        .unreadable => return error.TestUnexpectedResult,
    }

    // SHA-256 repo parses with sha256 even when excludesFile is uncontained.
    try makeTestRepo(d, "sha256");
    try writeTestFile(d, "sha256/.git/config", "[extensions]\nobjectformat = sha256\n[core]\nexcludesfile = ../out\n");
    const idx256 = try git_index.buildForTest(arena, 2, .sha256, &.{.{ .path = "s256.txt" }}, "");
    try writeTestFile(d, "sha256/.git/index", idx256);
    switch (try trackedFiles(arena, try pjoin(arena, &.{ root, "sha256" }))) {
        .readable => |tf| try std.testing.expect(tf.contains("s256.txt")),
        .unreadable => return error.TestUnexpectedResult,
    }

    // Corrupt index, symlinked index, symlinked .git, external gitdir, invalid .git, non-repo.
    try makeTestRepo(d, "corrupt");
    try writeTestFile(d, "corrupt/.git/index", "DIRC bad");
    try std.testing.expectEqual(TrackedFilesReason.index_unavailable, (try trackedFiles(arena, try pjoin(arena, &.{ root, "corrupt" }))).unreadable);

    try makeTestRepo(d, "symidx");
    try d.symLink(std.testing.io, "../../repo/.git/index", "symidx/.git/index", .{});
    try std.testing.expectEqual(TrackedFilesReason.index_unavailable, (try trackedFiles(arena, try pjoin(arena, &.{ root, "symidx" }))).unreadable);

    try d.createDirPath(std.testing.io, "symgit");
    try d.symLink(std.testing.io, "../repo/.git", "symgit/.git", .{});
    try std.testing.expectEqual(TrackedFilesReason.git_entry_unsafe, (try trackedFiles(arena, try pjoin(arena, &.{ root, "symgit" }))).unreadable);

    try writeTestFile(d, "extgit/.git", "gitdir: ../repo/.git\n");
    try std.testing.expectEqual(TrackedFilesReason.git_dir_uncontained, (try trackedFiles(arena, try pjoin(arena, &.{ root, "extgit" }))).unreadable);

    try writeTestFile(d, "badgit/.git", "not a gitdir\n");
    try std.testing.expectEqual(TrackedFilesReason.invalid_git_file, (try trackedFiles(arena, try pjoin(arena, &.{ root, "badgit" }))).unreadable);

    const real_tmp = try io_mod.realpathAlloc(arena, "/tmp");
    if ((try layout.discover(arena, real_tmp)) == null) {
        try std.testing.expectEqual(TrackedFilesReason.no_repo, (try trackedFiles(arena, real_tmp)).unreadable);
    }

    try std.testing.expectEqual(TrackedFilesReason.root_unavailable, (try trackedFiles(arena, "relative")).unreadable);
}

fn classifyIgnoreFuzz(raw: []const u8) IgnoreFiles {
    const bad: IgnoreFiles = .{ .unavailable = true };
    if (raw.len == 0) return .{};
    if (raw[0] == '/' or raw[raw.len - 1] == '/' or std.mem.startsWith(u8, raw, "~/")) return bad;
    if (std.mem.find(u8, raw, "//") != null or std.mem.eql(u8, raw, ".") or std.mem.endsWith(u8, raw, "/.")) return bad;
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    var it = std.mem.splitScalar(u8, raw, '/');
    while (it.next()) |s| {
        if (std.mem.eql(u8, s, ".")) continue;
        if (std.mem.eql(u8, s, "..")) return bad;
        if (w.end == 0 and (std.mem.eql(u8, s, "lf") or std.mem.eql(u8, s, "ld"))) return bad;
        if (w.end > 0) w.writeByte('/') catch unreachable;
        w.writeAll(s) catch unreachable;
    }
    const n = w.buffered();
    if (n.len == 0 or std.mem.eql(u8, n, "a")) return bad;
    for ([_][]const u8{ "ok/", "b/", "a/b/" }) |p| if (std.mem.startsWith(u8, n, p)) return bad;
    if (std.mem.eql(u8, n, "ok")) return .{ .excludes_file = "OK\n" };
    if (std.mem.eql(u8, n, "b")) return .{ .excludes_file = "B\n" };
    if (std.mem.eql(u8, n, "a/b")) return .{ .excludes_file = "AB\n" };
    return .{};
}
