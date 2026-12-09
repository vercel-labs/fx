//! Whether the profile's `copy` key covers a worktree root. Pure: the caller
//! resolves `~/` and links first, so this file does no I/O, reads no clock, and
//! allocates nothing.
const std = @import("std");

/// What the profile lets fx copy. `all` covers every root. Otherwise a root is
/// covered when one of `folders` is the root or a folder above it.
pub const Copy = struct {
    all: bool = false,
    /// Absolute folders, normalized, with links resolved by the caller. A folder
    /// that does not exist covers nothing, so the caller leaves it out.
    folders: []const []const u8 = &.{},
};

/// Whether `copy` covers `real_root`, an absolute path with links resolved.
pub fn covers(copy: Copy, real_root: []const u8) bool {
    if (copy.all) return true;
    for (copy.folders) |folder| {
        if (folderCovers(folder, real_root)) return true;
    }
    return false;
}

fn folderCovers(folder: []const u8, root: []const u8) bool {
    if (folder.len == 0) return false;
    if (!std.mem.startsWith(u8, root, folder)) return false;
    if (root.len == folder.len or folder[folder.len - 1] == '/') return true;
    return root[folder.len] == '/';
}

test "all covers every root" {
    const copy: Copy = .{ .all = true };
    try std.testing.expect(covers(copy, "/Users/example/code/app"));
    try std.testing.expect(covers(copy, "/tmp/work"));
}

test "a listed folder covers itself and every root under it" {
    const folders = [_][]const u8{"/Users/example/code"};
    const copy: Copy = .{ .folders = &folders };
    try std.testing.expect(covers(copy, "/Users/example/code"));
    try std.testing.expect(covers(copy, "/Users/example/code/app"));
    try std.testing.expect(covers(copy, "/Users/example/code/app/nested/deeper"));
}

test "a listed folder covers whole path parts only" {
    const folders = [_][]const u8{"/Users/example/code"};
    const copy: Copy = .{ .folders = &folders };
    try std.testing.expect(!covers(copy, "/Users/example/code2"));
    try std.testing.expect(!covers(copy, "/Users/example/codex/app"));
}

test "a folder below the root does not cover the root" {
    const folders = [_][]const u8{"/Users/example/code/app"};
    const copy: Copy = .{ .folders = &folders };
    try std.testing.expect(!covers(copy, "/Users/example/code"));
    try std.testing.expect(!covers(copy, "/Users/example"));
}

test "an empty copy covers nothing" {
    const copy: Copy = .{};
    try std.testing.expect(!covers(copy, "/Users/example/code"));
}

test "the filesystem root covers every absolute root" {
    const folders = [_][]const u8{"/"};
    const copy: Copy = .{ .folders = &folders };
    try std.testing.expect(covers(copy, "/Users/example/code"));
}

test "any listed folder may cover the root" {
    const folders = [_][]const u8{ "/Users/example/other", "/Users/example/code" };
    const copy: Copy = .{ .folders = &folders };
    try std.testing.expect(covers(copy, "/Users/example/code/app"));
}
