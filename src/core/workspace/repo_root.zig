//! Finds the Git worktree that holds a folder by reading names and small
//! metadata files only. It never runs git and never follows a symlinked
//! `.git`, so a repository's configuration cannot make it run a program and
//! a planted link cannot point it elsewhere.
//!
//! The nearest folder at or above the start whose `.git` entry exists is the
//! worktree root. That entry must be a directory or a regular file holding a
//! `gitdir:` line. Any other entry, such as a symlink, a FIFO, an unreadable
//! or oversized file, or a file without `gitdir:`, ends the walk with no
//! repository instead of looking further up.
const std = @import("std");
const io_mod = @import("../shared/io.zig");

/// A `.git` file larger than this is not a gitdir file.
pub const max_metadata_bytes: usize = 4096;

pub const Found = struct {
    /// The worktree root: the start folder or one of its ancestors, as a
    /// slice of the start path.
    root: []const u8,
    /// The repository's git directory: `<root>/.git`, or the folder a
    /// `.git` file names, resolved against `root` when relative. Owned by
    /// the allocator passed to `find`.
    git_dir: []u8,
    /// True when `<root>/.git` is a file that names `git_dir`, as in a
    /// linked worktree, and false when it is the git directory itself.
    git_file: bool = false,
};

const Resolution = union(enum) {
    missing,
    invalid,
    found: struct { git_dir: []u8, git_file: bool },
};

/// The repository a folder belongs to, as consent names it. Every worktree
/// of one repository has the same identity, and nothing else has it.
pub const Identity = union(enum) {
    /// The realpath of the repository's common git directory.
    git: []u8,
    /// The realpath of the folder itself: it is in no repository, or its
    /// `.git` file names a git directory whose back-link does not name it.
    folder: []u8,

    /// The identity as one text, `git:<path>` or `folder:<path>`, so a
    /// folder can never have the text of a common git directory. The caller
    /// owns the result.
    pub fn text(self: Identity, alloc: std.mem.Allocator) error{OutOfMemory}![]u8 {
        return switch (self) {
            .git => |path| std.mem.concat(alloc, u8, &.{ "git:", path }),
            .folder => |path| std.mem.concat(alloc, u8, &.{ "folder:", path }),
        };
    }
};

pub const IdentityError = error{ OutOfMemory, FolderUnresolved };

/// The identity of the repository that holds `start`, an existing folder.
/// A `.git` directory is its own repository. A `.git` file counts for the
/// repository of the git directory it names only when git's back-link in
/// that directory (`gitdir`) names this worktree's `.git`, so a planted or
/// copied `.git` file cannot claim another repository's consent. The path in
/// the result is owned by `alloc`.
pub fn identity(alloc: std.mem.Allocator, start: []const u8) IdentityError!Identity {
    const found = (try find(alloc, start)) orelse return folderIdentity(alloc, start);
    defer alloc.free(found.git_dir);
    if (!found.git_file) {
        return .{ .git = realpathOrNull(alloc, found.git_dir) orelse return folderIdentity(alloc, found.root) };
    }
    if (!try backLinkNamesRoot(alloc, found)) return folderIdentity(alloc, found.root);
    const common = try commonDir(alloc, found.git_dir);
    defer alloc.free(common);
    return .{ .git = realpathOrNull(alloc, common) orelse return folderIdentity(alloc, found.root) };
}

fn folderIdentity(alloc: std.mem.Allocator, folder: []const u8) IdentityError!Identity {
    return .{ .folder = realpathOrNull(alloc, folder) orelse return error.FolderUnresolved };
}

fn realpathOrNull(alloc: std.mem.Allocator, path: []const u8) ?[]u8 {
    return io_mod.realpathAlloc(alloc, path) catch null;
}

/// Whether `<git_dir>/gitdir`, which git writes in a linked worktree's git
/// directory, names the same `.git` file as `<root>/.git`. A relative
/// back-link is resolved against the git directory, as git does.
fn backLinkNamesRoot(alloc: std.mem.Allocator, found: Found) error{OutOfMemory}!bool {
    const named = (try readLinkFile(alloc, found.git_dir, "gitdir")) orelse return false;
    defer alloc.free(named);
    const dot_git = try std.Io.Dir.path.join(alloc, &.{ found.root, ".git" });
    defer alloc.free(dot_git);
    const named_real = realpathOrNull(alloc, named) orelse return false;
    defer alloc.free(named_real);
    const own_real = realpathOrNull(alloc, dot_git) orelse return false;
    defer alloc.free(own_real);
    return std.mem.eql(u8, named_real, own_real);
}

