//! The engine tests' stand-in for the host's resolution of a call's paths
//! (`Socket.resolve_call_targets`). It only joins a path to the workspace and
//! takes its real path; the host's own rules (home folders, scope checks,
//! the hooks trust file) are tested in
//! `src/host/permissions/permission_targets.zig`, and each engine test whose
//! result depends on them has a twin there.

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("shared").io;
const workspace_path = @import("shared").workspace_path;
// The file change contract is the host tools' own; support.zig names it.
const file_mutation_contract = @import("support.zig").file_mutation_contract;
const types = @import("shared").types;
const permissions = @import("../../../permissions/permissions.zig");
const tool_preparation = @import("../../tool_preparation.zig");
const file_mutation_preparation = @import("../../file_mutation_preparation.zig");
const tool_dispatch = @import("../../../tools/tools.zig").tool_dispatch;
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

/// A `tool_preparation.FileMutationPreparer` for tests that call the
/// preparation functions directly.
pub fn preparer() tool_preparation.FileMutationPreparer {
    return .{ .ctx = @ptrCast(@constCast(&resolver_ctx)), .prepare = prepareFileMutationCall };
}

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

/// A file's identity as the host's tools check it before they act: its
/// device, inode and kind, read from an open handle.
pub fn fileIdentity(handle: std.Io.File.Handle, stat: std.Io.File.Stat) anyerror!file_mutation_contract.FileIdentity {
    return .{ .device = try handleDevice(handle), .inode = @intCast(stat.inode), .kind = stat.kind };
}

fn handleDevice(handle: std.Io.File.Handle) !u64 {
    switch (builtin.target.os.tag) {
        .linux => {
            const linux = std.os.linux;
            var statx = std.mem.zeroes(linux.Statx);
            if (linux.errno(linux.statx(handle, "", linux.AT.EMPTY_PATH, linux.STATX.BASIC_STATS, &statx)) != .SUCCESS) {
                return error.Unexpected;
            }
            const major: u64 = statx.dev_major;
            const minor: u64 = statx.dev_minor;
            return (minor & 0xff) | ((major & 0xfff) << 8) | ((minor & ~@as(u64, 0xff)) << 12) | ((major & ~@as(u64, 0xfff)) << 32);
        },
        .macos, .ios, .tvos, .watchos, .visionos => {
            var native = std.mem.zeroes(std.c.Stat);
            if (std.c.errno(std.c.fstat(handle, &native)) != .SUCCESS) return error.Unexpected;
            return @as(u32, @bitCast(native.dev));
        },
        else => return 0,
    }
}

/// The identity of the file or folder at `path`, without following a final
/// symlink. Null when nothing is there.
fn identityAt(path: []const u8) !?file_mutation_contract.FileIdentity {
    var file = std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{
        .allow_directory = true,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io_mod.getIo());
    return try fileIdentity(file.handle, try file.stat(io_mod.getIo()));
}

