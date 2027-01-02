//! Native workspace indexer: which files and folders exist under a set of
//! roots, decided by git's ignore rules read as data. It never starts a
//! process, so a repository's configuration cannot make it run a program.
//! Outside code imports only this file; `scripts/check-indexer-boundary.sh`
//! enforces that, the import allowlist and the no-process rule in CI.

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const git_config = @import("git_config.zig");
const layout = @import("layout.zig");
const scan_mod = @import("scan.zig");
const sources_mod = @import("sources.zig");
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

/// The two ignore sources outside the tree that a remote run copies into the sandbox (V5),
/// as bytes. `excludes_file` is what `core.excludesFile` names, and `info_exclude` is the
/// common git directory's `info/exclude`. A source that cannot be read, or config the
/// indexer cannot load, sets `unavailable`.
pub const IgnoreFiles = struct {
    excludes_file: ?[]const u8 = null,
    info_exclude: ?[]const u8 = null,
    unavailable: bool = false,
};

/// Reads the excludes sources the way the scan reads them: through the same layout, config
/// and settings, with the same follow rule for `core.excludesFile`. Read only. The bytes
/// belong to `arena`.
pub fn ignoreFiles(arena: Allocator, workspace_root: []const u8) Allocator.Error!IgnoreFiles {
    const found = (layout.discover(arena, workspace_root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidGitFile => return .{ .unavailable = true },
    }) orelse return .{};
    const context = try git_config.Context.fromEnvironment(arena, found);
    const loaded = try git_config.loadAll(arena, &context);
    const settings = try git_config.ignoreSettings(arena, loaded, &context);
    var result: IgnoreFiles = .{ .unavailable = loaded.unavailable.len > 0 or settings.invalid.len > 0 };
    if (settings.excludes_file) |path| {
        const outcome = if (settings.excludes_file_follows_symlinks)
            try bounded_read.readUserAbsolute(arena, path, ignore.max_pattern_file_bytes)
        else
            try bounded_read.readAbsolute(arena, path, ignore.max_pattern_file_bytes);
        switch (outcome) {
            .content => |content| result.excludes_file = content,
            .missing => {},
            .unavailable => result.unavailable = true,
        }
    }
    const info_exclude = try sources_mod.infoExcludePath(arena, found.common_dir);
    switch (try bounded_read.readAbsolute(arena, info_exclude, ignore.max_pattern_file_bytes)) {
        .content => |content| result.info_exclude = content,
        .missing => {},
        .unavailable => result.unavailable = true,
    }
    return result;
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

/// Whether `git_dir/index` holds a mode-160000 gitlink (submodule): `null` when
/// the index is absent, `true` when a gitlink is present or the index cannot be
/// read or parsed as plain SHA-1 data, and `false` otherwise. Scratch memory
/// belongs to `arena`.
pub fn indexHasGitlink(arena: Allocator, git_dir: []const u8) Allocator.Error!?bool {
    const out = try @import("git_index.zig").readBounded(arena, arena, try std.Io.Dir.path.join(arena, &.{ git_dir, "index" }), .sha1, std.math.maxInt(usize));
    for (if (out == .index) out.index.entries else return if (out == .missing) null else true) |e| if (e.gitlink) return true;
    return false;
}

/// Reads an existing regular file at an absolute path without following a final symlink or blocking on special files.
pub const readRegularFile = bounded_read.readAbsolute;

test {
    _ = @import("bounded_read.zig");
    _ = @import("wildmatch.zig");
    _ = @import("ignore.zig");
    _ = @import("sources.zig");
    _ = @import("git_index.zig");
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

test "indexHasGitlink returns null when missing, false when plain, and true for gitlinks or unreadable indexes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const git_index = @import("git_index.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");

    try std.testing.expectEqual(@as(?bool, null), try indexHasGitlink(arena, root));

    const plain = try git_index.buildForTest(arena, 2, .sha1, &.{.{ .path = "a.txt" }}, "");
    try writeTestFile(tmp.dir, "index", plain);
    try std.testing.expectEqual(@as(?bool, false), try indexHasGitlink(arena, root));

    const linked = try git_index.buildForTest(arena, 2, .sha1, &.{.{ .path = "lib", .mode = 0o160000 }}, "");
    try writeTestFile(tmp.dir, "index", linked);
    try std.testing.expectEqual(@as(?bool, true), try indexHasGitlink(arena, root));

    const split = try git_index.buildForTest(arena, 2, .sha1, &.{.{ .path = "a.txt" }}, "link\x00\x00\x00\x00");
    try writeTestFile(tmp.dir, "index", split);
    try std.testing.expectEqual(@as(?bool, true), try indexHasGitlink(arena, root));

    try writeTestFile(tmp.dir, "index", "corrupt");
    try std.testing.expectEqual(@as(?bool, true), try indexHasGitlink(arena, root));

    try writeTestFile(tmp.dir, "target", plain);
    try tmp.dir.deleteFile(std.testing.io, "index");
    try tmp.dir.symLink(std.testing.io, "target", "index", .{});
    try std.testing.expectEqual(@as(?bool, true), try indexHasGitlink(arena, root));
}
