const std = @import("std");
const testing_allocator = @import("../shared/testing_allocator.zig");
const builtin_mod = @import("builtin");
const file_mutation_contract = @import("../tooling/file_mutation_contract.zig");
const io_mod = @import("../shared/io.zig");
const types = @import("../shared/types.zig");

const PathScope = enum {
    workspace_only,
    workspace_or_external,
    workspace_or_external_create,
};

const ResolvedInput = struct {
    absolute: []const u8,
    external_intent: bool,
};

const ExternalPathInput = union(enum) {
    absolute: []const u8,
    home_relative: []const u8,
    workspace_relative: []const u8,
};

pub const BoundedFileTargetComponent = struct {
    start: usize,
    end: usize,
};

pub const BoundedFileTargetResolution = struct {
    canonical_target_path: []const u8,
    anchor_path_end: usize,
    anchor_is_external: bool,
    relative_components: []const BoundedFileTargetComponent,
};

const FileTargetResolveError = error{
    PathOutsideWorkspace,
    FileNotFound,
    HomeNotSet,
    InvalidPath,
    WorkspaceUnavailable,
    TooManyPathComponents,
    AccessDenied,
    PermissionDenied,
    NotDir,
    SymLinkLoop,
    NameTooLong,
    BadPathName,
    NotLink,
    IsDir,
    PathAlreadyExists,
    OperationUnsupported,
    UnsupportedReparsePointType,
    NoDevice,
    NetworkNotFound,
    UnrecognizedVolume,
    InputOutput,
    FileSystem,
    FileTooBig,
    NoSpaceLeft,
    ReadOnlyFileSystem,
    DeviceBusy,
    FileBusy,
    PipeBusy,
    FileLocksUnsupported,
    WouldBlock,
    AntivirusInterference,
    Streaming,
    Canceled,
    Unexpected,
    SystemResources,
    ProcessFdQuotaExceeded,
    SystemFdQuotaExceeded,
};

const path_entry_whitespace = " \t\r\n";
const max_symbolic_link_expansions: usize = 40;

const FileIdentityError = error{
    Unexpected,
    SystemResources,
    ProcessFdQuotaExceeded,
    SystemFdQuotaExceeded,
};

pub fn fileIdentity(
    device: u64,
    stat: std.Io.File.Stat,
) file_mutation_contract.FileIdentity {
    return .{
        .device = device,
        .inode = @intCast(stat.inode),
        .kind = stat.kind,
    };
}

pub fn directoryIdentity(
    dir: std.Io.Dir,
) (FileIdentityError || std.Io.Dir.StatFileError)!file_mutation_contract.FileIdentity {
    const stat = try dir.statFile(io_mod.getIo(), ".", .{ .follow_symlinks = false });
    return fileIdentity(try descriptorDevice(dir.handle), stat);
}

/// The identity of the file that `path` names, through any symlinks. Its device, inode, and
/// kind come from one stat, so they describe one file, and the path is never opened.
pub fn pathIdentity(path: []const u8) std.Io.Dir.StatFileError!file_mutation_contract.FileIdentity {
    return pathIdentityImpl(path, true);
}

pub fn pathIdentityNoFollow(path: []const u8) std.Io.Dir.StatFileError!file_mutation_contract.FileIdentity {
    return pathIdentityImpl(path, false);
}

fn pathIdentityImpl(path: []const u8, follow: bool) std.Io.Dir.StatFileError!file_mutation_contract.FileIdentity {
    const io = io_mod.getIo();
    const cwd = std.Io.Dir.cwd();
    switch (builtin_mod.target.os.tag) {
        .linux => {
            const statx = try io_mod.linuxStatx(io, cwd.handle, path, follow);
            return fileIdentity(linuxDevice(statx.dev_major, statx.dev_minor), try std.Io.Threaded.statFromLinux(&statx));
        },
        .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => {
            const native = try io_mod.posixStat(io, cwd.handle, path, follow);
            return fileIdentity(darwinDevice(native.dev), std.Io.Threaded.statFromPosix(&native));
        },
        else => return fileIdentity(0, try io_mod.statFile(cwd, path, .{ .follow_symlinks = follow })),
    }
}

pub fn descriptorDevice(handle: std.Io.File.Handle) FileIdentityError!u64 {
    return switch (builtin_mod.target.os.tag) {
        .linux => blk: {
            const linux = std.os.linux;
            while (true) {
                var statx = std.mem.zeroes(linux.Statx);
                switch (linux.errno(linux.statx(
                    handle,
                    "",
                    linux.AT.EMPTY_PATH,
                    linux.STATX.BASIC_STATS,
                    &statx,
                ))) {
                    .SUCCESS => break :blk linuxDevice(statx.dev_major, statx.dev_minor),
                    .INTR => {},
                    .NOMEM => return error.SystemResources,
                    .MFILE => return error.ProcessFdQuotaExceeded,
                    .NFILE => return error.SystemFdQuotaExceeded,
                    else => return error.Unexpected,
                }
            }
        },
        .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => blk: {
            while (true) {
                var native = std.mem.zeroes(std.c.Stat);
                switch (std.c.errno(std.c.fstat(handle, &native))) {
                    .SUCCESS => break :blk darwinDevice(native.dev),
                    .INTR => {},
                    .NOMEM => return error.SystemResources,
                    .MFILE => return error.ProcessFdQuotaExceeded,
                    .NFILE => return error.SystemFdQuotaExceeded,
                    else => return error.Unexpected,
                }
            }
        },
        else => 0,
    };
}

pub fn directoryEntryDevice(
    dir: std.Io.Dir,
    component: []const u8,
) FileIdentityError!u64 {
    if (component.len > std.Io.Dir.max_path_bytes) return error.Unexpected;
    var component_z_buffer: [std.Io.Dir.max_path_bytes + 1]u8 = undefined;
    @memcpy(component_z_buffer[0..component.len], component);
    component_z_buffer[component.len] = 0;
    const component_z = component_z_buffer[0..component.len :0];

    return switch (builtin_mod.target.os.tag) {
        .linux => blk: {
            const linux = std.os.linux;
            while (true) {
                var statx = std.mem.zeroes(linux.Statx);
                switch (linux.errno(linux.statx(
                    dir.handle,
                    component_z.ptr,
                    linux.AT.SYMLINK_NOFOLLOW,
                    linux.STATX.BASIC_STATS,
                    &statx,
                ))) {
                    .SUCCESS => break :blk linuxDevice(statx.dev_major, statx.dev_minor),
                    .INTR => {},
                    .NOMEM => return error.SystemResources,
                    .MFILE => return error.ProcessFdQuotaExceeded,
                    .NFILE => return error.SystemFdQuotaExceeded,
                    else => return error.Unexpected,
                }
            }
        },
        .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => blk: {
            while (true) {
                var native = std.mem.zeroes(std.c.Stat);
                switch (std.c.errno(std.c.fstatat(
                    dir.handle,
                    component_z.ptr,
                    &native,
                    std.c.AT.SYMLINK_NOFOLLOW,
                ))) {
                    .SUCCESS => break :blk darwinDevice(native.dev),
                    .INTR => {},
                    .NOMEM => return error.SystemResources,
                    .MFILE => return error.ProcessFdQuotaExceeded,
                    .NFILE => return error.SystemFdQuotaExceeded,
                    else => return error.Unexpected,
                }
            }
        },
        else => 0,
    };
}

/// Darwin's dev_t is a signed i32 (devfs reports negative values), so widen its bits.
fn darwinDevice(dev: std.c.dev_t) u64 {
    return @as(u32, @bitCast(dev));
}

fn linuxDevice(major: u32, minor: u32) u64 {
    return (@as(u64, minor) & 0xff) |
        ((@as(u64, major) & 0xfff) << 8) |
        ((@as(u64, minor) & ~@as(u64, 0xff)) << 12) |
        ((@as(u64, major) & ~@as(u64, 0xfff)) << 32);
}

pub fn resolveWorkspacePath(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    input_path: []const u8,
    mode: types.ResolveMode,
) ![]const u8 {
    return resolvePath(arena, workspace_root, input_path, null, mode, .workspace_only);
}

pub fn resolveWorkspaceOrExternalPath(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    input_path: []const u8,
) ![]const u8 {
    return resolveWorkspaceOrExternalPathWithHome(
        arena,
        workspace_root,
        input_path,
        io_mod.homeDir(),
        .existing,
    );
}

/// Resolves decoded filename bytes without trimming or unescaping them.
/// The returned path is owned by `arena`; root and containment policy are unchanged.
pub fn resolve_workspace_or_external_literal_path(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    path: []const u8,
) ![]const u8 {
    return resolve_workspace_or_external_literal_path_with_home(arena, workspace_root, path, io_mod.homeDir());
}

/// Same literal policy with captured HOME bytes. The caller owns the result.
pub fn resolve_workspace_or_external_literal_path_with_home(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    path: []const u8,
    home_dir: ?[]const u8,
) ![]const u8 {
    return resolve_literal_path(arena, workspace_root, path, home_dir, .existing, .workspace_or_external);
}

pub fn resolveWorkspaceOrExternalCreatePath(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    input_path: []const u8,
) ![]const u8 {
    return resolveWorkspaceOrExternalPathWithHome(
        arena,
        workspace_root,
        input_path,
        io_mod.homeDir(),
        .create,
    );
}

pub fn resolveFileMutationTargetBounded(
    workspace_root: []const u8,
    input_path: []const u8,
    mode: types.ResolveMode,
    primary_path_scratch: []u8,
    secondary_path_scratch: []u8,
    component_scratch: []BoundedFileTargetComponent,
) FileTargetResolveError!BoundedFileTargetResolution {
    const cleaned = std.mem.trim(u8, input_path, path_entry_whitespace);
    if (cleaned.len == 0) return error.InvalidPath;

    const input = try resolveBoundedFileTargetInput(workspace_root, cleaned, secondary_path_scratch);
    return resolveBoundedAbsoluteFileTarget(
        workspace_root,
        input.absolute,
        input.external_intent,
        mode,
        primary_path_scratch,
        secondary_path_scratch,
        component_scratch,
    );
}

fn resolveWorkspaceOrExternalPathWithHome(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    input_path: []const u8,
    home_dir: ?[]const u8,
    mode: types.ResolveMode,
) ![]const u8 {
    const scope: PathScope = switch (mode) {
        .existing => .workspace_or_external,
        .create => .workspace_or_external_create,
    };
    return resolvePath(arena, workspace_root, input_path, home_dir, mode, scope);
}

fn resolvePath(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    input_path: []const u8,
    home_dir: ?[]const u8,
    mode: types.ResolveMode,
    scope: PathScope,
) ![]const u8 {
    return resolve_literal_path(arena, workspace_root, std.mem.trim(u8, input_path, path_entry_whitespace), home_dir, mode, scope);
}

fn resolve_literal_path(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    path: []const u8,
    home_dir: ?[]const u8,
    mode: types.ResolveMode,
    scope: PathScope,
) ![]const u8 {
    if (path.len == 0) return error.InvalidPath;
    const input = try resolveInput(arena, workspace_root, path, home_dir, scope);

    const resolved = switch (mode) {
        .existing => try io_mod.realpathAlloc(arena, input.absolute),
        .create => if (scope == .workspace_or_external_create and input.external_intent)
            try resolveAbsoluteCreateTargetPath(arena, input.absolute)
        else
            try resolveCreateTargetPath(arena, workspace_root, input.absolute),
    };

    if (!input.external_intent) try ensurePathInsideWorkspace(workspace_root, resolved);
    return resolved;
}

fn resolveInput(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    cleaned: []const u8,
    home_dir: ?[]const u8,
    scope: PathScope,
) !ResolvedInput {
    if (scope == .workspace_only) {
        return .{
            .absolute = if (std.Io.Dir.path.isAbsolute(cleaned))
                try std.Io.Dir.path.resolveAlloc(arena, &.{cleaned})
            else
                try std.Io.Dir.path.resolveAlloc(arena, &.{ workspace_root, cleaned }),
            .external_intent = false,
        };
    }

    return switch (try classifyExternalPathInput(cleaned)) {
        .absolute => |absolute| .{
            .absolute = try std.Io.Dir.path.resolveAlloc(arena, &.{absolute}),
            .external_intent = true,
        },
        .home_relative => |relative| blk: {
            const home = home_dir orelse return error.HomeNotSet;
            if (home.len == 0 or !std.Io.Dir.path.isAbsolute(home)) return error.InvalidPath;

            const expanded = if (relative.len == 0)
                home
            else
                try std.mem.concat(arena, u8, &.{ home, relative });
            break :blk .{
                .absolute = try std.Io.Dir.path.resolveAlloc(arena, &.{expanded}),
                .external_intent = true,
            };
        },
        .workspace_relative => |relative| blk: {
            const absolute = try std.Io.Dir.path.resolveAlloc(arena, &.{ workspace_root, relative });
            break :blk .{
                .absolute = absolute,
                .external_intent = !pathInside(workspace_root, absolute),
            };
        },
    };
}

fn classifyExternalPathInput(cleaned: []const u8) error{InvalidPath}!ExternalPathInput {
    if (cleaned.len == 0) return error.InvalidPath;
    if (std.Io.Dir.path.isAbsolute(cleaned)) return .{ .absolute = cleaned };
    if (std.mem.eql(u8, cleaned, "~")) return .{ .home_relative = "" };
    if (std.mem.startsWith(u8, cleaned, "~/")) {
        return .{ .home_relative = cleaned[1..] };
    }
    if (cleaned[0] == '~') return error.InvalidPath;
    return .{ .workspace_relative = cleaned };
}

