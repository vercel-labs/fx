//! The host's answer to the engine's question "which paths does this call
//! act on?" (`Socket.resolve_call_targets`). Resolving a path on disk is host
//! work: the engine only reads the canonical paths it gets back.

const std = @import("std");
const lib = @import("../../libfx/lib.zig");
const types = @import("shared").types;
const io_mod = @import("shared").io;

const testing_allocator = @import("shared").testing_allocator;
const wildcard = @import("shared").wildcard;
const pathing = @import("../../core/workspace/pathing.zig");
const hooks_host = @import("../../core/hooks_host/hooks_host.zig");
const file_mutation_contract = @import("../../libfx/lib.zig").file_mutation_contract;

const permissions = lib.permissions;
const tool_preparation = lib.tool_preparation;
const tool_args = lib.tool_args;
const vision_contracts = @import("../../libfx/agent/agent.zig").runtime_vision_contracts;
const workspace_access = lib.workspace;
const AccessScope = lib.workspace.AccessScope;
const Allocator = std.mem.Allocator;

const FileTargetDraft = permissions.FileTargetDraft;
const FileTargetEvaluationError = permissions.FileTargetEvaluationError;
const PermissionCallTarget = permissions.PermissionCallTarget;
const PermissionCallTargets = permissions.PermissionCallTargets;
const PermissionMode = permissions.PermissionMode;
const PermissionTargetKind = permissions.PermissionTargetKind;
const RuleDecision = permissions.RuleDecision;
const allowsExternalPath = permissions.allowsExternalPath;
const evaluatePreparedFileMutationTargets = permissions.evaluatePreparedFileMutationTargets;
const isCanonicalWebFetchDomainPattern = permissions.isCanonicalWebFetchDomainPattern;
const isTypedFileMutationTool = permissions.isTypedFileMutationTool;
const permissionNameForTool = permissions.permissionNameForTool;
const ruleDecisionFor = permissions.ruleDecisionFor;
const sessionGrantAllowed = permissions.sessionGrantAllowed;
const staticPermissionTargetForCall = permissions.staticPermissionTargetForCall;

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
        .paths => |kind| permissionTargetsForCallInScope(alloc, scope, call, kind),
    };
}

/// A file's identity as the host's tools check it before they act.
pub fn fileIdentityOf(handle: std.Io.File.Handle, stat: std.Io.File.Stat) !file_mutation_contract.FileIdentity {
    return pathing.fileIdentity(try pathing.descriptorDevice(handle), stat);
}

/// Whether `path` names an existing folder, following symlinks, as an
/// external always grant's root needs it (`permissions.suggestedSessionGrants`).
pub fn namesExistingFolder(path: []const u8) bool {
    if (!std.Io.Dir.path.isAbsolute(path)) return false;
    const stat = std.Io.Dir.cwd().statFile(io_mod.getIo(), path, .{}) catch return false;
    return stat.kind == .directory;
}

fn commandCwdTargets(
    alloc: Allocator,
    scope: AccessScope,
    call: types.ToolCall,
) !permissions.PermissionCallTargets {
    const cwd = try resolveCommandCwdForCallInScope(alloc, scope, call);
    errdefer alloc.free(cwd);
    const items = try alloc.alloc(permissions.PermissionCallTarget, 1);
    items[0] = .{ .role = "target", .path = @constCast(cwd) };
    return .{ .items = items };
}

const ResolvedPermissionCallTarget = struct {
    role: []const u8,
    path: []const u8,
};

pub fn permissionTargetForCall(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    call: types.ToolCall,
    target_kind: PermissionTargetKind,
) ![]const u8 {
    if (try staticPermissionTargetForCall(arena, call)) |target| return target;

    const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);

    return switch (target_kind) {
        .command_cwd => blk: {
            const command = try tool_args.requiredStringArg(args, "command");
            const cwd = try resolveCommandCwdFromArgs(arena, workspace_root, args);
            break :blk arena.print("{s}::{s}", .{ cwd, command });
        },
        .url => arena.dupe(u8, try tool_args.requiredStringArg(args, "url")),
        .path_optional_existing => blk: {
            const path_arg = tool_args.optionalStringArg(args, "path") orelse ".";
            break :blk if (path_arg.len == 0 or std.mem.eql(u8, path_arg, "."))
                arena.dupe(u8, workspace_root)
            else
                try resolveFileToolPath(arena, workspace_root, call.name, path_arg, .existing);
        },
        .path_create_parent => blk: {
            const path_arg = try tool_args.requiredStringArg(args, "path");
            const target_path = try resolveFileToolPath(arena, workspace_root, call.name, path_arg, .create);
            break :blk std.Io.Dir.path.dirname(target_path) orelse target_path;
        },
        .path_existing_parent => blk: {
            const path_arg = try tool_args.requiredStringArg(args, "path");
            const target_path = try resolveFileToolPath(arena, workspace_root, call.name, path_arg, .existing);
            break :blk std.Io.Dir.path.dirname(target_path) orelse target_path;
        },
        .path_existing => blk: {
            const path_arg = try tool_args.requiredStringArg(args, "path");
            break :blk try resolveFileToolPath(arena, workspace_root, call.name, path_arg, .existing);
        },
        .none => try arena.dupe(u8, call.name),
    };
}

pub fn resolveCommandCwdForCallInScope(
    alloc: std.mem.Allocator,
    scope: workspace_access.AccessScope,
    call: types.ToolCall,
) ![]const u8 {
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const args = try tool_args.parseToolArgsObject(scratch, call.arguments_json);
    const cwd = try resolveCommandCwdFromArgsInScope(scratch, scope, args);
    return alloc.dupe(u8, cwd);
}

fn resolveCommandCwdFromArgs(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    args: std.json.ObjectMap,
) ![]const u8 {
    const cwd_input = tool_args.nullablePlaceholderStringArg(args, "cwd") orelse ".";
    if (std.mem.eql(u8, cwd_input, ".")) return arena.dupe(u8, workspace_root);
    return pathing.resolveWorkspaceOrExternalPath(arena, workspace_root, cwd_input);
}

fn resolveCommandCwdFromArgsInScope(
    arena: std.mem.Allocator,
    scope: workspace_access.AccessScope,
    args: std.json.ObjectMap,
) ![]const u8 {
    const cwd_input = tool_args.nullablePlaceholderStringArg(args, "cwd") orelse ".";
    if (std.mem.eql(u8, cwd_input, ".")) return arena.dupe(u8, scope.primary_directory);
    return pathing.resolveWorkspaceOrExternalPath(arena, scope.primary_directory, cwd_input);
}

