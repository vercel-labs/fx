const std = @import("std");
const collections = @import("../shared/collections.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const io_mod = @import("../shared/io.zig");
const pathing = @import("pathing.zig");

const Allocator = std.mem.Allocator;

pub const max_additional_directories: usize = 16;
/// Returns an owned identity for an existing directory. The caller frees it
/// with the allocator passed here.
pub fn addDirectoryIdentityAlloc(
    alloc: Allocator,
    primary_directory: []const u8,
    input_path: []const u8,
) Error![]u8 {
    return canonicalExistingDirectory(alloc, primary_directory, input_path);
}

pub const Error = Allocator.Error || error{
    InvalidPath,
    PathNotFound,
    NotDirectory,
    UnknownAdditionalDirectory,
    PrimaryDirectory,
    TooManyDirectories,
};

pub const UpgradeLaunchError = Error || error{
    RetargetedAdditionalDirectory,
};

pub const Entry = struct {
    path: []u8,
    saved: bool,
    command_line: bool,
    available: bool,
    active: bool,
};

pub const SavedSource = struct {
    source: []const u8,
    identity: []const u8,
    identity_canonical: bool = true,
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

    fn additionalRootForPath(self: AccessScope, absolute_path: []const u8) ?[]const u8 {
        for (self.additional_directories) |entry| {
            if (entry.active and pathing.pathInside(entry.path, absolute_path)) return entry.path;
        }
        return null;
    }

    fn rootForPath(self: AccessScope, absolute_path: []const u8) ?[]const u8 {
        if (pathing.pathInside(self.primary_directory, absolute_path)) {
            return self.primary_directory;
        }
        return self.additionalRootForPath(absolute_path);
    }

    /// Returns a deep copy of `self`. `alloc` owns the returned slices.
    pub noinline fn clone(self: AccessScope, alloc: Allocator) Allocator.Error!AccessScope {
        const primary = try alloc.dupe(u8, self.primary_directory);
        errdefer alloc.free(primary);
        if (self.additional_directories.len == 0) return primaryOnly(primary);
        const entries = try alloc.alloc(Entry, self.additional_directories.len);
        errdefer alloc.free(entries);
        var copied: usize = 0;
        errdefer freeEntries(alloc, entries[0..copied]);
        for (self.additional_directories, 0..) |entry, i| {
            entries[i] = entry;
            entries[i].path = try alloc.dupe(u8, entry.path);
            copied = i + 1;
        }
        return .{ .primary_directory = primary, .additional_directories = entries };
    }
};

pub const WorkspaceAccess = struct {
    entries: []Entry = &.{},
    saved_sources: []SavedSource = &.{},
    saved_suppressed: bool = false,

    pub fn init(
        alloc: Allocator,
        primary_directory: []const u8,
        saved_directories: []const []const u8,
        command_line_directories: []const []const u8,
        saved_suppressed: bool,
    ) Error!WorkspaceAccess {
        var entries: collections.List(Entry) = .empty;
        errdefer entries.deinit(alloc);
        errdefer freeEntries(alloc, entries.items);
        var saved_sources: collections.List(SavedSource) = .empty;
        errdefer saved_sources.deinit(alloc);
        errdefer freeSavedSources(alloc, saved_sources.items);

        for (saved_directories) |path| {
            const resolved = try resolveSavedDirectory(alloc, primary_directory, path);
            const identity = alloc.dupe(u8, resolved.path) catch |err| {
                alloc.free(resolved.path);
                return err;
            };
            errdefer alloc.free(identity);
            try appendOrMerge(
                alloc,
                &entries,
                resolved.path,
                true,
                false,
                resolved.available,
            );
            const source = try alloc.dupe(u8, path);
            errdefer alloc.free(source);
            try saved_sources.append(alloc, .{
                .source = source,
                .identity = identity,
                .identity_canonical = resolved.available,
            });
        }
        for (command_line_directories) |path| {
            const resolved = try canonicalExistingDirectory(alloc, primary_directory, path);
            try appendOrMerge(alloc, &entries, resolved, false, true, true);
        }

        const owned_entries = try entries.toOwnedSlice(alloc);
        errdefer {
            freeEntries(alloc, owned_entries);
            if (owned_entries.len > 0) alloc.free(owned_entries);
        }
        const owned_sources = try saved_sources.toOwnedSlice(alloc);
        var result = WorkspaceAccess{
            .entries = owned_entries,
            .saved_sources = owned_sources,
            .saved_suppressed = saved_suppressed,
        };
        result.recomputeActive();
        return result;
    }

    /// Adds the directories a client asked for one session, after the ones
    /// held, as launch directories. A repeat and the primary directory add
    /// nothing. On error `self` may hold some of them, so the caller drops it.
    pub fn addRequested(
        self: *WorkspaceAccess,
        alloc: Allocator,
        primary_directory: []const u8,
        directories: []const []const u8,
    ) Error!void {
        defer self.recomputeActive();
        for (directories) |path| {
            try validateStoredPath(path);
            const canonical = canonicalExistingDirectory(alloc, primary_directory, path) catch |err| switch (err) {
                error.PrimaryDirectory => continue,
                else => return err,
            };
            try appendOwnedEntryOrMerge(alloc, self, canonical, false, true, true);
        }
    }

    pub fn deinit(self: *WorkspaceAccess, alloc: Allocator) void {
        freeEntries(alloc, self.entries);
        if (self.entries.len > 0) alloc.free(self.entries);
        freeSavedSources(alloc, self.saved_sources);
        if (self.saved_sources.len > 0) alloc.free(self.saved_sources);
        self.* = .{};
    }

    pub fn scope(self: *const WorkspaceAccess, primary_directory: []const u8) AccessScope {
        return .{
            .primary_directory = primary_directory,
            .additional_directories = self.entries,
        };
    }

    pub fn eql(self: *const WorkspaceAccess, other: *const WorkspaceAccess) bool {
        if (self.entries.len != other.entries.len) return false;
        for (self.entries, other.entries) |left, right| {
            if (!std.mem.eql(u8, left.path, right.path) or
                left.saved != right.saved or
                left.command_line != right.command_line or
                left.available != right.available or
                left.active != right.active)
            {
                return false;
            }
        }
        return true;
    }

    pub fn commandLineSourceRemoved(
        self: *const WorkspaceAccess,
        replacement: *const WorkspaceAccess,
    ) bool {
        for (self.entries) |entry| {
            if (!entry.command_line) continue;
            var retained = false;
            for (replacement.entries) |candidate| {
                if (candidate.command_line and std.mem.eql(u8, entry.path, candidate.path)) {
                    retained = true;
                    break;
                }
            }
            if (!retained) return true;
        }
        return false;
    }

    pub fn stageAvailabilityRefresh(
        self: *const WorkspaceAccess,
        alloc: Allocator,
        primary_directory: []const u8,
    ) Error!?WorkspaceAccess {
        const refreshed_sources = try alloc.alloc(RefreshedSavedSource, self.saved_sources.len);
        defer alloc.free(refreshed_sources);
        var initialized_sources: usize = 0;
        defer for (refreshed_sources[0..initialized_sources]) |source| alloc.free(source.identity);

        for (self.saved_sources, refreshed_sources) |source, *refreshed| {
            const resolved = if (source.identity_canonical)
                try resolveObservedDirectory(alloc, primary_directory, source.identity)
            else
                try resolveSavedDirectory(alloc, primary_directory, source.source);
            refreshed.* = .{
                .source = source,
                .identity = resolved.path,
                .identity_canonical = source.identity_canonical or resolved.available,
                .available = resolved.available,
            };
            initialized_sources += 1;
        }

        var replacement = WorkspaceAccess{
            .saved_suppressed = self.saved_suppressed,
        };
        errdefer replacement.deinit(alloc);
        for (refreshed_sources) |source| {
            try appendSavedSource(
                alloc,
                &replacement,
                source.source.source,
                source.identity,
                source.identity_canonical,
            );
        }

        const appended_sources = try alloc.alloc(bool, refreshed_sources.len);
        defer alloc.free(appended_sources);
        @memset(appended_sources, false);

        for (self.entries) |entry| {
            for (refreshed_sources, 0..) |source, source_index| {
                if (appended_sources[source_index] or
                    !std.mem.eql(u8, source.source.identity, entry.path))
                {
                    continue;
                }
                try appendOwnedEntryOrMerge(
                    alloc,
                    &replacement,
                    try alloc.dupe(u8, source.identity),
                    true,
                    false,
                    source.available,
                );
                appended_sources[source_index] = true;
            }
            if (!entry.command_line) continue;
            const resolved = try resolveObservedDirectory(alloc, primary_directory, entry.path);
            try appendOwnedEntryOrMerge(
                alloc,
                &replacement,
                resolved.path,
                false,
                true,
                resolved.available,
            );
        }
        for (refreshed_sources, 0..) |source, source_index| {
            if (appended_sources[source_index]) continue;
            try appendOwnedEntryOrMerge(
                alloc,
                &replacement,
                try alloc.dupe(u8, source.identity),
                true,
                false,
                source.available,
            );
        }

        replacement.recomputeActive();
        if (self.refreshStateEql(&replacement)) {
            replacement.deinit(alloc);
            return null;
        }
        return replacement;
    }

    /// Returns an owned slice and owned paths. The caller frees every path and
    /// then the slice with the allocator passed here.
    pub fn savedDirectoriesAlloc(self: *const WorkspaceAccess, alloc: Allocator) Allocator.Error![][]u8 {
        return self.directoriesAlloc(alloc, .saved);
    }

    fn directoriesAlloc(
        self: *const WorkspaceAccess,
        alloc: Allocator,
        comptime field: enum { saved, command_line },
    ) Allocator.Error![][]u8 {
        var paths: std.ArrayList([]u8) = .empty;
        errdefer {
            for (paths.items) |path| alloc.free(path);
            paths.deinit(alloc);
        }
        for (self.entries) |entry| {
            const include = switch (field) {
                .saved => entry.saved,
                .command_line => entry.command_line,
            };
            if (!include) continue;
            try paths.append(alloc, try alloc.dupe(u8, entry.path));
        }
        return paths.toOwnedSlice(alloc);
    }

    /// Returns owned source spellings in durable order. The caller frees every
    /// path and then the slice with the allocator passed here.
    pub fn savedSourcePathsAlloc(self: *const WorkspaceAccess, alloc: Allocator) Allocator.Error![][]u8 {
        var paths: std.ArrayList([]u8) = .empty;
        errdefer {
            for (paths.items) |path| alloc.free(path);
            paths.deinit(alloc);
        }
        for (self.saved_sources) |source| {
            try paths.append(alloc, try alloc.dupe(u8, source.source));
        }
        return paths.toOwnedSlice(alloc);
    }

    pub fn stageAddSaved(
        self: *const WorkspaceAccess,
        alloc: Allocator,
        primary_directory: []const u8,
        input_path: []const u8,
    ) Error!WorkspaceAccess {
        const canonical = try canonicalExistingDirectory(alloc, primary_directory, input_path);
        defer alloc.free(canonical);
        for (self.entries) |entry| {
            if (entry.saved and std.mem.eql(u8, entry.path, canonical)) {
                return self.clone(alloc);
            }
        }

        var replacement = try self.clone(alloc);
        errdefer replacement.deinit(alloc);
        try appendSavedSource(alloc, &replacement, canonical, canonical, true);

        for (replacement.entries) |*entry| {
            if (!std.mem.eql(u8, entry.path, canonical)) continue;
            entry.saved = true;
            replacement.recomputeActive();
            return replacement;
        }
        if (replacement.entries.len >= max_additional_directories) return error.TooManyDirectories;
        try appendEntry(alloc, &replacement, .{
            .path = try alloc.dupe(u8, canonical),
            .saved = true,
            .command_line = false,
            .available = true,
            .active = false,
        });
        replacement.recomputeActive();
        return replacement;
    }

    pub fn stageRemove(
        self: *const WorkspaceAccess,
        alloc: Allocator,
        primary_directory: []const u8,
        input_path: []const u8,
    ) Error!WorkspaceAccess {
        const identity = try self.removalIdentityAlloc(alloc, primary_directory, input_path);
        defer alloc.free(identity);

        var replacement = try self.clone(alloc);
        errdefer replacement.deinit(alloc);
        try removeIdentity(alloc, &replacement, identity);
        replacement.recomputeActive();
        return replacement;
    }

    pub fn stageClear(self: *const WorkspaceAccess) WorkspaceAccess {
        return .{
            .saved_suppressed = self.saved_suppressed,
        };
    }

    pub fn clone(self: *const WorkspaceAccess, alloc: Allocator) Allocator.Error!WorkspaceAccess {
        var replacement = WorkspaceAccess{
            .saved_suppressed = self.saved_suppressed,
        };
        errdefer replacement.deinit(alloc);
        for (self.entries) |entry| {
            try appendEntry(alloc, &replacement, .{
                .path = try alloc.dupe(u8, entry.path),
                .saved = entry.saved,
                .command_line = entry.command_line,
                .available = entry.available,
                .active = entry.active,
            });
        }
        for (self.saved_sources) |source| {
            try appendSavedSource(
                alloc,
                &replacement,
                source.source,
                source.identity,
                source.identity_canonical,
            );
        }
        return replacement;
    }

    fn stageLaunch(
        self: *const WorkspaceAccess,
        alloc: Allocator,
        primary_directory: []const u8,
        command_line_directories: []const []const u8,
        saved_suppressed: bool,
    ) Error!WorkspaceAccess {
        var replacement = WorkspaceAccess{
            .saved_suppressed = saved_suppressed,
        };
        errdefer replacement.deinit(alloc);
        for (self.entries) |entry| {
            if (!entry.saved) continue;
            try appendEntry(alloc, &replacement, .{
                .path = try alloc.dupe(u8, entry.path),
                .saved = true,
                .command_line = false,
                .available = entry.available,
                .active = false,
            });
        }
        for (self.saved_sources) |source| {
            try appendSavedSource(
                alloc,
                &replacement,
                source.source,
                source.identity,
                source.identity_canonical,
            );
        }
        for (command_line_directories) |path| {
            const canonical = try canonicalExistingDirectory(alloc, primary_directory, path);
            try appendOwnedEntryOrMerge(alloc, &replacement, canonical, false, true, true);
        }
        replacement.recomputeActive();
        return replacement;
    }

    pub fn applyLaunch(
        self: *WorkspaceAccess,
        alloc: Allocator,
        primary_directory: []const u8,
        command_line_directories: []const []const u8,
        saved_suppressed: bool,
    ) Error!void {
        const replacement = try self.stageLaunch(alloc, primary_directory, command_line_directories, saved_suppressed);
        self.deinit(alloc);
        self.* = replacement;
    }

    /// Applies launch `--add-dir` entries for an `--upgrade-relaunch` startup
    /// only when every installed command-line entry matches the exact canonical
    /// identity inherited on the command line. Compares the staged entries
    /// directly rather than performing a second pre-use realpath check.
    pub fn applyUpgradeLaunch(
        self: *WorkspaceAccess,
        alloc: Allocator,
        primary_directory: []const u8,
        command_line_directories: []const []const u8,
        saved_suppressed: bool,
    ) UpgradeLaunchError!void {
        var replacement = try self.stageLaunch(alloc, primary_directory, command_line_directories, saved_suppressed);
        errdefer replacement.deinit(alloc);
        try verifyInheritedCommandLineEntries(&replacement, command_line_directories);
        self.deinit(alloc);
        self.* = replacement;
    }

    fn verifyInheritedCommandLineEntries(
        access: *const WorkspaceAccess,
        command_line_directories: []const []const u8,
    ) UpgradeLaunchError!void {
        for (command_line_directories) |inherited| {
            var matched = false;
            for (access.entries) |entry| {
                if (entry.command_line and entry.available and std.mem.eql(u8, entry.path, inherited)) {
                    matched = true;
                    break;
                }
            }
            if (!matched) return error.RetargetedAdditionalDirectory;
        }
        for (access.entries) |entry| {
            if (!entry.command_line) continue;
            var matched = false;
            for (command_line_directories) |inherited| {
                if (std.mem.eql(u8, entry.path, inherited)) {
                    matched = true;
                    break;
                }
            }
            if (!matched) return error.RetargetedAdditionalDirectory;
        }
    }

    fn removalIdentityAlloc(
        self: *const WorkspaceAccess,
        alloc: Allocator,
        primary_directory: []const u8,
        input_path: []const u8,
    ) Error![]u8 {
        const normalized_input = try resolveAbsoluteInput(alloc, primary_directory, input_path);
        defer alloc.free(normalized_input);
        for (self.saved_sources) |source| {
            const normalized_source = try resolveAbsoluteInput(alloc, primary_directory, source.source);
            defer alloc.free(normalized_source);
            if (std.mem.eql(u8, normalized_source, normalized_input)) {
                return alloc.dupe(u8, source.identity);
            }
        }

        const resolved = try resolveSavedDirectory(alloc, primary_directory, input_path);
        for (self.entries) |entry| {
            if (std.mem.eql(u8, entry.path, resolved.path)) return resolved.path;
        }
        alloc.free(resolved.path);
        return error.UnknownAdditionalDirectory;
    }

    pub fn commandLineDirectoriesAlloc(
        self: *const WorkspaceAccess,
        alloc: Allocator,
    ) Allocator.Error![][]u8 {
        return self.directoriesAlloc(alloc, .command_line);
    }

    fn recomputeActive(self: *WorkspaceAccess) void {
        for (self.entries) |*entry| {
            const source_active = entry.command_line or (entry.saved and !self.saved_suppressed);
            entry.active = entry.available and source_active;
        }
    }

    fn refreshStateEql(self: *const WorkspaceAccess, other: *const WorkspaceAccess) bool {
        if (!self.eql(other) or self.saved_sources.len != other.saved_sources.len) return false;
        for (self.saved_sources, other.saved_sources) |left, right| {
            if (!std.mem.eql(u8, left.source, right.source) or
                !std.mem.eql(u8, left.identity, right.identity) or
                left.identity_canonical != right.identity_canonical)
            {
                return false;
            }
        }
        return true;
    }
};

fn resolveAbsoluteInput(alloc: Allocator, primary_directory: []const u8, input_path: []const u8) Error![]u8 {
    if (input_path.len == 0 or input_path.len > std.Io.Dir.max_path_bytes or
        !std.unicode.utf8ValidateSlice(input_path) or
        std.mem.findScalar(u8, input_path, 0) != null)
    {
        return error.InvalidPath;
    }
    return if (std.Io.Dir.path.isAbsolute(input_path))
        std.Io.Dir.path.resolveAlloc(alloc, &.{input_path})
    else
        std.Io.Dir.path.resolveAlloc(alloc, &.{ primary_directory, input_path });
}

const SavedResolution = struct {
    path: []u8,
    available: bool,
};

const RefreshedSavedSource = struct {
    source: SavedSource,
    identity: []u8,
    identity_canonical: bool,
    available: bool,
};

fn resolveSavedDirectory(
    alloc: Allocator,
    primary_directory: []const u8,
    input_path: []const u8,
) Error!SavedResolution {
    try validateStoredPath(input_path);
    const canonical = canonicalExistingDirectory(alloc, primary_directory, input_path) catch |err| switch (err) {
        error.PathNotFound, error.NotDirectory => {
            const normalized = try resolveAbsoluteInput(alloc, primary_directory, input_path);
            defer alloc.free(normalized);
            if (std.mem.eql(u8, normalized, primary_directory)) return error.PrimaryDirectory;
            var arena_state = std.heap.ArenaAllocator.init(alloc);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const identity = pathing.resolveCreateTargetFromNearestExisting(
                arena,
                "/",
                normalized,
            ) catch |resolve_err| switch (resolve_err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidPath,
            };
            return .{ .path = try alloc.dupe(u8, identity), .available = false };
        },
        else => return err,
    };
    return .{ .path = canonical, .available = true };
}

fn canonicalExistingDirectory(
    alloc: Allocator,
    primary_directory: []const u8,
    input_path: []const u8,
) Error![]u8 {
    if (input_path.len == 0 or input_path.len > std.Io.Dir.max_path_bytes or
        !std.unicode.utf8ValidateSlice(input_path) or
        std.mem.findScalar(u8, input_path, 0) != null)
    {
        return error.InvalidPath;
    }

    const absolute = if (std.Io.Dir.path.isAbsolute(input_path))
        try alloc.dupe(u8, input_path)
    else
        try std.Io.Dir.path.resolveAlloc(alloc, &.{ primary_directory, input_path });
    defer alloc.free(absolute);

    const canonical = io_mod.realpathAlloc(alloc, absolute) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound,
        error.AccessDenied,
        error.PermissionDenied,
        error.SymLinkLoop,
        error.NameTooLong,
        error.InputOutput,
        => return error.PathNotFound,
        error.NotDir => return error.NotDirectory,
        else => return error.InvalidPath,
    };
    errdefer alloc.free(canonical);

    try statCanonicalDirectory(canonical);
    if (std.mem.eql(u8, canonical, primary_directory)) return error.PrimaryDirectory;
    return canonical;
}

