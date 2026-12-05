//! The folders a session may act in: the primary directory and the
//! additional directories, each marked active or not. Pure data; the host
//! resolves and saves the folders (`src/core/workspace/workspace_access.zig`).
const std = @import("std");
const workspace_path = @import("shared").workspace_path;

pub const Entry = struct {
    path: []u8,
    saved: bool,
    command_line: bool,
    available: bool,
    active: bool,
};

pub const AccessScope = struct {
    primary_directory: []const u8,
    additional_directories: []const Entry,

    pub fn contains(self: AccessScope, absolute_path: []const u8) bool {
        return self.rootForPath(absolute_path) != null;
    }

    pub fn primaryOnly(primary_directory: []const u8) AccessScope {
        return .{ .primary_directory = primary_directory, .additional_directories = &.{} };
    }

    /// The folder a tool runs against when its call names none, such as the
    /// shell tool without `cwd`: the scope's primary directory, or
    /// `workspace_root` when the caller has no scope.
    pub fn primaryDirectoryOf(scope: ?AccessScope, workspace_root: []const u8) []const u8 {
        return (scope orelse primaryOnly(workspace_root)).primary_directory;
    }

    pub fn additionalRootForPath(self: AccessScope, absolute_path: []const u8) ?[]const u8 {
        for (self.additional_directories) |entry| {
            if (entry.active and workspace_path.pathInside(entry.path, absolute_path)) return entry.path;
        }
        return null;
    }

    pub fn rootForPath(self: AccessScope, absolute_path: []const u8) ?[]const u8 {
        if (workspace_path.pathInside(self.primary_directory, absolute_path)) {
            return self.primary_directory;
        }
        return self.additionalRootForPath(absolute_path);
    }
};

test "access scope admits only active roots" {
    const entries = [_]Entry{
        .{ .path = @constCast("/shared"), .saved = true, .command_line = false, .available = true, .active = true },
        .{ .path = @constCast("/offline"), .saved = true, .command_line = false, .available = false, .active = false },
    };
    const scope = AccessScope{
        .primary_directory = "/project",
        .additional_directories = &entries,
    };

    try std.testing.expect(scope.contains("/project/src/main.zig"));
    try std.testing.expect(scope.contains("/shared/lib.zig"));
    try std.testing.expect(!scope.contains("/offline/file.txt"));
    try std.testing.expect(!scope.contains("/external/file.txt"));
}