pub fn permissionTargetsForCall(
    alloc: std.mem.Allocator,
    workspace_root: []const u8,
    call: types.ToolCall,
    target_kind: PermissionTargetKind,
) !PermissionCallTargets {
    if (isTypedFileMutationTool(call.name)) {
        return error.TypedFileMutationTargetRequired;
    }

    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    if (std.mem.eql(u8, call.name, "vision")) {
        const request = vision_contracts.parse_vision_request(
            scratch,
            call.arguments_json,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidToolArguments,
        };
        defer request.deinit(scratch);
        if (request.paths()) |paths| {
            const targets = try scratch.alloc(ResolvedPermissionCallTarget, paths.len);
            for (paths, 0..) |path, index| {
                const resolved = try pathing.resolveWorkspaceOrExternalPath(
                    scratch,
                    workspace_root,
                    path,
                );
                for (targets[0..index]) |previous| {
                    if (std.mem.eql(u8, previous.path, resolved)) {
                        return error.InvalidToolArguments;
                    }
                }
                targets[index] = .{ .role = "image", .path = resolved };
            }
            return ownedPermissionCallTargets(alloc, targets);
        }
    }

    const target = try permissionTargetForCall(scratch, workspace_root, call, target_kind);
    return ownedPermissionCallTargets(alloc, &.{.{ .role = "target", .path = target }});
}

pub fn permissionTargetsForCallInScope(
    alloc: std.mem.Allocator,
    scope: workspace_access.AccessScope,
    call: types.ToolCall,
    target_kind: PermissionTargetKind,
) !PermissionCallTargets {
    if (target_kind != .command_cwd) {
        return permissionTargetsForCall(alloc, scope.primary_directory, call, target_kind);
    }
    const target = try permissionTargetForCallInScope(alloc, scope, call, target_kind);
    defer alloc.free(@constCast(target));
    return ownedPermissionCallTargets(alloc, &.{.{ .role = "target", .path = target }});
}

pub fn permissionTargetForCallInScope(
    arena: std.mem.Allocator,
    scope: workspace_access.AccessScope,
    call: types.ToolCall,
    target_kind: PermissionTargetKind,
) ![]const u8 {
    if (target_kind != .command_cwd) {
        return permissionTargetForCall(arena, scope.primary_directory, call, target_kind);
    }
    const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
    const command = try tool_args.requiredStringArg(args, "command");
    const cwd = try resolveCommandCwdFromArgsInScope(arena, scope, args);
    return arena.print("{s}::{s}", .{ cwd, command });
}

/// Resolves the canonical requested path without requiring it to exist.
/// Callers must first establish that the tool's ordinary target contract is
/// an existing `path` argument.
pub fn missingPathTargetForCallInScope(
    arena: std.mem.Allocator,
    scope: workspace_access.AccessScope,
    call: types.ToolCall,
) ![]const u8 {
    const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
    const path_arg = try tool_args.requiredStringArg(args, "path");
    return resolveFileToolPath(
        arena,
        scope.primary_directory,
        call.name,
        path_arg,
        .create,
    );
}

const FileTargetResolverError = @typeInfo(@typeInfo(@TypeOf(pathing.resolveFileMutationTargetBounded)).@"fn".return_type.?).error_union.error_set;

const FileTargetWalk = struct {
    anchor_identity: file_mutation_contract.FileIdentity,
    target_identity: ?file_mutation_contract.FileIdentity,
};

const FileTargetWalkResult = union(enum) {
    failure: file_mutation_contract.FileTargetResolutionFailure,
    ok: FileTargetWalk,
};

/// Whether `target`, a canonical path from the resolver, is the hooks trust file of the profile fx uses. The
/// folder is resolved the way a target is, so a symlinked parent cannot hide the file. A process with no home
/// folder has no trust file, so nothing is refused. Names compare without case, because on macOS a name that
/// differs only in case can be the same file.
fn namesHooksTrustFile(alloc: std.mem.Allocator, target: []const u8) !bool {
    const home = io_mod.homeDir() orelse return false;
    const trust_path = try hooks_host.trust.path(alloc, home);
    defer alloc.free(trust_path);
    const folder = std.Io.Dir.path.dirname(trust_path) orelse return std.ascii.eqlIgnoreCase(target, trust_path);
    const resolved_folder = io_mod.realpathAlloc(alloc, folder) catch try alloc.dupe(u8, folder);
    defer alloc.free(resolved_folder);
    const resolved = try std.Io.Dir.path.join(alloc, &.{ resolved_folder, std.Io.Dir.path.basename(trust_path) });
    defer alloc.free(resolved);
    return std.ascii.eqlIgnoreCase(target, resolved);
}

pub fn prepareFileMutationTargets(
    alloc: std.mem.Allocator,
    workspace_root: []const u8,
    input: file_mutation_contract.FileMutationInput,
) FileTargetEvaluationError!file_mutation_contract.FileTargetPreparationResult {
    const mode: types.ResolveMode = switch (input) {
        .write => .create,
        .edit => .existing,
    };

    var primary_path_scratch: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var secondary_path_scratch: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var bounded_component_scratch: [file_mutation_contract.max_file_target_components]pathing.BoundedFileTargetComponent = undefined;
    const bounded = pathing.resolveFileMutationTargetBounded(
        workspace_root,
        input.path(),
        mode,
        &primary_path_scratch,
        &secondary_path_scratch,
        &bounded_component_scratch,
    ) catch |err| {
        const failure = normalizeFileTargetResolverError(err) catch |operational| return operational;
        return .{ .target_resolution_failure = failure };
    };

    if (!boundedResolutionValid(bounded)) {
        return .{ .target_resolution_failure = .invalid_path };
    }

    // Every file tool admits its target here, before any permission mode, so full access is checked too.
    if (try namesHooksTrustFile(alloc, bounded.canonical_target_path)) {
        return .{ .target_resolution_failure = .hooks_trust_file };
    }
    const component_count = bounded.relative_components.len;
    const traversal_count = component_count - 1;
    const worst_case_item_count = @max(component_count, 2);
    const proof_charge = file_mutation_contract.proofCharge(
        bounded.canonical_target_path.len,
        component_count,
        traversal_count,
        worst_case_item_count,
    ) orelse return .{ .target_resolution_failure = .policy_proof_too_large };
    if (proof_charge > file_mutation_contract.max_file_target_proof_bytes) {
        return .{ .target_resolution_failure = .policy_proof_too_large };
    }

    var traversal_scratch: [file_mutation_contract.max_file_target_components]file_mutation_contract.TraversalDirectory = undefined;
    const traversal = traversal_scratch[0..traversal_count];
    const walk = switch (try walkFileTargetDirectories(bounded, mode, traversal)) {
        .failure => |failure| return .{ .target_resolution_failure = failure },
        .ok => |value| value,
    };

    var draft_scratch: [file_mutation_contract.max_file_target_components + 1]FileTargetDraft = undefined;
    const item_count = assembleFileTargetDrafts(bounded, walk, traversal, &draft_scratch);
    const drafts = draft_scratch[0..item_count];

    return .{ .prepared = try ownedResolvedFileTargets(
        alloc,
        bounded,
        walk.anchor_identity,
        traversal,
        drafts,
    ) };
}