/// The absolute path a file tool's `input_path` names before any symlink in it is followed: the workspace or home
/// folder joined with it, `.` and `..` folded away, as `resolveFileMutationTargetBounded` starts from. The result is
/// in `scratch`. The control-file check reads it so the place the agent named counts, whatever the links resolve to.
pub fn fileTargetWrittenPath(
    workspace_root: []const u8,
    input_path: []const u8,
    scratch: []u8,
) FileTargetResolveError![]const u8 {
    const cleaned = std.mem.trim(u8, input_path, path_entry_whitespace);
    if (cleaned.len == 0) return error.InvalidPath;
    return (try resolveBoundedFileTargetInput(workspace_root, cleaned, scratch)).absolute;
}

fn resolveBoundedFileTargetInput(
    workspace_root: []const u8,
    cleaned: []const u8,
    scratch: []u8,
) FileTargetResolveError!ResolvedInput {
    return switch (try classifyExternalPathInput(cleaned)) {
        .absolute => |absolute| .{
            .absolute = try normalizeAbsolutePathInto(scratch, absolute),
            .external_intent = true,
        },
        .home_relative => |relative| blk: {
            // homeDir returns only an absolute path.
            const home = io_mod.homeDir() orelse return error.HomeNotSet;
            break :blk .{
                .absolute = try normalizeBaseRelativePathInto(scratch, home, relative),
                .external_intent = true,
            };
        },
        .workspace_relative => |relative| blk: {
            if (workspace_root.len == 0 or !std.Io.Dir.path.isAbsolute(workspace_root)) {
                return error.WorkspaceUnavailable;
            }
            const absolute = try normalizeBaseRelativePathInto(scratch, workspace_root, relative);
            break :blk .{
                .absolute = absolute,
                .external_intent = !pathInside(workspace_root, absolute),
            };
        },
    };
}

fn resolveBoundedAbsoluteFileTarget(
    workspace_root: []const u8,
    initial_absolute: []const u8,
    external_intent: bool,
    mode: types.ResolveMode,
    primary_path_scratch: []u8,
    secondary_path_scratch: []u8,
    component_scratch: []BoundedFileTargetComponent,
) FileTargetResolveError!BoundedFileTargetResolution {
    if (primary_path_scratch.len == 0 or secondary_path_scratch.len == 0) return error.InvalidPath;

    var pending_scratch = secondary_path_scratch;
    var output_scratch = primary_path_scratch;
    var pending_path_len = initial_absolute.len;
    var symbolic_link_expansions: usize = 0;

    while (true) {
        const step = try traverseBoundedAbsoluteFileTarget(
            workspace_root,
            pending_scratch,
            pending_path_len,
            mode,
            output_scratch,
            component_scratch,
            &symbolic_link_expansions,
        );

        switch (step) {
            .restart_path_len => |restart_path_len| {
                if (!external_intent and !pathInside(workspace_root, output_scratch[0..restart_path_len])) {
                    return error.PathOutsideWorkspace;
                }

                const previous_pending = pending_scratch;
                pending_scratch = output_scratch;
                output_scratch = previous_pending;
                pending_path_len = restart_path_len;
            },
            .complete => |complete| {
                const canonical_target_path = output_scratch[0..complete.path_len];
                if (!external_intent and !pathInside(workspace_root, canonical_target_path)) {
                    return error.PathOutsideWorkspace;
                }

                if (output_scratch.ptr != primary_path_scratch.ptr) {
                    if (complete.path_len > primary_path_scratch.len) return error.InvalidPath;
                    @memmove(primary_path_scratch[0..complete.path_len], canonical_target_path);
                }

                return boundedResolution(
                    workspace_root,
                    primary_path_scratch[0..complete.path_len],
                    complete.anchor_path_end,
                    component_scratch[0..complete.component_count],
                );
            },
        }
    }
}

const BoundedTraversalStep = union(enum) {
    restart_path_len: usize,
    complete: struct {
        path_len: usize,
        anchor_path_end: usize,
        component_count: usize,
    },
};

fn traverseBoundedAbsoluteFileTarget(
    workspace_root: []const u8,
    pending_scratch: []u8,
    pending_path_len: usize,
    mode: types.ResolveMode,
    path_scratch: []u8,
    component_scratch: []BoundedFileTargetComponent,
    symbolic_link_expansions: *usize,
) FileTargetResolveError!BoundedTraversalStep {
    if (pending_path_len == 0 or pending_path_len > pending_scratch.len or path_scratch.len == 0) {
        return error.InvalidPath;
    }

    const absolute = pending_scratch[0..pending_path_len];
    path_scratch[0] = std.Io.Dir.path.sep;
    var path_len: usize = 1;
    var component_count: usize = 0;
    const workspace_target = pathInside(workspace_root, absolute);
    var workspace_anchor_end: ?usize = if (workspace_target and std.mem.eql(u8, workspace_root, "/"))
        1
    else
        null;

    const zio = io_mod.getIo();
    var current_dir = std.Io.Dir.openDirAbsolute(zio, "/", .{ .follow_symlinks = false }) catch |err| {
        return mapDirOpenError(err);
    };
    defer current_dir.close(zio);

    var iter = PathComponentIterator.init(absolute);
    if (!iter.hasNext()) {
        return .{ .complete = .{
            .path_len = path_len,
            .anchor_path_end = path_len,
            .component_count = 0,
        } };
    }

    while (iter.next()) |component| {
        if (std.mem.eql(u8, component, "..")) {
            return .{ .restart_path_len = try climbFromRealFolder(path_scratch, path_len, absolute[iter.index..]) };
        }
        const parent_path_end = path_len;
        const span = try appendBoundedPathComponent(path_scratch, &path_len, component);
        const is_final = !iter.hasNext();

        if (is_final) {
            _ = current_dir.statFile(zio, component, .{ .follow_symlinks = false }) catch |err| switch (mapStatFileError(err)) {
                error.FileNotFound => {
                    if (mode == .existing) return error.FileNotFound;
                    try appendBoundedRelativeComponent(component_scratch, &component_count, span);
                    return .{ .complete = .{
                        .path_len = path_len,
                        .anchor_path_end = if (workspace_target)
                            workspace_anchor_end orelse return error.PathOutsideWorkspace
                        else
                            parent_path_end,
                        .component_count = component_count,
                    } };
                },
                else => |mapped| return mapped,
            };

            if (workspace_target and std.mem.eql(u8, path_scratch[0..path_len], workspace_root)) {
                return .{ .complete = .{
                    .path_len = path_len,
                    .anchor_path_end = path_len,
                    .component_count = 0,
                } };
            }

            try appendBoundedRelativeComponent(component_scratch, &component_count, span);
            return .{ .complete = .{
                .path_len = path_len,
                .anchor_path_end = if (workspace_target)
                    workspace_anchor_end orelse return error.PathOutsideWorkspace
                else
                    parent_path_end,
                .component_count = component_count,
            } };
        }

        const next_dir = openBoundedChildDirNoFollow(current_dir, component) catch |err| switch (err) {
            error.FileNotFound => {
                if (mode == .existing) return error.FileNotFound;
                if (hasParentPart(absolute[iter.index..])) {
                    return .{ .restart_path_len = try foldBelowMissingFolder(path_scratch, parent_path_end, component, absolute[iter.index..]) };
                }
                try appendBoundedRelativeComponent(component_scratch, &component_count, span);
                while (iter.next()) |missing_component| {
                    const missing_span = try appendBoundedPathComponent(path_scratch, &path_len, missing_component);
                    try appendBoundedRelativeComponent(component_scratch, &component_count, missing_span);
                }
                return .{ .complete = .{
                    .path_len = path_len,
                    .anchor_path_end = if (workspace_target)
                        workspace_anchor_end orelse return error.PathOutsideWorkspace
                    else
                        parent_path_end,
                    .component_count = component_count,
                } };
            },
            else => |mapped| return mapped,
        };

        if (next_dir == null) {
            const restart_path_len = try resolveBoundedIntermediateSymlink(
                current_dir,
                component,
                parent_path_end,
                iter.index,
                pending_scratch,
                pending_path_len,
                path_scratch,
                symbolic_link_expansions,
            );
            return .{ .restart_path_len = restart_path_len };
        }

        current_dir.close(zio);
        current_dir = next_dir.?;

        if (workspace_target) {
            if (workspace_anchor_end == null) {
                if (std.mem.eql(u8, path_scratch[0..path_len], workspace_root)) {
                    workspace_anchor_end = path_len;
                }
            } else {
                try appendBoundedRelativeComponent(component_scratch, &component_count, span);
            }
        }
    }

    return error.InvalidPath;
}

fn resolveBoundedIntermediateSymlink(
    parent: std.Io.Dir,
    component: []const u8,
    parent_path_end: usize,
    suffix_offset: usize,
    pending_scratch: []u8,
    pending_path_len: usize,
    output_scratch: []u8,
    symbolic_link_expansions: *usize,
) FileTargetResolveError!usize {
    if (symbolic_link_expansions.* >= max_symbolic_link_expansions) return error.SymLinkLoop;
    symbolic_link_expansions.* += 1;

    if (suffix_offset > pending_path_len) return error.InvalidPath;
    const suffix_len = pending_path_len - suffix_offset;
    if (suffix_len > pending_scratch.len) return error.InvalidPath;
    const suffix_start = pending_scratch.len - suffix_len;
    @memmove(
        pending_scratch[suffix_start .. suffix_start + suffix_len],
        pending_scratch[suffix_offset..pending_path_len],
    );

    const zio = io_mod.getIo();
    const link_len = parent.readLink(zio, component, pending_scratch[0..suffix_start]) catch |err| {
        return mapReadLinkError(err);
    };
    if (link_len == 0) return error.InvalidPath;

    const link_target = pending_scratch[0..link_len];
    var resolved_len: usize = if (std.Io.Dir.path.isAbsolute(link_target)) absolute: {
        if (output_scratch.len == 0) return error.InvalidPath;
        output_scratch[0] = std.Io.Dir.path.sep;
        break :absolute 1;
    } else parent_path_end;

    if (resolved_len > output_scratch.len) return error.InvalidPath;
    try appendUnfoldedPathPartInto(output_scratch, &resolved_len, link_target);
    try appendUnfoldedPathPartInto(
        output_scratch,
        &resolved_len,
        pending_scratch[suffix_start .. suffix_start + suffix_len],
    );
    return resolved_len;
}

/// The restart path for a `..` met right after `real_folder_len` bytes of `scratch`, a folder with no symlink in it:
/// its parent, climbed once more for each `..` that follows at once, then the rest as written. The system applies
/// `..` only after it follows the links before it, and the traversal reaches `..` only past them, so the parent of the
/// real folder is where the system goes, and that parent has no symlink in it either.
fn climbFromRealFolder(scratch: []u8, real_folder_len: usize, rest: []const u8) FileTargetResolveError!usize {
    var len = real_folder_len;
    popNormalizedPathComponent(scratch, &len);
    var parts = PathComponentIterator.init(rest);
    var unread = rest;
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) {
            popNormalizedPathComponent(scratch, &len);
        } else if (!std.mem.eql(u8, part, ".")) {
            break;
        }
        unread = rest[parts.index..];
    }
    try appendUnfoldedPathPartInto(scratch, &len, unread);
    return len;
}

/// The restart path for `missing`, a folder that does not exist below the first `real_folder_len` bytes of `scratch`,
/// followed by `rest`. A missing folder holds no symlink, so a `..` below it cancels the name before it, as written.
/// Past the `..` that climbs back to the real folder, `rest` stays as written: it can lead through a symlink before a
/// later `..`, which only the traversal reads right.
fn foldBelowMissingFolder(scratch: []u8, real_folder_len: usize, missing: []const u8, rest: []const u8) FileTargetResolveError!usize {
    var len = real_folder_len;
    _ = try appendPathPart(scratch, &len, missing);
    var names_below: usize = 1;
    var parts = PathComponentIterator.init(rest);
    while (parts.next()) |part| {
        if (std.mem.findScalar(u8, part, 0) != null) return error.InvalidPath;
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (!std.mem.eql(u8, part, "..")) {
            _ = try appendPathPart(scratch, &len, part);
            names_below += 1;
            continue;
        }
        popNormalizedPathComponent(scratch, &len);
        names_below -= 1;
        if (names_below == 0) {
            try appendUnfoldedPathPartInto(scratch, &len, rest[parts.index..]);
            return len;
        }
    }
    return len;
}

/// Whether `path` has a `..` part.
fn hasParentPart(path: []const u8) bool {
    var parts = PathComponentIterator.init(path);
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return true;
    }
    return false;
}

/// Appends each part of `raw_path` to the path in `scratch`, leaving out empty and `.` parts but keeping `..`, which
/// only the traversal may apply, once it has followed the links before it.
fn appendUnfoldedPathPartInto(
    scratch: []u8,
    path_len: *usize,
    raw_path: []const u8,
) FileTargetResolveError!void {
    var parts = PathComponentIterator.init(raw_path);
    while (parts.next()) |part| {
        if (std.mem.findScalar(u8, part, 0) != null) return error.InvalidPath;
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        _ = try appendPathPart(scratch, path_len, part);
    }
}