fn statCanonicalDirectory(canonical: []const u8) Error!void {
    const stat = io_mod.statFile(std.Io.Dir.cwd(), canonical, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return error.PathNotFound,
        error.NotDir => return error.NotDirectory,
        else => return error.InvalidPath,
    };
    if (stat.kind != .directory) return error.NotDirectory;
}

fn resolveObservedDirectory(
    alloc: Allocator,
    primary_directory: []const u8,
    identity: []const u8,
) Error!SavedResolution {
    const canonical = canonicalExistingDirectory(alloc, primary_directory, identity) catch |err| switch (err) {
        error.PathNotFound, error.NotDirectory => return .{
            .path = try alloc.dupe(u8, identity),
            .available = false,
        },
        else => return err,
    };
    if (std.mem.eql(u8, canonical, identity)) return .{ .path = canonical, .available = true };
    alloc.free(canonical);
    return .{
        .path = try alloc.dupe(u8, identity),
        .available = false,
    };
}

fn validateStoredPath(path: []const u8) Error!void {
    if (path.len == 0 or path.len > std.Io.Dir.max_path_bytes or
        !std.Io.Dir.path.isAbsolute(path) or
        !std.unicode.utf8ValidateSlice(path) or
        std.mem.findScalar(u8, path, 0) != null)
    {
        return error.InvalidPath;
    }
}

