//! Locates the git repository that contains a workspace root the way git's
//! discovery does, reading only data: `.git` directories, `.git` files with a
//! `gitdir:` pointer (linked worktrees and submodules), and `commondir`.

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const bounded_read = @import("bounded_read.zig");

const Allocator = std.mem.Allocator;

const max_metadata_bytes: usize = 4096;

pub const Layout = struct {
    /// Absolute directory holding `.git`; repository paths are relative to it.
    worktree_root: []const u8,
    /// Absolute per-worktree git directory, holding `HEAD` and `index`.
    git_dir: []const u8,
    /// Absolute shared git directory, holding `config` and `info/exclude`.
    common_dir: []const u8,
    /// Workspace root relative to `worktree_root`: empty, or `a/b` without
    /// a leading or trailing slash.
    prefix: []const u8,
};

const DiscoverError = error{ OutOfMemory, InvalidGitFile };

/// Returns the innermost repository containing the absolute directory
/// `start`, or null when there is none. All memory belongs to `arena`. As in
/// git, a `.git` file that is not a valid `gitdir:` pointer is an error, and a
/// `.git` directory that is not a git directory is skipped.
pub fn discover(arena: Allocator, start: []const u8) DiscoverError!?Layout {
    std.debug.assert(std.Io.Dir.path.isAbsolute(start));
    const normalized = io_mod.realpathAlloc(arena, start) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    var candidate: []const u8 = normalized;
    while (true) {
        if (try layoutAt(arena, candidate)) |found| {
            const prefix = if (found.worktree_root.len == normalized.len)
                ""
            else if (std.mem.eql(u8, found.worktree_root, "/"))
                normalized[1..]
            else
                normalized[found.worktree_root.len + 1 ..];
            return .{
                .worktree_root = found.worktree_root,
                .git_dir = found.git_dir,
                .common_dir = found.common_dir,
                .prefix = prefix,
            };
        }
        const parent = std.Io.Dir.path.dirname(candidate) orelse return null;
        if (std.mem.eql(u8, parent, candidate)) return null;
        candidate = parent;
    }
}

const NestedRepo = enum { none, repository, invalid };

/// Classifies whether the absolute directory `dir` holds a repository of its
/// own, distinguishing a malformed `.git` file so fail-closed callers do not
/// ignore it.
pub fn nestedRepository(arena: Allocator, dir: []const u8) Allocator.Error!NestedRepo {
    const found = layoutAt(arena, dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidGitFile => return .invalid,
    };
    return if (found != null) .repository else .none;
}

/// Whether the absolute directory `dir` holds a repository of its own, as
/// git's is_nonbare_repository_dir decides: a `.git` git directory or a valid
/// `gitdir:` file. An invalid `.git` file does not count.
pub fn hasOwnRepository(arena: Allocator, dir: []const u8) Allocator.Error!bool {
    return (try nestedRepository(arena, dir)) == .repository;
}

fn layoutAt(arena: Allocator, dir: []const u8) DiscoverError!?Layout {
    const dot_git = try std.Io.Dir.path.join(arena, &.{ dir, ".git" });
    const stat = std.Io.Dir.cwd().statFile(io_mod.getIo(), dot_git, .{ .follow_symlinks = true }) catch return null;
    switch (stat.kind) {
        .directory => {
            const dirs = try gitDirs(arena, dot_git) orelse return null;
            return .{ .worktree_root = dir, .git_dir = dirs.git_dir, .common_dir = dirs.common_dir, .prefix = "" };
        },
        .file => {
            const target = try readGitFile(arena, dir, dot_git) orelse return error.InvalidGitFile;
            const dirs = try gitDirs(arena, target) orelse return error.InvalidGitFile;
            return .{ .worktree_root = dir, .git_dir = dirs.git_dir, .common_dir = dirs.common_dir, .prefix = "" };
        },
        else => return null,
    }
}