const PathComponentIterator = struct {
    path: []const u8,
    index: usize,

    fn init(path: []const u8) PathComponentIterator {
        return .{
            .path = path,
            .index = if (path.len > 0 and path[0] == std.Io.Dir.path.sep) 1 else 0,
        };
    }

    fn next(self: *PathComponentIterator) ?[]const u8 {
        while (self.index < self.path.len and self.path[self.index] == std.Io.Dir.path.sep) {
            self.index += 1;
        }
        if (self.index >= self.path.len) return null;

        const start = self.index;
        while (self.index < self.path.len and self.path[self.index] != std.Io.Dir.path.sep) {
            self.index += 1;
        }
        const end = self.index;
        if (self.index < self.path.len) self.index += 1;
        return self.path[start..end];
    }

    fn hasNext(self: *const PathComponentIterator) bool {
        var copy = self.*;
        return copy.next() != null;
    }
};

fn boundedResolution(
    workspace_root: []const u8,
    canonical_target_path: []const u8,
    anchor_path_end: usize,
    relative_components: []const BoundedFileTargetComponent,
) BoundedFileTargetResolution {
    return .{
        .canonical_target_path = canonical_target_path,
        .anchor_path_end = anchor_path_end,
        .anchor_is_external = !pathInside(workspace_root, canonical_target_path[0..anchor_path_end]),
        .relative_components = relative_components,
    };
}

fn normalizeAbsolutePathInto(scratch: []u8, raw_path: []const u8) FileTargetResolveError![]const u8 {
    if (!std.Io.Dir.path.isAbsolute(raw_path)) return error.InvalidPath;
    if (scratch.len == 0) return error.InvalidPath;

    scratch[0] = std.Io.Dir.path.sep;
    var len: usize = 1;
    try normalizeRelativePathPartInto(scratch, &len, raw_path);
    return scratch[0..len];
}

fn normalizeBaseRelativePathInto(
    scratch: []u8,
    base_abs: []const u8,
    relative_path: []const u8,
) FileTargetResolveError![]const u8 {
    if (!std.Io.Dir.path.isAbsolute(base_abs)) return error.InvalidPath;
    if (scratch.len == 0) return error.InvalidPath;

    scratch[0] = std.Io.Dir.path.sep;
    var len: usize = 1;
    try normalizeRelativePathPartInto(scratch, &len, base_abs);
    try normalizeRelativePathPartInto(scratch, &len, relative_path);
    return scratch[0..len];
}

fn normalizeRelativePathPartInto(
    scratch: []u8,
    path_len: *usize,
    raw_path: []const u8,
) FileTargetResolveError!void {
    var index: usize = 0;
    while (index < raw_path.len) {
        while (index < raw_path.len and raw_path[index] == std.Io.Dir.path.sep) {
            index += 1;
        }
        if (index >= raw_path.len) return;

        const start = index;
        while (index < raw_path.len and raw_path[index] != std.Io.Dir.path.sep) : (index += 1) {
            if (raw_path[index] == 0) return error.InvalidPath;
        }
        const component = raw_path[start..index];

        if (component.len == 0 or std.mem.eql(u8, component, ".")) {
            continue;
        } else if (std.mem.eql(u8, component, "..")) {
            popNormalizedPathComponent(scratch, path_len);
        } else {
            _ = try appendBoundedPathComponent(scratch, path_len, component);
        }
    }
}

fn popNormalizedPathComponent(path: []const u8, path_len: *usize) void {
    if (path_len.* <= 1) return;

    var index = path_len.* - 1;
    while (index > 0 and path[index] != std.Io.Dir.path.sep) {
        index -= 1;
    }
    path_len.* = if (index == 0) 1 else index;
}

fn appendBoundedPathComponent(
    scratch: []u8,
    path_len: *usize,
    component: []const u8,
) FileTargetResolveError!BoundedFileTargetComponent {
    if (component.len == 0 or isDotPart(component)) return error.InvalidPath;
    return appendPathPart(scratch, path_len, component);
}

/// Appends `part` to the path in `scratch` as it is, `..` included.
fn appendPathPart(
    scratch: []u8,
    path_len: *usize,
    part: []const u8,
) FileTargetResolveError!BoundedFileTargetComponent {
    const needs_separator = path_len.* > 1;
    const required_len = path_len.* + part.len + @intFromBool(needs_separator);
    if (required_len > scratch.len) return error.InvalidPath;

    if (needs_separator) {
        scratch[path_len.*] = std.Io.Dir.path.sep;
        path_len.* += 1;
    }

    const start = path_len.*;
    @memcpy(scratch[start .. start + part.len], part);
    path_len.* += part.len;
    return .{ .start = start, .end = path_len.* };
}

fn appendBoundedRelativeComponent(
    component_scratch: []BoundedFileTargetComponent,
    component_count: *usize,
    span: BoundedFileTargetComponent,
) FileTargetResolveError!void {
    if (component_count.* >= component_scratch.len) return error.TooManyPathComponents;
    component_scratch[component_count.*] = span;
    component_count.* += 1;
}

fn openBoundedChildDirNoFollow(parent: std.Io.Dir, component: []const u8) FileTargetResolveError!?std.Io.Dir {
    const zio = io_mod.getIo();
    return parent.openDir(zio, component, .{ .follow_symlinks = false }) catch |err| {
        const mapped = mapDirOpenError(err);
        if (mapped == error.NotDir) {
            const stat = parent.statFile(zio, component, .{ .follow_symlinks = false }) catch |stat_err| {
                return mapStatFileError(stat_err);
            };
            if (stat.kind == .sym_link) return null;
        }
        return mapped;
    };
}

fn mapDirOpenError(err: std.Io.Dir.OpenError) FileTargetResolveError {
    return switch (err) {
        error.FileNotFound => error.FileNotFound,
        error.NotDir => error.NotDir,
        error.AccessDenied => error.AccessDenied,
        error.PermissionDenied => error.PermissionDenied,
        error.SymLinkLoop => error.SymLinkLoop,
        error.ProcessFdQuotaExceeded => error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded => error.SystemFdQuotaExceeded,
        error.NoDevice => error.NoDevice,
        error.SystemResources => error.SystemResources,
        error.NetworkNotFound => error.NetworkNotFound,
        error.NameTooLong => error.NameTooLong,
        error.BadPathName => error.BadPathName,
        error.Canceled => error.Canceled,
        error.Unexpected => error.Unexpected,
    };
}

fn mapStatFileError(err: std.Io.Dir.StatFileError) FileTargetResolveError {
    return switch (err) {
        error.PipeBusy => error.PipeBusy,
        error.NoDevice => error.NoDevice,
        error.NetworkNotFound => error.NetworkNotFound,
        error.AntivirusInterference => error.AntivirusInterference,
        error.AccessDenied => error.AccessDenied,
        error.PermissionDenied => error.PermissionDenied,
        error.SymLinkLoop => error.SymLinkLoop,
        error.ProcessFdQuotaExceeded => error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded => error.SystemFdQuotaExceeded,
        error.FileNotFound => error.FileNotFound,
        error.SystemResources => error.SystemResources,
        error.FileTooBig => error.FileTooBig,
        error.IsDir => error.IsDir,
        error.NoSpaceLeft => error.NoSpaceLeft,
        error.NotDir => error.NotDir,
        error.PathAlreadyExists => error.PathAlreadyExists,
        error.ReadOnlyFileSystem => error.ReadOnlyFileSystem,
        error.DeviceBusy => error.DeviceBusy,
        error.FileLocksUnsupported => error.FileLocksUnsupported,
        error.FileBusy => error.FileBusy,
        error.WouldBlock => error.WouldBlock,
        error.NameTooLong => error.NameTooLong,
        error.BadPathName => error.BadPathName,
        error.Canceled => error.Canceled,
        error.Unexpected => error.Unexpected,
        error.Streaming => error.Streaming,
    };
}

fn mapReadLinkError(err: std.Io.Dir.ReadLinkError) FileTargetResolveError {
    return switch (err) {
        error.AccessDenied => error.AccessDenied,
        error.PermissionDenied => error.PermissionDenied,
        error.FileSystem => error.FileSystem,
        error.SymLinkLoop => error.SymLinkLoop,
        error.FileNotFound => error.FileNotFound,
        error.SystemResources => error.SystemResources,
        error.NotLink => error.NotLink,
        error.NotDir => error.NotDir,
        error.UnsupportedReparsePointType => error.UnsupportedReparsePointType,
        error.NetworkNotFound => error.NetworkNotFound,
        error.AntivirusInterference => error.AntivirusInterference,
        error.FileBusy => error.FileBusy,
        error.NameTooLong => error.NameTooLong,
        error.BadPathName => error.BadPathName,
        error.Canceled => error.Canceled,
        error.Unexpected => error.Unexpected,
    };
}

fn resolveWorkspacePathEntry(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    input_path: []const u8,
) ![]const u8 {
    const parts = try resolveWorkspacePathEntryParts(arena, workspace_root, input_path);
    const resolved_parent = try resolveWorkspacePath(arena, workspace_root, parts.parent, .existing);
    return std.Io.Dir.path.join(arena, &.{ resolved_parent, parts.basename });
}

fn resolveWorkspacePathEntryExisting(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    input_path: []const u8,
) ![]const u8 {
    const target = try resolveWorkspacePathEntry(arena, workspace_root, input_path);
    _ = try io_mod.statFile(std.Io.Dir.cwd(), target, .{ .follow_symlinks = false });
    return target;
}

fn resolveWorkspacePathEntryCreate(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    input_path: []const u8,
) ![]const u8 {
    const parts = try resolveWorkspacePathEntryParts(arena, workspace_root, input_path);
    const resolved_parent = try resolveWorkspacePathEntryCreateParent(arena, workspace_root, parts.parent);
    return std.Io.Dir.path.join(arena, &.{ resolved_parent, parts.basename });
}

fn resolveCreateTargetPath(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    absolute: []const u8,
) ![]const u8 {
    return io_mod.realpathAlloc(arena, absolute) catch |err| switch (err) {
        error.FileNotFound => try resolveCreateTargetFromNearestExisting(arena, workspace_root, absolute),
        else => return err,
    };
}

/// The most links and folds `resolveAbsoluteCreateTargetPath` follows from the path it is given.
pub const max_create_target_links = 16;

pub fn resolveCreateTargetFromNearestExisting(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    absolute: []const u8,
) ![]const u8 {
    try ensureCreateTargetSymlinksInsideWorkspace(arena, workspace_root, absolute);

    var missing_components: std.ArrayList([]const u8) = .empty;
    defer missing_components.deinit(arena);

    var current = absolute;
    while (true) {
        if (io_mod.realpathAlloc(arena, current)) |existing| {
            try ensurePathInsideWorkspace(workspace_root, existing);

            if (missing_components.items.len > 0) {
                var dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), existing, .{});
                dir.close(io_mod.getIo());
            }

            var resolved = existing;
            var i = missing_components.items.len;
            while (i > 0) {
                i -= 1;
                resolved = try std.Io.Dir.path.join(arena, &.{ resolved, missing_components.items[i] });
            }
            return resolved;
        } else |err| switch (err) {
            error.FileNotFound => {
                const basename = std.Io.Dir.path.basename(current);
                if (basename.len == 0) return err;
                try missing_components.append(arena, basename);

                const parent = std.Io.Dir.path.dirname(current) orelse return err;
                if (std.mem.eql(u8, parent, current)) return err;
                current = parent;
            },
            else => return err,
        }
    }
}

/// Resolves `absolute`, which may not exist yet, through its nearest existing
/// parent and every symlink on the way, with no workspace check. Links that
/// come back to a path already resolved fail with `error.SymLinkLoop`, as the
/// system would loop on them too. The result lives in `arena`.
pub fn resolveAbsoluteCreateTargetPath(arena: std.mem.Allocator, absolute: []const u8) anyerror![]const u8 {
    var trail: CreateTargetTrail = .{};
    return resolveCreateTargetAlong(arena, absolute, &trail);
}

fn resolveCreateTargetAlong(arena: std.mem.Allocator, absolute: []const u8, trail: *CreateTargetTrail) anyerror![]const u8 {
    try trail.add(absolute);
    return io_mod.realpathAlloc(arena, absolute) catch |err| switch (err) {
        error.FileNotFound => try resolveAbsoluteCreateTargetFromNearestExisting(arena, absolute, trail),
        else => return err,
    };
}

/// The paths one `resolveAbsoluteCreateTargetPath` call has resolved, the first one included, which tell links that
/// loop from a long chain of them.
const CreateTargetTrail = struct {
    paths: [max_create_target_links + 1][]const u8 = undefined,
    len: usize = 0,

    /// Adds `path`, which must live as long as the trail. A path met again loops. Past the limit, fx cannot tell
    /// where the links end, while the system may still follow them to a file, so the place stays one fx could not
    /// check, with the error it had before loops were told apart, never one where no file can be.
    fn add(self: *CreateTargetTrail, path: []const u8) !void {
        for (self.paths[0..self.len]) |earlier| {
            if (std.mem.eql(u8, earlier, path)) return error.SymLinkLoop;
        }
        if (self.len == self.paths.len) return error.PathOutsideWorkspace;
        self.paths[self.len] = path;
        self.len += 1;
    }
};

/// Whether `err` from `resolveAbsoluteCreateTargetPath` means no file can be at the path: a file stands where a folder
/// must be, its links loop, which the system refuses too, or no folder on it exists. Any other error, such as a folder
/// fx may not search, leaves the place unknown.
pub fn nothingCanBeThere(err: anyerror) bool {
    return err == error.FileNotFound or err == error.NotDir or err == error.SymLinkLoop;
}

