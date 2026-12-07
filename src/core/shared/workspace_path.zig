//! Pure path facts about a workspace, which the engine and the host both use:
//! whether a path lies inside a root, and the model-visible form of a path.
//! No I/O: the paths are compared as text.
const std = @import("std");

pub fn pathInside(root: []const u8, candidate: []const u8) bool {
    if (std.mem.eql(u8, root, candidate)) return true;
    if (!std.mem.startsWith(u8, candidate, root)) return false;
    if (root.len == 0) return false;
    if (root[root.len - 1] == std.Io.Dir.path.sep) return true;
    return candidate.len > root.len and candidate[root.len] == std.Io.Dir.path.sep;
}

/// The model-visible form of `path`: relative to `workspace_root` when it lies
/// inside it, so worktrees of one repository render the same prompt text, and
/// unchanged otherwise. Borrows `path`; returns "." for the root itself.
pub fn workspaceRelative(workspace_root: []const u8, path: []const u8) []const u8 {
    if (workspace_root.len <= 1 or !std.Io.Dir.path.isAbsolute(workspace_root)) return path;
    if (!pathInside(workspace_root, path)) return path;
    const start = if (workspace_root[workspace_root.len - 1] == std.Io.Dir.path.sep) workspace_root.len else workspace_root.len + 1;
    return if (start >= path.len) "." else path[start..];
}

test "workspaceRelative shortens only paths inside the workspace" {
    try std.testing.expectEqualStrings("AGENTS.md", workspaceRelative("/w/repo", "/w/repo/AGENTS.md"));
    try std.testing.expectEqualStrings(".fx/skills", workspaceRelative("/w/repo/", "/w/repo/.fx/skills"));
    try std.testing.expectEqualStrings(".", workspaceRelative("/w/repo", "/w/repo"));
    try std.testing.expectEqualStrings(".", workspaceRelative("/w/repo/", "/w/repo/"));
    try std.testing.expectEqualStrings("/w/repo-evil/AGENTS.md", workspaceRelative("/w/repo", "/w/repo-evil/AGENTS.md"));
    try std.testing.expectEqualStrings("/w/AGENTS.md", workspaceRelative("/w/repo", "/w/AGENTS.md"));
    try std.testing.expectEqualStrings("/home/u/.fx/skills", workspaceRelative("/w/repo", "/home/u/.fx/skills"));
    try std.testing.expectEqualStrings("/etc/x", workspaceRelative("/", "/etc/x"));
    try std.testing.expectEqualStrings("/w/repo/a", workspaceRelative("", "/w/repo/a"));
    try std.testing.expectEqualStrings("/w/repo/a", workspaceRelative("w/repo", "/w/repo/a"));
}

test "pathInside preserves exact child empty-root and prefix semantics" {
    try std.testing.expect(pathInside("/workspace", "/workspace"));
    try std.testing.expect(pathInside("/workspace", "/workspace/file.txt"));
    try std.testing.expect(pathInside("/workspace/", "/workspace/file.txt"));
    try std.testing.expect(pathInside("", ""));
    try std.testing.expect(!pathInside("", "/workspace"));
    try std.testing.expect(!pathInside("/workspace", "/workspace-evil/file.txt"));
    try std.testing.expect(pathInside("/", "/anywhere"));
    try std.testing.expect(!pathInside("/", "anywhere"));
    try std.testing.expect(pathInside("/Users/example/repo/", "/Users/example/repo/sub"));
    try std.testing.expect(!pathInside("/Users/example/repo", "/Users/example/repo2"));
}