fn resolveDiskPath(arena: Allocator, base: []const u8, raw: []const u8) Allocator.Error!?[]const u8 {
    const joined = try io_mod.joinWithoutCollapsing(arena, base, raw);
    return io_mod.realpathAlloc(arena, joined) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

/// git's read_gitfile: `gitdir: <path>`, relative to the `.git` file's
/// directory.
fn readGitFile(arena: Allocator, dir: []const u8, dot_git: []const u8) Allocator.Error!?[]const u8 {
    const content = switch (try bounded_read.readAbsolute(arena, dot_git, max_metadata_bytes)) {
        .content => |bytes| bytes,
        .missing, .unavailable => return null,
    };
    const prefix = "gitdir: ";
    if (!std.mem.startsWith(u8, content, prefix)) return null;
    const raw = std.mem.trimEnd(u8, content[prefix.len..], " \t\r\n");
    if (raw.len == 0 or std.mem.findScalar(u8, raw, 0) != null) return null;
    return resolveDiskPath(arena, dir, raw);
}

const GitDirs = struct { git_dir: []const u8, common_dir: []const u8 };

/// git's is_git_directory: a valid `HEAD` in the git directory, and `objects`
/// and `refs` directories in the common directory, which `commondir` may
/// relocate. Discovery must accept exactly the directories git accepts, or git
/// would walk past one fx stopped at and use another repository's config. A
/// symlinked `HEAD`, which git accepts when it points into `refs/`, is
/// rejected here; safe git then refuses because git and fx disagree.
fn gitDirs(arena: Allocator, git_dir: []const u8) Allocator.Error!?GitDirs {
    var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), git_dir, .{}) catch return null;
    defer dir.close(io_mod.getIo());
    const head = switch (try bounded_read.readAt(arena, dir, "HEAD", max_metadata_bytes)) {
        .content => |bytes| bytes,
        .missing, .unavailable => return null,
    };
    if (!validHead(head[0..@min(head.len, max_head_bytes)])) return null;
    const common_dir = switch (try bounded_read.readAt(arena, dir, "commondir", max_metadata_bytes)) {
        .content => |bytes| blk: {
            const raw = std.mem.trimEnd(u8, bytes, " \t\r\n");
            if (raw.len == 0 or std.mem.findScalar(u8, raw, 0) != null) return null;
            break :blk try resolveDiskPath(arena, git_dir, raw) orelse return null;
        },
        .missing => git_dir,
        .unavailable => return null,
    };
    for ([_][]const u8{ "objects", "refs" }) |name| {
        const path = try std.Io.Dir.path.join(arena, &.{ common_dir, name });
        const stat = std.Io.Dir.cwd().statFile(io_mod.getIo(), path, .{ .follow_symlinks = true }) catch return null;
        if (stat.kind != .directory) return null;
    }
    return .{ .git_dir = git_dir, .common_dir = common_dir };
}

/// git reads at most 255 bytes of `HEAD` when validating it.
const max_head_bytes: usize = 255;

/// git's validate_headref for a regular file: a symbolic ref into `refs/`,
/// or a detached object id in either hash format.
fn validHead(content: []const u8) bool {
    if (content.len < 4) return false;
    if (std.mem.startsWith(u8, content, "ref:")) {
        const target = std.mem.trimStart(u8, content["ref:".len..], " \t\r\n\x0b\x0c");
        if (std.mem.startsWith(u8, target, "refs/")) return true;
    }
    return hexPrefix(content, 40) or hexPrefix(content, 64);
}

fn hexPrefix(content: []const u8, len: usize) bool {
    if (content.len < len) return false;
    for (content[0..len]) |byte| if (!std.ascii.isHex(byte)) return false;
    return true;
}

/// Returns the branch `HEAD` points at (`refs/heads/<name>`), or null when
/// detached or unreadable. Memory belongs to `arena`.
pub fn currentBranch(arena: Allocator, layout: Layout) Allocator.Error!?[]const u8 {
    const head_path = try std.Io.Dir.path.join(arena, &.{ layout.git_dir, "HEAD" });
    const content = switch (try bounded_read.readAbsolute(arena, head_path, max_metadata_bytes)) {
        .content => |bytes| bytes,
        .missing, .unavailable => return null,
    };
    const prefix = "ref: refs/heads/";
    const trimmed = std.mem.trim(u8, content, " \t\r\n");
    if (!std.mem.startsWith(u8, trimmed, prefix) or trimmed.len == prefix.len) return null;
    return trimmed[prefix.len..];
}

fn writeTestFile(dir: std.Io.Dir, path: []const u8, content: []const u8) !void {
    if (std.Io.Dir.path.dirname(path)) |parent| try dir.createDirPath(std.testing.io, parent);
    try dir.writeFile(std.testing.io, .{ .sub_path = path, .data = content });
}