/// The stand-in for the host's walk of a file change's target
/// (`permission_targets.prepareFileMutationTargets`): the real path of the
/// deepest folder that exists, the names still to create, and each existing
/// folder's identity. It keeps the host's proof shape, so the engine's own
/// policy step (`permissions.evaluatePreparedFileMutationTargets`) reads it.
pub fn prepareFileMutation(
    arena: Allocator,
    root: []const u8,
    input: file_mutation_contract.FileMutationInput,
) !file_mutation_contract.FileTargetPreparationResult {
    const target = absolute(arena, root, input.path()) catch return .{ .target_resolution_failure = .invalid_path };
    var missing: std.ArrayList([]const u8) = .empty;
    var existing = std.Io.Dir.path.dirname(target) orelse return .{ .target_resolution_failure = .invalid_path };
    const real_existing = while (true) {
        break io_mod.realpathAlloc(arena, existing) catch |err| switch (err) {
            error.FileNotFound => {
                try missing.insert(arena, 0, std.Io.Dir.path.basename(existing));
                existing = std.Io.Dir.path.dirname(existing) orelse return .{ .target_resolution_failure = .invalid_path };
                continue;
            },
            else => return err,
        };
    };
    var parts: std.ArrayList([]const u8) = .empty;
    try parts.append(arena, real_existing);
    try parts.appendSlice(arena, missing.items);
    try parts.append(arena, std.Io.Dir.path.basename(target));
    const canonical = try std.Io.Dir.path.join(arena, parts.items);
    const target_identity = if (missing.items.len == 0) try identityAt(canonical) else null;
    if (input == .edit and target_identity == null) return .{ .target_resolution_failure = .file_not_found };

    const inside = workspace_path.pathInside(root, canonical);
    const anchor_end = if (inside) root.len else real_existing.len;
    const anchor_identity = (try identityAt(canonical[0..anchor_end])) orelse return .{ .target_resolution_failure = .file_not_found };

    var components: std.ArrayList(file_mutation_contract.PathSpan) = .empty;
    defer components.deinit(arena);
    var start = anchor_end + 1;
    while (start <= canonical.len) {
        const end = std.mem.findScalarPos(u8, canonical, start, '/') orelse canonical.len;
        try components.append(arena, .{ .start = start, .end = end });
        start = end + 1;
    }
    const spans = try components.toOwnedSlice(arena);
    const traversal = try arena.alloc(file_mutation_contract.TraversalDirectory, spans.len - 1);
    for (traversal, spans[0..traversal.len], 0..) |*entry, span, index| {
        const identity = if (span.end <= real_existing.len) try identityAt(canonical[0..span.end]) else null;
        entry.* = .{
            .component_index = index,
            .path_end = span.end,
            .state = if (identity) |value| .{ .existing = value } else .{ .create = .{ .permission_target_index = 0 } },
        };
    }

    var items: std.ArrayList(file_mutation_contract.ResolvedPermissionTarget) = .empty;
    try items.append(arena, .{ .kind = .target, .disposition = .target_entry, .path_end = canonical.len, .expected_identity = target_identity });
    if (traversal.len == 0) {
        try items.append(arena, .{ .kind = .parent, .disposition = .existing_parent, .path_end = anchor_end, .expected_identity = anchor_identity });
    } else {
        const parent = &traversal[traversal.len - 1];
        switch (parent.state) {
            .existing => |identity| try items.append(arena, .{ .kind = .parent, .disposition = .existing_parent, .path_end = parent.path_end, .expected_identity = identity }),
            .create => {
                parent.state.create.permission_target_index = items.items.len;
                try items.append(arena, .{ .kind = .parent, .disposition = .create_parent, .path_end = parent.path_end, .expected_identity = null });
            },
        }
        var index = traversal.len - 1;
        while (index > 0) {
            index -= 1;
            switch (traversal[index].state) {
                .existing => {},
                .create => {
                    traversal[index].state.create.permission_target_index = items.items.len;
                    try items.append(arena, .{ .kind = .parent, .disposition = .create_parent, .path_end = traversal[index].path_end, .expected_identity = null });
                },
            }
        }
    }
    return .{ .prepared = .{
        .canonical_target_path = canonical,
        .anchor = .{
            .scope = if (inside) .workspace else .external,
            .path_end = anchor_end,
            .identity = anchor_identity,
            .relative_components = spans,
        },
        .traversal_directories = traversal,
        .items = try items.toOwnedSlice(arena),
        .owns_memory = false,
    } };
}

/// The fake host's full evaluation of a file change's targets: the walk
/// above, then the engine's policy step.
pub fn evaluateFileMutation(
    arena: Allocator,
    root: []const u8,
    input: file_mutation_contract.FileMutationInput,
    permission_mode: types.PermissionMode,
    local_grants: []const types.PermissionGrant,
) anyerror!file_mutation_contract.FileTargetPolicyResult {
    var prepared = switch (try prepareFileMutation(arena, root, input)) {
        .target_resolution_failure => |failure| return .{ .target_resolution_failure = failure },
        .prepared => |value| value,
    };
    return permissions.evaluatePreparedFileMutationTargets(
        arena,
        root,
        std.meta.activeTag(input),
        &prepared,
        permission_mode,
        .{},
        &.{},
        local_grants,
    );
}