fn appendEntry(alloc: Allocator, access: *WorkspaceAccess, entry: Entry) Allocator.Error!void {
    errdefer alloc.free(entry.path);
    const expanded = try alloc.alloc(Entry, access.entries.len + 1);
    @memcpy(expanded[0..access.entries.len], access.entries);
    expanded[access.entries.len] = entry;
    if (access.entries.len > 0) alloc.free(access.entries);
    access.entries = expanded;
}

fn appendSavedSource(
    alloc: Allocator,
    access: *WorkspaceAccess,
    source: []const u8,
    identity: []const u8,
    identity_canonical: bool,
) Allocator.Error!void {
    const expanded = try alloc.alloc(SavedSource, access.saved_sources.len + 1);
    errdefer alloc.free(expanded);
    const owned_source = try alloc.dupe(u8, source);
    errdefer alloc.free(owned_source);
    const owned_identity = try alloc.dupe(u8, identity);
    errdefer alloc.free(owned_identity);
    @memcpy(expanded[0..access.saved_sources.len], access.saved_sources);
    expanded[access.saved_sources.len] = .{
        .source = owned_source,
        .identity = owned_identity,
        .identity_canonical = identity_canonical,
    };
    if (access.saved_sources.len > 0) alloc.free(access.saved_sources);
    access.saved_sources = expanded;
}