const max_symlink_hops_below_non_folder = 16;

/// Resolves `absolute`, whose path runs through a part that is not a folder,
/// so nothing can be there: the nearest part above it that exists, with every
/// symlink resolved, also one that names a file, joined with the rest of the
/// path as written. Permission rules match the result, so a link must never
/// hide the folder it leads into. The result lives in `arena`.
pub fn resolveBelowNonFolder(arena: std.mem.Allocator, absolute: []const u8) anyerror![]const u8 {
    return resolveBelowNonFolderAtHop(arena, absolute, 0);
}

fn resolveBelowNonFolderAtHop(arena: std.mem.Allocator, absolute: []const u8, hop: usize) anyerror![]const u8 {
    if (hop > max_symlink_hops_below_non_folder) return error.SymLinkLoop;
    var rest: std.ArrayList([]const u8) = .empty;
    defer rest.deinit(arena);
    var current = absolute;
    while (true) {
        if (io_mod.realpathAlloc(arena, current)) |existing| {
            if (!hasDotPart(rest.items)) return joinReversed(arena, existing, rest.items);
            return resolveBelowNonFolderAtHop(arena, try foldBelowRealFolder(arena, existing, rest.items), hop + 1);
        } else |err| switch (err) {
            error.NotDir, error.FileNotFound => {
                // A link that leads through a file or a missing part cannot be
                // resolved by the system, so it is followed here. Nothing, so
                // no link, can sit below a file.
                const link_target = symlinkTargetAbsolute(arena, current) catch |link_err| switch (link_err) {
                    error.NotDir => null,
                    else => return link_err,
                };
                if (link_target) |target| {
                    return resolveBelowNonFolderAtHop(arena, try joinReversed(arena, target, rest.items), hop + 1);
                }
                const parent = std.Io.Dir.path.dirname(current) orelse return err;
                try rest.append(arena, std.Io.Dir.path.basename(current));
                current = parent;
            },
            else => return err,
        }
    }
}

/// The path to resolve again for `real_folder`, a folder with no symlink in it, followed by `reversed_parts` from last
/// to first, the rest of a path whose first part is missing or below a file. Nothing there is a symlink, so a `..`
/// there cancels the name before it, as written. Past the first `..` that climbs back to `real_folder` or above it,
/// the parts stay as written: they can lead through a symlink before a later `..`, which only resolving them again
/// reads right. The result lives in `arena`.
fn foldBelowRealFolder(arena: std.mem.Allocator, real_folder: []const u8, reversed_parts: []const []const u8) ![]const u8 {
    var names_below: usize = 0;
    var i = reversed_parts.len;
    while (i > 0) {
        i -= 1;
        const part = reversed_parts[i];
        if (std.mem.eql(u8, part, "..")) {
            if (names_below == 0) {
                const parent = std.Io.Dir.path.dirname(real_folder) orelse real_folder;
                return joinReversed(arena, parent, reversed_parts[0..i]);
            }
            names_below -= 1;
            if (names_below == 0) return joinReversed(arena, real_folder, reversed_parts[0..i]);
        } else if (!std.mem.eql(u8, part, ".")) {
            names_below += 1;
        }
    }
    return std.Io.Dir.path.resolveAlloc(arena, &.{try joinReversed(arena, real_folder, reversed_parts)});
}

/// `base` joined with `reversed_parts` from last to first, in `arena`.
fn joinReversed(arena: std.mem.Allocator, base: []const u8, reversed_parts: []const []const u8) ![]const u8 {
    var joined = base;
    var i = reversed_parts.len;
    while (i > 0) {
        i -= 1;
        joined = try std.Io.Dir.path.join(arena, &.{ joined, reversed_parts[i] });
    }
    return joined;
}

test "a path below a file resolves through the nearest folder above it" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "real");
    try tmp.dir.symLink(io_mod.getIo(), "real", "link", .{ .is_directory = true });
    var file = try tmp.dir.createFile(io_mod.getIo(), "real/plain", .{});
    file.close(io_mod.getIo());
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    const below = try std.Io.Dir.path.join(arena, &.{ root, "link", "plain", "sub", "AGENTS.md" });

    try std.testing.expectEqualStrings(
        try std.Io.Dir.path.join(arena, &.{ root, "real", "plain", "sub", "AGENTS.md" }),
        try resolveBelowNonFolder(arena, below),
    );
}

test "a path below a symlink to a file resolves to the file the link names" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "secret");
    try tmp.dir.createDirPath(io_mod.getIo(), "allowed");
    var file = try tmp.dir.createFile(io_mod.getIo(), "secret/plain", .{});
    file.close(io_mod.getIo());
    try tmp.dir.symLink(io_mod.getIo(), "../secret/plain", "allowed/to_file", .{});
    try tmp.dir.symLink(io_mod.getIo(), "../secret/plain/inner", "allowed/through_file", .{});
    try tmp.dir.symLink(io_mod.getIo(), "../allowed/to_file", "allowed/chain", .{});
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");

    const Case = struct { written: []const u8, resolved: []const u8 };
    for ([_]Case{
        .{ .written = "allowed/to_file/sub/AGENTS.md", .resolved = "secret/plain/sub/AGENTS.md" },
        .{ .written = "allowed/to_file/AGENTS.md", .resolved = "secret/plain/AGENTS.md" },
        .{ .written = "allowed/through_file/AGENTS.md", .resolved = "secret/plain/inner/AGENTS.md" },
        .{ .written = "allowed/chain/sub/AGENTS.md", .resolved = "secret/plain/sub/AGENTS.md" },
    }) |case| {
        try std.testing.expectEqualStrings(
            try std.Io.Dir.path.join(arena, &.{ root, case.resolved }),
            try resolveBelowNonFolder(arena, try std.Io.Dir.path.join(arena, &.{ root, case.written })),
        );
    }
}

test "a path below a symlink to a file whose target passes a symlinked folder before .. resolves as the system does" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    // `allowed/sub` links to `deep/inner`, so the system reads `sub/..` as `deep`. A file of the same name beside
    // the links is where a resolver that folds `sub/..` away would land.
    try tmp.dir.createDirPath(io, "deep/inner");
    try tmp.dir.createDirPath(io, "allowed");
    for ([_][]const u8{ "deep/plain", "allowed/plain" }) |path| {
        var file = try tmp.dir.createFile(io, path, .{});
        file.close(io);
    }
    try tmp.dir.symLink(io, "../deep/inner", "allowed/sub", .{ .is_directory = true });
    try tmp.dir.symLink(io, "sub/../plain", "allowed/through_sub", .{});
    try tmp.dir.symLink(io, "missing/../sub/../plain", "allowed/missing_then_sub", .{});
    // The link's target goes on below the file it reaches.
    try tmp.dir.symLink(io, "sub/../plain/inner", "allowed/through_sub_inner", .{});
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    try tmp.dir.symLink(io, try std.Io.Dir.path.join(arena, &.{ root, "allowed/sub/../plain/inner" }), "allowed/absolute_inner", .{});

    const Case = struct { written: []const u8, resolved: []const u8 };
    for ([_]Case{
        .{ .written = "allowed/through_sub/AGENTS.md", .resolved = "deep/plain/AGENTS.md" },
        .{ .written = "allowed/missing_then_sub/AGENTS.md", .resolved = "deep/plain/AGENTS.md" },
        .{ .written = "allowed/through_sub_inner/sub/AGENTS.md", .resolved = "deep/plain/inner/sub/AGENTS.md" },
        .{ .written = "allowed/absolute_inner/sub/AGENTS.md", .resolved = "deep/plain/inner/sub/AGENTS.md" },
    }) |case| {
        errdefer std.debug.print("written {s}\n", .{case.written});
        try std.testing.expectEqualStrings(
            try std.Io.Dir.path.join(arena, &.{ root, case.resolved }),
            try resolveBelowNonFolder(arena, try std.Io.Dir.path.join(arena, &.{ root, case.written })),
        );
    }
}

test "a path below a symlink loop fails instead of resolving" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.symLink(io_mod.getIo(), "loop_b/plain", "loop_a", .{});
    try tmp.dir.symLink(io_mod.getIo(), "loop_a/plain", "loop_b", .{});
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");

    try std.testing.expectError(
        error.SymLinkLoop,
        resolveBelowNonFolder(arena, try std.Io.Dir.path.join(arena, &.{ root, "loop_a", "AGENTS.md" })),
    );
}

test "a path below a chain of links through files resolves up to the hop limit and fails past it" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    var file = try tmp.dir.createFile(io, "plain", .{});
    file.close(io);
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");

    // Each link leads through the next one and the last through `plain`, so the system
    // fails on the file, not on the loop limit, and every link costs fx one hop.
    for ([_]usize{ max_symlink_hops_below_non_folder, max_symlink_hops_below_non_folder + 1 }) |links| {
        const prefix = try arena.print("chain{d}_", .{links});
        for (0..links) |index| {
            const next = if (index + 1 == links) "plain/x" else try arena.print("{s}{d}/x", .{ prefix, index + 1 });
            try tmp.dir.symLink(io, next, try arena.print("{s}{d}", .{ prefix, index }), .{});
        }
        const written = try arena.print("{s}/{s}0/AGENTS.md", .{ root, prefix });
        const resolved = resolveBelowNonFolder(arena, written);
        if (links > max_symlink_hops_below_non_folder) {
            try std.testing.expectError(error.SymLinkLoop, resolved);
            continue;
        }
        var expected: std.ArrayList(u8) = .empty;
        try expected.print(arena, "{s}/plain", .{root});
        for (0..links) |_| try expected.appendSlice(arena, "/x");
        try expected.appendSlice(arena, "/AGENTS.md");
        try std.testing.expectEqualStrings(expected.items, try resolved);
    }
}

fn resolveAbsoluteCreateTargetFromNearestExisting(
    arena: std.mem.Allocator,
    absolute: []const u8,
    trail: *CreateTargetTrail,
) anyerror![]const u8 {
    var missing_components: std.ArrayList([]const u8) = .empty;
    defer missing_components.deinit(arena);

    var current = absolute;
    while (true) {
        if (io_mod.realpathAlloc(arena, current)) |existing| {
            if (missing_components.items.len > 0) {
                var dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), existing, .{});
                dir.close(io_mod.getIo());
            }

            if (!hasDotPart(missing_components.items)) return joinReversed(arena, existing, missing_components.items);
            return resolveCreateTargetAlong(arena, try foldBelowRealFolder(arena, existing, missing_components.items), trail);
        } else |err| switch (err) {
            error.FileNotFound => {
                if (try symlinkTargetAbsolute(arena, current)) |target| {
                    var resolved_target = target;
                    var i = missing_components.items.len;
                    while (i > 0) {
                        i -= 1;
                        resolved_target = try std.Io.Dir.path.join(arena, &.{ resolved_target, missing_components.items[i] });
                    }
                    return resolveCreateTargetAlong(arena, resolved_target, trail);
                }

                const basename = std.Io.Dir.path.basename(current);
                if (basename.len == 0) return err;
                try missing_components.append(arena, basename);

                const parent = std.Io.Dir.path.dirname(current) orelse return err;
                if (std.mem.eql(u8, parent, current)) return err;
                current = parent;
            },
            else => return err,
        }
    }
}

/// Fails unless every dangling symlink on `absolute`, and the nearest part of it that exists, lead inside the
/// workspace. A link's target is resolved whole, as the system would follow it, since a `..` in it after a missing or
/// symlinked folder can leave the workspace however the target reads.
fn ensureCreateTargetSymlinksInsideWorkspace(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    absolute: []const u8,
) !void {
    var current = absolute;
    while (true) {
        if (io_mod.realpathAlloc(arena, current)) |existing| {
            try ensurePathInsideWorkspace(workspace_root, existing);
            return;
        } else |err| switch (err) {
            error.FileNotFound => {
                if (try symlinkTargetAbsolute(arena, current)) |target| {
                    try ensurePathInsideWorkspace(workspace_root, try resolveAbsoluteCreateTargetPath(arena, target));
                }

                const basename = std.Io.Dir.path.basename(current);
                if (basename.len == 0) return err;
                const parent = std.Io.Dir.path.dirname(current) orelse return err;
                if (std.mem.eql(u8, parent, current)) return err;
                current = parent;
            },
            else => return err,
        }
    }
}

/// The place the symlink at `path` names, as an absolute path in `arena`, or null when `path` is not a symlink. The
/// path is not folded: the system follows each link in it before it applies the `..` after that link, so `sub/..`
/// leaves the folder `sub` leads to, and only a resolution by the system, such as `realpath`, reads it right.
pub fn symlinkTargetAbsolute(arena: std.mem.Allocator, path: []const u8) !?[]const u8 {
    const stat = io_mod.statFile(std.Io.Dir.cwd(), path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (stat.kind != .sym_link) return null;

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try std.Io.Dir.readLinkAbsolute(io_mod.getIo(), path, &buf);
    const target = buf[0..len];
    if (std.Io.Dir.path.isAbsolute(target)) return try arena.dupe(u8, target);

    const parent = std.Io.Dir.path.dirname(path) orelse return error.PathOutsideWorkspace;
    return try std.Io.Dir.path.join(arena, &.{ parent, target });
}

/// Whether `part` is `.` or `..`, which a path keeps only until it is folded.
fn isDotPart(part: []const u8) bool {
    return std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..");
}

/// Whether any of `parts` is `.` or `..`.
fn hasDotPart(parts: []const []const u8) bool {
    for (parts) |part| {
        if (isDotPart(part)) return true;
    }
    return false;
}

fn ensurePathInsideWorkspace(workspace_root: []const u8, absolute: []const u8) !void {
    if (workspace_root.len == 0) return error.WorkspaceUnavailable;
    if (!pathInside(workspace_root, absolute)) return error.PathOutsideWorkspace;
}

/// Search filters match this text, so out of memory is returned: the absolute
/// path in its place would match other files.
pub fn workspaceRelativePath(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    absolute: []const u8,
) ![]const u8 {
    if (!pathInside(workspace_root, absolute)) return arena.dupe(u8, absolute);
    return std.Io.Dir.path.relativeAlloc(arena, "/", null, workspace_root, absolute);
}

fn ensureParentDirectories(path_abs: []const u8) !void {
    const parent = std.Io.Dir.path.dirname(path_abs) orelse return;

    var root = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), "/", .{});
    defer root.close(io_mod.getIo());

    const relative_to_root = std.mem.trimStart(u8, parent, "/");
    if (relative_to_root.len == 0) return;
    try root.createDirPath(io_mod.getIo(), relative_to_root);
}