/// The stand-in for the host's preparation of a typed file change
/// (`Socket.prepare_file_mutation`, `tool_admission.prepareFileMutation`):
/// it decodes the call with its registered tool and walks the target as
/// `prepareFileMutation` does. The result owns its memory in `alloc`.
pub fn prepareFileMutationCall(
    _: *anyopaque,
    alloc: Allocator,
    call: types.ToolCall,
    request: file_mutation_preparation.FileMutationPreparationRequest,
) anyerror!file_mutation_preparation.FileMutationExecutionPreparation {
    const tool = request.tool_registry.lookup(call.name) orelse
        return .{ .tool_failure = try alloc.dupe(u8, "file mutation tool is not registered") };
    const kind: file_mutation_contract.Kind = switch (tool.executor_kind) {
        .write_file => .write,
        .edit_file => .edit,
        .host => return .not_file_mutation,
        else => return .{ .tool_failure = try alloc.dupe(u8, "unsupported file mutation tool") },
    };
    const take_input = tool.take_file_mutation_input_fn orelse
        return .{ .tool_failure = try alloc.dupe(u8, "file mutation tool registration is missing canonical input ownership") };
    const decode_ctx = tool_dispatch.DispatchContext{ .allocator = alloc };
    var input = switch (try tool.decode(decode_ctx, call.arguments_json)) {
        .failure => |reason| return .{ .tool_failure = reason },
        .input => |tool_input| blk: {
            if (tool.validate) |validate| {
                if (try validate(decode_ctx, tool_input)) |reason| {
                    tool_input.deinit(alloc);
                    return .{ .tool_failure = reason };
                }
            }
            break :blk take_input(tool_input, alloc);
        },
    };
    var input_owned = true;
    defer if (input_owned) input.deinit(alloc);
    if (std.meta.activeTag(input) != kind) {
        return .{ .tool_failure = try alloc.dupe(u8, "file mutation tool registration returned mismatched input kind") };
    }

    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    const walked = switch (try prepareFileMutation(scratch_state.allocator(), request.workspace_root, input)) {
        .target_resolution_failure => |failure| return .{
            .target_resolution_failure = try alloc.print("file mutation target resolution failed: {s}", .{@tagName(failure)}),
        },
        .prepared => |value| value,
    };
    const canonical = try alloc.dupe(u8, walked.canonical_target_path);
    errdefer alloc.free(canonical);
    const components = try alloc.dupe(file_mutation_contract.PathSpan, walked.anchor.relative_components);
    errdefer alloc.free(components);
    const traversal = try alloc.dupe(file_mutation_contract.TraversalDirectory, walked.traversal_directories);
    errdefer alloc.free(traversal);
    const items = try alloc.dupe(file_mutation_contract.ResolvedPermissionTarget, walked.items);
    errdefer alloc.free(items);
    const workspace_root = try alloc.dupe(u8, request.workspace_root);
    errdefer alloc.free(workspace_root);
    const call_id = try alloc.dupe(u8, call.id);
    var arguments_hasher = std.crypto.hash.sha2.Sha256.init(.{});
    arguments_hasher.update(call.arguments_json);
    input_owned = false;
    var anchor = walked.anchor;
    anchor.relative_components = components;
    return .{ .prepared = .{
        .call_id = call_id,
        .arguments_hash = arguments_hasher.finalResult(),
        .workspace_root = workspace_root,
        .input = input,
        .targets = .{
            .canonical_target_path = canonical,
            .anchor = anchor,
            .traversal_directories = traversal,
            .items = items,
        },
    } };
}