fn appendOwnedEntryOrMerge(
    alloc: Allocator,
    access: *WorkspaceAccess,
    owned_path: []u8,
    saved: bool,
    command_line: bool,
    available: bool,
) Error!void {
    for (access.entries) |*entry| {
        if (!std.mem.eql(u8, entry.path, owned_path)) continue;
        alloc.free(owned_path);
        entry.saved = entry.saved or saved;
        entry.command_line = entry.command_line or command_line;
        entry.available = entry.available or available;
        return;
    }
    if (access.entries.len >= max_additional_directories) {
        alloc.free(owned_path);
        return error.TooManyDirectories;
    }
    return appendEntry(alloc, access, .{
        .path = owned_path,
        .saved = saved,
        .command_line = command_line,
        .available = available,
        .active = false,
    });
}

fn removeIdentity(
    alloc: Allocator,
    access: *WorkspaceAccess,
    identity: []const u8,
) Allocator.Error!void {
    var entry_count: usize = 0;
    for (access.entries) |entry| {
        if (!std.mem.eql(u8, entry.path, identity)) entry_count += 1;
    }
    var source_count: usize = 0;
    for (access.saved_sources) |source| {
        if (!std.mem.eql(u8, source.identity, identity)) source_count += 1;
    }

    const entries: []Entry = if (entry_count == 0) &.{} else try alloc.alloc(Entry, entry_count);
    errdefer if (entries.len > 0) alloc.free(entries);
    const sources: []SavedSource = if (source_count == 0) &.{} else try alloc.alloc(SavedSource, source_count);
    errdefer if (sources.len > 0) alloc.free(sources);

    var entry_index: usize = 0;
    for (access.entries) |entry| {
        if (std.mem.eql(u8, entry.path, identity)) {
            alloc.free(entry.path);
        } else {
            entries[entry_index] = entry;
            entry_index += 1;
        }
    }
    var source_index: usize = 0;
    for (access.saved_sources) |source| {
        if (std.mem.eql(u8, source.identity, identity)) {
            alloc.free(source.source);
            alloc.free(source.identity);
        } else {
            sources[source_index] = source;
            source_index += 1;
        }
    }
    if (access.entries.len > 0) alloc.free(access.entries);
    if (access.saved_sources.len > 0) alloc.free(access.saved_sources);
    access.entries = entries;
    access.saved_sources = sources;
}

fn appendOrMerge(
    alloc: Allocator,
    entries: *collections.List(Entry),
    owned_path: []u8,
    saved: bool,
    command_line: bool,
    available: bool,
) Error!void {
    errdefer alloc.free(owned_path);
    for (entries.items) |*entry| {
        if (!std.mem.eql(u8, entry.path, owned_path)) continue;
        alloc.free(owned_path);
        entry.saved = entry.saved or saved;
        entry.command_line = entry.command_line or command_line;
        entry.available = entry.available or available;
        return;
    }
    if (entries.items.len >= max_additional_directories) {
        return error.TooManyDirectories;
    }
    try entries.append(alloc, .{
        .path = owned_path,
        .saved = saved,
        .command_line = command_line,
        .available = available,
        .active = false,
    });
}

fn freeEntries(alloc: Allocator, entries: []Entry) void {
    for (entries) |entry| alloc.free(entry.path);
}

fn freeSavedSources(alloc: Allocator, sources: []const SavedSource) void {
    for (sources) |source| {
        alloc.free(source.source);
        alloc.free(source.identity);
    }
}

test "workspace access merges source state without moving roots" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "primary", .default_dir);
    try tmp.dir.createDir(std.testing.io, "shared", .default_dir);
    try tmp.dir.createDir(std.testing.io, "docs", .default_dir);

    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const shared = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "shared");
    defer alloc.free(shared);
    const docs = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "docs");
    defer alloc.free(docs);

    var access = try WorkspaceAccess.init(
        alloc,
        primary,
        &.{ shared, docs },
        &.{shared},
        false,
    );
    defer access.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), access.entries.len);
    try std.testing.expectEqualStrings(shared, access.entries[0].path);
    try std.testing.expect(access.entries[0].saved);
    try std.testing.expect(access.entries[0].command_line);
    try std.testing.expect(access.entries[0].active);
    try std.testing.expectEqualStrings(docs, access.entries[1].path);
}