const PathEntryParts = struct {
    parent: []const u8,
    basename: []const u8,
};

fn resolveWorkspacePathEntryParts(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    input_path: []const u8,
) !PathEntryParts {
    const cleaned = std.mem.trim(u8, input_path, path_entry_whitespace);
    if (cleaned.len == 0) return error.InvalidPath;

    if (invalidPathEntryBasename(std.Io.Dir.path.basename(cleaned))) return error.InvalidPath;

    const absolute = if (std.Io.Dir.path.isAbsolute(cleaned))
        try std.Io.Dir.path.resolveAlloc(arena, &.{cleaned})
    else
        try std.Io.Dir.path.resolveAlloc(arena, &.{ workspace_root, cleaned });

    const parent = std.Io.Dir.path.dirname(absolute) orelse return error.PathOutsideWorkspace;
    const basename = std.Io.Dir.path.basename(absolute);
    if (invalidPathEntryBasename(basename)) return error.InvalidPath;

    return .{ .parent = parent, .basename = basename };
}

fn resolveWorkspacePathEntryCreateParent(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    parent: []const u8,
) ![]const u8 {
    const resolved_parent = io_mod.realpathAlloc(arena, parent) catch |err| switch (err) {
        error.FileNotFound => return resolveCreateTargetFromNearestExisting(arena, workspace_root, parent),
        else => return err,
    };

    try ensurePathInsideWorkspace(workspace_root, resolved_parent);
    var dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), resolved_parent, .{});
    dir.close(io_mod.getIo());
    return resolved_parent;
}

fn invalidPathEntryBasename(basename: []const u8) bool {
    return basename.len == 0 or std.mem.eql(u8, basename, ".") or std.mem.eql(u8, basename, "..");
}

/// The nearest folder at or above `start` that holds a `.git` entry (the
/// directory, or the file a linked worktree has), as a prefix of `start`, or
/// null outside a repository. An entry that cannot be inspected counts as
/// absent, so callers keep an out-of-memory-only error set.
pub fn repositoryRoot(alloc: std.mem.Allocator, start: []const u8) std.mem.Allocator.Error!?[]const u8 {
    var current: ?[]const u8 = start;
    while (current) |dir| : (current = std.Io.Dir.path.dirname(dir)) {
        const marker = try std.Io.Dir.path.join(alloc, &.{ dir, ".git" });
        defer alloc.free(marker);
        _ = std.Io.Dir.cwd().statFile(io_mod.getIo(), marker, .{ .follow_symlinks = false }) catch continue;
        return dir;
    }
    return null;
}

pub fn pathInside(root: []const u8, candidate: []const u8) bool {
    if (std.mem.eql(u8, root, candidate)) return true;
    if (!std.mem.startsWith(u8, candidate, root)) return false;
    if (root.len == 0) return false;
    if (root[root.len - 1] == std.Io.Dir.path.sep) return true;
    return candidate.len > root.len and candidate[root.len] == std.Io.Dir.path.sep;
}

/// True when `path` belongs to the project opened at `workspace_root`. A
/// workspace that is or holds the home folder is no project: the person's own
/// programs live there. Pass real paths, and a null `home` when it is unknown.
pub fn insideProject(workspace_root: []const u8, home: ?[]const u8, path: []const u8) bool {
    if (home) |home_path| {
        if (pathInside(workspace_root, home_path)) return false;
    }
    return pathInside(workspace_root, path);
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

test "insideProject exempts only a workspace that is or holds the home folder" {
    const home = "/Users/example";
    const program = "/Users/example/Library/rex/bin/rex";
    try std.testing.expect(!insideProject(home, home, program));
    try std.testing.expect(!insideProject("/Users", home, program));
    try std.testing.expect(!insideProject("/", home, program));

    try std.testing.expect(insideProject("/Users/example/Library", home, program));
    try std.testing.expect(insideProject("/Users/example/repo", home, "/Users/example/repo/bin/rex"));
    try std.testing.expect(insideProject("/Users/example", "/Users/example2", program));
    try std.testing.expect(insideProject(home, null, program));
    try std.testing.expect(!insideProject("/Users/example/repo", home, program));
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

fn writeTestFile(dir: std.Io.Dir, path: []const u8, content: []const u8) !void {
    var file = try dir.createFile(io_mod.getIo(), path, .{ .truncate = true });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), content);
}

fn createTestSymlinkOrSkip(dir: std.Io.Dir, target_path: []const u8, link_path: []const u8, is_directory: bool) !void {
    const builtin = @import("builtin");
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;
    dir.symLink(io_mod.getIo(), target_path, link_path, .{ .is_directory = is_directory }) catch |err| {
        if (err == error.AccessDenied or std.mem.eql(u8, @errorName(err), "Permission" ++ "Denied")) {
            return error.SkipZigTest;
        }
        return err;
    };
}

test "bounded resolver anchors existing workspace target at workspace root" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/src");
    try writeTestFile(tmp.dir, "workspace/src/file.txt", "inside");

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const expected = try std.Io.Dir.path.join(arena, &.{ workspace, "src", "file.txt" });

    var primary: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var secondary: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var components: [8]BoundedFileTargetComponent = undefined;

    const resolved = try resolveFileMutationTargetBounded(
        workspace,
        "src/file.txt",
        .existing,
        &primary,
        &secondary,
        &components,
    );

    try std.testing.expectEqualStrings(expected, resolved.canonical_target_path);
    try std.testing.expectEqual(workspace.len, resolved.anchor_path_end);
    try std.testing.expect(!resolved.anchor_is_external);
    try std.testing.expectEqual(@as(usize, 2), resolved.relative_components.len);
    try std.testing.expectEqualStrings("src", resolved.canonical_target_path[resolved.relative_components[0].start..resolved.relative_components[0].end]);
    try std.testing.expectEqualStrings("file.txt", resolved.canonical_target_path[resolved.relative_components[1].start..resolved.relative_components[1].end]);
}

test "bounded resolver anchors existing explicit external target at parent" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    try writeTestFile(tmp.dir, "external/file.txt", "outside");

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external_parent = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external_parent);
    const external = try io_mod.dirRealpathAlloc(arena, tmp.dir, "external/file.txt");

    var primary: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var secondary: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var components: [8]BoundedFileTargetComponent = undefined;

    const resolved = try resolveFileMutationTargetBounded(
        workspace,
        external,
        .existing,
        &primary,
        &secondary,
        &components,
    );

    try std.testing.expectEqualStrings(external, resolved.canonical_target_path);
    try std.testing.expectEqual(external_parent.len, resolved.anchor_path_end);
    try std.testing.expect(resolved.anchor_is_external);
    try std.testing.expectEqual(@as(usize, 1), resolved.relative_components.len);
    try std.testing.expectEqualStrings("file.txt", resolved.canonical_target_path[resolved.relative_components[0].start..resolved.relative_components[0].end]);
}

test "bounded resolver expands ~ under an absolute HOME and refuses a relative one" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try writeTestFile(tmp.dir, "home/file.txt", "home");

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const expected = try std.Io.Dir.path.join(arena, &.{ home, "file.txt" });

    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();
    try environ.put("HOME", home);
    io_mod.setEnvironMap(&environ);
    defer io_mod.resetEnvironForTest();

    var primary: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var secondary: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var components: [8]BoundedFileTargetComponent = undefined;

    const resolved = try resolveFileMutationTargetBounded(
        workspace,
        "~/file.txt",
        .existing,
        &primary,
        &secondary,
        &components,
    );
    try std.testing.expectEqualStrings(expected, resolved.canonical_target_path);
    try std.testing.expect(resolved.anchor_is_external);

    // homeDir treats a relative HOME as unset, so `~` has no home to expand.
    try environ.put("HOME", "relative/home");
    try std.testing.expectError(error.HomeNotSet, resolveFileMutationTargetBounded(
        workspace,
        "~/file.txt",
        .existing,
        &primary,
        &secondary,
        &components,
    ));
}

test "bounded resolver resolves missing external final target from existing parent" {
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
    const expected = try std.Io.Dir.path.join(arena, &.{ external, "missing.txt" });

    var primary: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var secondary: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var components: [8]BoundedFileTargetComponent = undefined;

    const resolved = try resolveFileMutationTargetBounded(
        workspace,
        expected,
        .create,
        &primary,
        &secondary,
        &components,
    );

    try std.testing.expectEqualStrings(expected, resolved.canonical_target_path);
    try std.testing.expectEqual(external.len, resolved.anchor_path_end);
    try std.testing.expect(resolved.anchor_is_external);
    try std.testing.expectEqual(@as(usize, 1), resolved.relative_components.len);
    try std.testing.expectEqualStrings("missing.txt", resolved.canonical_target_path[resolved.relative_components[0].start..resolved.relative_components[0].end]);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io_mod.getIo(), expected, .{ .follow_symlinks = false }));
}

test "bounded resolver rejects component scratch overflow" {
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var primary: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var secondary: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var components: [2]BoundedFileTargetComponent = undefined;

    try std.testing.expectError(
        error.TooManyPathComponents,
        resolveFileMutationTargetBounded(
            workspace,
            "missing/parent/file.txt",
            .create,
            &primary,
            &secondary,
            &components,
        ),
    );
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io_mod.getIo(), "workspace/missing", .{ .follow_symlinks = false }));
}

test "bounded resolver resolves contained intermediate symlinks and preserves final symlink entry" {
    const builtin = @import("builtin");
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/real");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    try writeTestFile(tmp.dir, "workspace/real/target.txt", "inside");
    try writeTestFile(tmp.dir, "external/target.txt", "outside");

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);
    const expected_contained = try std.Io.Dir.path.join(arena, &.{ workspace, "real", "target.txt" });
    const external_file = try std.Io.Dir.path.join(arena, &.{ external, "target.txt" });
    const expected_missing = try std.Io.Dir.path.join(arena, &.{ workspace, "real", "missing-parent", "target.txt" });
    const expected_final_link = try std.Io.Dir.path.join(arena, &.{ workspace, "final-link.txt" });

    try createTestSymlinkOrSkip(tmp.dir, "real", "workspace/contained-dir-link", true);
    try createTestSymlinkOrSkip(tmp.dir, "real/missing-parent", "workspace/missing-dir-link", true);
    try createTestSymlinkOrSkip(tmp.dir, external, "workspace/external-dir-link", true);
    try createTestSymlinkOrSkip(tmp.dir, external_file, "workspace/final-link.txt", false);

    var primary: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var secondary: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var components: [8]BoundedFileTargetComponent = undefined;

    const contained = try resolveFileMutationTargetBounded(
        workspace,
        "contained-dir-link/target.txt",
        .existing,
        &primary,
        &secondary,
        &components,
    );

    try std.testing.expectEqualStrings(expected_contained, contained.canonical_target_path);
    try std.testing.expectEqual(workspace.len, contained.anchor_path_end);
    try std.testing.expect(!contained.anchor_is_external);
    try std.testing.expectEqual(@as(usize, 2), contained.relative_components.len);
    try std.testing.expectEqualStrings("real", contained.canonical_target_path[contained.relative_components[0].start..contained.relative_components[0].end]);
    try std.testing.expectEqualStrings("target.txt", contained.canonical_target_path[contained.relative_components[1].start..contained.relative_components[1].end]);

    const missing = try resolveFileMutationTargetBounded(
        workspace,
        "missing-dir-link/target.txt",
        .create,
        &primary,
        &secondary,
        &components,
    );

    try std.testing.expectEqualStrings(expected_missing, missing.canonical_target_path);
    try std.testing.expectEqual(workspace.len, missing.anchor_path_end);
    try std.testing.expect(!missing.anchor_is_external);
    try std.testing.expectEqual(@as(usize, 3), missing.relative_components.len);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io_mod.getIo(), expected_missing, .{ .follow_symlinks = false }));

    try std.testing.expectError(
        error.PathOutsideWorkspace,
        resolveFileMutationTargetBounded(
            workspace,
            "external-dir-link/target.txt",
            .existing,
            &primary,
            &secondary,
            &components,
        ),
    );

    const resolved = try resolveFileMutationTargetBounded(
        workspace,
        "final-link.txt",
        .existing,
        &primary,
        &secondary,
        &components,
    );

    try std.testing.expectEqualStrings(expected_final_link, resolved.canonical_target_path);
    try std.testing.expect(!std.mem.eql(u8, external_file, resolved.canonical_target_path));
    try std.testing.expectEqual(workspace.len, resolved.anchor_path_end);
    try std.testing.expect(!resolved.anchor_is_external);
    try std.testing.expectEqual(@as(usize, 1), resolved.relative_components.len);
    try std.testing.expectEqualStrings("final-link.txt", resolved.canonical_target_path[resolved.relative_components[0].start..resolved.relative_components[0].end]);
}