/// The common git directory of a linked worktree's git directory: the one
/// its `commondir` file names, or the git directory itself without one.
fn commonDir(alloc: std.mem.Allocator, git_dir: []const u8) error{OutOfMemory}![]u8 {
    return (try readLinkFile(alloc, git_dir, "commondir")) orelse alloc.dupe(u8, git_dir);
}

/// One line of a small metadata file in `dir`, as a path resolved against
/// `dir` when relative. Null when the file is missing, not a regular file,
/// too large, or empty.
fn readLinkFile(alloc: std.mem.Allocator, dir: []const u8, name: []const u8) error{OutOfMemory}!?[]u8 {
    const path = try std.Io.Dir.path.join(alloc, &.{ dir, name });
    defer alloc.free(path);
    const content = (try readMetadataFile(alloc, path)) orelse return null;
    defer alloc.free(content);
    const trimmed = std.mem.trim(u8, content, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (std.Io.Dir.path.isAbsolute(trimmed)) return try alloc.dupe(u8, trimmed);
    return try std.Io.Dir.path.resolveAlloc(alloc, &.{ dir, trimmed });
}

/// The worktree holding `start`, which need not exist yet: a folder a
/// mutation is about to create counts as its nearest existing ancestor's.
/// Null outside a repository or at an invalid `.git` entry.
pub fn find(alloc: std.mem.Allocator, start: []const u8) error{OutOfMemory}!?Found {
    var candidate = start;
    while (true) {
        switch (try resolveAt(alloc, candidate)) {
            .found => |git| return .{ .root = candidate, .git_dir = git.git_dir, .git_file = git.git_file },
            .invalid => return null,
            .missing => {},
        }
        const parent = std.Io.Dir.path.dirname(candidate) orelse return null;
        if (std.mem.eql(u8, parent, candidate)) return null;
        candidate = parent;
    }
}

fn resolveAt(alloc: std.mem.Allocator, candidate: []const u8) error{OutOfMemory}!Resolution {
    const dot_git = try std.Io.Dir.path.join(alloc, &.{ candidate, ".git" });
    defer alloc.free(dot_git);
    const stat = std.Io.Dir.cwd().statFile(
        io_mod.getIo(),
        dot_git,
        .{ .follow_symlinks = false },
    ) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir => .missing,
        else => .invalid,
    };
    if (stat.kind == .directory) return .{ .found = .{ .git_dir = try alloc.dupe(u8, dot_git), .git_file = false } };
    if (stat.kind != .file or stat.size > max_metadata_bytes) return .invalid;

    const content = try readMetadataFile(alloc, dot_git) orelse return .invalid;
    defer alloc.free(content);
    const trimmed = std.mem.trim(u8, content, " \t\r\n");
    const prefix = "gitdir:";
    if (!std.mem.startsWith(u8, trimmed, prefix)) return .invalid;
    const raw = std.mem.trim(u8, trimmed[prefix.len..], " \t\r\n");
    if (raw.len == 0) return .invalid;
    const git_dir = if (std.Io.Dir.path.isAbsolute(raw))
        try alloc.dupe(u8, raw)
    else
        try std.Io.Dir.path.resolveAlloc(alloc, &.{ candidate, raw });
    return .{ .found = .{ .git_dir = git_dir, .git_file = true } };
}

fn readMetadataFile(alloc: std.mem.Allocator, path: []const u8) error{OutOfMemory}!?[]u8 {
    var file = io_mod.openExistingReadOnlyRegularFile(
        std.Io.Dir.cwd(),
        path,
        .no_follow,
    ) catch return null;
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, max_metadata_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

fn writeTestFile(dir: std.Io.Dir, path: []const u8, content: []const u8) !void {
    if (std.Io.Dir.path.dirname(path)) |parent| try dir.createDirPath(std.testing.io, parent);
    var file = try dir.createFile(std.testing.io, path, .{ .truncate = true });
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, content);
}