fn makeTestRepo(dir: std.Io.Dir, git_dir: []const u8) !void {
    const head = try std.Io.Dir.path.join(std.testing.allocator, &.{ git_dir, "HEAD" });
    defer std.testing.allocator.free(head);
    try writeTestFile(dir, head, "ref: refs/heads/main\n");
    for ([_][]const u8{ "objects", "refs" }) |name| {
        const path = try std.Io.Dir.path.join(std.testing.allocator, &.{ git_dir, name });
        defer std.testing.allocator.free(path);
        try dir.createDirPath(std.testing.io, path);
    }
}

test "layout discovery finds the innermost repository and the workspace prefix" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try makeTestRepo(tmp.dir, "repo/.git");
    try tmp.dir.createDirPath(std.testing.io, "repo/a/b");
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");

    const start = try std.Io.Dir.path.join(arena, &.{ root, "repo/a/b" });
    const found = (try discover(arena, start)).?;
    try std.testing.expectEqualStrings(try std.Io.Dir.path.join(arena, &.{ root, "repo" }), found.worktree_root);
    try std.testing.expectEqualStrings(try std.Io.Dir.path.join(arena, &.{ root, "repo/.git" }), found.git_dir);
    try std.testing.expectEqualStrings(found.git_dir, found.common_dir);
    try std.testing.expectEqualStrings("a/b", found.prefix);
    try std.testing.expectEqualStrings("main", (try currentBranch(arena, found)).?);

    const at_root = (try discover(arena, try std.Io.Dir.path.join(arena, &.{ root, "repo/" }))).?;
    try std.testing.expectEqualStrings("", at_root.prefix);
}

test "layout discovery follows gitdir files and commondir for linked worktrees" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try makeTestRepo(tmp.dir, "main/.git");
    try writeTestFile(tmp.dir, "main/.git/worktrees/wt/HEAD", "ref: refs/heads/feature/x\n");
    try writeTestFile(tmp.dir, "main/.git/worktrees/wt/commondir", "../..\n");
    try writeTestFile(tmp.dir, "wt/.git", "gitdir: ../main/.git/worktrees/wt\n");
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");

    const found = (try discover(arena, try std.Io.Dir.path.join(arena, &.{ root, "wt" }))).?;
    try std.testing.expectEqualStrings(try std.Io.Dir.path.join(arena, &.{ root, "wt" }), found.worktree_root);
    try std.testing.expectEqualStrings(try std.Io.Dir.path.join(arena, &.{ root, "main/.git/worktrees/wt" }), found.git_dir);
    try std.testing.expectEqualStrings(try std.Io.Dir.path.join(arena, &.{ root, "main/.git" }), found.common_dir);
    try std.testing.expectEqualStrings("feature/x", (try currentBranch(arena, found)).?);
}

test "layout discovery rejects bad gitdir files and skips non-git .git directories" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestFile(tmp.dir, "bad/.git", "not a pointer\n");
    try writeTestFile(tmp.dir, "dangling/.git", "gitdir: ./missing\n");
    try makeTestRepo(tmp.dir, "outer/.git");
    try tmp.dir.createDirPath(std.testing.io, "outer/inner/.git");
    try tmp.dir.createDirPath(std.testing.io, "plain/sub");
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");

    try std.testing.expectError(error.InvalidGitFile, discover(arena, try std.Io.Dir.path.join(arena, &.{ root, "bad" })));
    try std.testing.expectError(error.InvalidGitFile, discover(arena, try std.Io.Dir.path.join(arena, &.{ root, "dangling" })));
    const outer = (try discover(arena, try std.Io.Dir.path.join(arena, &.{ root, "outer/inner" }))).?;
    try std.testing.expectEqualStrings(try std.Io.Dir.path.join(arena, &.{ root, "outer" }), outer.worktree_root);
    try std.testing.expectEqualStrings("inner", outer.prefix);
    // The test directory may itself sit inside a checkout, so only require
    // that discovery does not stop inside it.
    if (try discover(arena, try std.Io.Dir.path.join(arena, &.{ root, "plain/sub" }))) |enclosing| {
        try std.testing.expect(!std.mem.startsWith(u8, enclosing.worktree_root, root));
    }
}