pub fn evaluateFileMutationTargets(
    alloc: std.mem.Allocator,
    workspace_root: []const u8,
    input: file_mutation_contract.FileMutationInput,
    permission_mode: types.PermissionMode,
    rules: types.PermissionRuleSet,
    session_grants: []const types.PermissionGrant,
    local_grants: []const types.PermissionGrant,
) FileTargetEvaluationError!file_mutation_contract.FileTargetPolicyResult {
    var prepared = switch (try prepareFileMutationTargets(
        alloc,
        workspace_root,
        input,
    )) {
        .target_resolution_failure => |failure| return .{ .target_resolution_failure = failure },
        .prepared => |value| value,
    };
    return evaluatePreparedFileMutationTargets(
        alloc,
        workspace_root,
        std.meta.activeTag(input),
        &prepared,
        permission_mode,
        rules,
        session_grants,
        local_grants,
    );
}

fn walkFileTargetDirectories(
    bounded: pathing.BoundedFileTargetResolution,
    mode: types.ResolveMode,
    traversal: []file_mutation_contract.TraversalDirectory,
) FileTargetEvaluationError!FileTargetWalkResult {
    const zio = io_mod.getIo();
    var current_dir = std.Io.Dir.openDirAbsolute(
        zio,
        bounded.canonical_target_path[0..bounded.anchor_path_end],
        .{ .follow_symlinks = false },
    ) catch |err| {
        const failure = normalizeDirOpenError(err) catch |operational| return operational;
        return .{ .failure = failure };
    };
    defer current_dir.close(zio);

    const anchor_stat = current_dir.statFile(zio, ".", .{ .follow_symlinks = false }) catch |err| {
        const failure = normalizeStatFileError(err) catch |operational| return operational;
        return .{ .failure = failure };
    };
    if (anchor_stat.kind != .directory) {
        return .{ .failure = .not_directory };
    }
    const anchor_identity = pathing.fileIdentity(
        try pathing.descriptorDevice(current_dir.handle),
        anchor_stat,
    );

    var missing_parent_seen = false;
    for (bounded.relative_components[0..traversal.len], 0..) |component, component_index| {
        const path_end = component.end;
        if (missing_parent_seen) {
            traversal[component_index] = .{
                .component_index = component_index,
                .path_end = path_end,
                .state = .{ .create = .{ .permission_target_index = undefined } },
            };
            continue;
        }

        const component_name = bounded.canonical_target_path[component.start..component.end];
        const next_dir = current_dir.openDir(zio, component_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => {
                if (mode == .existing) {
                    return .{ .failure = .file_not_found };
                }
                missing_parent_seen = true;
                traversal[component_index] = .{
                    .component_index = component_index,
                    .path_end = path_end,
                    .state = .{ .create = .{ .permission_target_index = undefined } },
                };
                continue;
            },
            else => {
                const failure = normalizeDirOpenError(err) catch |operational| return operational;
                return .{ .failure = failure };
            },
        };

        const child_stat = next_dir.statFile(zio, ".", .{ .follow_symlinks = false }) catch |err| {
            next_dir.close(zio);
            const failure = normalizeStatFileError(err) catch |operational| return operational;
            return .{ .failure = failure };
        };
        if (child_stat.kind != .directory) {
            next_dir.close(zio);
            return .{ .failure = .not_directory };
        }
        const child_device = pathing.descriptorDevice(next_dir.handle) catch |err| {
            next_dir.close(zio);
            return err;
        };
        const child_identity = pathing.fileIdentity(child_device, child_stat);
        traversal[component_index] = .{
            .component_index = component_index,
            .path_end = path_end,
            .state = .{ .existing = child_identity },
        };

        current_dir.close(zio);
        current_dir = next_dir;
    }

    const target_component = bounded.relative_components[bounded.relative_components.len - 1];
    const target_name = bounded.canonical_target_path[target_component.start..target_component.end];
    var target_identity: ?file_mutation_contract.FileIdentity = null;
    if (!missing_parent_seen) {
        const target_stat = current_dir.statFile(zio, target_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => if (mode == .existing) {
                return .{ .failure = .file_not_found };
            } else null,
            else => {
                const failure = normalizeStatFileError(err) catch |operational| return operational;
                return .{ .failure = failure };
            },
        };
        if (target_stat) |stat| {
            target_identity = pathing.fileIdentity(
                try pathing.directoryEntryDevice(current_dir, target_name),
                stat,
            );
        }
    }

    return .{ .ok = .{
        .anchor_identity = anchor_identity,
        .target_identity = target_identity,
    } };
}

fn assembleFileTargetDrafts(
    bounded: pathing.BoundedFileTargetResolution,
    walk: FileTargetWalk,
    traversal: []file_mutation_contract.TraversalDirectory,
    drafts: []FileTargetDraft,
) usize {
    var item_count: usize = 0;
    drafts[item_count] = .{
        .kind = .target,
        .disposition = .target_entry,
        .path_end = bounded.canonical_target_path.len,
        .expected_identity = walk.target_identity,
    };
    item_count += 1;

    if (traversal.len == 0) {
        drafts[item_count] = .{
            .kind = .parent,
            .disposition = .existing_parent,
            .path_end = bounded.anchor_path_end,
            .expected_identity = walk.anchor_identity,
        };
    } else {
        const parent_index = traversal.len - 1;
        drafts[item_count] = switch (traversal[parent_index].state) {
            .existing => |identity| .{
                .kind = .parent,
                .disposition = .existing_parent,
                .path_end = traversal[parent_index].path_end,
                .expected_identity = identity,
            },
            .create => .{
                .kind = .parent,
                .disposition = .create_parent,
                .path_end = traversal[parent_index].path_end,
                .expected_identity = null,
            },
        };
        switch (traversal[parent_index].state) {
            .existing => {},
            .create => traversal[parent_index].state.create.permission_target_index = item_count,
        }
    }
    item_count += 1;

    var parent_index = if (traversal.len > 1) traversal.len - 1 else 0;
    while (parent_index > 0) {
        parent_index -= 1;
        switch (traversal[parent_index].state) {
            .existing => {},
            .create => {
                traversal[parent_index].state.create.permission_target_index = item_count;
                drafts[item_count] = .{
                    .kind = .parent,
                    .disposition = .create_parent,
                    .path_end = traversal[parent_index].path_end,
                    .expected_identity = null,
                };
                item_count += 1;
            },
        }
    }
    return item_count;
}