test "workspace access retains missing saved directories as inactive" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "primary", .default_dir);

    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const missing = try std.Io.Dir.path.resolveAlloc(alloc, &.{ primary, "../missing" });
    defer alloc.free(missing);

    var access = try WorkspaceAccess.init(alloc, primary, &.{missing}, &.{}, false);
    defer access.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), access.entries.len);
    try std.testing.expect(!access.entries[0].available);
    try std.testing.expect(!access.entries[0].active);
}

test "workspace access refreshes availability after a saved directory disappears and returns" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "primary", .default_dir);
    try tmp.dir.createDir(std.testing.io, "saved", .default_dir);

    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const saved = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "saved");
    defer alloc.free(saved);

    var access = try WorkspaceAccess.init(alloc, primary, &.{saved}, &.{}, false);
    defer access.deinit(alloc);
    try std.testing.expect(access.entries[0].available);
    try std.testing.expect(access.entries[0].active);

    try tmp.dir.deleteTree(std.testing.io, "saved");
    var unavailable = (try access.stageAvailabilityRefresh(alloc, primary)).?;
    access.deinit(alloc);
    access = unavailable;
    unavailable = .{};
    try std.testing.expect(!access.entries[0].available);
    try std.testing.expect(!access.entries[0].active);

    try tmp.dir.createDir(std.testing.io, "saved", .default_dir);
    var available = (try access.stageAvailabilityRefresh(alloc, primary)).?;
    access.deinit(alloc);
    access = available;
    available = .{};
    try std.testing.expect(access.entries[0].available);
    try std.testing.expect(access.entries[0].active);
    try std.testing.expect((try access.stageAvailabilityRefresh(alloc, primary)) == null);
}

test "workspace access deactivates an observed root when its ancestor becomes unusable" {
    for ([_]bool{ false, true }) |loop| {
        const alloc = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(std.testing.io, "primary");
        try tmp.dir.createDirPath(std.testing.io, "parent/shared");
        const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
        defer alloc.free(primary);
        const shared = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "parent/shared");
        defer alloc.free(shared);
        var access = try WorkspaceAccess.init(alloc, primary, &.{shared}, &.{}, false);
        defer access.deinit(alloc);
        try tmp.dir.rename("parent", tmp.dir, "held", std.testing.io);
        if (loop) {
            try tmp.dir.symLink(std.testing.io, "parent", "parent", .{ .is_directory = true });
        } else {
            try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "parent", .data = "not a directory" });
        }
        var unavailable = (try access.stageAvailabilityRefresh(alloc, primary)) orelse return error.TestExpectedRefresh;
        access.deinit(alloc);
        access = unavailable;
        unavailable = .{};
        try std.testing.expect(!access.entries[0].available);
        try std.testing.expect(!access.scope(primary).contains(shared));
        try tmp.dir.deleteFile(std.testing.io, "parent");
        try tmp.dir.rename("held", tmp.dir, "parent", std.testing.io);
        var restored = (try access.stageAvailabilityRefresh(alloc, primary)) orelse return error.TestExpectedRefresh;
        defer restored.deinit(alloc);
        try std.testing.expect(restored.entries[0].available);
        try std.testing.expect(restored.scope(primary).contains(shared));
    }
}

test "workspace access canonicalizes a saved directory restored through a symlinked ancestor" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "primary", .default_dir);
    try tmp.dir.createDir(std.testing.io, "real-parent", .default_dir);
    try tmp.dir.createDir(std.testing.io, "real-parent/shared", .default_dir);

    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const shared = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "real-parent/shared");
    defer alloc.free(shared);
    const source = try std.Io.Dir.path.resolveAlloc(alloc, &.{ primary, "../parent-link/shared" });
    defer alloc.free(source);

    var access = try WorkspaceAccess.init(alloc, primary, &.{source}, &.{}, false);
    defer access.deinit(alloc);
    try std.testing.expect(!access.entries[0].available);

    tmp.dir.symLink(std.testing.io, "real-parent", "parent-link", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };

    var replacement = (try access.stageAvailabilityRefresh(alloc, primary)).?;
    defer replacement.deinit(alloc);
    try std.testing.expect(!access.entries[0].available);
    try std.testing.expectEqualStrings(source, access.entries[0].path);
    try std.testing.expectEqualStrings(shared, replacement.entries[0].path);
    try std.testing.expectEqualStrings(shared, replacement.saved_sources[0].identity);
    try std.testing.expect(replacement.saved_sources[0].identity_canonical);
    try std.testing.expect(replacement.scope(primary).contains(shared));
}

test "workspace access rejects an availability refresh that splits past capacity" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "primary", .default_dir);
    try tmp.dir.createDir(std.testing.io, "real-a", .default_dir);
    try tmp.dir.createDir(std.testing.io, "real-b", .default_dir);
    tmp.dir.symLink(std.testing.io, "real-a", "link-a", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };
    try tmp.dir.symLink(std.testing.io, "real-a", "link-b", .{ .is_directory = true });

    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const source_a = try std.Io.Dir.path.resolveAlloc(alloc, &.{ primary, "../link-a/shared" });
    defer alloc.free(source_a);
    const source_b = try std.Io.Dir.path.resolveAlloc(alloc, &.{ primary, "../link-b/shared" });
    defer alloc.free(source_b);

    var existing: [max_additional_directories - 1][]u8 = undefined;
    var initialized: usize = 0;
    defer for (existing[0..initialized]) |path| alloc.free(path);
    var saved: [max_additional_directories + 1][]const u8 = undefined;
    saved[0] = source_a;
    saved[1] = source_b;
    for (&existing, 0..) |*path, index| {
        const name = try alloc.print("existing-{d}", .{index});
        defer alloc.free(name);
        try tmp.dir.createDir(std.testing.io, name, .default_dir);
        path.* = try io_mod.dirRealpathAlloc(alloc, tmp.dir, name);
        initialized += 1;
        saved[index + 2] = path.*;
    }

    var access = try WorkspaceAccess.init(alloc, primary, &saved, &.{}, false);
    defer access.deinit(alloc);
    try std.testing.expectEqual(max_additional_directories, access.entries.len);
    try std.testing.expect(!access.entries[0].available);

    try tmp.dir.createDir(std.testing.io, "real-a/shared", .default_dir);
    try tmp.dir.createDir(std.testing.io, "real-b/shared", .default_dir);
    try tmp.dir.deleteFile(std.testing.io, "link-b");
    try tmp.dir.symLink(std.testing.io, "real-b", "link-b", .{ .is_directory = true });

    try std.testing.expectError(
        error.TooManyDirectories,
        access.stageAvailabilityRefresh(alloc, primary),
    );
    try std.testing.expectEqual(max_additional_directories, access.entries.len);
    try std.testing.expect(!access.entries[0].available);
    try std.testing.expect(!access.entries[0].active);
}