test "layout discovery accepts exactly the git directories git accepts" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try makeTestRepo(tmp.dir, "outer/.git");
    // Without `refs`, git skips the inner directory and uses the outer one.
    try writeTestFile(tmp.dir, "outer/no-refs/.git/HEAD", "ref: refs/heads/main\n");
    try tmp.dir.createDirPath(std.testing.io, "outer/no-refs/.git/objects");
    try makeTestRepo(tmp.dir, "outer/bad-head/.git");
    try writeTestFile(tmp.dir, "outer/bad-head/.git/HEAD", "ref: heads/main\n");
    try makeTestRepo(tmp.dir, "outer/detached/.git");
    try writeTestFile(tmp.dir, "outer/detached/.git/HEAD", "0123456789abcdef0123456789abcdef01234567\n");
    try makeTestRepo(tmp.dir, "outer/spaced/.git");
    try writeTestFile(tmp.dir, "outer/spaced/.git/HEAD", "ref:\t refs/heads/main\n");
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");

    const cases = [_]struct { start: []const u8, worktree: []const u8 }{
        .{ .start = "outer/no-refs", .worktree = "outer" },
        .{ .start = "outer/bad-head", .worktree = "outer" },
        .{ .start = "outer/detached", .worktree = "outer/detached" },
        .{ .start = "outer/spaced", .worktree = "outer/spaced" },
    };
    for (cases) |case| {
        const found = (try discover(arena, try std.Io.Dir.path.join(arena, &.{ root, case.start }))).?;
        try std.testing.expectEqualStrings(try std.Io.Dir.path.join(arena, &.{ root, case.worktree }), found.worktree_root);
    }
}

test "git config null byte rejected in gitdir and commondir" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try makeTestRepo(tmp.dir, "main/.git");
    try writeTestFile(tmp.dir, "wt/.git", "gitdir: ../main/.git\x00ignored\n");
    try writeTestFile(tmp.dir, "main/.git/worktrees/wt2/HEAD", "ref: refs/heads/main\n");
    try writeTestFile(tmp.dir, "main/.git/worktrees/wt2/commondir", "../..\x00ignored\n");
    try writeTestFile(tmp.dir, "wt2/.git", "gitdir: ../main/.git/worktrees/wt2\n");
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");

    const wt_dir = try std.Io.Dir.path.join(arena, &.{ root, "wt" });
    const wt_dot_git = try std.Io.Dir.path.join(arena, &.{ wt_dir, ".git" });
    try std.testing.expectEqual(@as(?[]const u8, null), try readGitFile(arena, wt_dir, wt_dot_git));
    try std.testing.expectError(error.InvalidGitFile, discover(arena, wt_dir));
    try std.testing.expectError(error.InvalidGitFile, discover(arena, try std.Io.Dir.path.join(arena, &.{ root, "wt2" })));
}