fn ownedResolvedFileTargets(
    alloc: std.mem.Allocator,
    bounded: pathing.BoundedFileTargetResolution,
    anchor_identity: file_mutation_contract.FileIdentity,
    traversal: []const file_mutation_contract.TraversalDirectory,
    drafts: []const FileTargetDraft,
) error{OutOfMemory}!file_mutation_contract.ResolvedFileMutationTargets {
    const canonical_target_path = try alloc.dupe(u8, bounded.canonical_target_path);
    errdefer alloc.free(canonical_target_path);
    const relative_components = try alloc.alloc(file_mutation_contract.PathSpan, bounded.relative_components.len);
    errdefer alloc.free(relative_components);
    const traversal_directories = try alloc.alloc(file_mutation_contract.TraversalDirectory, traversal.len);
    errdefer alloc.free(traversal_directories);
    const items = try alloc.alloc(file_mutation_contract.ResolvedPermissionTarget, drafts.len);
    errdefer alloc.free(items);

    for (bounded.relative_components, relative_components) |source, *destination| {
        destination.* = .{ .start = source.start, .end = source.end };
    }
    @memcpy(traversal_directories, traversal);
    for (drafts, items) |draft, *item| {
        item.* = .{
            .kind = draft.kind,
            .disposition = draft.disposition,
            .path_end = draft.path_end,
            .expected_identity = draft.expected_identity,
        };
    }

    return .{
        .canonical_target_path = canonical_target_path,
        .anchor = .{
            .scope = if (bounded.anchor_is_external) .external else .workspace,
            .path_end = bounded.anchor_path_end,
            .identity = anchor_identity,
            .relative_components = relative_components,
        },
        .traversal_directories = traversal_directories,
        .items = items,
    };
}

fn boundedResolutionValid(resolution: pathing.BoundedFileTargetResolution) bool {
    if (resolution.canonical_target_path.len == 0) return false;
    if (!std.Io.Dir.path.isAbsolute(resolution.canonical_target_path)) return false;
    if (resolution.anchor_path_end == 0 or resolution.anchor_path_end > resolution.canonical_target_path.len) return false;
    if (resolution.relative_components.len == 0) return false;
    if (resolution.relative_components.len > file_mutation_contract.max_file_target_components) return false;

    var expected_start = if (resolution.anchor_path_end == 1)
        resolution.anchor_path_end
    else
        resolution.anchor_path_end + 1;
    for (resolution.relative_components) |component| {
        if (component.start != expected_start) return false;
        if (component.end <= component.start or component.end > resolution.canonical_target_path.len) return false;
        expected_start = component.end + 1;
    }
    return resolution.relative_components[resolution.relative_components.len - 1].end == resolution.canonical_target_path.len;
}

fn normalizeFileTargetResolverError(err: FileTargetResolverError) FileTargetEvaluationError!file_mutation_contract.FileTargetResolutionFailure {
    return switch (err) {
        error.PathOutsideWorkspace => .path_outside_workspace,
        error.FileNotFound => .file_not_found,
        error.HomeNotSet => .home_not_set,
        error.InvalidPath => .invalid_path,
        error.WorkspaceUnavailable => .workspace_unavailable,
        error.TooManyPathComponents => .too_many_path_components,
        error.AccessDenied, error.PermissionDenied => .access_denied,
        error.NotDir => .not_directory,
        error.SymLinkLoop => .symlink_loop,
        error.NameTooLong => .name_too_long,
        error.BadPathName => .bad_path_name,
        error.NotLink, error.IsDir, error.PathAlreadyExists => .path_state_changed,
        error.OperationUnsupported, error.UnsupportedReparsePointType => .unsupported_path_operation,
        error.NoDevice,
        error.NetworkNotFound,
        error.UnrecognizedVolume,
        error.InputOutput,
        error.FileSystem,
        error.FileTooBig,
        error.NoSpaceLeft,
        error.ReadOnlyFileSystem,
        error.DeviceBusy,
        error.FileBusy,
        error.PipeBusy,
        error.FileLocksUnsupported,
        error.WouldBlock,
        error.AntivirusInterference,
        error.Streaming,
        => .filesystem_unavailable,
        error.Canceled => error.Canceled,
        error.Unexpected => error.Unexpected,
        error.SystemResources => error.SystemResources,
        error.ProcessFdQuotaExceeded => error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded => error.SystemFdQuotaExceeded,
    };
}

fn normalizeDirOpenError(err: std.Io.Dir.OpenError) FileTargetEvaluationError!file_mutation_contract.FileTargetResolutionFailure {
    return switch (err) {
        error.FileNotFound => .file_not_found,
        error.NotDir => .not_directory,
        error.AccessDenied, error.PermissionDenied => .access_denied,
        error.SymLinkLoop => .symlink_loop,
        error.NoDevice, error.NetworkNotFound => .filesystem_unavailable,
        error.NameTooLong => .name_too_long,
        error.BadPathName => .bad_path_name,
        error.Canceled => error.Canceled,
        error.Unexpected => error.Unexpected,
        error.SystemResources => error.SystemResources,
        error.ProcessFdQuotaExceeded => error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded => error.SystemFdQuotaExceeded,
    };
}

fn normalizeStatFileError(err: std.Io.Dir.StatFileError) FileTargetEvaluationError!file_mutation_contract.FileTargetResolutionFailure {
    return switch (err) {
        error.FileNotFound => .file_not_found,
        error.AccessDenied, error.PermissionDenied => .access_denied,
        error.NotDir => .not_directory,
        error.SymLinkLoop => .symlink_loop,
        error.NameTooLong => .name_too_long,
        error.BadPathName => .bad_path_name,
        error.IsDir, error.PathAlreadyExists => .path_state_changed,
        error.PipeBusy,
        error.NoDevice,
        error.NetworkNotFound,
        error.AntivirusInterference,
        error.FileTooBig,
        error.NoSpaceLeft,
        error.ReadOnlyFileSystem,
        error.DeviceBusy,
        error.FileLocksUnsupported,
        error.FileBusy,
        error.WouldBlock,
        error.Streaming,
        => .filesystem_unavailable,
        error.Canceled => error.Canceled,
        error.Unexpected => error.Unexpected,
        error.SystemResources => error.SystemResources,
        error.ProcessFdQuotaExceeded => error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded => error.SystemFdQuotaExceeded,
    };
}

fn ownedPermissionCallTargets(
    alloc: std.mem.Allocator,
    source: []const ResolvedPermissionCallTarget,
) !PermissionCallTargets {
    const items = try alloc.alloc(PermissionCallTarget, source.len);
    errdefer alloc.free(items);

    var initialized: usize = 0;
    errdefer {
        for (items[0..initialized]) |target| alloc.free(target.path);
    }

    for (source, 0..) |target, index| {
        items[index] = .{
            .role = target.role,
            .path = try alloc.dupe(u8, target.path),
        };
        initialized += 1;
    }
    return .{ .items = items };
}

pub fn resolveFileToolPath(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    tool_name: []const u8,
    path_arg: []const u8,
    mode: types.ResolveMode,
) ![]const u8 {
    if (!allowsExternalPath(tool_name)) {
        return pathing.resolveWorkspacePath(arena, workspace_root, path_arg, mode);
    }

    return switch (mode) {
        .existing => pathing.resolveWorkspaceOrExternalPath(arena, workspace_root, path_arg),
        .create => pathing.resolveWorkspaceOrExternalCreatePath(arena, workspace_root, path_arg),
    };
}