test "workspace access normalizes equivalent missing saved directory identities" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "primary", .default_dir);

    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const missing = try std.Io.Dir.path.resolveAlloc(alloc, &.{ primary, "../missing" });
    defer alloc.free(missing);
    const dot_alias = try alloc.print("{s}{c}.", .{ missing, std.Io.Dir.path.sep });
    defer alloc.free(dot_alias);
    const parent_alias = try alloc.print(
        "{s}{c}child{c}..",
        .{ missing, std.Io.Dir.path.sep, std.Io.Dir.path.sep },
    );
    defer alloc.free(parent_alias);

    var access = try WorkspaceAccess.init(
        alloc,
        primary,
        &.{ dot_alias, parent_alias },
        &.{},
        false,
    );
    defer access.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), access.entries.len);
    try std.testing.expectEqualStrings(missing, access.entries[0].path);
    var removed = try access.stageRemove(alloc, primary, missing);
    defer removed.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), removed.entries.len);
}

test "workspace access preserves observed source identity across retarget and launch" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "primary", .default_dir);
    try tmp.dir.createDir(std.testing.io, "first", .default_dir);
    try tmp.dir.createDir(std.testing.io, "second", .default_dir);
    tmp.dir.symLink(std.testing.io, "first", "saved-link", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };

    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const first = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "first");
    defer alloc.free(first);
    const source = try std.Io.Dir.path.resolveAlloc(alloc, &.{ primary, "../saved-link" });
    defer alloc.free(source);

    var access = try WorkspaceAccess.init(alloc, primary, &.{source}, &.{}, false);
    defer access.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), access.saved_sources.len);
    try std.testing.expectEqualStrings(source, access.saved_sources[0].source);
    try std.testing.expectEqualStrings(first, access.saved_sources[0].identity);

    try tmp.dir.deleteFile(std.testing.io, "saved-link");
    try tmp.dir.symLink(std.testing.io, "second", "saved-link", .{ .is_directory = true });

    var cloned = try access.clone(alloc);
    defer cloned.deinit(alloc);
    try cloned.applyLaunch(alloc, primary, &.{}, false);
    try std.testing.expectEqualStrings(first, cloned.entries[0].path);
    try std.testing.expectEqualStrings(first, cloned.saved_sources[0].identity);

    var removed = try cloned.stageRemove(alloc, primary, source);
    defer removed.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), removed.entries.len);
    try std.testing.expectEqual(@as(usize, 0), removed.saved_sources.len);
}

test "workspace access removes a disappeared saved source by its spelling" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "primary", .default_dir);
    try tmp.dir.createDir(std.testing.io, "shared", .default_dir);
    tmp.dir.symLink(std.testing.io, "shared", "saved-link", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };

    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const source = try std.Io.Dir.path.resolveAlloc(alloc, &.{ primary, "../saved-link" });
    defer alloc.free(source);

    var access = try WorkspaceAccess.init(alloc, primary, &.{source}, &.{}, false);
    defer access.deinit(alloc);
    try tmp.dir.deleteFile(std.testing.io, "saved-link");

    var removed = try access.stageRemove(alloc, primary, source);
    defer removed.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), removed.entries.len);
}

test "workspace access resolves unavailable identities through existing ancestor links" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "primary", .default_dir);
    try tmp.dir.createDir(std.testing.io, "real-parent", .default_dir);
    tmp.dir.symLink(std.testing.io, "real-parent", "parent-link", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };

    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const real_parent = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "real-parent");
    defer alloc.free(real_parent);
    const real_missing = try std.Io.Dir.path.join(alloc, &.{ real_parent, "missing" });
    defer alloc.free(real_missing);
    const linked_missing = try std.Io.Dir.path.resolveAlloc(alloc, &.{ primary, "../parent-link/missing" });
    defer alloc.free(linked_missing);

    var access = try WorkspaceAccess.init(
        alloc,
        primary,
        &.{ real_missing, linked_missing },
        &.{},
        false,
    );
    defer access.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), access.entries.len);
    try std.testing.expectEqualStrings(real_missing, access.entries[0].path);
    try std.testing.expectEqual(@as(usize, 2), access.saved_sources.len);
    var removed = try access.stageRemove(alloc, primary, linked_missing);
    defer removed.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), removed.entries.len);
}

test "workspace access suppresses saved roots but keeps command line roots" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "primary", .default_dir);
    try tmp.dir.createDir(std.testing.io, "saved", .default_dir);
    try tmp.dir.createDir(std.testing.io, "launch", .default_dir);

    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const saved = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "saved");
    defer alloc.free(saved);
    const launch = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "launch");
    defer alloc.free(launch);

    var access = try WorkspaceAccess.init(alloc, primary, &.{saved}, &.{launch}, true);
    defer access.deinit(alloc);

    try std.testing.expect(!access.entries[0].active);
    try std.testing.expect(access.entries[1].active);
}

test "workspace access rejects the primary root and capacity overflow" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "primary", .default_dir);
    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);

    try std.testing.expectError(
        error.PrimaryDirectory,
        WorkspaceAccess.init(alloc, primary, &.{primary}, &.{}, false),
    );

    var paths: [max_additional_directories + 1][]u8 = undefined;
    var initialized: usize = 0;
    defer for (paths[0..initialized]) |path| alloc.free(path);
    for (&paths, 0..) |*path, index| {
        const name = try alloc.print("root-{d}", .{index});
        defer alloc.free(name);
        try tmp.dir.createDir(std.testing.io, name, .default_dir);
        path.* = try io_mod.dirRealpathAlloc(alloc, tmp.dir, name);
        initialized += 1;
    }

    try std.testing.expectError(
        error.TooManyDirectories,
        WorkspaceAccess.init(alloc, primary, &paths, &.{}, false),
    );
}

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

test "workspace access stages add remove clear without mutating the source" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "primary", .default_dir);
    try tmp.dir.createDir(std.testing.io, "saved", .default_dir);
    try tmp.dir.createDir(std.testing.io, "launch", .default_dir);

    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const saved = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "saved");
    defer alloc.free(saved);
    const launch = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "launch");
    defer alloc.free(launch);

    var original = try WorkspaceAccess.init(alloc, primary, &.{saved}, &.{launch}, false);
    defer original.deinit(alloc);

    var added = try original.stageAddSaved(alloc, primary, launch);
    defer added.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), original.entries.len);
    try std.testing.expect(!original.entries[1].saved);
    try std.testing.expect(added.entries[1].saved);
    try std.testing.expect(added.entries[1].command_line);
    try std.testing.expectEqual(@as(usize, 2), added.saved_sources.len);

    var removed = try added.stageRemove(alloc, primary, launch);
    defer removed.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), removed.entries.len);
    try std.testing.expectEqualStrings(saved, removed.entries[0].path);
    try std.testing.expectEqual(@as(usize, 1), removed.saved_sources.len);

    var cleared = removed.stageClear();
    defer cleared.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), cleared.entries.len);
    try std.testing.expectEqual(@as(usize, 0), cleared.saved_sources.len);
}