test "layout discovery resolves symlinks before parent segments in gitdir, commondir, and start" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(std.testing.io, "a/b");
    try tmp.dir.createDirPath(std.testing.io, "a/sub");
    try tmp.dir.createDirPath(std.testing.io, "repo/sub");
    try makeTestRepo(tmp.dir, "a/real_git");
    try writeTestFile(tmp.dir, "a/real_git/HEAD", "ref: refs/heads/target\n");
    try makeTestRepo(tmp.dir, "repo/real_git");
    try writeTestFile(tmp.dir, "repo/real_git/HEAD", "ref: refs/heads/lexical\n");
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    const ab = try std.Io.Dir.path.join(arena, &.{ root, "a/b" });
    const real_git = try std.Io.Dir.path.join(arena, &.{ root, "a/real_git" });
    try tmp.dir.symLink(std.testing.io, ab, "repo/link", .{ .is_directory = true });

    // Relative gitdir: symlink must resolve before `..`.
    try writeTestFile(tmp.dir, "repo/.git", "gitdir: link/../real_git\n");
    const rel = (try discover(arena, try std.Io.Dir.path.join(arena, &.{ root, "repo" }))).?;
    try std.testing.expectEqualStrings(real_git, rel.git_dir);
    try std.testing.expectEqualStrings(real_git, rel.common_dir);
    try std.testing.expectEqualStrings("target", (try currentBranch(arena, rel)).?);

    // Absolute gitdir containing a symlink followed by `..`.
    try writeTestFile(tmp.dir, "repo_abs/.git", try arena.print("gitdir: {s}/repo/link/../real_git\n", .{root}));
    const abs = (try discover(arena, try std.Io.Dir.path.join(arena, &.{ root, "repo_abs" }))).?;
    try std.testing.expectEqualStrings(real_git, abs.git_dir);
    try std.testing.expectEqualStrings(real_git, abs.common_dir);

    // Relative commondir containing a symlink followed by `..`.
    try makeTestRepo(tmp.dir, "a/real_common");
    try makeTestRepo(tmp.dir, "wt_git/real_common");
    try writeTestFile(tmp.dir, "wt_git/HEAD", "ref: refs/heads/wt-branch\n");
    try tmp.dir.symLink(std.testing.io, ab, "wt_git/clink", .{ .is_directory = true });
    try writeTestFile(tmp.dir, "wt_git/commondir", "clink/../real_common\n");
    try writeTestFile(tmp.dir, "wt/.git", "gitdir: ../wt_git\n");
    const real_common = try std.Io.Dir.path.join(arena, &.{ root, "a/real_common" });
    const wt = (try discover(arena, try std.Io.Dir.path.join(arena, &.{ root, "wt" }))).?;
    try std.testing.expectEqualStrings(try std.Io.Dir.path.join(arena, &.{ root, "wt_git" }), wt.git_dir);
    try std.testing.expectEqualStrings(real_common, wt.common_dir);

    // Symlinked `.git` directory keeps its `.git` basename while commondir resolves canonically.
    try tmp.dir.createDirPath(std.testing.io, "sym_repo");
    try tmp.dir.symLink(std.testing.io, "../wt_git", "sym_repo/.git", .{ .is_directory = true });
    const sym_dot_git = try std.Io.Dir.path.join(arena, &.{ root, "sym_repo/.git" });
    const sym = (try discover(arena, try std.Io.Dir.path.join(arena, &.{ root, "sym_repo" }))).?;
    try std.testing.expectEqualStrings(sym_dot_git, sym.git_dir);
    try std.testing.expectEqualStrings(real_common, sym.common_dir);

    // Start directory containing a symlink followed by `..` follows disk layout.
    try makeTestRepo(tmp.dir, "a/.git");
    const via_start = (try discover(arena, try std.Io.Dir.path.join(arena, &.{ root, "repo/link/../sub" }))).?;
    try std.testing.expectEqualStrings(try std.Io.Dir.path.join(arena, &.{ root, "a" }), via_start.worktree_root);
    try std.testing.expectEqualStrings("sub", via_start.prefix);

    // Dangling gitdir, dangling commondir, and nonexistent start.
    try writeTestFile(tmp.dir, "dang_gd/.git", "gitdir: ../repo/link/../missing\n");
    try std.testing.expectError(error.InvalidGitFile, discover(arena, try std.Io.Dir.path.join(arena, &.{ root, "dang_gd" })));
    try writeTestFile(tmp.dir, "dang_wt_git/HEAD", "ref: refs/heads/main\n");
    try tmp.dir.symLink(std.testing.io, ab, "dang_wt_git/clink", .{ .is_directory = true });
    try writeTestFile(tmp.dir, "dang_wt_git/commondir", "clink/../missing\n");
    try writeTestFile(tmp.dir, "dang_wt/.git", "gitdir: ../dang_wt_git\n");
    try std.testing.expectError(error.InvalidGitFile, discover(arena, try std.Io.Dir.path.join(arena, &.{ root, "dang_wt" })));
    try std.testing.expectEqual(@as(?Layout, null), try discover(arena, try std.Io.Dir.path.join(arena, &.{ root, "repo/link/../no_such_dir" })));
}