fn testWriteMutationInput(path: []const u8) file_mutation_contract.FileMutationInput {
    return .{ .write = .{
        .path = @constCast(path),
        .content = @constCast("x"),
    } };
}

fn testEditMutationInput(path: []const u8) file_mutation_contract.FileMutationInput {
    return .{ .edit = .{
        .path = @constCast(path),
        .old_string = @constCast("a"),
        .new_string = @constCast("b"),
    } };
}

fn checkFileTargetPreparationAllocationFailures(alloc: std.mem.Allocator, workspace: []const u8) !void {
    var prepared = switch (try prepareFileMutationTargets(
        alloc,
        workspace,
        testWriteMutationInput("existing/nested/file.txt"),
    )) {
        .target_resolution_failure => return error.TestUnexpectedResult,
        .prepared => |value| value,
    };
    defer prepared.deinit(alloc);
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

test "the hooks trust file is refused as a file-mutation target, and a file beside it is not" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try tmp.dir.createDirPath(io_mod.getIo(), ".fx");
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    // The workspace is the home folder, so the trust file is inside it and resolves like any target.
    switch (try prepareFileMutationTargets(alloc, home, testWriteMutationInput(".fx/hooks-trust.json"))) {
        .target_resolution_failure => |failure| try std.testing.expectEqual(
            file_mutation_contract.FileTargetResolutionFailure.hooks_trust_file,
            failure,
        ),
        .prepared => return error.TestExpectedRefusal,
    }
    var beside = switch (try prepareFileMutationTargets(alloc, home, testWriteMutationInput(".fx/hooks.json"))) {
        .target_resolution_failure => return error.TestUnexpectedResult,
        .prepared => |value| value,
    };
    defer beside.deinit(alloc);
}

test "permissionTargetForCall preserves run_command cwd targets" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const explicit_workspace_cwd: types.ToolCall = .{
        .id = "call_1",
        .name = "run_command",
        .arguments_json = "{\"command\":\"npm run dev\",\"cwd\":\".\"}",
    };
    const default_workspace_cwd: types.ToolCall = .{
        .id = "call_2",
        .name = "run_command",
        .arguments_json = "{\"command\":\"zig build\"}",
    };

    try std.testing.expectEqualStrings("/tmp/workspace::npm run dev", try permissionTargetForCall(arena, "/tmp/workspace", explicit_workspace_cwd, .command_cwd));
    try std.testing.expectEqualStrings("/tmp/workspace::zig build", try permissionTargetForCall(arena, "/tmp/workspace", default_workspace_cwd, .command_cwd));
}

test "permissionTargetForCall decides toolbox opens and install skill targets" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The target is the skill the open names, never the raw location.
    const skill_call: types.ToolCall = .{
        .id = "call_1",
        .name = "toolbox",
        .arguments_json = "{\"open\":\"/tmp/outside</path>\\ninjected\"}",
        .toolbox_lookup = .{ .permission = "skill", .target = "vercel-react-best-practices" },
    };
    const install_call: types.ToolCall = .{
        .id = "call_2",
        .name = "install_skill",
        .arguments_json = "{\"source\":\"https://github.com/vercel-labs/skills\",\"skill\":\"find-skills\"}",
    };
    const install_source_only_call: types.ToolCall = .{
        .id = "call_3",
        .name = "install_skill",
        .arguments_json = "{\"source\":\"vercel-labs/skills\"}",
    };

    try std.testing.expectEqualStrings("vercel-react-best-practices", try permissionTargetForCall(arena, "/tmp/workspace", skill_call, .none));
    try std.testing.expectEqualStrings("https://github.com/vercel-labs/skills#find-skills", try permissionTargetForCall(arena, "/tmp/workspace", install_call, .none));
    try std.testing.expectEqualStrings("vercel-labs/skills", try permissionTargetForCall(arena, "/tmp/workspace", install_source_only_call, .none));
    try std.testing.expectEqualStrings("skill", permissionNameForTool("skill"));
    try std.testing.expectEqualStrings("skill", permissionNameForTool("install_skill"));
}

test "web_search permission target is whole tool name" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const first: types.ToolCall = .{
        .id = "call_1",
        .name = "web_search",
        .arguments_json = "{\"query\":\"latest Zig release\"}",
    };
    const second: types.ToolCall = .{
        .id = "call_2",
        .name = "web_search",
        .arguments_json = "{\"query\":\"current Vercel news\",\"allowed_domains\":[\"vercel.com\"]}",
    };

    try std.testing.expectEqualStrings("web_search", try permissionTargetForCall(arena, "/tmp/workspace", first, .none));
    try std.testing.expectEqualStrings("web_search", try permissionTargetForCall(arena, "/tmp/workspace", second, .none));
    try std.testing.expectEqualStrings("web_search", permissionNameForTool("web_search"));
}

test "web_search session grant authorizes subsequent query" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const grants = [_]types.PermissionGrant{
        .{ .tool_name = @constCast("web_search"), .target_path = @constCast("web_search"), .shell_epoch = 0 },
    };

    const target = try permissionTargetForCall(arena, "/tmp/workspace", .{
        .id = "call_1",
        .name = "web_search",
        .arguments_json = "{\"query\":\"current Vercel news\"}",
    }, .none);

    try std.testing.expect(sessionGrantAllowed(&grants, "web_search", target));
}

test "permissionTargetsForCall exposes every canonical Vision path" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    inline for (.{ "first.png", "second.png" }) |name| {
        var file = try tmp.dir.createFile(std.testing.io, name, .{});
        file.close(std.testing.io);
    }

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const first = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "first.png");
    defer alloc.free(first);
    const second = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "second.png");
    defer alloc.free(second);
    const arguments = try alloc.print(
        "{{\"paths\":[\"first.png\",\"{s}\"],\"focus\":\"compare\"}}",
        .{second},
    );
    defer alloc.free(arguments);

    var targets = try permissionTargetsForCall(alloc, workspace, .{
        .id = "vision_paths",
        .name = "vision",
        .arguments_json = arguments,
    }, .none);
    defer targets.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), targets.items.len);
    try std.testing.expectEqualStrings("image", targets.items[0].role);
    try std.testing.expectEqualStrings(first, targets.items[0].path);
    try std.testing.expectEqualStrings("image", targets.items[1].role);
    try std.testing.expectEqualStrings(second, targets.items[1].path);

    var id_targets = try permissionTargetsForCall(alloc, workspace, .{
        .id = "vision_ids",
        .name = "vision",
        .arguments_json = "{\"image_ids\":[1],\"focus\":\"inspect\"}",
    }, .none);
    defer id_targets.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), id_targets.items.len);
    try std.testing.expectEqualStrings("vision", id_targets.items[0].path);
}

