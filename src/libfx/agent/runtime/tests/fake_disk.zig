//! The engine tests' stand-in for the host's resolution of a call's paths
//! (`Socket.resolve_call_targets`). It only joins a path to the workspace and
//! takes its real path; the host's own rules (home folders, scope checks,
//! the hooks trust file) are tested in
//! `src/host/permissions/permission_targets.zig`, and each engine test whose
//! result depends on them has a twin there.

const std = @import("std");
const io_mod = @import("shared").io;
const types = @import("shared").types;
const permissions = @import("../../../permissions/permissions.zig");
const tool_preparation = @import("../../tool_preparation.zig");
const tool_args = @import("../../../tools/tools.zig").tool_args;
const vision_contracts = @import("../vision_contracts.zig");
const AccessScope = @import("../../../workspace/workspace.zig").AccessScope;

const Allocator = std.mem.Allocator;

/// A `tool_preparation.TargetResolver` for tests that call the preparation
/// functions directly.
pub fn resolver() tool_preparation.TargetResolver {
    return .{ .ctx = @ptrCast(@constCast(&resolver_ctx)), .resolve = resolveCallTargets };
}

const resolver_ctx: u8 = 0;

pub fn resolveCallTargets(
    _: *anyopaque,
    alloc: Allocator,
    scope: AccessScope,
    call: types.ToolCall,
    want: tool_preparation.CallTargets,
) anyerror!permissions.PermissionCallTargets {
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const root = scope.primary_directory;
    switch (want) {
        .command_cwd => {
            const args = try tool_args.parseToolArgsObject(scratch, call.arguments_json);
            return owned(alloc, &.{.{ .role = "target", .path = try commandCwd(scratch, root, args) }});
        },
        .paths => |kind| {
            if (std.mem.eql(u8, call.name, "vision")) {
                if (try visionPaths(scratch, root, call)) |paths| return owned(alloc, paths);
            }
            return owned(alloc, &.{.{ .role = "target", .path = try targetForCall(scratch, root, call, kind) }});
        },
    }
}

const Target = struct { role: []const u8, path: []const u8 };

fn owned(alloc: Allocator, source: []const Target) !permissions.PermissionCallTargets {
    const items = try alloc.alloc(permissions.PermissionCallTarget, source.len);
    var initialized: usize = 0;
    errdefer {
        for (items[0..initialized]) |item| alloc.free(item.path);
        alloc.free(items);
    }
    for (source, items) |target, *item| {
        item.* = .{ .role = target.role, .path = try alloc.dupe(u8, target.path) };
        initialized += 1;
    }
    return .{ .items = items };
}

fn commandCwd(arena: Allocator, root: []const u8, args: std.json.ObjectMap) ![]const u8 {
    const cwd = tool_args.nullablePlaceholderStringArg(args, "cwd") orelse ".";
    if (std.mem.eql(u8, cwd, ".")) return arena.dupe(u8, root);
    return existingPath(arena, root, cwd);
}

fn visionPaths(arena: Allocator, root: []const u8, call: types.ToolCall) !?[]const Target {
    const request = vision_contracts.parse_vision_request(arena, call.arguments_json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidToolArguments,
    };
    const paths = request.paths() orelse return null;
    const targets = try arena.alloc(Target, paths.len);
    for (paths, targets, 0..) |path, *target, index| {
        const resolved = try existingPath(arena, root, path);
        for (targets[0..index]) |previous| {
            if (std.mem.eql(u8, previous.path, resolved)) return error.InvalidToolArguments;
        }
        target.* = .{ .role = "image", .path = resolved };
    }
    return targets;
}

fn targetForCall(
    arena: Allocator,
    root: []const u8,
    call: types.ToolCall,
    kind: permissions.PermissionTargetKind,
) ![]const u8 {
    if (try permissions.staticPermissionTargetForCall(arena, call)) |target| return target;
    const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
    return switch (kind) {
        .command_cwd => arena.print("{s}::{s}", .{
            try commandCwd(arena, root, args),
            try tool_args.requiredStringArg(args, "command"),
        }),
        .url => arena.dupe(u8, try tool_args.requiredStringArg(args, "url")),
        .path_optional_existing => blk: {
            const path = tool_args.optionalStringArg(args, "path") orelse ".";
            break :blk if (path.len == 0 or std.mem.eql(u8, path, "."))
                arena.dupe(u8, root)
            else
                existingPath(arena, root, path);
        },
        .path_create_parent => parentOf(try createPath(arena, root, try tool_args.requiredStringArg(args, "path"))),
        .path_existing_parent => parentOf(try existingPath(arena, root, try tool_args.requiredStringArg(args, "path"))),
        .path_existing => existingPath(arena, root, try tool_args.requiredStringArg(args, "path")),
        .none => arena.dupe(u8, call.name),
    };
}

fn parentOf(path: []const u8) []const u8 {
    return std.Io.Dir.path.dirname(path) orelse path;
}

fn absolute(arena: Allocator, root: []const u8, raw: []const u8) ![]const u8 {
    const path = std.mem.trim(u8, raw, " \t\r\n");
    if (path.len == 0) return error.InvalidPath;
    if (std.Io.Dir.path.isAbsolute(path)) return std.Io.Dir.path.resolveAlloc(arena, &.{path});
    return std.Io.Dir.path.resolveAlloc(arena, &.{ root, path });
}

/// The real path of an existing file or folder.
pub fn existingPath(arena: Allocator, root: []const u8, raw: []const u8) ![]const u8 {
    return io_mod.realpathAlloc(arena, try absolute(arena, root, raw));
}

/// The real path of an existing folder joined to the name to create in it.
pub fn createPath(arena: Allocator, root: []const u8, raw: []const u8) ![]const u8 {
    const path = try absolute(arena, root, raw);
    const parent = std.Io.Dir.path.dirname(path) orelse return arena.dupe(u8, path);
    return std.Io.Dir.path.join(arena, &.{ try io_mod.realpathAlloc(arena, parent), std.Io.Dir.path.basename(path) });
}