test "bounded resolver reports intermediate symlink loops" {
    const builtin = @import("builtin");
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;

    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    try createTestSymlinkOrSkip(tmp.dir, "loop-b", "workspace/loop-a", true);
    try createTestSymlinkOrSkip(tmp.dir, "loop-a", "workspace/loop-b", true);

    var primary: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var secondary: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var components: [8]BoundedFileTargetComponent = undefined;

    try std.testing.expectError(
        error.SymLinkLoop,
        resolveFileMutationTargetBounded(
            workspace,
            "loop-a/target.txt",
            .existing,
            &primary,
            &secondary,
            &components,
        ),
    );
}

test "bounded resolver does not allocate while resolving from fixed scratch" {
    const alloc = testing_allocator.no_resize;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    const failing_alloc = failing.allocator();
    try std.testing.expectError(error.OutOfMemory, failing_alloc.alloc(u8, 1));
    const allocation_attempts_before = failing.alloc_index;

    var primary: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var secondary: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var components: [4]BoundedFileTargetComponent = undefined;

    const resolved = try resolveFileMutationTargetBounded(
        workspace,
        "scratch-only.txt",
        .create,
        &primary,
        &secondary,
        &components,
    );

    try std.testing.expectEqual(allocation_attempts_before, failing.alloc_index);
    try std.testing.expectEqualStrings("scratch-only.txt", resolved.canonical_target_path[resolved.relative_components[0].start..resolved.relative_components[0].end]);
    try std.testing.expectEqual(@as(usize, 1), resolved.relative_components.len);
}

test "bounded resolver read-only create mode does not create target or parents" {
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
    const expected = try std.Io.Dir.path.join(arena, &.{ external, "new-parent", "target.txt" });

    var primary: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var secondary: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var components: [8]BoundedFileTargetComponent = undefined;

    const resolved = try resolveFileMutationTargetBounded(
        workspace,
        expected,
        .create,
        &primary,
        &secondary,
        &components,
    );

    try std.testing.expectEqualStrings(expected, resolved.canonical_target_path);
    try std.testing.expectEqual(external.len, resolved.anchor_path_end);
    try std.testing.expectEqual(@as(usize, 2), resolved.relative_components.len);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io_mod.getIo(), "external/new-parent", .{ .follow_symlinks = false }));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io_mod.getIo(), expected, .{ .follow_symlinks = false }));
}

test "ensurePathInsideWorkspace allows exact root and child paths" {
    try ensurePathInsideWorkspace("/home/user/project", "/home/user/project");
    try ensurePathInsideWorkspace("/home/user/project", "/home/user/project/src/main.zig");
}

test "ensurePathInsideWorkspace preserves root-with-trailing-separator behavior" {
    try ensurePathInsideWorkspace("/home/user/project/", "/home/user/project/src/main.zig");

    const sibling = ensurePathInsideWorkspace("/home/user/project/", "/home/user/project-other/src/main.zig");
    try std.testing.expectError(error.PathOutsideWorkspace, sibling);
}

test "ensurePathInsideWorkspace rejects outside paths and prefix collisions" {
    const outside = ensurePathInsideWorkspace("/home/user/project", "/home/user/other/file.txt");
    try std.testing.expectError(error.PathOutsideWorkspace, outside);

    const collision = ensurePathInsideWorkspace("/home/user/proj", "/home/user/project/file.txt");
    try std.testing.expectError(error.PathOutsideWorkspace, collision);
}

test "ensurePathInsideWorkspace rejects empty workspace roots" {
    const result = ensurePathInsideWorkspace("", "/some/path");
    try std.testing.expectError(error.WorkspaceUnavailable, result);
}

test "workspaceRelativePath returns relative paths inside workspace and absolute paths outside" {
    const alloc = std.testing.allocator;

    const relative = try workspaceRelativePath(alloc, "/home/user/project", "/home/user/project/src/main.zig");
    defer alloc.free(relative);
    try std.testing.expectEqualStrings("src/main.zig", relative);

    const outside = try workspaceRelativePath(alloc, "/home/user/project", "/etc/passwd");
    defer alloc.free(outside);
    try std.testing.expectEqualStrings("/etc/passwd", outside);
}

fn checkWorkspaceRelativePathAllocationFailures(alloc: std.mem.Allocator) !void {
    const relative = try workspaceRelativePath(alloc, "/home/user/project", "/home/user/project/src/main.zig");
    defer alloc.free(relative);
    try std.testing.expectEqualStrings("src/main.zig", relative);
}

test "out of memory while making a workspace path relative is returned, never the absolute path" {
    try testing_allocator.expectEachAllocationFailureReturned(checkWorkspaceRelativePathAllocationFailures, .{});
}

test "resolveWorkspacePath rejects empty and whitespace-only inputs" {
    const alloc = std.testing.allocator;

    const empty = resolveWorkspacePath(alloc, "/tmp/ws", "", .create);
    try std.testing.expectError(error.InvalidPath, empty);

    const whitespace = resolveWorkspacePath(alloc, "/tmp/ws", "   \t\n  ", .create);
    try std.testing.expectError(error.InvalidPath, whitespace);
}

test "resolveWorkspacePath rejects absolute paths outside the workspace" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    try writeTestFile(tmp.dir, "external/file.txt", "outside");

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const outside = try io_mod.dirRealpathAlloc(arena, tmp.dir, "external/file.txt");

    const result = resolveWorkspacePath(arena, workspace, outside, .existing);
    try std.testing.expectError(error.PathOutsideWorkspace, result);
}

test "literal path resolution preserves filename spaces while raw entry trims" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = " name ", .data = "literal" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "name", .data = "raw" });
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const literal = try resolve_workspace_or_external_literal_path(alloc, root, " name ");
    defer alloc.free(literal);
    const raw = try resolveWorkspaceOrExternalPath(alloc, root, " name ");
    defer alloc.free(raw);
    const expected = try std.Io.Dir.path.join(alloc, &.{ root, " name " });
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, literal);
    try std.testing.expectEqualStrings("name", std.Io.Dir.path.basename(raw));
    try std.testing.expectError(error.InvalidPath, resolve_workspace_or_external_literal_path(alloc, root, ""));
}

test "resolveWorkspaceOrExternalPath allows explicit absolute existing paths outside the workspace" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    try writeTestFile(tmp.dir, "external/file.txt", "outside");

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const outside = try io_mod.dirRealpathAlloc(arena, tmp.dir, "external/file.txt");

    const resolved = try resolveWorkspaceOrExternalPathWithHome(arena, workspace, outside, null, .existing);
    try std.testing.expectEqualStrings(outside, resolved);
}

test "external resolver expands home and canonicalizes relative and absolute aliases" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    try writeTestFile(tmp.dir, "home/fx-path-fixture.txt", "home");
    try writeTestFile(tmp.dir, "external/fx-path-fixture.txt", "external");

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const home_file = try io_mod.dirRealpathAlloc(arena, tmp.dir, "home/fx-path-fixture.txt");
    const external_file = try io_mod.dirRealpathAlloc(arena, tmp.dir, "external/fx-path-fixture.txt");

    const from_home = try resolveWorkspaceOrExternalPathWithHome(
        arena,
        workspace,
        "~/fx-path-fixture.txt",
        home,
        .existing,
    );
    const from_relative = try resolveWorkspaceOrExternalPathWithHome(
        arena,
        workspace,
        "../external/fx-path-fixture.txt",
        home,
        .existing,
    );
    const from_absolute = try resolveWorkspaceOrExternalPathWithHome(
        arena,
        workspace,
        external_file,
        home,
        .existing,
    );

    try std.testing.expectEqualStrings(home_file, from_home);
    try std.testing.expectEqualStrings(external_file, from_relative);
    try std.testing.expectEqualStrings(external_file, from_absolute);
}

test "external resolver supports create targets below home and outside workspace" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);
    const external_target = try std.Io.Dir.path.join(arena, &.{ external, "new", "nested.txt" });
    const home_target = try std.Io.Dir.path.join(arena, &.{ home, "new", "nested.txt" });

    const from_relative = try resolveWorkspaceOrExternalPathWithHome(
        arena,
        workspace,
        "../external/new/nested.txt",
        home,
        .create,
    );
    const from_absolute = try resolveWorkspaceOrExternalPathWithHome(
        arena,
        workspace,
        external_target,
        home,
        .create,
    );
    const from_home = try resolveWorkspaceOrExternalPathWithHome(
        arena,
        workspace,
        "~/new/nested.txt",
        home,
        .create,
    );

    try std.testing.expectEqualStrings(external_target, from_relative);
    try std.testing.expectEqualStrings(external_target, from_absolute);
    try std.testing.expectEqualStrings(home_target, from_home);
}

test "external resolver handles exact home root and normalized home escapes" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    try writeTestFile(tmp.dir, "home/fx-path-fixture.txt", "home");
    try writeTestFile(tmp.dir, "external/fx-path-fixture.txt", "external");

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const home_file = try io_mod.dirRealpathAlloc(arena, tmp.dir, "home/fx-path-fixture.txt");
    const external_file = try io_mod.dirRealpathAlloc(arena, tmp.dir, "external/fx-path-fixture.txt");

    const exact_home = try resolveWorkspaceOrExternalPathWithHome(arena, workspace, "~", home, .existing);
    const slash_home = try resolveWorkspaceOrExternalPathWithHome(arena, workspace, "~/", home, .existing);
    const escaped_home = try resolveWorkspaceOrExternalPathWithHome(
        arena,
        workspace,
        "~/../external/fx-path-fixture.txt",
        home,
        .existing,
    );
    const redundant_separator = try resolveWorkspaceOrExternalPathWithHome(
        arena,
        workspace,
        "~//fx-path-fixture.txt",
        home,
        .existing,
    );
    const filesystem_root = try resolveWorkspaceOrExternalPathWithHome(arena, workspace, "~", "/", .existing);

    try std.testing.expectEqualStrings(home, exact_home);
    try std.testing.expectEqualStrings(home, slash_home);
    try std.testing.expectEqualStrings(external_file, escaped_home);
    try std.testing.expectEqualStrings(home_file, redundant_separator);
    try std.testing.expectEqualStrings("/", filesystem_root);
}

test "external resolver rejects invalid home inputs and unsupported tilde forms" {
    const alloc = std.testing.allocator;

    try std.testing.expectError(
        error.HomeNotSet,
        resolveWorkspaceOrExternalPathWithHome(alloc, "/tmp/workspace", "~", null, .existing),
    );
    try std.testing.expectError(
        error.InvalidPath,
        resolveWorkspaceOrExternalPathWithHome(alloc, "/tmp/workspace", "~", "", .existing),
    );
    try std.testing.expectError(
        error.InvalidPath,
        resolveWorkspaceOrExternalPathWithHome(alloc, "/tmp/workspace", "~", "relative/home", .existing),
    );
    try std.testing.expectError(
        error.HomeNotSet,
        resolveWorkspaceOrExternalPathWithHome(alloc, "/tmp/workspace", "~/file.txt", null, .existing),
    );
    try std.testing.expectError(
        error.HomeNotSet,
        resolveWorkspaceOrExternalPathWithHome(alloc, "/tmp/workspace", "~//file.txt", null, .existing),
    );

    const invalid_paths = [_][]const u8{
        "~other",
        "~other/file.txt",
        "~notes.txt",
        "~+",
        "~-",
        "~~",
        "~\\file.txt",
        "~ user/file.txt",
        "",
        " \t\r\n ",
    };
    for (invalid_paths) |input_path| {
        try std.testing.expectError(
            error.InvalidPath,
            resolveWorkspaceOrExternalPathWithHome(alloc, "/tmp/workspace", input_path, "/tmp/home", .existing),
        );
    }
}

test "external resolver follows home symlinks but rejects workspace-relative symlink escapes" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    try writeTestFile(tmp.dir, "external/fx-path-fixture.txt", "external");

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);
    const external_file = try io_mod.dirRealpathAlloc(arena, tmp.dir, "external/fx-path-fixture.txt");

    try createTestSymlinkOrSkip(tmp.dir, external, "home/external-link", true);
    try createTestSymlinkOrSkip(tmp.dir, external, "workspace/external-link", true);

    const from_home_link = try resolveWorkspaceOrExternalPathWithHome(
        arena,
        workspace,
        "~/external-link/fx-path-fixture.txt",
        home,
        .existing,
    );
    try std.testing.expectEqualStrings(external_file, from_home_link);

    try std.testing.expectError(
        error.PathOutsideWorkspace,
        resolveWorkspaceOrExternalPathWithHome(
            arena,
            workspace,
            "external-link/fx-path-fixture.txt",
            home,
            .existing,
        ),
    );
}