test "permissionTargetsForCall rejects duplicate canonical Vision paths" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "image.png", .{});
    file.close(std.testing.io);

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const absolute = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "image.png");
    defer alloc.free(absolute);
    const arguments = try alloc.print(
        "{{\"paths\":[\"image.png\",\"{s}\"],\"focus\":\"compare\"}}",
        .{absolute},
    );
    defer alloc.free(arguments);

    try std.testing.expectError(
        error.InvalidToolArguments,
        permissionTargetsForCall(alloc, workspace, .{
            .id = "vision_duplicate_paths",
            .name = "vision",
            .arguments_json = arguments,
        }, .none),
    );
}

test "permissionTargetForCall covers active target kinds" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(std.testing.io, "workspace/src");
    {
        var file = try tmp.dir.createFile(std.testing.io, "workspace/src/app.zig", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "pub fn main() void {}\n");
    }

    const workspace = try @import("shared").io.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const src_dir = try std.Io.Dir.path.join(alloc, &.{ workspace, "src" });
    defer alloc.free(src_dir);
    const app_file = try std.Io.Dir.path.join(alloc, &.{ workspace, "src/app.zig" });
    defer alloc.free(app_file);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_]struct {
        call: types.ToolCall,
        target_kind: PermissionTargetKind,
        expected: []const u8,
    }{
        .{
            .call = .{ .id = "grep", .name = "grep_files", .arguments_json = "{\"pattern\":\"main\",\"path\":\"src\"}" },
            .target_kind = .path_optional_existing,
            .expected = src_dir,
        },
        .{
            .call = .{ .id = "glob_root", .name = "glob_files", .arguments_json = "{\"pattern\":\"*.zig\",\"path\":\"\"}" },
            .target_kind = .path_optional_existing,
            .expected = workspace,
        },
        .{
            .call = .{ .id = "grep_root", .name = "grep_files", .arguments_json = "{\"pattern\":\"main\"}" },
            .target_kind = .path_optional_existing,
            .expected = workspace,
        },
        .{
            .call = .{ .id = "read", .name = "read_file", .arguments_json = "{\"path\":\"src/app.zig\"}" },
            .target_kind = .path_existing,
            .expected = app_file,
        },
        .{
            .call = .{ .id = "ask", .name = "ask_user_question", .arguments_json = "{}" },
            .target_kind = .none,
            .expected = "ask_user_question",
        },
    };

    for (cases) |case| {
        try std.testing.expectEqualStrings(case.expected, try permissionTargetForCall(arena, workspace, case.call, case.target_kind));
    }
}

test "permissionTargetForCall resolves external absolute file tool targets" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(std.testing.io, "workspace");
    try tmp.dir.createDirPath(std.testing.io, "external");
    {
        var file = try tmp.dir.createFile(std.testing.io, "external/app.zig", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "pub fn main() void {}\n");
    }

    const workspace = try @import("shared").io.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external_file = try @import("shared").io.dirRealpathAlloc(alloc, tmp.dir, "external/app.zig");
    defer alloc.free(external_file);
    const external_new_file = try std.Io.Dir.path.join(alloc, &.{ std.Io.Dir.path.dirname(external_file).?, "new.zig" });
    defer alloc.free(external_new_file);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const read_call: types.ToolCall = .{
        .id = "read",
        .name = "read_file",
        .arguments_json = try arena.print("{{\"path\":\"{s}\"}}", .{external_file}),
    };
    try std.testing.expectEqualStrings(external_file, try permissionTargetForCall(arena, workspace, read_call, .path_existing));

    const write_call: types.ToolCall = .{
        .id = "write",
        .name = "write_file",
        .arguments_json = try arena.print("{{\"path\":\"{s}\",\"content\":\"\"}}", .{external_new_file}),
    };
    try std.testing.expectError(
        error.TypedFileMutationTargetRequired,
        permissionTargetForCall(arena, workspace, write_call, .none),
    );

    const edit_call: types.ToolCall = .{
        .id = "edit",
        .name = "edit_file",
        .arguments_json = try arena.print("{{\"path\":\"{s}\",\"old_string\":\"main\",\"new_string\":\"start\"}}", .{external_file}),
    };
    try std.testing.expectError(
        error.TypedFileMutationTargetRequired,
        permissionTargetForCall(arena, workspace, edit_call, .none),
    );
}

test "command cwd and grep accept explicit external paths" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "shared/src");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const shared = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "shared");
    defer alloc.free(shared);
    const active_entries = [_]workspace_access.Entry{.{
        .path = @constCast(shared),
        .saved = true,
        .command_line = false,
        .available = true,
        .active = true,
    }};
    const active_scope = workspace_access.AccessScope{
        .primary_directory = workspace,
        .additional_directories = &active_entries,
    };
    const removed_scope = workspace_access.AccessScope.primaryOnly(workspace);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const call = types.ToolCall{
        .id = "cwd",
        .name = "run_command",
        .arguments_json = try arena_state.allocator().print("{{\"command\":\"pwd\",\"cwd\":\"{s}\"}}", .{shared}),
    };
    const cwd = try resolveCommandCwdForCallInScope(alloc, active_scope, call);
    defer alloc.free(cwd);
    try std.testing.expectEqualStrings(shared, cwd);
    const external_cwd = try resolveCommandCwdForCallInScope(alloc, removed_scope, call);
    defer alloc.free(external_cwd);
    try std.testing.expectEqualStrings(shared, external_cwd);

    const search_call = types.ToolCall{
        .id = "search",
        .name = "grep_files",
        .arguments_json = try arena_state.allocator().print("{{\"pattern\":\"needle\",\"path\":\"{s}\"}}", .{shared}),
    };
    const search_target = try permissionTargetForCallInScope(arena_state.allocator(), active_scope, search_call, .path_optional_existing);
    try std.testing.expectEqualStrings(shared, search_target);
    const external_search_target = try permissionTargetForCallInScope(arena_state.allocator(), removed_scope, search_call, .path_optional_existing);
    try std.testing.expectEqualStrings(shared, external_search_target);
}

test "command permission target treats a textual null cwd as absent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const target = try permissionTargetForCall(arena, "/tmp/workspace", .{
        .id = "terminal",
        .name = "terminal",
        .arguments_json = "{\"action\":\"exec\",\"command\":\"ls\",\"cwd\":\" NULL \"}",
    }, .command_cwd);

    try std.testing.expectEqualStrings("/tmp/workspace::ls", target);
}

test "web_fetch permission target is canonical domain rather than full url" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const target = try permissionTargetForCall(arena, "/tmp/workspace", .{
        .id = "fetch",
        .name = "web_fetch",
        .arguments_json = "{\"url\":\"https://Example.COM./docs?q=1\",\"prompt\":\"extract\"}",
    }, .none);

    try std.testing.expectEqualStrings("domain:example.com", target);
}

test "web_fetch permission target supports bracketed ipv6 literal urls" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const target = try permissionTargetForCall(arena, "/tmp/workspace", .{
        .id = "fetch",
        .name = "web_fetch",
        .arguments_json = "{\"url\":\"https://[2606:4700:4700::1111]/dns-query\",\"prompt\":\"extract\"}",
    }, .none);

    try std.testing.expectEqualStrings("domain:[2606:4700:4700::1111]", target);
    try std.testing.expect(isCanonicalWebFetchDomainPattern(target));
}