test "workspace access rejects removal of an unknown existing directory" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "primary", .default_dir);
    try tmp.dir.createDir(std.testing.io, "saved", .default_dir);
    try tmp.dir.createDir(std.testing.io, "unknown", .default_dir);

    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const saved = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "saved");
    defer alloc.free(saved);
    const unknown = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "unknown");
    defer alloc.free(unknown);

    var access = try WorkspaceAccess.init(alloc, primary, &.{saved}, &.{}, false);
    defer access.deinit(alloc);

    try std.testing.expectError(
        error.UnknownAdditionalDirectory,
        access.stageRemove(alloc, primary, unknown),
    );
}

test "workspace access rejects removal of an unknown missing directory" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "primary", .default_dir);
    try tmp.dir.createDir(std.testing.io, "saved", .default_dir);

    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const saved = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "saved");
    defer alloc.free(saved);
    const unknown = try std.Io.Dir.path.resolveAlloc(alloc, &.{ primary, "../unknown" });
    defer alloc.free(unknown);

    var access = try WorkspaceAccess.init(alloc, primary, &.{saved}, &.{}, false);
    defer access.deinit(alloc);

    try std.testing.expectError(
        error.UnknownAdditionalDirectory,
        access.stageRemove(alloc, primary, unknown),
    );
}

test "workspace access removes a known saved directory after it disappears" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "primary", .default_dir);
    try tmp.dir.createDir(std.testing.io, "saved", .default_dir);

    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const saved = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "saved");
    defer alloc.free(saved);

    var access = try WorkspaceAccess.init(alloc, primary, &.{saved}, &.{}, false);
    defer access.deinit(alloc);
    try tmp.dir.deleteTree(std.testing.io, "saved");

    var removed = try access.stageRemove(alloc, primary, saved);
    defer removed.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), removed.entries.len);
}

test "workspace access removes an unavailable saved directory with a trailing separator" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "primary", .default_dir);
    try tmp.dir.createDir(std.testing.io, "saved", .default_dir);

    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const saved = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "saved");
    defer alloc.free(saved);
    const input_path = try alloc.print("{s}{c}", .{ saved, std.Io.Dir.path.sep });
    defer alloc.free(input_path);

    var access = try WorkspaceAccess.init(alloc, primary, &.{saved}, &.{}, false);
    defer access.deinit(alloc);
    try tmp.dir.deleteTree(std.testing.io, "saved");

    var removed = try access.stageRemove(alloc, primary, input_path);
    defer removed.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), removed.entries.len);
}

test "workspace access removes an unavailable saved directory with a dot segment" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "primary", .default_dir);
    try tmp.dir.createDir(std.testing.io, "saved", .default_dir);

    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const saved = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "saved");
    defer alloc.free(saved);
    const input_path = try alloc.print("{s}{c}.", .{ saved, std.Io.Dir.path.sep });
    defer alloc.free(input_path);

    var access = try WorkspaceAccess.init(alloc, primary, &.{saved}, &.{}, false);
    defer access.deinit(alloc);
    try tmp.dir.deleteTree(std.testing.io, "saved");

    var removed = try access.stageRemove(alloc, primary, input_path);
    defer removed.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), removed.entries.len);
}

test "workspace access removes an unavailable saved directory with a parent segment" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "primary", .default_dir);
    try tmp.dir.createDir(std.testing.io, "saved", .default_dir);

    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const saved = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "saved");
    defer alloc.free(saved);
    const input_path = try alloc.print(
        "{s}{c}missing{c}..",
        .{ saved, std.Io.Dir.path.sep, std.Io.Dir.path.sep },
    );
    defer alloc.free(input_path);

    var access = try WorkspaceAccess.init(alloc, primary, &.{saved}, &.{}, false);
    defer access.deinit(alloc);
    try tmp.dir.deleteTree(std.testing.io, "saved");

    var removed = try access.stageRemove(alloc, primary, input_path);
    defer removed.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), removed.entries.len);
}

test "workspace access removes a known saved directory replaced by a file" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "primary", .default_dir);
    try tmp.dir.createDir(std.testing.io, "saved", .default_dir);

    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const saved = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "saved");
    defer alloc.free(saved);

    var access = try WorkspaceAccess.init(alloc, primary, &.{saved}, &.{}, false);
    defer access.deinit(alloc);
    try tmp.dir.deleteTree(std.testing.io, "saved");
    var replacement = try tmp.dir.createFile(std.testing.io, "saved", .{});
    replacement.close(std.testing.io);

    var removed = try access.stageRemove(alloc, primary, saved);
    defer removed.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), removed.entries.len);
}

test "workspace access reports when a staged replacement removes command line authority" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "primary", .default_dir);
    try tmp.dir.createDir(std.testing.io, "saved", .default_dir);
    try tmp.dir.createDir(std.testing.io, "launch", .default_dir);

    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const saved = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "saved");
    defer alloc.free(saved);
    const launch = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "launch");
    defer alloc.free(launch);

    var saved_only = try WorkspaceAccess.init(alloc, primary, &.{saved}, &.{}, false);
    defer saved_only.deinit(alloc);
    var saved_removed = try saved_only.stageRemove(alloc, primary, saved);
    defer saved_removed.deinit(alloc);
    try std.testing.expect(!saved_only.commandLineSourceRemoved(&saved_removed));

    var flag_only = try WorkspaceAccess.init(alloc, primary, &.{}, &.{launch}, false);
    defer flag_only.deinit(alloc);
    var flag_removed = try flag_only.stageRemove(alloc, primary, launch);
    defer flag_removed.deinit(alloc);
    try std.testing.expect(flag_only.commandLineSourceRemoved(&flag_removed));

    var both_sources = try WorkspaceAccess.init(alloc, primary, &.{launch}, &.{launch}, false);
    defer both_sources.deinit(alloc);
    var both_removed = try both_sources.stageRemove(alloc, primary, launch);
    defer both_removed.deinit(alloc);
    try std.testing.expect(both_sources.commandLineSourceRemoved(&both_removed));

    var added = try flag_only.stageAddSaved(alloc, primary, saved);
    defer added.deinit(alloc);
    try std.testing.expect(!flag_only.commandLineSourceRemoved(&added));

    var cleared = flag_only.stageClear();
    defer cleared.deinit(alloc);
    try std.testing.expect(flag_only.commandLineSourceRemoved(&cleared));
}