test "layout discovery seeded fuzz resolves randomized symlink and parent paths" {
    const seed: u64 = 0x2026_1229;
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(std.testing.io, "deep/x/y");
    try tmp.dir.createDirPath(std.testing.io, "alt/p/q");
    try tmp.dir.createDirPath(std.testing.io, "ws/nest");
    try makeTestRepo(tmp.dir, "deep/real_gd");
    try makeTestRepo(tmp.dir, "deep/x/real_cm");
    try makeTestRepo(tmp.dir, "alt/real_gd");
    try makeTestRepo(tmp.dir, "alt/p/real_cm");
    try makeTestRepo(tmp.dir, "deep/real_gd/real_cm");
    try makeTestRepo(tmp.dir, "alt/real_gd/real_cm");
    try makeTestRepo(tmp.dir, "real_gd");
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    try tmp.dir.symLink(std.testing.io, try std.Io.Dir.path.join(arena, &.{ root, "deep/x/y" }), "ws/to_deep", .{ .is_directory = true });
    try tmp.dir.symLink(std.testing.io, try std.Io.Dir.path.join(arena, &.{ root, "alt/p/q" }), "ws/to_alt", .{ .is_directory = true });
    try tmp.dir.symLink(std.testing.io, try std.Io.Dir.path.join(arena, &.{ root, "deep/x/y" }), "deep/real_gd/c_deep", .{ .is_directory = true });
    try tmp.dir.symLink(std.testing.io, try std.Io.Dir.path.join(arena, &.{ root, "alt/p/q" }), "deep/real_gd/c_alt", .{ .is_directory = true });
    try tmp.dir.symLink(std.testing.io, try std.Io.Dir.path.join(arena, &.{ root, "deep/x/y" }), "alt/real_gd/c_deep", .{ .is_directory = true });
    try tmp.dir.symLink(std.testing.io, try std.Io.Dir.path.join(arena, &.{ root, "alt/p/q" }), "alt/real_gd/c_alt", .{ .is_directory = true });

    const ws_dir = try std.Io.Dir.path.join(arena, &.{ root, "ws" });
    const gd_paths = [_]struct { rel: []const u8, want: ?[]const u8 }{
        .{ .rel = "to_deep/../../real_gd", .want = try std.Io.Dir.path.join(arena, &.{ root, "deep/real_gd" }) },
        .{ .rel = "to_alt/../../real_gd", .want = try std.Io.Dir.path.join(arena, &.{ root, "alt/real_gd" }) },
        .{ .rel = "nest/../to_deep/../../real_gd", .want = try std.Io.Dir.path.join(arena, &.{ root, "deep/real_gd" }) },
        .{ .rel = "to_deep/../../missing_gd", .want = null },
    };
    const cm_paths = [_]struct { rel: []const u8, want: ?[]const u8 }{
        .{ .rel = "c_deep/../real_cm", .want = try std.Io.Dir.path.join(arena, &.{ root, "deep/x/real_cm" }) },
        .{ .rel = "c_alt/../real_cm", .want = try std.Io.Dir.path.join(arena, &.{ root, "alt/p/real_cm" }) },
        .{ .rel = "c_deep/../missing_cm", .want = null },
    };
    for (0..256) |_| {
        const g = gd_paths[rng.uintLessThan(usize, gd_paths.len)];
        const is_abs = rng.boolean();
        const gd_text = if (is_abs)
            try arena.print("gitdir: {s}/{s}\n", .{ ws_dir, g.rel })
        else
            try arena.print("gitdir: {s}\n", .{g.rel});
        try writeTestFile(tmp.dir, "ws/.git", gd_text);
        const use_cm = rng.boolean();
        const c = cm_paths[rng.uintLessThan(usize, cm_paths.len)];
        if (g.want) |want_gd| {
            const cm_file = try std.Io.Dir.path.join(arena, &.{ want_gd, "commondir" });
            if (use_cm) {
                const cm_text = if (rng.boolean())
                    try arena.print("{s}/{s}\n", .{ want_gd, c.rel })
                else
                    try arena.print("{s}\n", .{c.rel});
                try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = cm_file, .data = cm_text });
            } else {
                std.Io.Dir.cwd().deleteFile(std.testing.io, cm_file) catch |err| switch (err) {
                    error.FileNotFound => {},
                    else => return err,
                };
            }
        }
        const got = discover(arena, ws_dir);
        if (g.want == null or (use_cm and c.want == null)) {
            try std.testing.expectError(error.InvalidGitFile, got);
        } else {
            const found = (try got).?;
            try std.testing.expectEqualStrings(g.want.?, found.git_dir);
            try std.testing.expectEqualStrings(if (use_cm) c.want.? else g.want.?, found.common_dir);
        }
    }
}