test "external resolver preserves workspace intent for lexical re-entry" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    try writeTestFile(tmp.dir, "workspace/inside.txt", "inside");

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);
    const inside_file = try io_mod.dirRealpathAlloc(arena, tmp.dir, "workspace/inside.txt");
    const create_target = try std.Io.Dir.path.join(arena, &.{ workspace, "new", "nested.txt" });

    const existing = try resolveWorkspaceOrExternalPathWithHome(
        arena,
        workspace,
        "../workspace/inside.txt",
        null,
        .existing,
    );
    const create = try resolveWorkspaceOrExternalPathWithHome(
        arena,
        workspace,
        "../workspace/new/nested.txt",
        null,
        .create,
    );

    try std.testing.expectEqualStrings(inside_file, existing);
    try std.testing.expectEqualStrings(create_target, create);

    try createTestSymlinkOrSkip(tmp.dir, external, "workspace/outside-link", true);
    try std.testing.expectError(
        error.PathOutsideWorkspace,
        resolveWorkspaceOrExternalPathWithHome(
            arena,
            workspace,
            "../workspace/outside-link/new.txt",
            null,
            .create,
        ),
    );
}

test "external resolver normalizes aliases without shell expansion" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/$HOME");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/*");
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    try writeTestFile(tmp.dir, "workspace/inside.txt", "inside");
    try writeTestFile(tmp.dir, "workspace/$HOME/literal.txt", "literal-home");
    try writeTestFile(tmp.dir, "workspace/*/literal.txt", "literal-star");
    try writeTestFile(tmp.dir, "home/home.txt", "home");
    try writeTestFile(tmp.dir, "external/outside.txt", "outside");

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const home_with_separator = try arena.print("{s}/", .{home});
    const inside = try io_mod.dirRealpathAlloc(arena, tmp.dir, "workspace/inside.txt");
    const literal_home = try io_mod.dirRealpathAlloc(arena, tmp.dir, "workspace/$HOME/literal.txt");
    const literal_star = try io_mod.dirRealpathAlloc(arena, tmp.dir, "workspace/*/literal.txt");
    const home_file = try io_mod.dirRealpathAlloc(arena, tmp.dir, "home/home.txt");
    const external_file = try io_mod.dirRealpathAlloc(arena, tmp.dir, "external/outside.txt");

    try std.testing.expectEqualStrings(
        inside,
        try resolveWorkspaceOrExternalPathWithHome(arena, workspace, " ./nested/../inside.txt ", home, .existing),
    );
    try std.testing.expectEqualStrings(
        external_file,
        try resolveWorkspaceOrExternalPathWithHome(arena, workspace, "../external/./nested/../outside.txt", home, .existing),
    );
    try std.testing.expectEqualStrings(
        home_file,
        try resolveWorkspaceOrExternalPathWithHome(arena, workspace, "~///./home.txt", home_with_separator, .existing),
    );
    try std.testing.expectEqualStrings(
        literal_home,
        try resolveWorkspaceOrExternalPathWithHome(arena, workspace, "$HOME/literal.txt", home, .existing),
    );
    try std.testing.expectEqualStrings(
        literal_star,
        try resolveWorkspaceOrExternalPathWithHome(arena, workspace, "*/literal.txt", home, .existing),
    );
}

test "external resolver accepts deep lexical traversal to filesystem root" {
    const alloc = std.testing.allocator;
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(alloc);
    for (0..128) |_| try input.appendSlice(alloc, "../");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const resolved = try resolveWorkspaceOrExternalPathWithHome(
        arena,
        "/tmp/fx/deep/workspace",
        input.items,
        null,
        .existing,
    );
    try std.testing.expectEqualStrings("/", resolved);
}

test "external resolver canonicalizes a symlinked home root" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try writeTestFile(tmp.dir, "home/file.txt", "home");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    try createTestSymlinkOrSkip(tmp.dir, home, "home-link", true);

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    const home_link = try std.Io.Dir.path.join(arena, &.{ root, "home-link" });
    const home_file = try io_mod.dirRealpathAlloc(arena, tmp.dir, "home/file.txt");

    const resolved = try resolveWorkspaceOrExternalPathWithHome(
        arena,
        workspace,
        "~/file.txt",
        home_link,
        .existing,
    );
    try std.testing.expectEqualStrings(home_file, resolved);
}

test "workspace-only resolver keeps tilde literal and rejects relative escapes" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/~");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    try writeTestFile(tmp.dir, "workspace/~/literal.txt", "literal");
    try writeTestFile(tmp.dir, "external/outside.txt", "outside");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const literal = try io_mod.dirRealpathAlloc(arena, tmp.dir, "workspace/~/literal.txt");

    try std.testing.expectEqualStrings(
        literal,
        try resolveWorkspacePath(arena, workspace, "~/literal.txt", .existing),
    );
    try std.testing.expectError(
        error.PathOutsideWorkspace,
        resolveWorkspacePath(arena, workspace, "../external/outside.txt", .existing),
    );
}

test "external create resolver handles absolute outside and workspace targets" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    try writeTestFile(tmp.dir, "external/existing.txt", "outside");

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);
    const existing_outside = try io_mod.dirRealpathAlloc(arena, tmp.dir, "external/existing.txt");
    const missing_outside = try std.Io.Dir.path.join(arena, &.{ external, "missing.txt" });
    const missing_inside = try std.Io.Dir.path.join(arena, &.{ workspace, "missing", "new.txt" });

    const resolved_existing = try resolveWorkspaceOrExternalPathWithHome(arena, workspace, existing_outside, null, .create);
    try std.testing.expectEqualStrings(existing_outside, resolved_existing);

    const resolved_outside = try resolveWorkspaceOrExternalPathWithHome(arena, workspace, missing_outside, null, .create);
    try std.testing.expectEqualStrings(missing_outside, resolved_outside);

    const resolved_inside = try resolveWorkspaceOrExternalPathWithHome(arena, workspace, missing_inside, null, .create);
    try std.testing.expectEqualStrings(missing_inside, resolved_inside);
}

test "resolveWorkspaceOrExternalCreatePath allows missing external targets" {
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
    const missing_external = try std.Io.Dir.path.join(arena, &.{ external, "missing", "new.txt" });

    const resolved = try resolveWorkspaceOrExternalPathWithHome(arena, workspace, missing_external, null, .create);
    try std.testing.expectEqualStrings(missing_external, resolved);

    const relative_escape = try resolveWorkspaceOrExternalPathWithHome(arena, workspace, "../external/escape.txt", null, .create);
    const expected_escape = try std.Io.Dir.path.join(arena, &.{ external, "escape.txt" });
    try std.testing.expectEqualStrings(expected_escape, relative_escape);
}

test "resolveWorkspaceOrExternalCreatePath resolves dangling symlink targets outside workspace" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "allowed");
    try tmp.dir.createDirPath(io_mod.getIo(), "actual");

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const actual_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "actual");
    defer alloc.free(actual_dir);
    const actual_missing = try std.Io.Dir.path.join(arena, &.{ actual_dir, "missing.txt" });
    try createTestSymlinkOrSkip(tmp.dir, actual_missing, "allowed/link.txt", false);

    const link_path = try io_mod.dirRealpathAlloc(arena, tmp.dir, "allowed");
    const requested = try std.Io.Dir.path.join(arena, &.{ link_path, "link.txt" });

    const resolved = try resolveWorkspaceOrExternalPathWithHome(arena, workspace, requested, null, .create);
    try std.testing.expectEqualStrings(actual_missing, resolved);
}

test "resolveWorkspacePath create rejects dangling final symlink escaping workspace" {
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
    const external_missing = try std.Io.Dir.path.join(arena, &.{ external, "missing.txt" });
    try createTestSymlinkOrSkip(tmp.dir, external_missing, "workspace/outside-link", false);

    const result = resolveWorkspacePath(arena, workspace, "outside-link", .create);
    try std.testing.expectError(error.PathOutsideWorkspace, result);
}

test "resolveWorkspacePath create rejects nested dangling symlink escape" {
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
    try createTestSymlinkOrSkip(tmp.dir, external, "workspace/inner", true);
    try createTestSymlinkOrSkip(tmp.dir, "inner/missing.txt", "workspace/outer-link", false);

    const result = resolveWorkspacePath(arena, workspace, "outer-link", .create);
    try std.testing.expectError(error.PathOutsideWorkspace, result);
}

test "resolveWorkspacePath create preserves dangling symlink targeting workspace" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    try createTestSymlinkOrSkip(tmp.dir, "missing-inside.txt", "workspace/inside-link", false);

    const resolved = try resolveWorkspacePath(arena, workspace, "inside-link", .create);
    const expected = try std.Io.Dir.path.join(arena, &.{ workspace, "inside-link" });
    try std.testing.expectEqualStrings(expected, resolved);
}

test "resolveWorkspacePathEntry rejects empty dot dotdot and collapsed final components" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/dir");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    const invalid_paths = [_][]const u8{ "", "  \t", ".", "..", "/", "dir/.", "dir/.." };
    for (invalid_paths) |input_path| {
        const result = resolveWorkspacePathEntry(alloc, workspace, input_path);
        try std.testing.expectError(error.InvalidPath, result);
    }
}

test "resolveWorkspacePathEntry rejects absolute paths outside the workspace" {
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
    const outside_path = try std.Io.Dir.path.join(arena, &.{ external, "outside.txt" });

    const result = resolveWorkspacePathEntry(arena, workspace, outside_path);
    try std.testing.expectError(error.PathOutsideWorkspace, result);
}

test "resolveWorkspacePathEntryCreate uses nearest existing parent for missing nested paths" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    const resolved = try resolveWorkspacePathEntryCreate(arena, workspace, "missing/deeper/final.txt");
    const expected = try std.Io.Dir.path.join(arena, &.{ workspace, "missing", "deeper", "final.txt" });

    try ensurePathInsideWorkspace(workspace, resolved);
    try std.testing.expectEqualStrings(expected, resolved);
}

test "resolveWorkspacePathEntryExisting preserves the final symlink entry" {
    const builtin = @import("builtin");
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeTestFile(tmp.dir, "workspace/target.txt", "target\n");
    tmp.dir.symLink(io_mod.getIo(), "target.txt", "workspace/link.txt", .{ .is_directory = false }) catch |err| {
        if (err == error.AccessDenied or std.mem.eql(u8, @errorName(err), "Permission" ++ "Denied")) {
            return error.SkipZigTest;
        }
        return err;
    };

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const expected_link = try std.Io.Dir.path.join(arena, &.{ workspace, "link.txt" });
    const followed_target = try io_mod.realpathAlloc(arena, expected_link);

    const resolved = try resolveWorkspacePathEntryExisting(arena, workspace, "link.txt");

    try std.testing.expectEqualStrings(expected_link, resolved);
    try std.testing.expect(!std.mem.eql(u8, followed_target, resolved));
}

test "ensureParentDirectories creates missing absolute parent directories" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const file_path = try std.Io.Dir.path.join(arena, &.{ root, "a", "b", "created.txt" });
    const parent_path = try std.Io.Dir.path.join(arena, &.{ root, "a", "b" });

    try ensureParentDirectories(file_path);

    var parent = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), parent_path, .{});
    parent.close(io_mod.getIo());
}

test "device helpers read /dev and /dev/zero without panicking on a negative Darwin dev_t" {
    if (builtin_mod.target.os.tag != .macos) return error.SkipZigTest;
    const zio = io_mod.getIo();
    var root = try std.Io.Dir.openDirAbsolute(zio, "/", .{});
    defer root.close(zio);
    var dev = try std.Io.Dir.openDirAbsolute(zio, "/dev", .{});
    defer dev.close(zio);
    var zero = try std.Io.Dir.openFileAbsolute(zio, "/dev/zero", .{ .mode = .read_only });
    defer zero.close(zio);

    const dev_device = try descriptorDevice(dev.handle);
    try std.testing.expectEqual(dev_device, try directoryEntryDevice(root, "dev"));
    try std.testing.expectEqual(dev_device, try descriptorDevice(dev.handle));

    const zero_device = try descriptorDevice(zero.handle);
    try std.testing.expectEqual(zero_device, try directoryEntryDevice(dev, "zero"));
    try std.testing.expectEqual(dev_device, zero_device);
}

test "symlinkTargetAbsolute and resolveWorkspacePathEntryExisting return NotDir when parent or ancestor is a regular file" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "ws/dir");
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/dir/plain.txt", .data = "ok" });
    try tmp.dir.symLink(io, "plain.txt", "ws/dir/link.txt", .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/blocker", .data = "x" });

    const ws = try io_mod.dirRealpathAlloc(arena, tmp.dir, "ws");

    const missing = try std.Io.Dir.path.join(arena, &.{ ws, "missing", "child" });
    try std.testing.expectEqual(@as(?[]const u8, null), try symlinkTargetAbsolute(arena, missing));
    try std.testing.expectError(error.FileNotFound, resolveWorkspacePathEntryExisting(arena, ws, "dir/missing.txt"));

    const plain = try std.Io.Dir.path.join(arena, &.{ ws, "dir", "plain.txt" });
    const link = try std.Io.Dir.path.join(arena, &.{ ws, "dir", "link.txt" });
    try std.testing.expectEqual(@as(?[]const u8, null), try symlinkTargetAbsolute(arena, plain));
    try std.testing.expectEqualStrings(plain, (try symlinkTargetAbsolute(arena, link)).?);
    try std.testing.expectEqualStrings(plain, try resolveWorkspacePathEntryExisting(arena, ws, "dir/plain.txt"));

    const parent_blocked = try std.Io.Dir.path.join(arena, &.{ ws, "blocker", "child" });
    try std.testing.expectError(error.NotDir, symlinkTargetAbsolute(arena, parent_blocked));
    try std.testing.expectError(error.NotDir, resolveWorkspacePathEntryExisting(arena, ws, "blocker/child"));
    try std.testing.expectError(error.NotDir, resolveCreateTargetFromNearestExisting(arena, ws, parent_blocked));
    try std.testing.expectError(error.NotDir, resolveAbsoluteCreateTargetPath(arena, parent_blocked));

    const ancestor_blocked = try std.Io.Dir.path.join(arena, &.{ ws, "blocker", "sub", "child" });
    try std.testing.expectError(error.NotDir, symlinkTargetAbsolute(arena, ancestor_blocked));
    try std.testing.expectError(error.NotDir, resolveWorkspacePathEntryExisting(arena, ws, "blocker/sub/child"));
    try std.testing.expectError(error.NotDir, resolveCreateTargetFromNearestExisting(arena, ws, ancestor_blocked));
    try std.testing.expectError(error.NotDir, resolveAbsoluteCreateTargetPath(arena, ancestor_blocked));
}

