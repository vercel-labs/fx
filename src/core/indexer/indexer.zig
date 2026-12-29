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

/// Reads `core.excludesFile` and `.git/info/exclude` for a remote run, keeping repository
/// config, relative or workspace-local `core.excludesFile`, and `.git/info/exclude` strictly
/// inside `workspace_root` without following symlinks. Read only; bytes belong to `arena`.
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
        if (bounded_read.containedRelative(root, path)) |rel| {
            const out = try bounded_read.readContainedRel(arena, root_dir, rel, cap);
            if (!recordIgnoreSource(.excludes_file, .contained, out, &result.excludes_file))
                return finishIgnoreFiles(fail, .excludes_file_unavailable);
        } else {
            const nul = std.mem.findScalar(u8, path, 0) != null;
            const pfx = root.len > 1 and std.mem.startsWith(u8, path, root) and
                (path.len == root.len or path[root.len] == '/');
            const can_follow = settings.excludes_file_follows_symlinks and !nul and !pfx and blk: {
                if (!std.Io.Dir.path.isAbsolute(path)) break :blk true;
                // Lexical only; does not resolve external symlink, case, or firmlink aliases of a user path.
                const res = try std.Io.Dir.path.resolveAlloc(arena, &.{path});
                break :blk !std.mem.eql(u8, res, root) and bounded_read.containedRelative(root, res) == null;
            };
            if (!can_follow) {
                traceIgnoreSource(.excludes_file, .contained, .unavailable);
                return finishIgnoreFiles(fail, .excludes_file_unavailable);
            }
            const out = try bounded_read.readUserAbsolute(arena, path, cap);
            if (!recordIgnoreSource(.excludes_file, .user_follow, out, &result.excludes_file))
                return finishIgnoreFiles(fail, .excludes_file_unavailable);
        }
    }
    const info_out = try bounded_read.readContainedRel(arena, common_dir, "info/exclude", cap);
    if (!recordIgnoreSource(.info_exclude, .contained, info_out, &result.info_exclude))
        return finishIgnoreFiles(fail, .info_exclude_unavailable);
    return finishIgnoreFiles(result, .ok);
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

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
const TestEnvMap = std.meta.Child(@typeInfo(@TypeOf(io_mod.setEnvironMap)).@"fn".param_types[0].?);
const IgnoreEv = enum { gd, gu, dl, du, cf, cu, xm, xf, xl, xu, il, im, iu };
const ignore_ev_text = [_][]const u8{
    "git_dir policy=contained outcome=loaded",           "git_dir policy=contained outcome=unavailable",
    "common_dir policy=contained outcome=loaded",        "common_dir policy=contained outcome=unavailable",
    "config policy=contained outcome=loaded",            "config policy=contained outcome=unavailable",
    "excludes_file policy=user_follow outcome=missing",  "excludes_file policy=user_follow outcome=loaded",
    "excludes_file policy=contained outcome=loaded",     "excludes_file policy=contained outcome=unavailable",
    "info_exclude policy=contained outcome=loaded",      "info_exclude policy=contained outcome=missing",
    "info_exclude policy=contained outcome=unavailable",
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
    for ([_][]const u8{ "@R/lf", "@R/a/../lf", "lf", "~/../repo/lf" }) |ex| {
        try runIgnoreCase(.{ .scope = .global, .ex = ex }, &.{ .gd, .cf, .xu }, .excludes_file_unavailable, bad);
    }
    try runIgnoreCase(.{ .scope = .system, .ex = "lf" }, &.{ .gd, .cf, .xu }, .excludes_file_unavailable, bad);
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
}

test "ignoreFiles fixed-seed randomized paths stay contained" {
    const pjoin = std.Io.Dir.path.join;
    const find = std.mem.find;
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var fx = try IgnoreFx.init(a);
    defer fx.deinit();
    const repo, const gcfg = .{ try pjoin(a, &.{ fx.root, "repo" }), try pjoin(a, &.{ fx.root, "g.cfg" }) };
    const out_d = try pjoin(a, &.{ fx.root, "out/" });
    const toks = [_][]const u8{ "", ".", "./", "..", "../out/s", "ok", "a", "b", "lf", "ld", "/", "~/", out_d };
    var prng = std.Random.DefaultPrng.init(0x243f6a8885a308d3);
    const rng = prng.random();
    for (0..256) |_| {
        var rb: [256]u8 = undefined;
        var w = std.Io.Writer.fixed(&rb);
        for (0..rng.intRangeAtMost(usize, 1, 3)) |_| try w.writeAll(toks[rng.uintLessThan(usize, toks.len)]);
        const raw = w.buffered();
        const glob = raw.len > 0 and raw[0] != '/' and !std.mem.startsWith(u8, raw, "~/") and rng.boolean();
        const ln = try a.print("[core]\nexcludesfile = {s}\n", .{raw});
        try writeTestFile(fx.tmp.dir, "repo/.git/config", if (glob) "" else ln);
        try writeTestFile(fx.tmp.dir, "g.cfg", if (glob) ln else "");
        try fx.env.put("GIT_CONFIG_GLOBAL", if (glob) gcfg else "/dev/null");
        const got, const ev = try fx.call(a, repo);
        for ([_]?[]const u8{ got.excludes_file, got.info_exclude }) |m| {
            if (m) |p| try std.testing.expect(find(u8, p, "SENTINEL_OUT") == null);
        }
        try std.testing.expectEqualDeep(classifyIgnoreFuzz(raw), got);
        const trim = std.mem.trimEnd(u8, ev, "\n");
        const last = if (std.mem.findScalarLast(u8, trim, '\n')) |i| trim[i + 1 ..] else trim;
        const out_s: []const u8 = if (got.unavailable) "unavailable" else "ok";
        const head = try a.print("event=ignore_files_resolved schema=1 outcome={s} reason=", .{out_s});
        const tail_fmt = " excludes_loaded={} info_loaded={}";
        const tail = try a.print(tail_fmt, .{ got.excludes_file != null, got.info_exclude != null });
        try std.testing.expect(std.mem.startsWith(u8, last, head) and std.mem.endsWith(u8, last, tail));
        if (find(u8, ev, "source=config")) |ci| try std.testing.expect((find(u8, ev, "source=git_dir") orelse ci) < ci);
        try std.testing.expect(find(u8, ev, "policy=user_follow") == null);
        try std.testing.expect(find(u8, ev, "policy=uncontained") == null);
    }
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