test "web_fetch exact matcher never calls generic url wildcard matcher" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const target = try permissionTargetForCall(arena, "/tmp/workspace", .{
        .id = "fetch",
        .name = "web_fetch",
        .arguments_json = "{\"url\":\"https://example.com/docs\",\"prompt\":\"extract\"}",
    }, .none);

    var rules_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("url"), .pattern = @constCast("https://example.com/*"), .action = .allow },
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("domain:*.com"), .action = .allow },
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("domain:example.com?"), .action = .allow },
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("domain:example.com"), .action = .allow },
    };
    const rules: types.PermissionRuleSet = .{ .rules = &rules_buf };

    var generic_only = [_]types.PermissionRule{
        .{ .permission = @constCast("url"), .pattern = @constCast("https://example.com/*"), .action = .allow },
    };
    try std.testing.expectEqual(RuleDecision.none, try ruleDecisionFor(alloc, .{ .rules = &generic_only }, "/tmp/workspace", "web_fetch", target, .none));
    try std.testing.expectEqual(RuleDecision.allow, try ruleDecisionFor(alloc, rules, "/tmp/workspace", "web_fetch", target, .none));
}

test "file target preparation owns a policy-neutral proof consumed by policy evaluation" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/existing");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var prepared = switch (try prepareFileMutationTargets(
        alloc,
        workspace,
        testWriteMutationInput("existing/nested/file.txt"),
    )) {
        .target_resolution_failure => return error.TestUnexpectedResult,
        .prepared => |value| value,
    };
    defer prepared.deinit(alloc);

    try std.testing.expect(prepared.proofValid());
    try std.testing.expectEqualStrings(workspace, prepared.anchorPath());
    try std.testing.expectEqual(@as(usize, 3), prepared.anchor.relative_components.len);
    try std.testing.expectEqual(@as(usize, 2), prepared.traversal_directories.len);
    try std.testing.expectEqual(@as(usize, 2), prepared.items.len);
    const canonical_ptr = prepared.canonical_target_path.ptr;

    const result = try evaluatePreparedFileMutationTargets(
        alloc,
        workspace,
        .write,
        &prepared,
        .ask,
        .{},
        &.{},
        &.{},
    );
    var evaluated = switch (result) {
        .evaluated => |value| value,
        else => return error.TestUnexpectedResult,
    };
    defer evaluated.deinitOwned(alloc);

    try std.testing.expect(!prepared.owns_memory);
    try std.testing.expectEqual(canonical_ptr, evaluated.canonical_target_path.ptr);
    try std.testing.expect(evaluated.prompt_required);
    try std.testing.expect(evaluated.proofValid());
}

test "file target preparation cleans every partial allocation failure" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/existing");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkFileTargetPreparationAllocationFailures,
        .{workspace},
    );
}

test "file target evaluator returns ordered complete workspace proof" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/existing");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    const result = try evaluateFileMutationTargets(
        arena,
        workspace,
        testWriteMutationInput("existing/a/b/file.txt"),
        .ask,
        .{},
        &.{},
        &.{},
    );

    const evaluated = switch (result) {
        .evaluated => |value| value,
        else => return error.TestUnexpectedResult,
    };

    try std.testing.expectEqualStrings(workspace, evaluated.anchorPath());
    try std.testing.expectEqual(.workspace, evaluated.anchor.scope);
    try std.testing.expectEqual(.directory, evaluated.anchor.identity.kind);
    try std.testing.expect(evaluated.anchor.identity.inode != 0);
    try std.testing.expect(evaluated.anchor.identity.device != 0);
    try std.testing.expectEqual(@as(usize, 4), evaluated.anchor.relative_components.len);
    try std.testing.expectEqualStrings("existing", evaluated.component(evaluated.anchor.relative_components[0]));
    try std.testing.expectEqualStrings("a", evaluated.component(evaluated.anchor.relative_components[1]));
    try std.testing.expectEqualStrings("b", evaluated.component(evaluated.anchor.relative_components[2]));
    try std.testing.expectEqualStrings("file.txt", evaluated.component(evaluated.anchor.relative_components[3]));

    try std.testing.expectEqual(@as(usize, 3), evaluated.traversal_directories.len);
    try std.testing.expectEqual(@as(usize, 0), evaluated.traversal_directories[0].component_index);
    try std.testing.expectEqual(.directory, evaluated.traversal_directories[0].state.existing.kind);
    try std.testing.expect(evaluated.traversal_directories[0].state.existing.inode != evaluated.anchor.identity.inode);
    try std.testing.expectEqual(@as(usize, 2), evaluated.traversal_directories[1].state.create.permission_target_index);
    try std.testing.expectEqual(@as(usize, 1), evaluated.traversal_directories[2].state.create.permission_target_index);

    try std.testing.expectEqual(@as(usize, 3), evaluated.items.len);
    try std.testing.expectEqual(.target, evaluated.items[0].kind);
    try std.testing.expectEqual(.target_entry, evaluated.items[0].disposition);
    try std.testing.expect(evaluated.items[0].expected_identity == null);
    try std.testing.expectEqualStrings("existing/a/b/file.txt", evaluated.permissionPath(evaluated.items[0])[workspace.len + 1 ..]);
    try std.testing.expectEqual(.parent, evaluated.items[1].kind);
    try std.testing.expectEqual(.create_parent, evaluated.items[1].disposition);
    try std.testing.expectEqualStrings("existing/a/b", evaluated.permissionPath(evaluated.items[1])[workspace.len + 1 ..]);
    try std.testing.expectEqual(.parent, evaluated.items[2].kind);
    try std.testing.expectEqual(.create_parent, evaluated.items[2].disposition);
    try std.testing.expectEqualStrings("existing/a", evaluated.permissionPath(evaluated.items[2])[workspace.len + 1 ..]);
    try std.testing.expect(evaluated.prompt_required);
}

test "file target evaluator scans immediate parent deny after target ask" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/existing");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var rules = [_]types.PermissionRule{
        .{ .permission = @constCast("edit"), .pattern = @constCast("existing/a/b/file.txt"), .action = .ask },
        .{ .permission = @constCast("edit"), .pattern = @constCast("existing/a/b"), .action = .deny },
    };

    const result = try evaluateFileMutationTargets(
        arena,
        workspace,
        testWriteMutationInput("existing/a/b/file.txt"),
        .ask,
        .{ .rules = &rules },
        &.{},
        &.{},
    );

    switch (result) {
        .policy_denied => |denied| try std.testing.expectEqual(@as(usize, 1), denied.target_index),
        else => return error.TestUnexpectedResult,
    }
}

