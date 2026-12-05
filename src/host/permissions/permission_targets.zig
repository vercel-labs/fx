//! The host's answer to the engine's question "which paths does this call
//! act on?" (`Socket.resolve_call_targets`). Resolving a path on disk is host
//! work: the engine only reads the canonical paths it gets back.

const std = @import("std");
const lib = @import("../../libfx/lib.zig");
const types = @import("shared").types;
const io_mod = @import("shared").io;

const permissions = lib.permissions;
const tool_preparation = lib.tool_preparation;
const AccessScope = lib.workspace.AccessScope;
const Allocator = std.mem.Allocator;

/// Fills `Socket.resolve_call_targets` for every host. For `.command_cwd` the
/// list holds the one canonical working folder.
pub fn resolveCallTargets(
    _: *anyopaque,
    alloc: Allocator,
    scope: AccessScope,
    call: types.ToolCall,
    want: tool_preparation.CallTargets,
) anyerror!permissions.PermissionCallTargets {
    return switch (want) {
        .command_cwd => commandCwdTargets(alloc, scope, call),
        .paths => |kind| permissions.permissionTargetsForCallInScope(alloc, scope, call, kind),
    };
}

fn commandCwdTargets(
    alloc: Allocator,
    scope: AccessScope,
    call: types.ToolCall,
) !permissions.PermissionCallTargets {
    const cwd = try permissions.resolveCommandCwdForCallInScope(alloc, scope, call);
    errdefer alloc.free(cwd);
    const items = try alloc.alloc(permissions.PermissionCallTarget, 1);
    items[0] = .{ .role = "target", .path = @constCast(cwd) };
    return .{ .items = items };
}

test "the host resolves a command's working folder and a file tool's path through a symlink" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace/real");
    var file = try tmp.dir.createFile(std.testing.io, "workspace/real/notes.txt", .{});
    file.close(std.testing.io);
    try tmp.dir.symLink(std.testing.io, "real", "workspace/link", .{ .is_directory = true });

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const real = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace/real");
    defer alloc.free(real);
    const notes = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace/real/notes.txt");
    defer alloc.free(notes);
    var ctx: u8 = 0;

    var cwd = try resolveCallTargets(&ctx, alloc, AccessScope.primaryOnly(workspace), .{
        .id = "command",
        .name = "run_command",
        .arguments_json = "{\"command\":\"ls\",\"cwd\":\"link\"}",
    }, .command_cwd);
    defer cwd.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), cwd.items.len);
    try std.testing.expectEqualStrings(real, cwd.items[0].path);

    var paths = try resolveCallTargets(&ctx, alloc, AccessScope.primaryOnly(workspace), .{
        .id = "read",
        .name = "read_file",
        .arguments_json = "{\"path\":\"link/notes.txt\"}",
    }, .{ .paths = .path_existing });
    defer paths.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), paths.items.len);
    try std.testing.expectEqualStrings("target", paths.items[0].role);
    try std.testing.expectEqualStrings(notes, paths.items[0].path);

    try std.testing.expectError(error.FileNotFound, resolveCallTargets(&ctx, alloc, AccessScope.primaryOnly(workspace), .{
        .id = "missing",
        .name = "run_command",
        .arguments_json = "{\"command\":\"ls\",\"cwd\":\"gone\"}",
    }, .command_cwd));
}