test "a dangling relative symlink with .. resolves from the folder its link really sits in" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // `linked` is a symlink to `real/sub`, and the dangling link inside it names `../target.txt`: the system reads
    // `..` from `real/sub`, the folder the link sits in, not from the path written through `linked`.
    try tmp.dir.createDirPath(io, "real/sub");
    try tmp.dir.symLink(io, "real/sub", "linked", .{ .is_directory = true });
    try tmp.dir.symLink(io, "../target.txt", "real/sub/dangling", .{});
    const top = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");

    const through_link = try std.Io.Dir.path.join(arena, &.{ top, "linked", "dangling" });
    const expected = try std.Io.Dir.path.join(arena, &.{ top, "real", "target.txt" });
    // The target stays unfolded, for the system to follow `linked` before it applies `..`.
    const unfolded = try std.Io.Dir.path.join(arena, &.{ top, "linked", "../target.txt" });
    try std.testing.expectEqualStrings(unfolded, (try symlinkTargetAbsolute(arena, through_link)).?);
    try std.testing.expectEqualStrings(expected, try resolveAbsoluteCreateTargetPath(arena, through_link));
}

test "a dangling symlink whose target passes a symlinked folder before .. resolves as the system does" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // `fx/sub` links to `ws/deep`, so the system reads `sub/..` as `ws`, not as `fx`.
    try tmp.dir.createDirPath(io, "fx");
    try tmp.dir.createDirPath(io, "ws/deep");
    const top = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    try tmp.dir.symLink(io, try std.Io.Dir.path.join(arena, &.{ top, "ws", "deep" }), "fx/sub", .{ .is_directory = true });
    try tmp.dir.symLink(io, "sub/../relative.json", "fx/relative", .{});
    try tmp.dir.symLink(io, try std.Io.Dir.path.join(arena, &.{ top, "fx", "sub", "..", "absolute.json" }), "fx/absolute", .{});
    // A missing folder before `..` reads as a plain folder, and the rest still resolves through its links.
    try tmp.dir.symLink(io, "missing/../sub/after-missing.json", "fx/through-missing", .{});
    // Only `missing/..` folds away as written: `sub/..` after it still leaves the folder `sub` leads to.
    try tmp.dir.symLink(io, "missing/../sub/../after-both.json", "fx/missing-then-link", .{});

    const Case = struct { link: []const u8, expected: []const []const u8 };
    const cases = [_]Case{
        .{ .link = "relative", .expected = &.{ "ws", "relative.json" } },
        .{ .link = "absolute", .expected = &.{ "ws", "absolute.json" } },
        .{ .link = "through-missing", .expected = &.{ "ws", "deep", "after-missing.json" } },
        .{ .link = "missing-then-link", .expected = &.{ "ws", "after-both.json" } },
        // A path that goes on below the dangling link goes on from where the link leads.
        .{ .link = "relative/sub/AGENTS.md", .expected = &.{ "ws", "relative.json", "sub", "AGENTS.md" } },
    };
    for (cases) |case| {
        errdefer std.debug.print("link {s}\n", .{case.link});
        var expected_parts: [5][]const u8 = undefined;
        expected_parts[0] = top;
        for (case.expected, 1..) |part, index| expected_parts[index] = part;
        const expected = try std.Io.Dir.path.join(arena, expected_parts[0 .. case.expected.len + 1]);
        const link = try std.Io.Dir.path.join(arena, &.{ top, "fx", case.link });
        try std.testing.expectEqualStrings(expected, try resolveAbsoluteCreateTargetPath(arena, link));
    }
}

test "a dangling workspace symlink whose target leaves through a symlinked folder before .. is outside the workspace" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // `ws/up` links to `outside/deep`, so `up/../escape.txt` is `outside/escape.txt`, though it reads as `ws/escape.txt`.
    try tmp.dir.createDirPath(io, "ws");
    try tmp.dir.createDirPath(io, "outside/deep");
    const top = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    try tmp.dir.symLink(io, try std.Io.Dir.path.join(arena, &.{ top, "outside", "deep" }), "ws/up", .{ .is_directory = true });
    try tmp.dir.symLink(io, "up/../escape.txt", "ws/escape-link", .{});
    const workspace = try std.Io.Dir.path.join(arena, &.{ top, "ws" });

    try std.testing.expectError(error.PathOutsideWorkspace, resolveWorkspacePath(arena, workspace, "escape-link", .create));
}

test "a dangling workspace symlink whose target leaves through a missing folder before .. is outside the workspace" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // `missing` does not exist, so the system reads `missing/..` as `ws`: each link's target leaves the workspace,
    // though no folder on the way to it exists for `realpath` to resolve.
    try tmp.dir.createDirPath(io, "ws");
    try tmp.dir.createDirPath(io, "outside/deep");
    const top = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    try tmp.dir.symLink(io, try std.Io.Dir.path.join(arena, &.{ top, "outside", "deep" }), "ws/up", .{ .is_directory = true });
    try tmp.dir.symLink(io, "missing/../../outside/escape.txt", "ws/climb-out", .{});
    try tmp.dir.symLink(io, "missing/../up/../escape.txt", "ws/through-up", .{});
    // A target that stays inside after `missing/..` is still a place to create.
    try tmp.dir.symLink(io, "missing/../inside.txt", "ws/stays-in", .{});
    const workspace = try std.Io.Dir.path.join(arena, &.{ top, "ws" });

    for ([_][]const u8{ "climb-out", "through-up" }) |link| {
        errdefer std.debug.print("link {s}\n", .{link});
        try std.testing.expectError(error.PathOutsideWorkspace, resolveWorkspacePath(arena, workspace, link, .create));
        try std.testing.expectError(error.PathOutsideWorkspace, resolveWorkspaceOrExternalCreatePath(arena, workspace, link));
    }
    const stays_in = try std.Io.Dir.path.join(arena, &.{ workspace, "stays-in" });
    try std.testing.expectEqualStrings(stays_in, try resolveWorkspacePath(arena, workspace, "stays-in", .create));
}

test "a dangling symlink that loops through a missing folder is a loop, where no file can be" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // `missing/..` folds back to the folder the link sits in, so the link names itself again and again.
    try tmp.dir.symLink(io, "missing/../loop.json", "loop.json", .{});
    const top = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    const loop = try std.Io.Dir.path.join(arena, &.{ top, "loop.json" });

    try std.testing.expectError(error.SymLinkLoop, resolveAbsoluteCreateTargetPath(arena, loop));
}

test "a dangling chain of links resolves up to the hop limit, and past it the place stays unknown, not empty" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    // No link in either chain comes back to one before it, and the system follows each one to `end.json`, so past
    // fx's limit the place is one fx cannot check, never one where no file can be.
    for ([_]usize{ max_create_target_links, max_create_target_links + 1 }) |links| {
        const prefix = try arena.print("chain{d}_", .{links});
        for (0..links) |index| {
            const next = if (index + 1 == links) try arena.print("{s}end.json", .{prefix}) else try arena.print("{s}{d}", .{ prefix, index + 1 });
            try tmp.dir.symLink(io, next, try arena.print("{s}{d}", .{ prefix, index }), .{});
        }
        const first = try arena.print("{s}/{s}0", .{ top, prefix });
        const resolved = resolveAbsoluteCreateTargetPath(arena, first);
        if (links > max_create_target_links) {
            try std.testing.expectError(error.PathOutsideWorkspace, resolved);
            continue;
        }
        try std.testing.expectEqualStrings(try arena.print("{s}/{s}end.json", .{ top, prefix }), try resolved);
    }
}

test "bounded resolver applies .. in an intermediate symlink's target after the links before it" {
    const builtin = @import("builtin");
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    // `sub` links to `deep/inner`, so the system reads `sub/..` as `deep`. Both `deep/target-dir` and `target-dir`
    // exist, so a resolver that folds `sub/..` away lands on a real folder too, only the wrong one.
    for ([_][]const u8{ "workspace/deep/inner", "workspace/deep/target-dir", "workspace/target-dir", "external" }) |dir| {
        try tmp.dir.createDirPath(io, dir);
    }
    try createTestSymlinkOrSkip(tmp.dir, "deep/inner", "workspace/sub", true);
    try createTestSymlinkOrSkip(tmp.dir, "sub/../target-dir", "workspace/through-sub", true);
    try createTestSymlinkOrSkip(tmp.dir, "sub/..", "workspace/up-from-sub", true);
    try createTestSymlinkOrSkip(tmp.dir, "sub/../../target-dir", "workspace/climb-twice", true);
    // A link whose `..` leaves the workspace and comes back in lands inside it.
    try createTestSymlinkOrSkip(tmp.dir, "../workspace/target-dir", "workspace/round-trip", true);
    // The same for a round trip that climbs two folders, and with a `.` between the `..` parts.
    const top_name = std.Io.Dir.path.basename(try io_mod.dirRealpathAlloc(arena, tmp.dir, "."));
    try createTestSymlinkOrSkip(tmp.dir, try arena.print("../../{s}/workspace/target-dir", .{top_name}), "workspace/round-trip-twice", true);
    try createTestSymlinkOrSkip(tmp.dir, try arena.print(".././../{s}/workspace/target-dir", .{top_name}), "workspace/round-trip-dot", true);
    // A missing folder before `..` reads as a plain folder.
    try createTestSymlinkOrSkip(tmp.dir, "missing/../target-dir", "workspace/via-missing", true);
    // Only `missing/..` folds away as written: `sub/..` after it still leaves the folder `sub` leads to.
    try createTestSymlinkOrSkip(tmp.dir, "missing/../sub/../target-dir", "workspace/missing-then-sub", true);
    // A link that names itself before `..` loops, which the system refuses too.
    try createTestSymlinkOrSkip(tmp.dir, "loop/../loop", "workspace/loop", true);
    // `sub/../../..` is the folder above the workspace, so this link leaves it.
    try createTestSymlinkOrSkip(tmp.dir, "sub/../../../external", "workspace/escape", true);
    const workspace = try io_mod.dirRealpathAlloc(arena, tmp.dir, "workspace");

    const Case = struct { input: []const u8, expected: []const []const u8 };
    const cases = [_]Case{
        .{ .input = "through-sub/file.txt", .expected = &.{ "deep", "target-dir", "file.txt" } },
        .{ .input = "up-from-sub/file.txt", .expected = &.{ "deep", "file.txt" } },
        .{ .input = "climb-twice/file.txt", .expected = &.{ "target-dir", "file.txt" } },
        .{ .input = "round-trip/file.txt", .expected = &.{ "target-dir", "file.txt" } },
        .{ .input = "round-trip-twice/file.txt", .expected = &.{ "target-dir", "file.txt" } },
        .{ .input = "round-trip-dot/file.txt", .expected = &.{ "target-dir", "file.txt" } },
        .{ .input = "via-missing/file.txt", .expected = &.{ "target-dir", "file.txt" } },
        .{ .input = "missing-then-sub/file.txt", .expected = &.{ "deep", "target-dir", "file.txt" } },
    };
    var primary: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var secondary: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var components: [8]BoundedFileTargetComponent = undefined;
    for (cases) |case| {
        errdefer std.debug.print("input {s}\n", .{case.input});
        var expected_parts: [4][]const u8 = undefined;
        expected_parts[0] = workspace;
        for (case.expected, 1..) |part, index| expected_parts[index] = part;
        const expected = try std.Io.Dir.path.join(arena, expected_parts[0 .. case.expected.len + 1]);
        const resolved = resolveFileMutationTargetBounded(workspace, case.input, .create, &primary, &secondary, &components) catch |err| {
            std.debug.print("error {s}\n", .{@errorName(err)});
            return err;
        };
        try std.testing.expectEqualStrings(expected, resolved.canonical_target_path);
        try std.testing.expectEqual(workspace.len, resolved.anchor_path_end);
        try std.testing.expectEqual(case.expected.len, resolved.relative_components.len);
        for (case.expected, resolved.relative_components) |part, component| {
            try std.testing.expectEqualStrings(part, resolved.canonical_target_path[component.start..component.end]);
        }
    }
    for ([_]types.ResolveMode{ .create, .existing }) |mode| {
        try std.testing.expectError(
            error.SymLinkLoop,
            resolveFileMutationTargetBounded(workspace, "loop/file.txt", mode, &primary, &secondary, &components),
        );
    }
    try writeTestFile(tmp.dir, "external/target.txt", "outside");
    for ([_]types.ResolveMode{ .create, .existing }) |mode| {
        try std.testing.expectError(
            error.PathOutsideWorkspace,
            resolveFileMutationTargetBounded(workspace, "escape/target.txt", mode, &primary, &secondary, &components),
        );
    }
}