test "file target evaluator scans intermediate deny before grants" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/existing");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var rules = [_]types.PermissionRule{
        .{ .permission = @constCast("edit"), .pattern = @constCast("existing/a/b/file.txt"), .action = .ask },
        .{ .permission = @constCast("edit"), .pattern = @constCast("existing/a"), .action = .deny },
    };
    const grants = [_]types.PermissionGrant{.{
        .shell_epoch = 0,
        .tool_name = @constCast("edit"),
        .target_path = @constCast("/**"),
    }};

    const result = try evaluateFileMutationTargets(
        arena,
        workspace,
        testWriteMutationInput("existing/a/b/file.txt"),
        .ask,
        .{ .rules = &rules },
        &grants,
        &.{},
    );

    switch (result) {
        .policy_denied => |denied| try std.testing.expectEqual(@as(usize, 2), denied.target_index),
        else => return error.TestUnexpectedResult,
    }
}

test "file target evaluator records existing traversal and target identities" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/existing/deeper");
    var file = try tmp.dir.createFile(io_mod.getIo(), "workspace/existing/deeper/file.txt", .{});
    file.close(io_mod.getIo());

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const expected_target = try std.Io.Dir.path.join(arena, &.{ workspace, "existing", "deeper", "file.txt" });
    const expected_target_stat = try std.Io.Dir.cwd().statFile(io_mod.getIo(), expected_target, .{ .follow_symlinks = false });

    const result = try evaluateFileMutationTargets(
        arena,
        workspace,
        testEditMutationInput("existing/deeper/file.txt"),
        .auto,
        .{},
        &.{},
        &.{},
    );
    const evaluated = switch (result) {
        .evaluated => |value| value,
        else => return error.TestUnexpectedResult,
    };

    try std.testing.expect(evaluated.prompt_required);
    try std.testing.expectEqual(@as(usize, 2), evaluated.traversal_directories.len);
    try std.testing.expectEqual(.directory, evaluated.traversal_directories[0].state.existing.kind);
    try std.testing.expectEqual(.directory, evaluated.traversal_directories[1].state.existing.kind);
    try std.testing.expectEqual(@as(usize, 2), evaluated.items.len);
    try std.testing.expectEqual(.file, evaluated.items[0].expected_identity.?.kind);
    try std.testing.expectEqual(@as(u64, @intCast(expected_target_stat.inode)), evaluated.items[0].expected_identity.?.inode);
    try std.testing.expectEqual(.existing_parent, evaluated.items[1].disposition);
    try std.testing.expectEqual(
        evaluated.traversal_directories[1].state.existing.inode,
        evaluated.items[1].expected_identity.?.inode,
    );
}

test "file target evaluator binds external parent and grant state" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    var file = try tmp.dir.createFile(io_mod.getIo(), "external/file.txt", .{});
    file.close(io_mod.getIo());

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);
    const target = try std.Io.Dir.path.join(arena, &.{ external, "file.txt" });
    const grants = [_]types.PermissionGrant{.{
        .shell_epoch = 0,
        .tool_name = @constCast("edit"),
        .target_path = @constCast("/**"),
    }};

    const result = try evaluateFileMutationTargets(
        arena,
        workspace,
        testEditMutationInput(target),
        .ask,
        .{},
        &grants,
        &.{},
    );
    const evaluated = switch (result) {
        .evaluated => |value| value,
        else => return error.TestUnexpectedResult,
    };

    try std.testing.expectEqual(.external, evaluated.anchor.scope);
    try std.testing.expectEqualStrings(external, evaluated.anchorPath());
    try std.testing.expectEqual(.directory, evaluated.anchor.identity.kind);
    try std.testing.expect(evaluated.anchor.identity.device != 0);
    try std.testing.expectEqual(@as(usize, 1), evaluated.anchor.relative_components.len);
    try std.testing.expectEqual(@as(usize, 0), evaluated.traversal_directories.len);
    try std.testing.expectEqual(@as(usize, 2), evaluated.items.len);
    try std.testing.expect(evaluated.items[0].session_grant_allowed);
    try std.testing.expect(evaluated.items[1].session_grant_allowed);
    try std.testing.expect(!evaluated.prompt_required);
    try std.testing.expectEqual(
        evaluated.anchor.identity.inode,
        evaluated.items[1].expected_identity.?.inode,
    );
}

test "file target evaluator requires approval for unconfigured external target in auto mode" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);
    const target = try std.Io.Dir.path.join(arena, &.{ external, "new", "file.txt" });

    const result = try evaluateFileMutationTargets(
        arena,
        workspace,
        testWriteMutationInput(target),
        .auto,
        .{},
        &.{},
        &.{},
    );
    const evaluated = switch (result) {
        .evaluated => |value| value,
        else => return error.TestUnexpectedResult,
    };

    try std.testing.expectEqual(.external, evaluated.anchor.scope);
    try std.testing.expectEqualStrings(external, evaluated.anchorPath());
    try std.testing.expectEqual(@as(usize, 2), evaluated.anchor.relative_components.len);
    try std.testing.expectEqual(@as(usize, 1), evaluated.traversal_directories.len);
    try std.testing.expectEqual(@as(usize, 1), evaluated.traversal_directories[0].state.create.permission_target_index);
    try std.testing.expect(evaluated.prompt_required);
}

test "file target evaluator propagates only operational failures" {
    try std.testing.expectError(error.Canceled, normalizeFileTargetResolverError(error.Canceled));
    try std.testing.expectError(error.Unexpected, normalizeFileTargetResolverError(error.Unexpected));
    try std.testing.expectError(error.SystemResources, normalizeDirOpenError(error.SystemResources));
    try std.testing.expectError(error.ProcessFdQuotaExceeded, normalizeDirOpenError(error.ProcessFdQuotaExceeded));
    try std.testing.expectError(error.SystemFdQuotaExceeded, normalizeStatFileError(error.SystemFdQuotaExceeded));

    const alloc = testing_allocator.no_resize;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        evaluateFileMutationTargets(
            failing.allocator(),
            workspace,
            testWriteMutationInput("file.txt"),
            .auto,
            .{},
            &.{},
            &.{},
        ),
    );
    try std.testing.expect(failing.has_induced_failure);
}

test "the host tells an external grant whether its target is a folder" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "external/dir");
    var file = try tmp.dir.createFile(std.testing.io, "external/dir/notes.txt", .{});
    file.close(std.testing.io);
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external/dir");
    defer alloc.free(dir);
    const notes = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external/dir/notes.txt");
    defer alloc.free(notes);

    try std.testing.expect(namesExistingFolder(dir));
    try std.testing.expect(!namesExistingFolder(notes));
    try std.testing.expect(!namesExistingFolder("relative/dir"));

    const grants = try permissions.suggestedSessionGrants(alloc, "/no/such/workspace", "read_file", dir, .path_existing, 0, namesExistingFolder(dir));
    defer types.freePermissionGrantSlice(alloc, grants);
    const pattern = try alloc.print("{s}/**", .{dir});
    defer alloc.free(pattern);
    try std.testing.expectEqualStrings(pattern, grants[0].target_path);
}