fn expectRoot(base: []const u8, sub: []const u8, want: ?[]const u8) !void {
    const alloc = std.testing.allocator;
    const start = try std.Io.Dir.path.join(alloc, &.{ base, sub });
    defer alloc.free(start);
    const found = try find(alloc, start);
    defer if (found) |value| alloc.free(value.git_dir);
    if (want) |rel| {
        const expected = try std.Io.Dir.path.join(alloc, &.{ base, rel });
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, found.?.root);
    } else {
        // The temporary folder may itself sit inside a repository; only a
        // root inside it would be wrong.
        if (found) |value| try std.testing.expect(!std.mem.startsWith(u8, value.root, base));
    }
}

test "the nearest folder with a .git directory or gitdir file is the worktree root" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "repo/.git");
    try tmp.dir.createDirPath(std.testing.io, "repo/src");
    try tmp.dir.createDirPath(std.testing.io, "repo/nested/.git");
    try tmp.dir.createDirPath(std.testing.io, "plain");
    try tmp.dir.createDirPath(std.testing.io, "linked/src");
    try writeTestFile(tmp.dir, "linked/.git", "gitdir: ../repo/.git\n");
    const base = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(base);

    try expectRoot(base, "repo", "repo");
    try expectRoot(base, "repo/src", "repo");
    // A folder a mutation is about to create counts as its parent's.
    try expectRoot(base, "repo/src/new/deeper", "repo");
    try expectRoot(base, "repo/nested/x", "repo/nested");
    try expectRoot(base, "plain", null);
    try expectRoot(base, "linked/src", "linked");

    const start = try std.Io.Dir.path.join(std.testing.allocator, &.{ base, "linked/src" });
    defer std.testing.allocator.free(start);
    const found = (try find(std.testing.allocator, start)).?;
    defer std.testing.allocator.free(found.git_dir);
    const expected = try std.Io.Dir.path.join(std.testing.allocator, &.{ base, "repo/.git" });
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, found.git_dir);
}

test "a symlinked, malformed, or oversized .git ends the walk with no repository" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "outer/.git");
    try tmp.dir.createDirPath(std.testing.io, "outer/link/src");
    try tmp.dir.symLink(std.testing.io, "../.git", "outer/link/.git", .{ .is_directory = true });
    try tmp.dir.createDirPath(std.testing.io, "outer/junk/src");
    try writeTestFile(tmp.dir, "outer/junk/.git", "not a gitdir line\n");
    try tmp.dir.createDirPath(std.testing.io, "outer/huge/src");
    const huge = try std.testing.allocator.alloc(u8, max_metadata_bytes + 1);
    defer std.testing.allocator.free(huge);
    @memset(huge, 'x');
    try writeTestFile(tmp.dir, "outer/huge/.git", huge);
    const base = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(base);

    // Each invalid entry stops the walk rather than reaching `outer`.
    try expectRoot(base, "outer/link/src", null);
    try expectRoot(base, "outer/junk/src", null);
    try expectRoot(base, "outer/huge/src", null);
    try expectRoot(base, "outer", "outer");
}

fn expectIdentity(start: []const u8, want: []const u8) !void {
    const alloc = std.testing.allocator;
    const found = try identity(alloc, start);
    const path = switch (found) {
        .git, .folder => |value| value,
    };
    defer alloc.free(path);
    const got = try found.text(alloc);
    defer alloc.free(got);
    try std.testing.expectEqualStrings(want, got);
}

/// A main worktree `main` and a linked worktree `wt1` as `git worktree add`
/// writes them: `wt1/.git` names `main/.git/worktrees/wt1`, which holds the
/// back-link `gitdir` and `commondir`.
fn writeLinkedWorktree(dir: std.Io.Dir, base: []const u8, back_link: []const u8) !void {
    try dir.createDirPath(std.testing.io, "main/.git/worktrees/wt1");
    try dir.createDirPath(std.testing.io, "wt1/src");
    const git_dir = try std.Io.Dir.path.join(std.testing.allocator, &.{ base, "main/.git/worktrees/wt1" });
    defer std.testing.allocator.free(git_dir);
    const git_line = try std.mem.concat(std.testing.allocator, u8, &.{ "gitdir: ", git_dir, "\n" });
    defer std.testing.allocator.free(git_line);
    try writeTestFile(dir, "wt1/.git", git_line);
    try writeTestFile(dir, "main/.git/worktrees/wt1/gitdir", back_link);
    try writeTestFile(dir, "main/.git/worktrees/wt1/commondir", "../..\n");
}