test "workspace access releases partial state across allocation failures" {
    const backing = testing_allocator.no_resize;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "primary", .default_dir);
    try tmp.dir.createDir(std.testing.io, "saved", .default_dir);
    try tmp.dir.createDir(std.testing.io, "launch", .default_dir);

    const primary = try io_mod.dirRealpathAlloc(backing, tmp.dir, "primary");
    defer backing.free(primary);
    const saved = try io_mod.dirRealpathAlloc(backing, tmp.dir, "saved");
    defer backing.free(saved);
    const launch = try io_mod.dirRealpathAlloc(backing, tmp.dir, "launch");
    defer backing.free(launch);

    var probe = std.testing.FailingAllocator.init(backing, .{});
    var counted = try WorkspaceAccess.init(
        probe.allocator(),
        primary,
        &.{saved},
        &.{launch},
        false,
    );
    counted.deinit(probe.allocator());
    try std.testing.expectEqual(probe.allocated_bytes, probe.freed_bytes);

    for (0..probe.alloc_index) |fail_index| {
        var failing = std.testing.FailingAllocator.init(backing, .{ .fail_index = fail_index });
        if (WorkspaceAccess.init(
            failing.allocator(),
            primary,
            &.{saved},
            &.{launch},
            false,
        )) |access| {
            var owned = access;
            owned.deinit(failing.allocator());
        } else |err| switch (err) {
            error.OutOfMemory => {},
            else => return err,
        }
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "canonicalExistingDirectory and statCanonicalDirectory return NotDirectory when parent or ancestor is a regular file" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "primary");
    try tmp.dir.createDirPath(io, "other");
    try tmp.dir.writeFile(io, .{ .sub_path = "blocker", .data = "x" });

    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const other = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "other");
    defer alloc.free(other);

    const missing = try std.Io.Dir.path.join(alloc, &.{ root, "missing", "child" });
    defer alloc.free(missing);
    try std.testing.expectError(error.PathNotFound, statCanonicalDirectory(missing));
    try std.testing.expectError(error.PathNotFound, canonicalExistingDirectory(alloc, primary, missing));

    try statCanonicalDirectory(other);
    const resolved = try canonicalExistingDirectory(alloc, primary, other);
    defer alloc.free(resolved);
    try std.testing.expectEqualStrings(other, resolved);

    const parent_blocked = try std.Io.Dir.path.join(alloc, &.{ root, "blocker", "child" });
    defer alloc.free(parent_blocked);
    try std.testing.expectError(error.NotDirectory, statCanonicalDirectory(parent_blocked));
    try std.testing.expectError(error.NotDirectory, canonicalExistingDirectory(alloc, primary, parent_blocked));

    const ancestor_blocked = try std.Io.Dir.path.join(alloc, &.{ root, "blocker", "sub", "child" });
    defer alloc.free(ancestor_blocked);
    try std.testing.expectError(error.NotDirectory, statCanonicalDirectory(ancestor_blocked));
    try std.testing.expectError(error.NotDirectory, canonicalExistingDirectory(alloc, primary, ancestor_blocked));
}

test "applyUpgradeLaunch rejects retargeted or non-canonical inherited command-line directories without mutating access" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "primary", .default_dir);
    try tmp.dir.createDir(io, "approved", .default_dir);
    try tmp.dir.createDir(io, "other", .default_dir);
    try tmp.dir.createDir(io, "victim", .default_dir);

    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const approved = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "approved");
    defer alloc.free(approved);
    const other = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "other");
    defer alloc.free(other);

    // Unmodified canonical inherited directories (including duplicate) succeed.
    {
        var access = try WorkspaceAccess.init(alloc, primary, &.{approved}, &.{}, false);
        defer access.deinit(alloc);
        try access.applyUpgradeLaunch(alloc, primary, &.{ approved, approved, other }, false);
        try std.testing.expectEqual(@as(usize, 2), access.entries.len);
        try std.testing.expect(access.entries[0].saved and access.entries[0].command_line);
        try std.testing.expectEqualStrings(approved, access.entries[0].path);
        try std.testing.expect(!access.entries[1].saved and access.entries[1].command_line);
        try std.testing.expectEqualStrings(other, access.entries[1].path);
    }

    // Non-canonical spelling (relative path) is rejected without mutating access.
    {
        var access: WorkspaceAccess = .{};
        defer access.deinit(alloc);
        try std.testing.expectError(
            error.RetargetedAdditionalDirectory,
            access.applyUpgradeLaunch(alloc, primary, &.{"../approved"}, false),
        );
        try std.testing.expectEqual(@as(usize, 0), access.entries.len);
    }

    // Retargeting an inherited directory to a symlink pointing at an unapproved
    // directory is rejected without installing the victim root.
    try tmp.dir.deleteDir(io, "approved");
    tmp.dir.symLink(io, "victim", "approved", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };
    {
        var access: WorkspaceAccess = .{};
        defer access.deinit(alloc);
        try std.testing.expectError(
            error.RetargetedAdditionalDirectory,
            access.applyUpgradeLaunch(alloc, primary, &.{approved}, false),
        );
        try std.testing.expectEqual(@as(usize, 0), access.entries.len);
    }

    // Even when the path was also a saved directory, a retargeted --add-dir is rejected.
    {
        var access = try WorkspaceAccess.init(alloc, primary, &.{}, &.{}, false);
        defer access.deinit(alloc);
        try appendEntry(alloc, &access, .{
            .path = try alloc.dupe(u8, approved),
            .saved = true,
            .command_line = false,
            .available = true,
            .active = true,
        });
        try std.testing.expectError(
            error.RetargetedAdditionalDirectory,
            access.applyUpgradeLaunch(alloc, primary, &.{approved}, false),
        );
        try std.testing.expectEqual(@as(usize, 1), access.entries.len);
        try std.testing.expect(!access.entries[0].command_line);
        try std.testing.expectEqualStrings(approved, access.entries[0].path);
    }

    // Retargeting one inherited directory onto another inherited directory is also rejected.
    try tmp.dir.deleteFile(io, "approved");
    try tmp.dir.symLink(io, "other", "approved", .{ .is_directory = true });
    {
        var access: WorkspaceAccess = .{};
        defer access.deinit(alloc);
        try std.testing.expectError(
            error.RetargetedAdditionalDirectory,
            access.applyUpgradeLaunch(alloc, primary, &.{ approved, other }, false),
        );
        try std.testing.expectEqual(@as(usize, 0), access.entries.len);
    }
}

test "requested additional directories join once, in order, after the held ones" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var paths: [3][]u8 = undefined;
    for (&paths, [_][]const u8{ "primary", "held", "asked" }) |*path, name| {
        try tmp.dir.createDir(std.testing.io, name, .default_dir);
        path.* = try io_mod.dirRealpathAlloc(arena, tmp.dir, name);
    }
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "file", .data = "x" });
    const file = try io_mod.dirRealpathAlloc(arena, tmp.dir, "file");

    var access = try WorkspaceAccess.init(alloc, paths[0], &.{paths[1]}, &.{}, true);
    defer access.deinit(alloc);
    try access.addRequested(alloc, paths[0], &.{ paths[2], paths[0], paths[2], paths[1] });
    try std.testing.expectEqual(@as(usize, 2), access.entries.len);
    try std.testing.expectEqualStrings(paths[1], access.entries[0].path);
    try std.testing.expectEqualStrings(paths[2], access.entries[1].path);
    // A suppressed saved directory that the client asks for is active.
    try std.testing.expect(access.entries[0].active and access.entries[1].active);

    try std.testing.expectError(error.InvalidPath, access.addRequested(alloc, paths[0], &.{"asked"}));
    try std.testing.expectError(error.NotDirectory, access.addRequested(alloc, paths[0], &.{file}));
    try std.testing.expectError(error.PathNotFound, access.addRequested(alloc, paths[0], &.{try std.Io.Dir.path.join(arena, &.{ paths[0], "missing" })}));
}