test "every worktree of a repository has the identity of its common git directory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(base);
    const back_link = try std.mem.concat(std.testing.allocator, u8, &.{ base, "/wt1/.git\n" });
    defer std.testing.allocator.free(back_link);
    try writeLinkedWorktree(tmp.dir, base, back_link);

    const want = try std.mem.concat(std.testing.allocator, u8, &.{ "git:", base, "/main/.git" });
    defer std.testing.allocator.free(want);
    const main_root = try std.Io.Dir.path.join(std.testing.allocator, &.{ base, "main" });
    defer std.testing.allocator.free(main_root);
    const linked_src = try std.Io.Dir.path.join(std.testing.allocator, &.{ base, "wt1/src" });
    defer std.testing.allocator.free(linked_src);
    try expectIdentity(main_root, want);
    try expectIdentity(linked_src, want);
}

test "a back-link git wrote relative to the git directory names the worktree too" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(base);
    try writeLinkedWorktree(tmp.dir, base, "../../../../wt1/.git\n");

    const want = try std.mem.concat(std.testing.allocator, u8, &.{ "git:", base, "/main/.git" });
    defer std.testing.allocator.free(want);
    const linked = try std.Io.Dir.path.join(std.testing.allocator, &.{ base, "wt1" });
    defer std.testing.allocator.free(linked);
    try expectIdentity(linked, want);
}

test "a .git file whose git directory does not link back is its own folder, not the repository it claims" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(base);
    const back_link = try std.mem.concat(std.testing.allocator, u8, &.{ base, "/wt1/.git\n" });
    defer std.testing.allocator.free(back_link);
    try writeLinkedWorktree(tmp.dir, base, back_link);

    // A planted folder that copies wt1's .git file: the back-link names wt1.
    try tmp.dir.createDirPath(std.testing.io, "main/planted");
    const git_line = try tmp.dir.readFileAlloc(std.testing.io, "wt1/.git", std.testing.allocator, .limited(max_metadata_bytes));
    defer std.testing.allocator.free(git_line);
    try writeTestFile(tmp.dir, "main/planted/.git", git_line);
    // A folder whose .git file names the main git directory, which has no back-link.
    try tmp.dir.createDirPath(std.testing.io, "claims-main");
    const main_line = try std.mem.concat(std.testing.allocator, u8, &.{ "gitdir: ", base, "/main/.git\n" });
    defer std.testing.allocator.free(main_line);
    try writeTestFile(tmp.dir, "claims-main/.git", main_line);

    const planted = try std.Io.Dir.path.join(std.testing.allocator, &.{ base, "main/planted" });
    defer std.testing.allocator.free(planted);
    const planted_want = try std.mem.concat(std.testing.allocator, u8, &.{ "folder:", planted });
    defer std.testing.allocator.free(planted_want);
    try expectIdentity(planted, planted_want);

    const claims = try std.Io.Dir.path.join(std.testing.allocator, &.{ base, "claims-main" });
    defer std.testing.allocator.free(claims);
    const claims_want = try std.mem.concat(std.testing.allocator, u8, &.{ "folder:", claims });
    defer std.testing.allocator.free(claims_want);
    try expectIdentity(claims, claims_want);
}

test "a folder outside any repository is its own folder" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "plain/.git-not");
    const base = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(base);
    const plain = try std.Io.Dir.path.join(std.testing.allocator, &.{ base, "plain" });
    defer std.testing.allocator.free(plain);
    const found = try identity(std.testing.allocator, plain);
    switch (found) {
        // The temporary folder may itself sit inside a repository; only an identity inside it would be wrong.
        .git => |path| {
            defer std.testing.allocator.free(path);
            try std.testing.expect(!std.mem.startsWith(u8, path, plain));
        },
        .folder => |path| {
            defer std.testing.allocator.free(path);
            try std.testing.expectEqualStrings(plain, path);
        },
    }
}
