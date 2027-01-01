const std = @import("std");
const testing_allocator = @import("../core/shared/testing_allocator.zig");

const debug_trace = @import("../core/shared/debug_trace.zig");
const io_mod = @import("../core/shared/io.zig");
const process_group = @import("../core/shared/process_group.zig");
const close_latch = @import("../core/shared/close_latch.zig");
const testing_fifo = @import("../core/shared/testing_fifo.zig");
const skill_commands = @import("../core/skills/skill_commands.zig");
const skill_contract = @import("../core/skills/skill_contract.zig");
const skill_runtime = @import("../core/skills/skill_runtime.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const workspace_access = @import("../core/workspace/workspace_access.zig");

const Allocator = std.mem.Allocator;

const RootSpec = skill_contract.RootSpec;

/// Roots scanned at the workspace root and each ancestor directory below
/// home, in precedence order: fx's own folder, then the `.agents` folder of
/// the Agent Skills standard. fx reads no other tool's folder.
const workspace_roots = [_]RootSpec{
    .{ .source = .workspace_fx, .path = ".fx/skills" },
    .{ .source = .workspace_agents, .path = ".agents/skills" },
};

/// Home-relative roots scanned after the managed install root.
const global_roots = [_]RootSpec{
    .{ .source = .global_agents, .path = ".agents/skills" },
};

pub const root_policy: skill_contract.RootPolicy = .{
    .workspace_roots = &workspace_roots,
    .managed_root_source = .global_fx,
    .global_roots = &global_roots,
};

pub fn loadVisibleSkillsForTool(
    alloc: Allocator,
    workspace_root: []const u8,
    skills_dir: []const u8,
    access_scope: ?workspace_access.AccessScope,
) !skill_runtime.SkillDiscovery {
    const home = io_mod.homeDir() orelse skill_runtime.homeFromSkillsDir(skills_dir);
    var additional: skill_runtime.AdditionalDirectories = .{};
    return skill_runtime.loadVisibleSkills(
        alloc,
        workspace_root,
        home,
        skills_dir,
        additional.policy(root_policy, if (access_scope) |scope| scope.additional_directories else &.{}),
    );
}

const InstallResult = skill_commands.InstallResult;

const InstallSourceKind = enum { local, remote };

const InstallRequest = struct {
    kind: InstallSourceKind,
    source: []u8,
    filter: ?[]u8,

    pub fn deinit(self: *InstallRequest, alloc: Allocator) void {
        alloc.free(self.source);
        if (self.filter) |value| alloc.free(value);
        self.* = undefined;
    }
};

const ParsedSource = struct {
    kind: InstallSourceKind = .remote,
    source: []const u8,
    filter: ?[]const u8 = null,
};

const CommandRequest = skill_commands.CommandRequest;
const InstallCommand = skill_commands.InstallCommand;
const Command = skill_commands.Command;
const CommandResult = skill_commands.CommandResult;
const InstallStop = skill_commands.InstallStop;

pub const command_provider = skill_commands.Provider{
    .parse_command_fn = parseCommand,
    .execute_command_fn = executeCommand,
    .install_fn = installCommandResult,
};

/// How often a clone that can be stopped looks at its cancel and deadline.
const clone_stop_poll_ms: i64 = 100;

fn parseCommand(rest: []const u8) Command {
    const trimmed = std.mem.trim(u8, rest, " \t");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "list")) return .list;
    if (std.mem.startsWith(u8, trimmed, "show ")) return .{ .show = std.mem.trim(u8, trimmed[5..], " \t") };
    if (std.mem.startsWith(u8, trimmed, "add ") or std.mem.startsWith(u8, trimmed, "install ")) {
        return .{ .install = parseInstallCommand(trimmed) };
    }
    if (std.mem.startsWith(u8, trimmed, "create ")) return .{ .create = std.mem.trim(u8, trimmed[7..], " \t") };
    if (std.mem.startsWith(u8, trimmed, "remove ")) return .{ .remove = std.mem.trim(u8, trimmed[7..], " \t") };
    if (std.mem.eql(u8, trimmed, "path")) return .path;
    return .usage;
}

fn parseInstallCommand(trimmed: []const u8) InstallCommand {
    const args_raw = if (std.mem.startsWith(u8, trimmed, "add "))
        std.mem.trim(u8, trimmed[4..], " \t")
    else
        std.mem.trim(u8, trimmed[8..], " \t");

    var source: []const u8 = args_raw;
    var filter: ?[]const u8 = null;

    if (std.mem.find(u8, args_raw, "--skill ")) |idx| {
        source = std.mem.trim(u8, args_raw[0..idx], " \t");
        filter = std.mem.trim(u8, args_raw[idx + 8 ..], " \t");
    } else if (std.mem.find(u8, args_raw, "--skill=")) |idx| {
        source = std.mem.trim(u8, args_raw[0..idx], " \t");
        filter = std.mem.trim(u8, args_raw[idx + 8 ..], " \t");
    }

    return .{ .source = source, .filter = filter };
}

fn executeCommand(alloc: Allocator, command: Command, request: CommandRequest) !CommandResult {
    return switch (command) {
        .list => .open_menu,
        .show => |name| focusSkillResult(alloc, name, request),
        .install => |install| installCommandResult(alloc, request.skills_dir, install, .{}),
        .create => |name| createCommandResult(alloc, request.skills_dir, name),
        .remove => |name| removeCommandResult(alloc, request, name),
        .path => noticeFmt(
            alloc,
            "fx reads skills from .fx/skills and .agents/skills in the workspace, and from ~/.agents/skills.\n" ++
                "fx managed install root: {s}",
            .{request.skills_dir},
            false,
        ),
        .usage => noticeLiteral(alloc, "usage: /skills [list|add|install|show|create|remove|path] [name|url|path]", false),
    };
}

fn focusSkillResult(alloc: Allocator, name: []const u8, request: CommandRequest) !CommandResult {
    if (request.find_skill(request.find_ctx, name) != null) {
        return .{ .focus_menu = try alloc.dupe(u8, name) };
    }
    return noticeFmt(alloc, "Skill '{s}' not found.", .{name}, false);
}

fn installCommandResult(alloc: Allocator, skills_dir: []const u8, install: InstallCommand, stop: InstallStop) !CommandResult {
    var result = installFromSourceStoppable(alloc, skills_dir, install.source, install.filter, stop) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return noticeFmt(alloc, "Stopped installing from {s}.", .{install.source}, false),
        error.SkillInstallTimedOut => return noticeFmt(alloc, "Stopped installing from {s}: the clone took too long.", .{install.source}, false),
        else => return noticeLiteral(alloc, "Failed to install. Check the source path or URL and try again.", false),
    };

    if (result.installed.items.len == 0) {
        result.deinit(alloc);
        if (install.filter) |filter| {
            return noticeFmt(alloc, "Skill '{s}' not found in the repository.", .{filter}, false);
        }
        return noticeLiteral(alloc, "No skills found (no SKILL.md files).", false);
    }

    return .{ .installed = result };
}

fn createCommandResult(alloc: Allocator, skills_dir: []const u8, name: []const u8) !CommandResult {
    const path = createSkillTemplate(alloc, skills_dir, name) catch |err| switch (err) {
        error.InvalidSkillName => return noticeLiteral(alloc, "Invalid skill name. Use a single directory name without '/' or '\\'.", false),
        else => return err,
    };
    defer alloc.free(path);
    return noticeFmt(alloc, "Created {s}", .{path}, true);
}

fn removeCommandResult(alloc: Allocator, request: CommandRequest, name: []const u8) !CommandResult {
    const skill = request.find_skill(request.find_ctx, name) orelse {
        return noticeFmt(alloc, "Skill '{s}' not found.", .{name}, false);
    };

    if (!skill.managed_install) {
        return noticeFmt(alloc, "Skill '{s}' comes from {s}, not the fx managed install root. Remove it from {s}.", .{ name, skill.source_label, skill.path }, false);
    }

    removeSkill(request.skills_dir, std.Io.Dir.path.basename(skill.path)) catch {
        return noticeFmt(alloc, "Failed to remove skill '{s}'.", .{name}, false);
    };
    return noticeFmt(alloc, "Removed skill '{s}'.", .{name}, true);
}

fn noticeLiteral(alloc: Allocator, text: []const u8, reload: bool) !CommandResult {
    return .{ .notice = .{ .text = try alloc.dupe(u8, text), .reload = reload } };
}

fn noticeFmt(alloc: Allocator, comptime fmt: []const u8, args: anytype, reload: bool) !CommandResult {
    return .{ .notice = .{ .text = try alloc.print(fmt, args), .reload = reload } };
}

pub fn installFromSource(alloc: Allocator, skills_dir: []const u8, source: []const u8, filter: ?[]const u8) !InstallResult {
    return installFromSourceStoppable(alloc, skills_dir, source, filter, .{});
}

/// `installFromSource` that `stop` ends: before its clone, during it, which
/// it stops through the process door, and before its copy. Returns
/// error.Canceled or error.SkillInstallTimedOut then.
fn installFromSourceStoppable(alloc: Allocator, skills_dir: []const u8, source: []const u8, filter: ?[]const u8, stop: InstallStop) !InstallResult {
    var request = try normalizeInstallRequest(alloc, source, filter);
    defer request.deinit(alloc);
    try checkStop(stop);

    if (request.kind == .local) {
        const source_dir = try resolveInstallDirectory(alloc, request.source);
        defer alloc.free(source_dir);
        const copy = try beginCopy(stop);
        defer copy.end();
        return installFromDirectory(alloc, skills_dir, source_dir, std.Io.Dir.path.basename(source_dir), request.filter);
    }

    return installFromGitHub(alloc, skills_dir, request.source, request.filter, stop);
}

fn checkStop(stop: InstallStop) error{ Canceled, SkillInstallTimedOut }!void {
    if (stop.cancel) |flag| if (flag.load(.acquire)) return error.Canceled;
    if (stop.deadline_ms) |deadline| if (io_mod.awakeMilliTimestamp() >= deadline) return error.SkillInstallTimedOut;
}

/// Holds the copy into the skills folder for one install at a time. An
/// install that was cancelled while it waited copies nothing.
const CopyHold = struct {
    mutex: ?*std.Io.Mutex,

    fn end(self: CopyHold) void {
        if (self.mutex) |held| held.unlock(io_mod.getIo());
    }
};

fn beginCopy(stop: InstallStop) error{Canceled}!CopyHold {
    const mutex = stop.copy_mutex orelse return .{ .mutex = null };
    // Once a close began, an install job holds here until fx ends, so it
    // changes no skill after the close (`tests/tla/recovery/HeadlessClose.tla`
    // NoStepAfterClose).
    close_latch.holdWhileClosing("skills_install_copy");
    mutex.lockUncancelable(io_mod.getIo());
    if (stop.cancel) |flag| if (flag.load(.acquire)) {
        mutex.unlock(io_mod.getIo());
        return error.Canceled;
    };
    return .{ .mutex = mutex };
}

fn normalizeInstallRequest(alloc: Allocator, raw_source: []const u8, explicit_filter: ?[]const u8) !InstallRequest {
    const trimmed = std.mem.trim(u8, raw_source, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidSkillInstallSource;
    if (std.mem.findScalar(u8, trimmed, 0) != null) return error.InvalidSkillInstallSource;

    const command_source = parseNpxInstallSource(trimmed) orelse ParsedSource{ .source = trimmed };
    const inline_source = try parseInlineInstallSource(command_source.source);
    const merged_filter = try mergeInstallFilters(command_source.filter, inline_source.filter, explicit_filter);

    const source = try alloc.dupe(u8, inline_source.source);
    errdefer alloc.free(source);
    const filter = if (merged_filter) |value| try alloc.dupe(u8, value) else null;

    return .{
        .kind = inline_source.kind,
        .source = source,
        .filter = filter,
    };
}

pub fn looksLikeInstallCommand(input: []const u8) bool {
    return looksLikeSkillsInstallCommand(std.mem.trim(u8, input, " \t\r\n"));
}

fn removeSkill(skills_dir: []const u8, name: []const u8) !void {
    try skill_contract.validateManagedSkillName(name);

    var dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), skills_dir, .{});
    defer dir.close(io_mod.getIo());
    try dir.deleteTree(io_mod.getIo(), name);
}

fn createSkillTemplate(alloc: Allocator, skills_dir: []const u8, name: []const u8) ![]const u8 {
    try skill_contract.validateManagedSkillName(name);

    try io_mod.makeDirRecursive(skills_dir);

    const skill_dir = try std.Io.Dir.path.join(alloc, &.{ skills_dir, name });
    defer alloc.free(skill_dir);

    try io_mod.makeDirRecursive(skill_dir);

    const skill_file_path = try std.Io.Dir.path.join(alloc, &.{ skill_dir, "SKILL.md" });
    errdefer alloc.free(skill_file_path);

    const template = try alloc.print("---\nname: {s}\ndescription: Describe when this skill should activate\n---\n\n# {s}\n\nInstructions for this skill...\n", .{ name, name });
    defer alloc.free(template);

    var file = try std.Io.Dir.createFileAbsolute(io_mod.getIo(), skill_file_path, .{});
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), template);

    return skill_file_path;
}

noinline fn logCloneTempDirFailed(stage: []const u8, err: anyerror, path: []const u8) void {
    debug_trace.logf("skills", "clone temp dir failed stage={s} err={t} path={s}", .{ stage, err, path });
}

const clone_temp_dir_prefix = "fx-skill-install-";
const clone_temp_dir_random_bytes = 16;
const clone_temp_dir_leaf_len = clone_temp_dir_prefix.len + clone_temp_dir_random_bytes * 2;

fn resolveCloneTempBase() []const u8 {
    return io_mod.getenvAbsolutePath("TMPDIR") orelse "/tmp";
}

noinline fn writeHexLower(out: []u8, src: []const u8) void {
    const digits = "0123456789abcdef";
    for (src, 0..) |b, i| {
        out[i * 2] = digits[b >> 4];
        out[i * 2 + 1] = digits[b & 0xf];
    }
}

fn formatCloneTempLeaf(entropy: [clone_temp_dir_random_bytes]u8) [clone_temp_dir_leaf_len]u8 {
    var leaf: [clone_temp_dir_leaf_len]u8 = undefined;
    @memcpy(leaf[0..clone_temp_dir_prefix.len], clone_temp_dir_prefix);
    writeHexLower(leaf[clone_temp_dir_prefix.len..], &entropy);
    return leaf;
}

/// Exclusive 0o700 clone directory pinned to its canonicalized parent handle; call deinit to remove and free it.
const CloneTempDir = struct {
    parent: std.Io.Dir,
    path: []u8,

    fn create(alloc: Allocator) !CloneTempDir {
        const zio = io_mod.getIo();
        var entropy: [clone_temp_dir_random_bytes]u8 = undefined;
        zio.randomSecure(&entropy) catch |err| {
            logCloneTempDirFailed("entropy", err, "");
            return err;
        };
        return createAt(alloc, resolveCloneTempBase(), entropy);
    }

    fn createAt(alloc: Allocator, raw_base: []const u8, entropy: [clone_temp_dir_random_bytes]u8) !CloneTempDir {
        const zio = io_mod.getIo();
        // Reject embedded NUL bytes before passing to realpathAlloc, which expects a C string.
        if (std.mem.findScalar(u8, raw_base, 0) != null) {
            logCloneTempDirFailed("resolve", error.BadPathName, "");
            return error.BadPathName;
        }
        if (!std.Io.Dir.path.isAbsolute(raw_base)) {
            logCloneTempDirFailed("resolve", error.InvalidPath, raw_base);
            return error.InvalidPath;
        }
        const base = io_mod.realpathAlloc(alloc, raw_base) catch |err| {
            logCloneTempDirFailed("resolve", err, raw_base);
            return err;
        };
        const leaf = formatCloneTempLeaf(entropy);
        var parent: std.Io.Dir = undefined;
        const path = blk: {
            defer alloc.free(base);
            // Opened without .iterate (O_PATH on Linux); only valid as a dirfd for *at operations.
            parent = io_mod.openDirAbsoluteNoFollow(base, .{}) catch |err| {
                logCloneTempDirFailed("open", err, base);
                return err;
            };
            errdefer parent.close(zio);
            // Allocate path before createDir so OOM cannot leave an empty directory behind.
            break :blk try std.Io.Dir.path.join(alloc, &.{ base, &leaf });
        };
        errdefer {
            alloc.free(path);
            parent.close(zio);
        }

        // Fail closed on PathAlreadyExists without retrying or deleting any existing entry.
        parent.createDir(zio, &leaf, .fromMode(0o700)) catch |err| {
            logCloneTempDirFailed("create", err, path);
            return err;
        };
        debug_trace.logf("skills", "clone temp dir ready owned=true mode=0700 path={s}", .{path});
        return .{ .parent = parent, .path = path };
    }

    noinline fn deinit(self: *CloneTempDir, alloc: Allocator) void {
        const zio = io_mod.getIo();
        const leaf = self.path[self.path.len - clone_temp_dir_leaf_len ..];
        const prev = zio.swapCancelProtection(.blocked);
        if (self.parent.deleteTree(zio, leaf)) |_| {
            debug_trace.logf("skills", "clone temp dir removed owned=true path={s}", .{self.path});
        } else |err| {
            logCloneTempDirFailed("cleanup", err, self.path);
        }
        _ = zio.swapCancelProtection(prev);
        self.parent.close(zio);
        alloc.free(self.path);
        self.* = undefined;
    }
};

fn installFromGitHub(alloc: Allocator, skills_dir: []const u8, url: []const u8, filter: ?[]const u8, stop: InstallStop) !InstallResult {
    const git_url = try cloneUrlForSource(alloc, url);
    defer alloc.free(git_url);
    try io_mod.makeDirRecursive(skills_dir);

    var clone_dir = try CloneTempDir.create(alloc);
    defer clone_dir.deinit(alloc);

    const argv = [_][]const u8{ "git", "clone", "--depth", "1", git_url, clone_dir.path };
    const term = try runClone(alloc, &argv, stop);

    switch (term) {
        .exited => |code| if (code != 0) return error.SkillInstallFailed,
        else => return error.SkillInstallFailed,
    }

    const copy = try beginCopy(stop);
    defer copy.end();
    return installFromDirectory(alloc, skills_dir, clone_dir.path, extractRepoName(url), filter);
}

fn installFromDirectory(alloc: Allocator, skills_dir: []const u8, source_dir: []const u8, fallback_name: []const u8, filter: ?[]const u8) !InstallResult {
    return installFromDirectoryWithMetadataReader(alloc, skills_dir, source_dir, fallback_name, filter, readInstallMetadataPrefix);
}

const InstallMetadataReadError = error{
    OutOfMemory,
    StreamTooLong,
    UnexpectedEndOfFile,
} || std.Io.File.StatError || std.Io.File.ReadPositionalError;

const InstallMetadataReader = *const fn (Allocator, *std.Io.File) InstallMetadataReadError!?[]u8;

fn installFromDirectoryWithMetadataReader(
    alloc: Allocator,
    skills_dir: []const u8,
    source_dir: []const u8,
    fallback_name: []const u8,
    filter: ?[]const u8,
    metadata_reader: InstallMetadataReader,
) !InstallResult {
    try io_mod.makeDirRecursive(skills_dir);

    var result = InstallResult{ .installed = .empty };
    errdefer result.deinit(alloc);

    var root_dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), source_dir, .{ .iterate = true });
    defer root_dir.close(io_mod.getIo());

    var maybe_root_file: ?std.Io.File = io_mod.openExistingReadOnlyRegularFile(root_dir, "SKILL.md", .no_follow) catch |err| blk: {
        if (err == error.DurablePathUnsafe) break :blk null;
        try propagateInstallOpenError(err);
        break :blk null;
    };
    if (maybe_root_file) |*file| {
        defer file.close(io_mod.getIo());
        const maybe_root_content = metadata_reader(alloc, file) catch |err| blk: {
            try propagateInstallMetadataReadError(err);
            break :blk null;
        };
        if (maybe_root_content) |root_content| {
            defer alloc.free(root_content);
            const parsed = skill_contract.parseSkillFile(root_content);
            switch (skill_contract.resolveMetadata(parsed, fallback_name)) {
                .valid => |metadata| {
                    const destination_safe = blk: {
                        skill_contract.validateManagedSkillName(fallback_name) catch break :blk false;
                        break :blk true;
                    };
                    if (destination_safe and (filter == null or std.mem.eql(u8, filter.?, metadata.name) or std.mem.eql(u8, filter.?, fallback_name))) {
                        try copySkillDir(alloc, source_dir, skills_dir, fallback_name);
                        const installed_name = try alloc.dupe(u8, metadata.name);
                        errdefer alloc.free(installed_name);
                        try result.installed.append(alloc, installed_name);
                    }
                },
                .invalid => {},
            }
        }
    }

    var walker = try root_dir.walk(alloc);
    defer walker.deinit();

    while (try walker.next(io_mod.getIo())) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.eql(u8, entry.basename, "SKILL.md")) continue;

        const parent_path = std.Io.Dir.path.dirname(entry.path) orelse continue;
        const dir_name = std.Io.Dir.path.basename(parent_path);
        if (std.mem.startsWith(u8, dir_name, ".")) continue;
        skill_contract.validateManagedSkillName(dir_name) catch continue;

        const skill_file = try std.Io.Dir.path.join(alloc, &.{ source_dir, entry.path });
        defer alloc.free(skill_file);

        var file = std.Io.Dir.openFileAbsolute(io_mod.getIo(), skill_file, .{}) catch |err| {
            try propagateInstallOpenError(err);
            continue;
        };
        defer file.close(io_mod.getIo());
        const content = metadata_reader(alloc, &file) catch |err| {
            try propagateInstallMetadataReadError(err);
            continue;
        } orelse continue;
        defer alloc.free(content);

        const parsed = skill_contract.parseSkillFile(content);
        const metadata = switch (skill_contract.resolveMetadata(parsed, dir_name)) {
            .valid => |value| value,
            .invalid => continue,
        };
        if (filter) |requested| {
            if (!std.mem.eql(u8, dir_name, requested) and !std.mem.eql(u8, metadata.name, requested)) continue;
        }

        const src_dir = try std.Io.Dir.path.join(alloc, &.{ source_dir, parent_path });
        defer alloc.free(src_dir);

        try copySkillDir(alloc, src_dir, skills_dir, dir_name);
        const installed_name = try alloc.dupe(u8, metadata.name);
        errdefer alloc.free(installed_name);
        try result.installed.append(alloc, installed_name);
    }

    return result;
}

fn readInstallMetadataPrefix(alloc: Allocator, file: *std.Io.File) InstallMetadataReadError!?[]u8 {
    const stat = try file.stat(io_mod.getIo());
    if (stat.kind != .file) return null;
    const file_size = std.math.cast(usize, stat.size) orelse return null;
    return try skill_contract.readMetadataPrefix(alloc, file, file_size);
}

fn propagateInstallOpenError(err: anytype) @TypeOf(err)!void {
    return switch (err) {
        error.Canceled,
        error.Unexpected,
        error.SystemResources,
        error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded,
        => err,
        else => {},
    };
}

fn propagateInstallMetadataReadError(err: InstallMetadataReadError) InstallMetadataReadError!void {
    return switch (err) {
        error.OutOfMemory,
        error.Canceled,
        error.Unexpected,
        error.SystemResources,
        => err,
        else => {},
    };
}

fn isExplicitLocalPath(input: []const u8) bool {
    return std.Io.Dir.path.isAbsolute(input) or
        std.mem.eql(u8, input, ".") or
        std.mem.eql(u8, input, "..") or
        std.mem.startsWith(u8, input, "./") or
        std.mem.startsWith(u8, input, "../") or
        std.mem.eql(u8, input, "~") or
        std.mem.startsWith(u8, input, "~/");
}

/// Resolves an explicit local skill directory to an existing absolute path.
/// The caller frees the returned slice with `alloc`.
fn resolveInstallDirectory(alloc: Allocator, source: []const u8) ![]u8 {
    const resolved = if (std.mem.eql(u8, source, "~") or std.mem.startsWith(u8, source, "~/")) blk: {
        const home = io_mod.homeDir() orelse return error.InvalidSkillInstallSource;
        break :blk if (source.len == 1) try alloc.dupe(u8, home) else try std.Io.Dir.path.join(alloc, &.{ home, source[2..] });
    } else if (std.Io.Dir.path.isAbsolute(source))
        try alloc.dupe(u8, source)
    else
        try io_mod.realpathAlloc(alloc, source);
    errdefer alloc.free(resolved);

    var dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), resolved, .{});
    dir.close(io_mod.getIo());
    return resolved;
}

fn parseNpxInstallSource(input: []const u8) ?ParsedSource {
    if (!looksLikeSkillsInstallCommand(input)) return null;

    var source: ?[]const u8 = null;
    var filter: ?[]const u8 = null;

    var tokens = std.mem.tokenizeAny(u8, input, " \t\r\n");
    while (tokens.next()) |token| {
        if (std.mem.eql(u8, token, "npx") or std.mem.eql(u8, token, "bunx") or std.mem.eql(u8, token, "skills") or std.mem.eql(u8, token, "add") or std.mem.eql(u8, token, "-g") or std.mem.eql(u8, token, "-y")) {
            continue;
        }
        if (std.mem.eql(u8, token, "--skill")) {
            filter = tokens.next() orelse return null;
            continue;
        }
        if (std.mem.startsWith(u8, token, "--skill=")) {
            filter = token[8..];
            continue;
        }
        if (std.mem.startsWith(u8, token, "-")) continue;
        if (source == null) {
            source = token;
            continue;
        }
    }

    return if (source) |value| .{ .source = value, .filter = filter } else null;
}

fn looksLikeSkillsInstallCommand(input: []const u8) bool {
    return (std.mem.startsWith(u8, input, "npx ") or std.mem.startsWith(u8, input, "bunx ")) and std.mem.find(u8, input, "skills add") != null;
}

fn parseInlineInstallSource(input: []const u8) error{InvalidSkillInstallSource}!ParsedSource {
    if (isExplicitLocalPath(input)) return .{ .kind = .local, .source = input };
    if (try parseSkillsDotShSource(input)) |parsed| return parsed;
    if (parseRepoSkillSource(input)) |parsed| return parsed;
    return .{ .kind = .remote, .source = input };
}

fn isInvalidSkillsDotShSegment(seg: []const u8) bool {
    return seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..") or std.mem.findAny(u8, seg, "@:\\\x00") != null;
}

fn parseSkillsDotShSource(input: []const u8) error{InvalidSkillInstallSource}!?ParsedSource {
    const rest = for ([_][]const u8{ "https://skills.sh/", "http://skills.sh/", "skills.sh/" }) |prefix| {
        if (std.mem.startsWith(u8, input, prefix)) break input[prefix.len..];
    } else return null;

    const trimmed = if (std.mem.endsWith(u8, rest, "/")) rest[0 .. rest.len - 1] else rest;
    var parts = std.mem.splitScalar(u8, trimmed, '/');
    const owner = parts.next() orelse return error.InvalidSkillInstallSource;
    const repo = parts.next() orelse return error.InvalidSkillInstallSource;
    const skill = parts.next();
    if (parts.next() != null) return error.InvalidSkillInstallSource;

    if (isInvalidSkillsDotShSegment(owner) or isInvalidSkillsDotShSegment(repo) or owner[0] == '~' or owner[0] == '-') {
        return error.InvalidSkillInstallSource;
    }
    if (skill) |s| if (isInvalidSkillsDotShSegment(s)) return error.InvalidSkillInstallSource;

    return .{
        .kind = .remote,
        .source = trimmed[0 .. owner.len + 1 + repo.len],
        .filter = skill,
    };
}

fn parseRepoSkillSource(input: []const u8) ?ParsedSource {
    if (!isLikelyRepoSkillSource(input)) return null;
    const at = std.mem.findScalarLast(u8, input, '@') orelse return null;
    return .{
        .kind = .remote,
        .source = input[0..at],
        .filter = input[at + 1 ..],
    };
}

fn isLikelyRepoSkillSource(input: []const u8) bool {
    if (std.mem.startsWith(u8, input, "http://") or std.mem.startsWith(u8, input, "https://") or std.mem.startsWith(u8, input, "git@")) return false;

    const at = std.mem.findScalarLast(u8, input, '@') orelse return false;
    const slash = std.mem.findScalarLast(u8, input[0..at], '/') orelse return false;
    return slash > 0 and at + 1 < input.len;
}

fn mergeInstallFilters(a: ?[]const u8, b: ?[]const u8, c: ?[]const u8) !?[]const u8 {
    var merged: ?[]const u8 = null;
    const filters = [_]?[]const u8{ a, b, c };
    for (filters) |value| {
        const filter = value orelse continue;
        if (filter.len == 0) continue;
        if (merged == null) {
            merged = filter;
            continue;
        }
        if (!std.mem.eql(u8, merged.?, filter)) return error.ConflictingSkillInstallFilter;
    }
    return merged;
}

fn cloneUrlForSource(alloc: Allocator, url: []const u8) ![]u8 {
    if (std.mem.findScalar(u8, url, 0) != null) return error.InvalidSkillInstallSource;
    if (std.mem.startsWith(u8, url, "https://") or std.mem.startsWith(u8, url, "http://")) {
        return alloc.dupe(u8, url);
    }
    if (std.mem.startsWith(u8, url, "git@")) {
        const rest = url[4..];
        const colon = std.mem.findScalar(u8, rest, ':') orelse return error.InvalidSkillInstallSource;
        if (colon == 0 or std.mem.findScalar(u8, rest[0..colon], '/') != null or colon + 1 >= rest.len) {
            return error.InvalidSkillInstallSource;
        }
        return alloc.dupe(u8, url);
    }
    return alloc.print("https://github.com/{s}.git", .{url});
}

/// Runs the clone in `argv` to its end, reading its output, and returns how
/// it ended. `stop` ends it early with error.Canceled or
/// error.SkillInstallTimedOut. Its listing at the process door ends before
/// the install copies the files.
fn runClone(alloc: Allocator, argv: []const []const u8, stop: InstallStop) !std.process.Child.Term {
    // A group of its own, so a stop ends the helpers git starts too.
    const spawned = try process_group.spawn(io_mod.getIo(), .{
        .argv = argv,
        .stdin = .ignore,
        .stderr = .pipe,
        .stdout = .pipe,
        .pgid = 0,
    }, .{});
    var child = spawned.child;
    // A clone left running is stopped with its group and killed while it is
    // listed; one the wait reaped only loses its listing.
    errdefer {
        process_group.stopChild(spawned.slot);
        process_group.killAndReap(&child, spawned.slot, "skill clone");
        if (child.stdout) |file| file.close(io_mod.getIo());
        if (child.stderr) |file| file.close(io_mod.getIo());
    }

    try drainCloneOutput(alloc, &child, stop);
    const term = try child.wait(io_mod.getIo());
    // Reaped, so its id is free.
    process_group.release(spawned.slot);
    return term;
}

/// Reads the clone's output until it ends. With a cancel or a deadline in
/// `stop`, it looks at them between reads and returns error.Canceled or
/// error.SkillInstallTimedOut, and its caller stops the clone.
fn drainCloneOutput(alloc: Allocator, child: *std.process.Child, stop: InstallStop) !void {
    var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(alloc, io_mod.getIo(), multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();

    const stdout_reader = multi_reader.reader(0);
    const stderr_reader = multi_reader.reader(1);

    const stoppable = stop.cancel != null or stop.deadline_ms != null;
    const timeout: std.Io.Timeout = if (stoppable)
        .{ .duration = .{ .raw = .fromMilliseconds(clone_stop_poll_ms), .clock = .awake } }
    else
        .none;
    while (true) {
        const keep_reading = if (multi_reader.fill(4096, timeout))
            true
        else |err| switch (err) {
            error.EndOfStream => false,
            error.Timeout => true,
            else => |e| return e,
        };

        stdout_reader.tossBuffered();
        stderr_reader.tossBuffered();

        if (!keep_reading) break;
        try checkStop(stop);
    }

    try multi_reader.checkAnyError();
}

fn extractRepoName(url: []const u8) []const u8 {
    var name = url;
    if (std.mem.findLast(u8, name, "/")) |idx| {
        name = name[idx + 1 ..];
    }
    if (std.mem.endsWith(u8, name, ".git")) {
        name = name[0 .. name.len - 4];
    }
    return name;
}

const InstallTransactionPaths = struct {
    root: []u8,
    staged: []u8,
    backup: []u8,

    fn init(alloc: Allocator, skills_dir: []const u8, token: [16]u8) !InstallTransactionPaths {
        const suffix = std.fmt.bytesToHex(token, .lower);
        const root = try alloc.print(
            "{s}/.skill-install-{s}",
            .{ skills_dir, suffix },
        );
        errdefer alloc.free(root);
        const staged = try std.Io.Dir.path.join(alloc, &.{ root, "staged" });
        errdefer alloc.free(staged);
        const backup = try std.Io.Dir.path.join(alloc, &.{ root, "backup" });
        return .{ .root = root, .staged = staged, .backup = backup };
    }

    fn deinit(self: *InstallTransactionPaths, alloc: Allocator) void {
        alloc.free(self.backup);
        alloc.free(self.staged);
        alloc.free(self.root);
        self.* = undefined;
    }
};

const install_transaction_attempts: usize = 8;
const install_lock_deadline_ms: u64 = 2_000;
const install_lock_dir_name = ".skill-install-locks";

fn fillInstallTransactionToken(_: ?*anyopaque, token: *[16]u8) void {
    io_mod.getIo().random(token);
}

const InstallTransactionTokenOps = struct {
    ctx: ?*anyopaque = null,
    fill: *const fn (?*anyopaque, *[16]u8) void = fillInstallTransactionToken,
};

fn renameInstallPath(_: ?*anyopaque, old_path: []const u8, new_path: []const u8) anyerror!void {
    try std.Io.Dir.renameAbsolute(old_path, new_path, io_mod.getIo());
}

const InstallMutationOps = struct {
    ctx: ?*anyopaque = null,
    rename: *const fn (?*anyopaque, []const u8, []const u8) anyerror!void = renameInstallPath,
};

const CopySkillDirOptions = struct {
    transaction_tokens: InstallTransactionTokenOps = .{},
    lock_ops: io_mod.LockOps = .{},
    lock_deadline_ms: u64 = install_lock_deadline_ms,
    mutation: InstallMutationOps = .{},
};

fn createInstallTransaction(
    alloc: Allocator,
    skills_dir: []const u8,
    token_ops: InstallTransactionTokenOps,
) !InstallTransactionPaths {
    for (0..install_transaction_attempts) |_| {
        var token: [16]u8 = undefined;
        token_ops.fill(token_ops.ctx, &token);
        var transaction = try InstallTransactionPaths.init(alloc, skills_dir, token);
        std.Io.Dir.createDirAbsolute(io_mod.getIo(), transaction.root, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {
                transaction.deinit(alloc);
                continue;
            },
            else => {
                transaction.deinit(alloc);
                return err;
            },
        };
        return transaction;
    }
    return error.SkillInstallTransactionCollision;
}

fn acquireSkillInstallLock(
    skills_dir: []const u8,
    skill_name: []const u8,
    deadline_ms: u64,
    lock_ops: io_mod.LockOps,
) !io_mod.TimedAdvisoryLock {
    const parent_path = std.Io.Dir.path.dirname(skills_dir) orelse return error.InvalidSkillsDirectory;
    var parent = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), parent_path, .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer parent.close(io_mod.getIo());

    var lock_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(parent, install_lock_dir_name);
    defer lock_dir.close();
    return io_mod.acquireTimedAdvisoryLockWithOps(&lock_dir, skill_name, deadline_ms, lock_ops) catch |err| switch (err) {
        error.LockBusy => return error.SkillInstallLockBusy,
        error.LockUnsupported => return error.SkillInstallLockUnsupported,
        else => return err,
    };
}

fn copySkillDir(alloc: Allocator, src_dir: []const u8, skills_dir: []const u8, skill_name: []const u8) !void {
    return copySkillDirWithOptions(alloc, src_dir, skills_dir, skill_name, .{});
}

fn copySkillDirWithOptions(
    alloc: Allocator,
    src_dir: []const u8,
    skills_dir: []const u8,
    skill_name: []const u8,
    options: CopySkillDirOptions,
) !void {
    try skill_contract.validateManagedSkillName(skill_name);
    try io_mod.makeDirRecursive(skills_dir);

    const dest_dir = try std.Io.Dir.path.join(alloc, &.{ skills_dir, skill_name });
    defer alloc.free(dest_dir);
    var transaction = try createInstallTransaction(alloc, skills_dir, options.transaction_tokens);
    defer transaction.deinit(alloc);

    var preserve_transaction = false;
    defer if (!preserve_transaction) {
        std.Io.Dir.cwd().deleteTree(io_mod.getIo(), transaction.root) catch |err| {
            debug_trace.logf("skills", "install transaction cleanup failed path={s} err={t}", .{ transaction.root, err });
        };
    };

    try copyDirRecursive(alloc, src_dir, transaction.staged);

    var install_lock = try acquireSkillInstallLock(skills_dir, skill_name, options.lock_deadline_ms, options.lock_ops);
    defer install_lock.release();

    var moved_existing = true;
    options.mutation.rename(options.mutation.ctx, dest_dir, transaction.backup) catch |err| switch (err) {
        error.FileNotFound => moved_existing = false,
        else => return err,
    };
    options.mutation.rename(options.mutation.ctx, transaction.staged, dest_dir) catch |commit_err| {
        if (moved_existing) {
            options.mutation.rename(options.mutation.ctx, transaction.backup, dest_dir) catch |rollback_err| {
                preserve_transaction = true;
                debug_trace.logf(
                    "skills",
                    "install rollback failed destination={s} transaction={s} backup={s} commit_err={t} rollback_err={t}",
                    .{ dest_dir, transaction.root, transaction.backup, commit_err, rollback_err },
                );
                return error.SkillInstallRollbackFailed;
            };
        }
        return commit_err;
    };
}

fn copyDirRecursive(alloc: Allocator, src_dir: []const u8, dest_dir: []const u8) !void {
    try io_mod.makeDirRecursive(dest_dir);

    var dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), src_dir, .{ .iterate = true });
    defer dir.close(io_mod.getIo());

    var it = dir.iterate();
    while (try it.next(io_mod.getIo())) |entry| {
        if (std.mem.startsWith(u8, entry.name, ".git")) continue;

        const src_path = try std.Io.Dir.path.join(alloc, &.{ src_dir, entry.name });
        defer alloc.free(src_path);
        const dst_path = try std.Io.Dir.path.join(alloc, &.{ dest_dir, entry.name });
        defer alloc.free(dst_path);

        switch (entry.kind) {
            .directory => try copyDirRecursive(alloc, src_path, dst_path),
            .file => try copyFile(alloc, src_path, dst_path),
            else => {},
        }
    }
}

fn copyFile(alloc: Allocator, src_path: []const u8, dst_path: []const u8) !void {
    if (std.Io.Dir.path.dirname(dst_path)) |parent| try io_mod.makeDirRecursive(parent);
    try io_mod.copyFileAtomic(alloc, src_path, dst_path);
}

fn resetInstalledSkillFixture(tmp: *std.testing.TmpDir) !void {
    tmp.dir.deleteTree(io_mod.getIo(), "dest/review") catch {};
    try writeTempFile(tmp, "dest/review/SKILL.md", "old skill\n");
}

fn expectNoInstallTransactionEntries(tmp: *std.testing.TmpDir) !void {
    var dest = try tmp.dir.openDir(io_mod.getIo(), "dest", .{ .iterate = true });
    defer dest.close(io_mod.getIo());
    var entries = dest.iterate();
    while (try entries.next(io_mod.getIo())) |entry| {
        try std.testing.expect(!std.mem.startsWith(u8, entry.name, ".skill-install-"));
    }
}

fn countImmediateSkillDirectories(root: []const u8) !usize {
    var dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), root, .{ .iterate = true });
    defer dir.close(io_mod.getIo());

    var count: usize = 0;
    var entries = dir.iterate();
    while (try entries.next(io_mod.getIo())) |entry| {
        if (entry.kind != .directory) continue;
        var candidate = try dir.openDir(io_mod.getIo(), entry.name, .{ .follow_symlinks = false });
        defer candidate.close(io_mod.getIo());
        const stat = candidate.statFile(io_mod.getIo(), "SKILL.md", .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        if (stat.kind == .file) count += 1;
    }
    return count;
}

const TestTransactionTokenState = struct {
    collision_token: [16]u8,
    fresh_token: [16]u8,
    collision_count: usize,
    calls: usize = 0,
};

fn fillTestTransactionToken(ctx: ?*anyopaque, token: *[16]u8) void {
    const state: *TestTransactionTokenState = @ptrCast(@alignCast(ctx.?));
    token.* = if (state.calls < state.collision_count) state.collision_token else state.fresh_token;
    state.calls += 1;
}

fn testTransactionTokenOps(state: *TestTransactionTokenState) InstallTransactionTokenOps {
    return .{ .ctx = state, .fill = fillTestTransactionToken };
}

fn testInstallLockUnsupported(_: ?*anyopaque, _: std.Io.File) anyerror!bool {
    return error.FileLocksUnsupported;
}

const RollbackLockTestState = struct {
    skills_dir: []const u8,
    skill_name: []const u8,
    rename_calls: usize = 0,
    observed_busy: bool = false,
};

fn renameWithCommitFailure(ctx: ?*anyopaque, old_path: []const u8, new_path: []const u8) anyerror!void {
    const state: *RollbackLockTestState = @ptrCast(@alignCast(ctx.?));
    state.rename_calls += 1;
    if (state.rename_calls == 2) {
        var competing = acquireSkillInstallLock(state.skills_dir, state.skill_name, 0, .{}) catch |err| switch (err) {
            error.SkillInstallLockBusy => {
                state.observed_busy = true;
                return error.InjectedSkillInstallCommitFailure;
            },
            else => return err,
        };
        competing.release();
        return error.SkillInstallLockNotHeld;
    }
    try renameInstallPath(null, old_path, new_path);
}

test "install transaction payloads are not immediate skill candidates" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTempFile(&tmp, "source/SKILL.md", "new skill\n");
    try resetInstalledSkillFixture(&tmp);

    const source_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "source");
    defer alloc.free(source_dir);
    const skills_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(skills_dir);
    var transaction = try InstallTransactionPaths.init(alloc, skills_dir, @as([16]u8, @splat(1)));
    defer transaction.deinit(alloc);
    defer std.Io.Dir.cwd().deleteTree(io_mod.getIo(), transaction.root) catch {};

    try copyDirRecursive(alloc, source_dir, transaction.staged);
    try copyDirRecursive(alloc, source_dir, transaction.backup);

    try std.testing.expectEqual(@as(usize, 1), try countImmediateSkillDirectories(skills_dir));
}

test "install transaction creation retries collisions without reusing roots" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io_mod.getIo(), "dest", .default_dir);

    const skills_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(skills_dir);
    const collision_token: [16]u8 = @splat(1);
    const fresh_token: [16]u8 = @splat(2);
    var collision = try InstallTransactionPaths.init(alloc, skills_dir, collision_token);
    defer collision.deinit(alloc);
    try std.Io.Dir.createDirAbsolute(io_mod.getIo(), collision.root, .default_dir);
    defer std.Io.Dir.cwd().deleteTree(io_mod.getIo(), collision.root) catch {};

    var token_state = TestTransactionTokenState{
        .collision_token = collision_token,
        .fresh_token = fresh_token,
        .collision_count = 1,
    };
    var transaction = try createInstallTransaction(alloc, skills_dir, testTransactionTokenOps(&token_state));
    defer transaction.deinit(alloc);
    defer std.Io.Dir.cwd().deleteTree(io_mod.getIo(), transaction.root) catch {};

    try std.testing.expectEqual(@as(usize, 2), token_state.calls);
    try std.testing.expect(!std.mem.eql(u8, collision.root, transaction.root));
}

test "install transaction collision exhaustion leaves the destination unchanged" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(&tmp, "source/SKILL.md", "new skill\n");
    try resetInstalledSkillFixture(&tmp);

    const source_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "source");
    defer alloc.free(source_dir);
    const skills_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(skills_dir);
    const installed_path = try std.Io.Dir.path.join(alloc, &.{ skills_dir, "review", "SKILL.md" });
    defer alloc.free(installed_path);
    const collision_token: [16]u8 = @splat(3);
    var collision = try InstallTransactionPaths.init(alloc, skills_dir, collision_token);
    defer collision.deinit(alloc);
    try std.Io.Dir.createDirAbsolute(io_mod.getIo(), collision.root, .default_dir);
    defer std.Io.Dir.cwd().deleteTree(io_mod.getIo(), collision.root) catch {};

    var token_state = TestTransactionTokenState{
        .collision_token = collision_token,
        .fresh_token = @as([16]u8, @splat(4)),
        .collision_count = install_transaction_attempts,
    };
    try std.testing.expectError(
        error.SkillInstallTransactionCollision,
        copySkillDirWithOptions(alloc, source_dir, skills_dir, "review", .{
            .transaction_tokens = testTransactionTokenOps(&token_state),
        }),
    );
    try std.testing.expectEqual(install_transaction_attempts, token_state.calls);
    const installed = try readAbsoluteFile(alloc, installed_path, 1024);
    defer alloc.free(installed);
    try std.testing.expectEqualStrings("old skill\n", installed);
    var collision_dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), collision.root, .{});
    collision_dir.close(io_mod.getIo());
}

test "skill install locks follow destination filesystem identity" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "dest/review");

    const skills_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(skills_dir);
    const destination_aliases = if (tmp.dir.openDir(io_mod.getIo(), "dest/Review", .{})) |opened| blk: {
        var alias_dir = opened;
        alias_dir.close(io_mod.getIo());
        break :blk true;
    } else |err| switch (err) {
        error.FileNotFound => false,
        else => return err,
    };

    var first = try acquireSkillInstallLock(skills_dir, "review", 0, .{});
    defer first.release();
    if (destination_aliases) {
        try std.testing.expectError(
            error.SkillInstallLockBusy,
            acquireSkillInstallLock(skills_dir, "Review", 0, .{}),
        );
    } else {
        var second = try acquireSkillInstallLock(skills_dir, "Review", 0, .{});
        second.release();
    }

    var distinct = try acquireSkillInstallLock(skills_dir, "other", 0, .{});
    distinct.release();
}

test "skill install lock leaves do not expand valid destination names" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io_mod.getIo(), "dest", .default_dir);

    const skills_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(skills_dir);
    const long_name = text_utils.repeat("n", 240);
    try skill_contract.validateManagedSkillName(long_name);
    var long_lock = try acquireSkillInstallLock(skills_dir, long_name, 0, .{});
    long_lock.release();
    const unusual_name = "Réview 🚀";
    try skill_contract.validateManagedSkillName(unusual_name);
    var unusual_lock = try acquireSkillInstallLock(skills_dir, unusual_name, 0, .{});
    unusual_lock.release();

    const parent_path = std.Io.Dir.path.dirname(skills_dir).?;
    var parent = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), parent_path, .{});
    defer parent.close(io_mod.getIo());
    var lock_dir = try parent.openDir(io_mod.getIo(), install_lock_dir_name, .{});
    defer lock_dir.close(io_mod.getIo());
    _ = try lock_dir.statFile(io_mod.getIo(), long_name, .{ .follow_symlinks = false });
    _ = try lock_dir.statFile(io_mod.getIo(), unusual_name, .{ .follow_symlinks = false });
}

test "busy skill install lock preserves the destination and cleans staging" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(&tmp, "source/SKILL.md", "new skill\n");
    try resetInstalledSkillFixture(&tmp);

    const source_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "source");
    defer alloc.free(source_dir);
    const skills_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(skills_dir);
    const installed_path = try std.Io.Dir.path.join(alloc, &.{ skills_dir, "review", "SKILL.md" });
    defer alloc.free(installed_path);

    {
        var held = try acquireSkillInstallLock(skills_dir, "review", 0, .{});
        defer held.release();
        try std.testing.expectError(
            error.SkillInstallLockBusy,
            copySkillDirWithOptions(alloc, source_dir, skills_dir, "review", .{ .lock_deadline_ms = 0 }),
        );
        const installed = try readAbsoluteFile(alloc, installed_path, 1024);
        defer alloc.free(installed);
        try std.testing.expectEqualStrings("old skill\n", installed);
        try expectNoInstallTransactionEntries(&tmp);
    }

    try copySkillDir(alloc, source_dir, skills_dir, "review");
    const installed = try readAbsoluteFile(alloc, installed_path, 1024);
    defer alloc.free(installed);
    try std.testing.expectEqualStrings("new skill\n", installed);
}

test "unsupported skill install locking fails closed before destination mutation" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(&tmp, "source/SKILL.md", "new skill\n");
    try resetInstalledSkillFixture(&tmp);

    const source_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "source");
    defer alloc.free(source_dir);
    const skills_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(skills_dir);
    const installed_path = try std.Io.Dir.path.join(alloc, &.{ skills_dir, "review", "SKILL.md" });
    defer alloc.free(installed_path);

    try std.testing.expectError(
        error.SkillInstallLockUnsupported,
        copySkillDirWithOptions(alloc, source_dir, skills_dir, "review", .{
            .lock_ops = .{ .try_lock = testInstallLockUnsupported },
        }),
    );
    const installed = try readAbsoluteFile(alloc, installed_path, 1024);
    defer alloc.free(installed);
    try std.testing.expectEqualStrings("old skill\n", installed);
    try expectNoInstallTransactionEntries(&tmp);
}

test "skill install lock remains held through rollback" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(&tmp, "source/SKILL.md", "new skill\n");
    try resetInstalledSkillFixture(&tmp);

    const source_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "source");
    defer alloc.free(source_dir);
    const skills_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(skills_dir);
    const installed_path = try std.Io.Dir.path.join(alloc, &.{ skills_dir, "review", "SKILL.md" });
    defer alloc.free(installed_path);
    var rollback_state = RollbackLockTestState{ .skills_dir = skills_dir, .skill_name = "review" };

    try std.testing.expectError(
        error.InjectedSkillInstallCommitFailure,
        copySkillDirWithOptions(alloc, source_dir, skills_dir, "review", .{
            .mutation = .{ .ctx = &rollback_state, .rename = renameWithCommitFailure },
        }),
    );
    try std.testing.expect(rollback_state.observed_busy);
    try std.testing.expectEqual(@as(usize, 3), rollback_state.rename_calls);
    const installed = try readAbsoluteFile(alloc, installed_path, 1024);
    defer alloc.free(installed);
    try std.testing.expectEqualStrings("old skill\n", installed);
    try expectNoInstallTransactionEntries(&tmp);
}

test "skill install coordination stays outside discovery" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try resetInstalledSkillFixture(&tmp);

    const skills_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(skills_dir);
    var install_lock = try acquireSkillInstallLock(skills_dir, "review", 0, .{});
    install_lock.release();

    try std.testing.expectEqual(@as(usize, 1), try countImmediateSkillDirectories(skills_dir));
    const parent_path = std.Io.Dir.path.dirname(skills_dir).?;
    var parent = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), parent_path, .{});
    defer parent.close(io_mod.getIo());
    var sibling = try parent.openDir(io_mod.getIo(), install_lock_dir_name, .{});
    sibling.close(io_mod.getIo());
    const inside_path = try std.Io.Dir.path.join(alloc, &.{ skills_dir, install_lock_dir_name });
    defer alloc.free(inside_path);
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.openDirAbsolute(io_mod.getIo(), inside_path, .{}),
    );
}

test "copySkillDir preserves the installed skill across allocation failures" {
    const backing = testing_allocator.no_resize;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTempFile(&tmp, "source/SKILL.md", "new skill\n");
    try writeTempFile(&tmp, "source/assets/data.txt", "new asset\n");
    try resetInstalledSkillFixture(&tmp);

    const source_dir = try io_mod.dirRealpathAlloc(backing, tmp.dir, "source");
    defer backing.free(source_dir);
    const skills_dir = try io_mod.dirRealpathAlloc(backing, tmp.dir, "dest");
    defer backing.free(skills_dir);
    const installed_path = try std.Io.Dir.path.join(backing, &.{ skills_dir, "review", "SKILL.md" });
    defer backing.free(installed_path);

    var counting = std.testing.FailingAllocator.init(backing, .{});
    try copySkillDir(counting.allocator(), source_dir, skills_dir, "review");
    try std.testing.expectEqual(counting.allocated_bytes, counting.freed_bytes);

    for (0..counting.alloc_index) |fail_index| {
        try resetInstalledSkillFixture(&tmp);
        var failing = std.testing.FailingAllocator.init(backing, .{ .fail_index = fail_index });
        if (copySkillDir(failing.allocator(), source_dir, skills_dir, "review")) {
            try std.testing.expect(!failing.has_induced_failure);
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            const installed = try readAbsoluteFile(backing, installed_path, 1024);
            defer backing.free(installed);
            try std.testing.expectEqualStrings("old skill\n", installed);
        }
        try expectNoInstallTransactionEntries(&tmp);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "fx loads skills only from its own folders and the .agents folders" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const folders = [_]struct { path: []const u8, name: []const u8, loads: bool }{
        .{ .path = "home/ws/.fx/skills", .name = "workspace-fx", .loads = true },
        .{ .path = "home/ws/.agents/skills", .name = "workspace-agents", .loads = true },
        .{ .path = "home/.fx/skills", .name = "home-fx", .loads = true },
        .{ .path = "home/.agents/skills", .name = "home-agents", .loads = true },
        .{ .path = "home/ws/skills", .name = "workspace-bare", .loads = false },
        .{ .path = "home/ws/.claude/skills", .name = "workspace-claude", .loads = false },
        .{ .path = "home/ws/.codex/skills", .name = "workspace-codex", .loads = false },
        .{ .path = "home/ws/.opencode/skills", .name = "workspace-opencode", .loads = false },
        .{ .path = "home/ws/.cursor/skills", .name = "workspace-cursor", .loads = false },
        .{ .path = "home/ws/.claw/skills", .name = "workspace-claw", .loads = false },
        .{ .path = "home/.claude/skills", .name = "home-claude", .loads = false },
        .{ .path = "home/.codex/skills", .name = "home-codex", .loads = false },
        .{ .path = "home/.config/opencode/skills", .name = "home-opencode", .loads = false },
        .{ .path = "home/.cursor/skills", .name = "home-cursor", .loads = false },
        .{ .path = "home/.claw/skills", .name = "home-claw", .loads = false },
    };
    for (folders) |folder| {
        const sub_path = try alloc.print("{s}/{s}/SKILL.md", .{ folder.path, folder.name });
        defer alloc.free(sub_path);
        const content = try alloc.print("---\nname: {s}\ndescription: a skill\n---\nbody\n", .{folder.name});
        defer alloc.free(content);
        try writeTempFile(&tmp, sub_path, content);
    }
    try tmp.dir.createDirPath(io_mod.getIo(), "home/ws/.git");

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/ws");
    defer alloc.free(workspace);
    const managed = try std.Io.Dir.path.join(alloc, &.{ home, ".fx/skills" });
    defer alloc.free(managed);

    var discovery = try skill_runtime.loadVisibleSkills(alloc, workspace, home, managed, root_policy);
    defer discovery.deinit(alloc);

    for (folders) |folder| {
        var found = false;
        for (discovery.skills) |skill| {
            if (std.mem.eql(u8, skill.name, folder.name)) found = true;
        }
        std.testing.expectEqual(folder.loads, found) catch |err| {
            std.debug.print("skill folder {s}: loads={} found={}\n", .{ folder.path, folder.loads, found });
            return err;
        };
    }
    try std.testing.expectEqual(@as(usize, 4), discovery.skills.len);
}

fn writeTempFile(tmp: *std.testing.TmpDir, sub_path: []const u8, content: []const u8) !void {
    if (std.Io.Dir.path.dirname(sub_path)) |parent| {
        try tmp.dir.createDirPath(io_mod.getIo(), parent);
    }
    var file = try tmp.dir.createFile(std.testing.io, sub_path, .{ .truncate = true });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), content);
}

fn writeLargeTempSkill(tmp: *std.testing.TmpDir, sub_path: []const u8, name: []const u8) !void {
    if (std.Io.Dir.path.dirname(sub_path)) |parent| {
        try tmp.dir.createDirPath(io_mod.getIo(), parent);
    }
    var file = try tmp.dir.createFile(std.testing.io, sub_path, .{ .truncate = true });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), "---\nname: ");
    try file.writeStreamingAll(io_mod.getIo(), name);
    try file.writeStreamingAll(io_mod.getIo(), "\ndescription: valid large skill\n---\n\n");
    const body_chunk: [16 * 1024]u8 = @splat('x');
    for (0..257) |_| try file.writeStreamingAll(io_mod.getIo(), &body_chunk);
    try file.writeStreamingAll(io_mod.getIo(), "\nLARGE_SKILL_TAIL\n");
}

fn readAbsoluteFile(alloc: Allocator, path: []const u8, max_bytes: usize) ![]u8 {
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, max_bytes);
}

fn expectNoAbsoluteFile(path: []const u8) !void {
    if (std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{})) |opened| {
        var file = opened;
        defer file.close(io_mod.getIo());
        try std.testing.expect(false);
    } else |_| {}
}

test "removeSkill deletes managed skill directory from absolute root" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTempFile(&tmp, "skills/review/SKILL.md", "body\n");
    const skills_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "skills");
    defer alloc.free(skills_dir);

    try removeSkill(skills_dir, "review");

    const removed_path = try std.Io.Dir.path.join(alloc, &.{ skills_dir, "review", "SKILL.md" });
    defer alloc.free(removed_path);
    try expectNoAbsoluteFile(removed_path);
}

test "createSkillTemplate preserves exact generated template content" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const skills_dir = try std.Io.Dir.path.join(alloc, &.{ root, "skills" });
    defer alloc.free(skills_dir);

    const path = try createSkillTemplate(alloc, skills_dir, "exact-skill");
    defer alloc.free(path);
    const content = try readAbsoluteFile(alloc, path, 1024 * 1024);
    defer alloc.free(content);

    try std.testing.expectEqualStrings(
        "---\nname: exact-skill\ndescription: Describe when this skill should activate\n---\n\n# exact-skill\n\nInstructions for this skill...\n",
        content,
    );
}

test "createSkillTemplate rejects invalid managed names" {
    const invalid_names = [_][]const u8{ "", ".", "..", "nested/name", "nested\\name", "/absolute" };
    for (invalid_names) |name| {
        try std.testing.expectError(error.InvalidSkillName, createSkillTemplate(std.testing.allocator, "/unused", name));
    }
}

test "removeSkill rejects invalid managed names" {
    const invalid_names = [_][]const u8{ "", ".", "..", "nested/name", "nested\\name", "/absolute" };
    for (invalid_names) |name| {
        try std.testing.expectError(error.InvalidSkillName, removeSkill("/unused", name));
    }
}

test "valid skill name supports template creation and removal" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const skills_dir = try std.Io.Dir.path.join(alloc, &.{ root, "skills" });
    defer alloc.free(skills_dir);

    const path = try createSkillTemplate(alloc, skills_dir, "simple-skill");
    defer alloc.free(path);
    try removeSkill(skills_dir, "simple-skill");
    try expectNoAbsoluteFile(path);
}

test "installFromSource installs from a local directory" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const skill_file_content = "---\nname: review\ndescription: local review skill\n---\n\nbody\n";
    try writeTempFile(&tmp, "pack/review/SKILL.md", skill_file_content);
    try writeTempFile(&tmp, "pack/review/assets/data.txt", "asset\n");
    try tmp.dir.createDirPath(io_mod.getIo(), "dest");

    const pack_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "pack");
    defer alloc.free(pack_dir);
    const dest_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(dest_dir);

    var result = try installFromSource(alloc, dest_dir, pack_dir, null);
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), result.installed.items.len);
    try std.testing.expectEqualStrings("review", result.installed.items[0]);

    const asset_path = try std.Io.Dir.path.join(alloc, &.{ dest_dir, "review", "assets", "data.txt" });
    defer alloc.free(asset_path);
    const asset = try readAbsoluteFile(alloc, asset_path, 1024);
    defer alloc.free(asset);
    try std.testing.expectEqualStrings("asset\n", asset);

    const installed_skill_path = try std.Io.Dir.path.join(alloc, &.{ dest_dir, "review", "SKILL.md" });
    defer alloc.free(installed_skill_path);
    const installed_skill = try readAbsoluteFile(alloc, installed_skill_path, 1024);
    defer alloc.free(installed_skill);
    try std.testing.expectEqualStrings(skill_file_content, installed_skill);
}

test "installFromSource skips malformed metadata and installs a valid neighbor" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTempFile(
        &tmp,
        "pack/malformed/SKILL.md",
        "---\nname: malformed\ndescription: first line\n  continued: description\n---\n\nMALFORMED BODY\n",
    );
    try writeTempFile(
        &tmp,
        "pack/valid/SKILL.md",
        "---\nname: valid\ndescription: valid neighbor\n---\n\nVALID BODY\n",
    );
    try tmp.dir.createDirPath(io_mod.getIo(), "dest");

    const pack_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "pack");
    defer alloc.free(pack_dir);
    const dest_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(dest_dir);

    var result = try installFromSource(alloc, dest_dir, pack_dir, null);
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), result.installed.items.len);
    try std.testing.expectEqualStrings("valid", result.installed.items[0]);

    const valid_path = try std.Io.Dir.path.join(alloc, &.{ dest_dir, "valid", "SKILL.md" });
    defer alloc.free(valid_path);
    const malformed_path = try std.Io.Dir.path.join(alloc, &.{ dest_dir, "malformed", "SKILL.md" });
    defer alloc.free(malformed_path);
    const installed = try readAbsoluteFile(alloc, valid_path, 1024);
    defer alloc.free(installed);
    try std.testing.expect(std.mem.find(u8, installed, "VALID BODY") != null);
    try expectNoAbsoluteFile(malformed_path);
}

test "installFromSource installs root skill using fallback name without frontmatter name" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTempFile(&tmp, "pack/SKILL.md", "# Root\n\nbody\n");
    try tmp.dir.createDirPath(io_mod.getIo(), "dest");

    const pack_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "pack");
    defer alloc.free(pack_dir);
    const dest_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(dest_dir);

    var result = try installFromSource(alloc, dest_dir, pack_dir, null);
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), result.installed.items.len);
    try std.testing.expectEqualStrings("pack", result.installed.items[0]);

    const installed_path = try std.Io.Dir.path.join(alloc, &.{ dest_dir, "pack", "SKILL.md" });
    defer alloc.free(installed_path);
    const content = try readAbsoluteFile(alloc, installed_path, 1024 * 1024);
    defer alloc.free(content);
    try std.testing.expectEqualStrings("# Root\n\nbody\n", content);
}

test "installFromSource filters root skill by parsed or fallback name" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTempFile(&tmp, "pack/SKILL.md", "---\nname: parsed-root\ndescription: root\n---\n\nbody\n");
    try tmp.dir.createDirPath(io_mod.getIo(), "dest-parsed");
    try tmp.dir.createDirPath(io_mod.getIo(), "dest-fallback");

    const pack_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "pack");
    defer alloc.free(pack_dir);
    const parsed_dest = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest-parsed");
    defer alloc.free(parsed_dest);
    const fallback_dest = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest-fallback");
    defer alloc.free(fallback_dest);

    var parsed_result = try installFromSource(alloc, parsed_dest, pack_dir, "parsed-root");
    defer parsed_result.deinit(alloc);
    var fallback_result = try installFromSource(alloc, fallback_dest, pack_dir, "pack");
    defer fallback_result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), parsed_result.installed.items.len);
    try std.testing.expectEqualStrings("parsed-root", parsed_result.installed.items[0]);
    try std.testing.expectEqual(@as(usize, 1), fallback_result.installed.items.len);
    try std.testing.expectEqualStrings("parsed-root", fallback_result.installed.items[0]);
}

test "installFromSource returns empty result when filter matches no skills" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTempFile(&tmp, "pack/SKILL.md", "---\nname: parsed-root\ndescription: root\n---\n\nbody\n");
    try writeTempFile(&tmp, "pack/review/SKILL.md", "---\nname: review\ndescription: nested\n---\n\nbody\n");
    try tmp.dir.createDirPath(io_mod.getIo(), "dest");

    const pack_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "pack");
    defer alloc.free(pack_dir);
    const dest_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(dest_dir);

    var result = try installFromSource(alloc, dest_dir, pack_dir, "missing");
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 0), result.installed.items.len);
}

test "installFromSource installs nested skills and preserves nested assets" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const skill_content = "---\nname: parsed-review\ndescription: |\n  nested review\n  instructions\n---\n\nbody\n";
    try writeTempFile(&tmp, "pack/review/SKILL.md", skill_content);
    try writeTempFile(&tmp, "pack/review/assets/data.txt", "nested asset\n");
    try tmp.dir.createDirPath(io_mod.getIo(), "dest");

    const pack_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "pack");
    defer alloc.free(pack_dir);
    const dest_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(dest_dir);

    var result = try installFromSource(alloc, dest_dir, pack_dir, null);
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), result.installed.items.len);
    try std.testing.expectEqualStrings("parsed-review", result.installed.items[0]);

    const asset_path = try std.Io.Dir.path.join(alloc, &.{ dest_dir, "review", "assets", "data.txt" });
    defer alloc.free(asset_path);
    const asset = try readAbsoluteFile(alloc, asset_path, 1024);
    defer alloc.free(asset);
    try std.testing.expectEqualStrings("nested asset\n", asset);

    const installed_path = try std.Io.Dir.path.join(alloc, &.{ dest_dir, "review", "SKILL.md" });
    defer alloc.free(installed_path);
    const installed = try readAbsoluteFile(alloc, installed_path, 1024);
    defer alloc.free(installed);
    try std.testing.expectEqualStrings(skill_content, installed);
}

test "installFromSource copies root and nested skill bodies beyond the former copy cap" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeLargeTempSkill(&tmp, "pack/SKILL.md", "large-root");
    try writeLargeTempSkill(&tmp, "pack/nested/SKILL.md", "large-nested");
    try tmp.dir.createDirPath(io_mod.getIo(), "dest");

    const pack_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "pack");
    defer alloc.free(pack_dir);
    const dest_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(dest_dir);

    var result = try installFromSource(alloc, dest_dir, pack_dir, null);
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), result.installed.items.len);
    try std.testing.expectEqualStrings("large-root", result.installed.items[0]);
    try std.testing.expectEqualStrings("large-nested", result.installed.items[1]);

    const root_path = try std.Io.Dir.path.join(alloc, &.{ dest_dir, "pack", "SKILL.md" });
    defer alloc.free(root_path);
    const nested_path = try std.Io.Dir.path.join(alloc, &.{ dest_dir, "nested", "SKILL.md" });
    defer alloc.free(nested_path);
    const root_content = try readAbsoluteFile(alloc, root_path, 5 * 1024 * 1024);
    defer alloc.free(root_content);
    const nested_content = try readAbsoluteFile(alloc, nested_path, 5 * 1024 * 1024);
    defer alloc.free(nested_content);
    try std.testing.expect(std.mem.endsWith(u8, root_content, "LARGE_SKILL_TAIL\n"));
    try std.testing.expect(std.mem.endsWith(u8, nested_content, "LARGE_SKILL_TAIL\n"));
}

test "installFromSource skips a symlinked root skill and installs a valid nested neighbor" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTempFile(&tmp, "outside/SKILL.md", "---\nname: outside\ndescription: outside root\n---\n\nbody\n");
    try writeTempFile(&tmp, "pack/valid/SKILL.md", "---\nname: valid\ndescription: valid nested skill\n---\n\nbody\n");
    tmp.dir.symLink(std.testing.io, "../outside/SKILL.md", "pack/SKILL.md", .{ .is_directory = false }) catch |err| {
        if (err == error.AccessDenied or err == error.FileSystem) return error.SkipZigTest;
        return err;
    };
    try tmp.dir.createDirPath(io_mod.getIo(), "dest");

    const pack_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "pack");
    defer alloc.free(pack_dir);
    const dest_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(dest_dir);

    var result = try installFromSource(alloc, dest_dir, pack_dir, null);
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), result.installed.items.len);
    try std.testing.expectEqualStrings("valid", result.installed.items[0]);

    const root_path = try std.Io.Dir.path.join(alloc, &.{ dest_dir, "pack", "SKILL.md" });
    defer alloc.free(root_path);
    const nested_path = try std.Io.Dir.path.join(alloc, &.{ dest_dir, "valid", "SKILL.md" });
    defer alloc.free(nested_path);
    try expectNoAbsoluteFile(root_path);
    const nested = try readAbsoluteFile(alloc, nested_path, 1024);
    defer alloc.free(nested);
    try std.testing.expect(std.mem.find(u8, nested, "valid nested skill") != null);
}

test "installFromSource skips an unsafe root destination and installs a valid nested skill" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTempFile(&tmp, "bad\\root/SKILL.md", "# Root\n\nbody\n");
    try writeTempFile(&tmp, "bad\\root/valid/SKILL.md", "---\nname: valid\ndescription: valid nested skill\n---\n\nbody\n");
    try tmp.dir.createDirPath(io_mod.getIo(), "dest");

    const source_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "bad\\root");
    defer alloc.free(source_dir);
    const dest_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(dest_dir);

    var result = try installFromSource(alloc, dest_dir, source_dir, null);
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), result.installed.items.len);
    try std.testing.expectEqualStrings("valid", result.installed.items[0]);
}

test "installFromSource skips an unsafe nested destination and installs a valid sibling" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTempFile(&tmp, "pack/bad\\nested/SKILL.md", "---\nname: nested\ndescription: invalid destination\n---\n\nbody\n");
    try writeTempFile(&tmp, "pack/valid/SKILL.md", "---\nname: valid\ndescription: valid sibling\n---\n\nbody\n");
    try tmp.dir.createDirPath(io_mod.getIo(), "dest");

    const pack_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "pack");
    defer alloc.free(pack_dir);
    const dest_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(dest_dir);

    var result = try installFromSource(alloc, dest_dir, pack_dir, null);
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), result.installed.items.len);
    try std.testing.expectEqualStrings("valid", result.installed.items[0]);
}

test "installFromDirectory propagates root and nested metadata operational failures" {
    const alloc = std.testing.allocator;
    const FailReader = struct {
        fn canceled(_: Allocator, _: *std.Io.File) InstallMetadataReadError!?[]u8 {
            return error.Canceled;
        }

        fn systemResources(_: Allocator, _: *std.Io.File) InstallMetadataReadError!?[]u8 {
            return error.SystemResources;
        }
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(&tmp, "root-pack/SKILL.md", "---\nname: root\n---\nbody\n");
    try writeTempFile(&tmp, "nested-pack/nested/SKILL.md", "---\nname: nested\n---\nbody\n");
    try tmp.dir.createDirPath(io_mod.getIo(), "root-dest");
    try tmp.dir.createDirPath(io_mod.getIo(), "nested-dest");

    const root_pack = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "root-pack");
    defer alloc.free(root_pack);
    const nested_pack = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "nested-pack");
    defer alloc.free(nested_pack);
    const root_dest = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "root-dest");
    defer alloc.free(root_dest);
    const nested_dest = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "nested-dest");
    defer alloc.free(nested_dest);

    try std.testing.expectError(
        error.Canceled,
        installFromDirectoryWithMetadataReader(
            alloc,
            root_dest,
            root_pack,
            "root-pack",
            null,
            FailReader.canceled,
        ),
    );
    try std.testing.expectError(
        error.SystemResources,
        installFromDirectoryWithMetadataReader(
            alloc,
            nested_dest,
            nested_pack,
            "nested-pack",
            null,
            FailReader.systemResources,
        ),
    );
}

test "installFromDirectory propagates nested metadata allocation failures" {
    const backing = testing_allocator.no_resize;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTempFile(&tmp, "pack/nested/SKILL.md", "---\nname: nested\ndescription: nested skill\n---\n\nbody\n");
    try tmp.dir.createDirPath(io_mod.getIo(), "dest");

    const pack_dir = try io_mod.dirRealpathAlloc(backing, tmp.dir, "pack");
    defer backing.free(pack_dir);
    const dest_dir = try io_mod.dirRealpathAlloc(backing, tmp.dir, "dest");
    defer backing.free(dest_dir);

    var counting = std.testing.FailingAllocator.init(backing, .{});
    var counted = try installFromDirectory(counting.allocator(), dest_dir, pack_dir, "pack", null);
    counted.deinit(counting.allocator());
    try std.testing.expectEqual(counting.allocated_bytes, counting.freed_bytes);

    for (0..counting.alloc_index) |fail_index| {
        var failing = std.testing.FailingAllocator.init(backing, .{ .fail_index = fail_index });
        if (installFromDirectory(failing.allocator(), dest_dir, pack_dir, "pack", null)) |result| {
            var owned = result;
            owned.deinit(failing.allocator());
            try std.testing.expect(!failing.has_induced_failure);
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "cloneUrlForSource preserves clone urls and expands owner repo shorthand" {
    const alloc = std.testing.allocator;

    const http_url = try cloneUrlForSource(alloc, "https://github.com/vercel-labs/agent-skills.git");
    defer alloc.free(http_url);
    const ssh_url = try cloneUrlForSource(alloc, "git@github.com:vercel-labs/agent-skills.git");
    defer alloc.free(ssh_url);
    const shorthand_url = try cloneUrlForSource(alloc, "vercel-labs/agent-skills");
    defer alloc.free(shorthand_url);

    try std.testing.expectEqualStrings("https://github.com/vercel-labs/agent-skills.git", http_url);
    try std.testing.expectEqualStrings("git@github.com:vercel-labs/agent-skills.git", ssh_url);
    try std.testing.expectEqualStrings("https://github.com/vercel-labs/agent-skills.git", shorthand_url);
}

test "install_skill clone output drain consumes stdout and stderr" {
    const script =
        "i=0; " ++
        "while [ $i -lt 4096 ]; do " ++
        "printf 'stdout-line-%04d\\n' \"$i\"; " ++
        "printf 'stderr-line-%04d\\n' \"$i\" >&2; " ++
        "i=$((i + 1)); " ++
        "done";
    const argv = [_][]const u8{ "/bin/sh", "-c", script };
    var child = try std.process.spawn(io_mod.getIo(), .{
        .argv = &argv,
        .stderr = .pipe,
        .stdout = .pipe,
    });

    var child_needs_cleanup = true;
    errdefer if (child_needs_cleanup) child.kill(io_mod.getIo());

    try drainCloneOutput(std.testing.allocator, &child, .{});
    const term = try child.wait(io_mod.getIo());
    child_needs_cleanup = false;

    switch (term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        else => return error.TestExpectedEqual,
    }
}

test "a held clone stops at its cancel and at its deadline, between reads" {
    // Each clone holds its pipes open for 5 s and writes nothing. A drain
    // that does not look at its stop between reads reads to the clone's end
    // and returns no error, so the test fails then, in 5 s, instead of
    // hanging.
    const io = io_mod.getIo();
    const argv = [_][]const u8{ "/bin/sh", "-c", "exec sleep 5" };

    var cancel = std.atomic.Value(bool).init(true);
    var cancelled = try std.process.spawn(io, .{ .argv = &argv, .stdin = .ignore, .stderr = .pipe, .stdout = .pipe });
    defer cancelled.kill(io);
    try std.testing.expectError(error.Canceled, drainCloneOutput(std.testing.allocator, &cancelled, .{ .cancel = &cancel }));

    var timed_out = try std.process.spawn(io, .{ .argv = &argv, .stdin = .ignore, .stderr = .pipe, .stdout = .pipe });
    defer timed_out.kill(io);
    try std.testing.expectError(error.SkillInstallTimedOut, drainCloneOutput(std.testing.allocator, &timed_out, .{ .deadline_ms = io_mod.awakeMilliTimestamp() }));
}

/// What `process_group.test_before_kill` saw: whether it ran, and whether the
/// process door still listed the child it was about to kill.
var clone_kill_seen: std.atomic.Value(bool) = .init(false);
var clone_listed_at_kill: std.atomic.Value(bool) = .init(false);

fn recordCloneListedAtKill(pid: std.posix.pid_t) void {
    clone_listed_at_kill.store(process_group.stopOfListedForTest(pid) != null, .seq_cst);
    clone_kill_seen.store(true, .seq_cst);
}

test "a clone whose output fails to read is killed while it is still listed at the process door" {
    clone_kill_seen.store(false, .seq_cst);
    clone_listed_at_kill.store(false, .seq_cst);
    process_group.test_before_kill = recordCloneListedAtKill;
    defer process_group.test_before_kill = null;
    // No byte of the output fits, so the read fails while the clone runs.
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, runClone(failing.allocator(), &.{ "/bin/sh", "-c", "printf x; exec sleep 30" }, .{}));
    try std.testing.expect(clone_kill_seen.load(.seq_cst));
    try std.testing.expect(clone_listed_at_kill.load(.seq_cst));
}

test "normalizeInstallRequest rejects blank input" {
    try std.testing.expectError(error.InvalidSkillInstallSource, normalizeInstallRequest(std.testing.allocator, " \t\r\n", null));
}

test "normalizeInstallRequest parses npx skills add with skill value" {
    var request = try normalizeInstallRequest(std.testing.allocator, "npx skills add vercel-labs/agent-skills --skill review -g -y", null);
    defer request.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("vercel-labs/agent-skills", request.source);
    try std.testing.expectEqualStrings("review", request.filter.?);
}

test "normalizeInstallRequest parses bunx skills add with skill equals" {
    var request = try normalizeInstallRequest(std.testing.allocator, "bunx skills add vercel-labs/agent-skills --skill=review --yes", null);
    defer request.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("vercel-labs/agent-skills", request.source);
    try std.testing.expectEqualStrings("review", request.filter.?);
}

test "normalizeInstallRequest parses owner repo skill shorthand" {
    var request = try normalizeInstallRequest(std.testing.allocator, "vercel-labs/agent-skills@vercel-react-best-practices", null);
    defer request.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("vercel-labs/agent-skills", request.source);
    try std.testing.expectEqualStrings("vercel-react-best-practices", request.filter.?);
}

test "normalizeInstallRequest parses skills dot sh urls" {
    var request = try normalizeInstallRequest(std.testing.allocator, "https://skills.sh/vercel-labs/agent-skills/vercel-react-best-practices", null);
    defer request.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("vercel-labs/agent-skills", request.source);
    try std.testing.expectEqualStrings("vercel-react-best-practices", request.filter.?);
}

test "normalizeInstallRequest rejects conflicting filters" {
    try std.testing.expectError(
        error.ConflictingSkillInstallFilter,
        normalizeInstallRequest(std.testing.allocator, "npx skills add vercel-labs/agent-skills@inline --skill command", "explicit"),
    );
}

test "normalizeInstallRequest ignores empty filters and allows identical duplicates" {
    var request = try normalizeInstallRequest(std.testing.allocator, "npx skills add vercel-labs/agent-skills@same --skill=", "same");
    defer request.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("vercel-labs/agent-skills", request.source);
    try std.testing.expectEqualStrings("same", request.filter.?);
}

test "looksLikeInstallCommand trims and rejects non npx bunx commands" {
    try std.testing.expect(looksLikeInstallCommand(" \n\tnpx skills add vercel-labs/agent-skills\r\n"));
    try std.testing.expect(looksLikeInstallCommand("bunx skills add vercel-labs/agent-skills"));
    try std.testing.expect(!looksLikeInstallCommand("pnpm dlx skills add vercel-labs/agent-skills"));
    try std.testing.expect(!looksLikeInstallCommand("npx skills list"));
}

test "skill source: normalizeInstallRequest preserves explicit local paths" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{
        "./skills.sh/a/b",
        "/tmp/skills.sh/a/b",
        "./owner/repo@s",
    };
    for (cases) |raw| {
        var req = try normalizeInstallRequest(alloc, raw, null);
        defer req.deinit(alloc);
        try std.testing.expectEqualStrings(raw, req.source);
        try std.testing.expectEqual(@as(?[]const u8, null), req.filter);
    }
}

test "skill source: normalizeInstallRequest anchors skills.sh host and rejects invalid paths" {
    const alloc = std.testing.allocator;
    const unchanged = [_][]const u8{
        "https://evil.com/skills.sh/a/b",
        "evil-skills.sh/a/b",
        "foo/skills.sh/a/b",
    };
    for (unchanged) |raw| {
        var req = try normalizeInstallRequest(alloc, raw, null);
        defer req.deinit(alloc);
        try std.testing.expectEqualStrings(raw, req.source);
        try std.testing.expectEqual(@as(?[]const u8, null), req.filter);
    }

    {
        var req = try normalizeInstallRequest(alloc, "https://skills.sh/a/b/", null);
        defer req.deinit(alloc);
        try std.testing.expectEqualStrings("a/b", req.source);
        try std.testing.expectEqual(@as(?[]const u8, null), req.filter);
    }
    {
        var req = try normalizeInstallRequest(alloc, "http://skills.sh/a/b/c", null);
        defer req.deinit(alloc);
        try std.testing.expectEqualStrings("a/b", req.source);
        try std.testing.expectEqualStrings("c", req.filter.?);
    }

    const rejected = [_][]const u8{
        "https://skills.sh//etc/passwd",
        "skills.sh/a//b",
        "skills.sh/../a",
        "skills.sh/./a",
        "skills.sh/a/..",
        "skills.sh/~/repo",
        "skills.sh/a/b/c/d",
        "git@foo\x00:bar",
        "./owner/repo\x00x",
        "https://skills.sh/git@host:a/b",
        "https://skills.sh/git@foo\x00:a/b",
        "https://skills.sh/http:/a",
        "https://skills.sh/a\\b/c",
    };
    for (rejected) |raw| {
        if (normalizeInstallRequest(alloc, raw, null)) |req| {
            var owned = req;
            owned.deinit(alloc);
            return error.TestExpectedError;
        } else |err| {
            try std.testing.expectEqual(@as(anyerror, error.InvalidSkillInstallSource), @as(anyerror, err));
        }
    }
}

test "skill source: cloneUrlForSource handles http prefixes and validates scp syntax" {
    const alloc = std.testing.allocator;
    const valid = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "httpfoo/bar", .expected = "https://github.com/httpfoo/bar.git" },
        .{ .input = "http://127.0.0.1:8080/pack.git", .expected = "http://127.0.0.1:8080/pack.git" },
        .{ .input = "https://example.com/a/b", .expected = "https://example.com/a/b" },
        .{ .input = "git@github.com:o/r", .expected = "git@github.com:o/r" },
    };
    for (valid) |case| {
        const url = try cloneUrlForSource(alloc, case.input);
        defer alloc.free(url);
        try std.testing.expectEqualStrings(case.expected, url);
    }

    const rejected = [_][]const u8{
        "git@foo",
        "git@:r",
        "git@h:",
        "git@a/b:c",
        "git@foo\x00:bar",
        "https://example.com\x00/a",
    };
    for (rejected) |input| {
        if (cloneUrlForSource(alloc, input)) |url| {
            alloc.free(url);
            return error.TestExpectedError;
        } else |err| {
            try std.testing.expectEqual(@as(anyerror, error.InvalidSkillInstallSource), @as(anyerror, err));
        }
    }
}

test "skill source: installFromSource fails on missing explicit local paths without running git" {
    const builtin = @import("builtin");
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi or !builtin.link_libc) return error.SkipZigTest;
    const profile_paths = @import("../core/shared/profile_paths.zig");
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "bin");
    try tmp.dir.createDirPath(io, "dest");
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.createDirPath(io, "cwd");

    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const bin_dir = try std.Io.Dir.path.join(alloc, &.{ root, "bin" });
    defer alloc.free(bin_dir);
    const dest_dir = try std.Io.Dir.path.join(alloc, &.{ root, "dest" });
    defer alloc.free(dest_dir);
    const home_dir = try std.Io.Dir.path.join(alloc, &.{ root, "home" });
    defer alloc.free(home_dir);
    const cwd_dir = try std.Io.Dir.path.join(alloc, &.{ root, "cwd" });
    defer alloc.free(cwd_dir);
    const cwd_dir_z = try alloc.dupeSentinel(u8, cwd_dir, 0);
    defer alloc.free(cwd_dir_z);
    const git_marker = try std.Io.Dir.path.join(alloc, &.{ root, "git-called" });
    defer alloc.free(git_marker);

    const script = try alloc.print("#!/bin/sh\nprintf called > '{s}'\nexit 1\n", .{git_marker});
    defer alloc.free(script);
    try tmp.dir.writeFile(io, .{
        .sub_path = "bin/git",
        .data = script,
        .flags = .{ .permissions = .fromMode(0o755) },
    });

    const orig_cwd = try io_mod.realpathAlloc(alloc, ".");
    defer alloc.free(orig_cwd);
    const orig_cwd_z = try alloc.dupeSentinel(u8, orig_cwd, 0);
    defer alloc.free(orig_cwd_z);
    if (std.c.chdir(cwd_dir_z.ptr) != 0) return error.Unexpected;
    defer _ = std.c.chdir(orig_cwd_z.ptr);

    profile_paths.resetFxHomeForTest();
    defer profile_paths.resetFxHomeForTest();

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("PATH", bin_dir);
    try env_map.put("HOME", home_dir);
    io_mod.setEnvironMap(&env_map);
    defer io_mod.resetEnvironForTest();

    const missing_sources = [_][]const u8{
        "./missing",
        "/nonexistent-skill-path",
        "~/missing",
    };
    for (missing_sources) |source| {
        if (installFromSource(alloc, dest_dir, source, null)) |installed| {
            var owned = installed;
            owned.deinit(alloc);
            return error.TestExpectedError;
        } else |err| {
            // Missing explicit local path must fail without invoking git (checked below).
            try std.testing.expectEqual(@as(anyerror, error.FileNotFound), @as(anyerror, err));
        }
        try expectNoAbsoluteFile(git_marker);
    }

    // With both HOME and FX_HOME unset, a home-relative source is rejected cleanly.
    _ = env_map.swapRemove("HOME");
    profile_paths.resetFxHomeForTest();
    if (installFromSource(alloc, dest_dir, "~/pack", null)) |installed| {
        var owned = installed;
        owned.deinit(alloc);
        return error.TestExpectedError;
    } else |err| {
        try std.testing.expectEqual(@as(anyerror, error.InvalidSkillInstallSource), @as(anyerror, err));
    }
    try expectNoAbsoluteFile(git_marker);
}

test "skill source: isExplicitLocalPath matches only explicit local prefixes" {
    const local_cases = [_][]const u8{
        ".",
        "..",
        "./",
        "./pack",
        "../",
        "../pack",
        "/",
        "/opt/skills/pack",
        "~",
        "~/",
        "~/pack",
    };
    for (local_cases) |input| {
        try std.testing.expect(isExplicitLocalPath(input));
    }

    const non_local_cases = [_][]const u8{
        "",
        "pack",
        "owner/repo",
        "owner/repo@review",
        ".hidden",
        "..pack",
        "~other/pack",
        ".\\pack",
        "..\\pack",
        "https://example.com/owner/repo",
        "http://127.0.0.1:8080/pack.git",
        "skills.sh/owner/repo",
        "git@github.com:owner/repo.git",
        "file:///opt/skills/pack",
    };
    for (non_local_cases) |input| {
        try std.testing.expect(!isExplicitLocalPath(input));
    }
}

test "skill source: resolveInstallDirectory expands home and requires HOME or FX_HOME" {
    const profile_paths = @import("../core/shared/profile_paths.zig");
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(&tmp, "home/pack/SKILL.md", "---\nname: home-pack\ndescription: home skill\n---\n\nbody\n");
    try tmp.dir.createDirPath(io, "dest");

    const home_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_dir);
    const pack_dir = try std.Io.Dir.path.join(alloc, &.{ home_dir, "pack" });
    defer alloc.free(pack_dir);
    const dest_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(dest_dir);

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HOME", home_dir);
    io_mod.setEnvironMap(&env_map);
    defer io_mod.resetEnvironForTest();
    profile_paths.resetFxHomeForTest();
    defer profile_paths.resetFxHomeForTest();

    const resolved_home = try resolveInstallDirectory(alloc, "~");
    defer alloc.free(resolved_home);
    try std.testing.expectEqualStrings(home_dir, resolved_home);

    const resolved_pack = try resolveInstallDirectory(alloc, "~/pack");
    defer alloc.free(resolved_pack);
    try std.testing.expectEqualStrings(pack_dir, resolved_pack);

    var installed = try installFromSource(alloc, dest_dir, "~/pack", null);
    defer installed.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), installed.installed.items.len);
    try std.testing.expectEqualStrings("home-pack", installed.installed.items[0]);

    _ = env_map.swapRemove("HOME");
    _ = env_map.swapRemove("FX_HOME");
    profile_paths.resetFxHomeForTest();
    try std.testing.expectError(error.InvalidSkillInstallSource, resolveInstallDirectory(alloc, "~"));
    try std.testing.expectError(error.InvalidSkillInstallSource, resolveInstallDirectory(alloc, "~/pack"));
}

test "skill source: classification and clone urls keep their laws on seeded random inputs" {
    const alloc = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0x6b2d49a1c3e50719);
    const random = prng.random();
    const tokens = [_][]const u8{
        "npx skills add ",
        "bunx skills add ",
        "--skill ",
        "--skill=",
        "-g ",
        "-y ",
        "./",
        "../",
        ".",
        "..",
        "/",
        "//",
        "~",
        "~/",
        "~user/",
        "https://",
        "http://",
        "http",
        "https://skills.sh/",
        "http://skills.sh/",
        "skills.sh/",
        "other-skills.sh/",
        "git@",
        "github.com",
        "example.com",
        "owner",
        "repo",
        "review",
        "@",
        ":",
        "-",
        " ",
        "\t",
        "\n",
    };

    var buf: [skill_install_source_buffer_bytes]u8 = undefined;
    for (0..10_000) |i| {
        const len: usize = if (i % 4 == 0) blk: {
            const n = random.uintAtMost(usize, 96);
            random.bytes(buf[0..n]);
            break :blk n;
        } else blk: {
            var pos: usize = 0;
            const count = random.uintAtMost(usize, 8);
            for (0..count) |_| {
                const tok = tokens[random.uintLessThan(usize, tokens.len)];
                if (pos + tok.len > buf.len) break;
                @memcpy(buf[pos..][0..tok.len], tok);
                pos += tok.len;
            }
            break :blk pos;
        };

        var req = normalizeInstallRequest(alloc, buf[0..len], null) catch continue;
        defer req.deinit(alloc);

        switch (req.kind) {
            .local => try std.testing.expect(isExplicitLocalPath(req.source)),
            .remote => {
                try std.testing.expect(!isExplicitLocalPath(req.source));
                const clone_url = cloneUrlForSource(alloc, req.source) catch continue;
                defer alloc.free(clone_url);
                if (std.mem.startsWith(u8, clone_url, "http://") or std.mem.startsWith(u8, clone_url, "https://")) {
                    continue;
                }
                try std.testing.expect(std.mem.startsWith(u8, clone_url, "git@"));
                const rest = clone_url[4..];
                const colon = std.mem.findScalar(u8, rest, ':') orelse return error.TestUnexpectedResult;
                try std.testing.expect(colon > 0);
                try std.testing.expect(std.mem.findScalar(u8, rest[0..colon], '/') == null);
                try std.testing.expect(colon + 1 < rest.len);
            },
        }
    }
}

/// The most bytes of an input that `fuzzSkillInstallSource` reads. A saved input past it
/// reads as empty.
const skill_install_source_buffer_bytes = 512;

fn fuzzSkillInstallSource(_: void, smith: *std.testing.Smith) !void {
    var buffer: [skill_install_source_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const input = buffer[0..len];

    var req = normalizeInstallRequest(std.testing.allocator, input, null) catch |err| switch (err) {
        error.InvalidSkillInstallSource, error.ConflictingSkillInstallFilter => return,
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer req.deinit(std.testing.allocator);

    if (req.kind == .remote) {
        const clone_url = cloneUrlForSource(std.testing.allocator, req.source) catch |err| switch (err) {
            error.InvalidSkillInstallSource => return,
            error.OutOfMemory => return error.OutOfMemory,
        };
        std.testing.allocator.free(clone_url);
    }
}

test "skill install source parses or is refused on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzSkillInstallSource, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            " \t\r\n",
            ".",
            "..",
            "./pack",
            "../pack",
            "/opt/skills/pack",
            "~",
            "~/",
            "~/pack",
            "~other/pack",
            "./skills.sh/a/b",
            "/tmp/skills.sh/a/b",
            "./owner/repo@review",
            "owner/repo",
            "owner/repo@review",
            "https://example.com/owner/repo.git",
            "http://127.0.0.1:8080/pack.git",
            "httpfoo",
            "httpfoo/bar",
            "https://skills.sh/owner/repo",
            "https://skills.sh/owner/repo/",
            "https://skills.sh/owner/repo/review",
            "http://skills.sh/owner/repo/review",
            "skills.sh/owner/repo",
            "https://skills.sh//opt/pack",
            "skills.sh/a//b",
            "skills.sh/../a",
            "skills.sh/./a",
            "skills.sh/a/..",
            "skills.sh/~/repo",
            "skills.sh/-o/repo",
            "skills.sh/a/b/c/d",
            "https://other.example/skills.sh/a/b",
            "git@github.com:owner/repo.git",
            "git@foo",
            "git@:repo",
            "git@host:",
            "git@a/b:c",
            "git@foo\x00:bar",
            "./owner/repo\x00x",
            "https://skills.sh/git@host:a/b",
            "https://skills.sh/git@foo\x00:a/b",
            "https://skills.sh/http:/a",
            "https://skills.sh/a\\b/c",
            "https://example.com\x00/a",
            "npx skills add owner/repo --skill review -g -y",
            "bunx skills add ./skills.sh/a/b --skill=review",
            "npx skills add https://skills.sh/owner/repo/review",
        }) ++ @import("fuzz_corpus").skill_install_source.*),
    });
}

test "every saved input of the skill_install_source fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").skill_install_source, skill_install_source_buffer_bytes);
}

test "installFromDirectory refuses a FIFO SKILL.md at once instead of waiting for a writer" {
    const builtin = @import("builtin");
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "pack");
    try tmp.dir.createDirPath(io_mod.getIo(), "dest");
    const pack_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "pack");
    defer alloc.free(pack_dir);
    const dest_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(dest_dir);
    const fifo = try std.Io.Dir.path.joinZ(alloc, &.{ pack_dir, "SKILL.md" });
    defer alloc.free(fifo);
    try testing_fifo.makeFifo(fifo.ptr);

    var guard: testing_fifo.WriterGuard = .{};
    try guard.start(fifo.ptr);
    defer guard.finish();

    var result = try installFromDirectory(alloc, dest_dir, pack_dir, "pack", null);
    defer result.deinit(alloc);
    if (guard.fired.load(.seq_cst)) return error.FifoOpenBlocked;
    try std.testing.expectEqual(@as(usize, 0), result.installed.items.len);
}

test "installFromDirectory installs root skill using fallback when no frontmatter name exists" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTempFile(&tmp, "pack/SKILL.md", "# Untitled\n\nbody\n");
    try tmp.dir.createDirPath(io_mod.getIo(), "dest");

    const pack_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "pack");
    defer alloc.free(pack_dir);
    const dest_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(dest_dir);

    var result = try installFromSource(alloc, dest_dir, pack_dir, null);
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), result.installed.items.len);
    try std.testing.expectEqualStrings("pack", result.installed.items[0]);

    const installed_path = try std.Io.Dir.path.join(alloc, &.{ dest_dir, "pack", "SKILL.md" });
    defer alloc.free(installed_path);
    const content = try readAbsoluteFile(alloc, installed_path, 1024 * 1024);
    defer alloc.free(content);
    try std.testing.expectEqualStrings("# Untitled\n\nbody\n", content);
}

/// A local install on its own task, which copies under `mutex`.
const CopyWaitInstall = struct {
    alloc: Allocator,
    dest_dir: []const u8,
    pack_dir: []const u8,
    mutex: *std.Io.Mutex,
    ended: std.Io.Event = .unset,
    result: anyerror!InstallResult = error.NotRun,

    fn run(self: *CopyWaitInstall) void {
        defer self.ended.set(io_mod.getIo());
        self.result = installFromSourceStoppable(self.alloc, self.dest_dir, self.pack_dir, null, .{ .copy_mutex = self.mutex });
    }
};

test "one install at a time copies into the skills folder" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(&tmp, "pack/SKILL.md", "# Untitled\n\nbody\n");
    try tmp.dir.createDirPath(io, "dest");
    const pack_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "pack");
    defer alloc.free(pack_dir);
    const dest_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(dest_dir);

    // Another install copies now.
    var mutex: std.Io.Mutex = .init;
    mutex.lockUncancelable(io);
    var copying = true;
    var install: CopyWaitInstall = .{ .alloc = alloc, .dest_dir = dest_dir, .pack_dir = pack_dir, .mutex = &mutex };
    var future = try io.concurrent(CopyWaitInstall.run, .{&install});
    defer {
        if (copying) mutex.unlock(io);
        future.await(io);
        if (install.result) |*result| result.deinit(alloc) else |_| {}
    }

    // It waits for that copy to end. Without the mutex it would copy now,
    // and end within the wait.
    try std.testing.expectError(error.Timeout, install.ended.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(300), .clock = .awake } }));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "dest/pack/SKILL.md", .{}));

    mutex.unlock(io);
    copying = false;
    install.ended.waitUncancelable(io);
    const result = try install.result;
    try std.testing.expectEqual(@as(usize, 1), result.installed.items.len);
    try tmp.dir.access(io, "dest/pack/SKILL.md", .{});
}

test "installFromDirectory filters root skill by parsed or fallback name" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTempFile(&tmp, "pack/SKILL.md", "---\nname: parsed-root\ndescription: root\n---\n\nbody\n");
    try tmp.dir.createDirPath(io_mod.getIo(), "dest-parsed");
    try tmp.dir.createDirPath(io_mod.getIo(), "dest-fallback");

    const pack_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "pack");
    defer alloc.free(pack_dir);
    const parsed_dest = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest-parsed");
    defer alloc.free(parsed_dest);
    const fallback_dest = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest-fallback");
    defer alloc.free(fallback_dest);

    var parsed_result = try installFromDirectory(alloc, parsed_dest, pack_dir, "fallback-root", "parsed-root");
    defer parsed_result.deinit(alloc);
    var fallback_result = try installFromDirectory(alloc, fallback_dest, pack_dir, "fallback-root", "fallback-root");
    defer fallback_result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), parsed_result.installed.items.len);
    try std.testing.expectEqualStrings("parsed-root", parsed_result.installed.items[0]);
    try std.testing.expectEqual(@as(usize, 1), fallback_result.installed.items.len);
    try std.testing.expectEqualStrings("parsed-root", fallback_result.installed.items[0]);
}

test "installFromDirectory returns empty result when no skills match filter" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTempFile(&tmp, "pack/SKILL.md", "---\nname: root-skill\ndescription: root\n---\n\nbody\n");
    try writeTempFile(&tmp, "pack/nested/SKILL.md", "---\nname: nested-skill\ndescription: nested\n---\n\nbody\n");
    try tmp.dir.createDirPath(io_mod.getIo(), "dest");

    const pack_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "pack");
    defer alloc.free(pack_dir);
    const dest_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(dest_dir);

    var result = try installFromDirectory(alloc, dest_dir, pack_dir, "fallback-root", "missing");
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 0), result.installed.items.len);
}

test "installFromDirectory installs nested skills with parent destination and parsed result name" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTempFile(&tmp, "pack/review/SKILL.md", "---\nname: parsed-review\ndescription: nested\n---\n\nbody\n");
    try tmp.dir.createDirPath(io_mod.getIo(), "dest");

    const pack_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "pack");
    defer alloc.free(pack_dir);
    const dest_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(dest_dir);

    var result = try installFromDirectory(alloc, dest_dir, pack_dir, "pack", null);
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), result.installed.items.len);
    try std.testing.expectEqualStrings("parsed-review", result.installed.items[0]);

    const installed_path = try std.Io.Dir.path.join(alloc, &.{ dest_dir, "review", "SKILL.md" });
    defer alloc.free(installed_path);
    const content = try readAbsoluteFile(alloc, installed_path, 1024 * 1024);
    defer alloc.free(content);
    try std.testing.expect(std.mem.find(u8, content, "name: parsed-review") != null);
}

test "copySkillDir preserves nested assets and skips git entries" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTempFile(&tmp, "src/SKILL.md", "---\nname: copied\ndescription: copied\n---\n\nbody\n");
    try writeTempFile(&tmp, "src/assets/data.txt", "hello\n");
    try writeTempFile(&tmp, "src/.git/config", "secret\n");
    try writeTempFile(&tmp, "src/.github/workflows/test.yml", "skip\n");
    try tmp.dir.createDirPath(io_mod.getIo(), "dest");

    const src_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "src");
    defer alloc.free(src_dir);
    const dest_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(dest_dir);

    try copySkillDir(alloc, src_dir, dest_dir, "copied");

    const asset_path = try std.Io.Dir.path.join(alloc, &.{ dest_dir, "copied", "assets", "data.txt" });
    defer alloc.free(asset_path);
    const asset = try readAbsoluteFile(alloc, asset_path, 1024);
    defer alloc.free(asset);
    try std.testing.expectEqualStrings("hello\n", asset);

    const git_path = try std.Io.Dir.path.join(alloc, &.{ dest_dir, "copied", ".git", "config" });
    defer alloc.free(git_path);
    const github_path = try std.Io.Dir.path.join(alloc, &.{ dest_dir, "copied", ".github", "workflows", "test.yml" });
    defer alloc.free(github_path);
    try expectNoAbsoluteFile(git_path);
    try expectNoAbsoluteFile(github_path);
}

test "copySkillDir rejects invalid managed destination names" {
    try std.testing.expectError(error.InvalidSkillName, copySkillDir(std.testing.allocator, "/unused-source", "/unused-dest", "nested/name"));
}

const StaticSkill = struct {
    name: []const u8,
    info: skill_commands.SkillInfo,
};

const StaticSkillCtx = struct {
    skills: []const StaticSkill,
};

fn findStaticSkill(ctx: *anyopaque, name: []const u8) ?skill_commands.SkillInfo {
    const static_ctx: *StaticSkillCtx = @ptrCast(@alignCast(ctx));
    for (static_ctx.skills) |skill| {
        if (std.mem.eql(u8, skill.name, name)) return skill.info;
    }
    return null;
}

fn staticCommandRequest(skills_dir: []const u8, static_ctx: *StaticSkillCtx) CommandRequest {
    return .{
        .skills_dir = skills_dir,
        .find_ctx = @ptrCast(static_ctx),
        .find_skill = findStaticSkill,
    };
}

test "built-in skills command parses install aliases and filters" {
    const add_command = parseCommand("add vercel-labs/agent-skills --skill review");
    switch (add_command) {
        .install => |install| {
            try std.testing.expectEqualStrings("vercel-labs/agent-skills", install.source);
            try std.testing.expectEqualStrings("review", install.filter.?);
        },
        else => return error.TestExpectedEqual,
    }

    const install_command = parseCommand("install vercel-labs/agent-skills --skill=workflow");
    switch (install_command) {
        .install => |install| {
            try std.testing.expectEqualStrings("vercel-labs/agent-skills", install.source);
            try std.testing.expectEqualStrings("workflow", install.filter.?);
        },
        else => return error.TestExpectedEqual,
    }
}

test "built-in skills path reports native workspace roots" {
    const alloc = std.testing.allocator;
    var static_ctx = StaticSkillCtx{ .skills = &.{} };
    var result = try executeCommand(alloc, parseCommand("path"), staticCommandRequest("/tmp/skills", &static_ctx));
    defer result.deinit(alloc);

    switch (result) {
        .notice => |notice| try std.testing.expectEqualStrings(
            "fx reads skills from .fx/skills and .agents/skills in the workspace, and from ~/.agents/skills.\n" ++
                "fx managed install root: /tmp/skills",
            notice.text,
        ),
        else => return error.TestExpectedEqual,
    }
}

test "built-in skills command focuses existing skills and reports missing names" {
    const alloc = std.testing.allocator;
    const skills = [_]StaticSkill{.{
        .name = "workspace",
        .info = .{
            .path = "/tmp/workspace/skills/workspace",
            .source_label = "workspace .fx/skills",
            .managed_install = false,
        },
    }};
    var static_ctx = StaticSkillCtx{ .skills = &skills };

    var focus = try executeCommand(alloc, parseCommand("show workspace"), staticCommandRequest("/tmp/skills", &static_ctx));
    defer focus.deinit(alloc);
    switch (focus) {
        .focus_menu => |name| try std.testing.expectEqualStrings("workspace", name),
        else => return error.TestExpectedEqual,
    }

    var missing = try executeCommand(alloc, parseCommand("show missing"), staticCommandRequest("/tmp/skills", &static_ctx));
    defer missing.deinit(alloc);
    switch (missing) {
        .notice => |notice| {
            try std.testing.expectEqualStrings("Skill 'missing' not found.", notice.text);
            try std.testing.expect(!notice.reload);
        },
        else => return error.TestExpectedEqual,
    }
}

test "built-in skills command installs from a local pack" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTempFile(&tmp, "pack/SKILL.md", "---\nname: root-skill\ndescription: root\n---\n\nbody\n");
    try tmp.dir.createDirPath(io_mod.getIo(), "dest");

    const pack_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "pack");
    defer alloc.free(pack_dir);
    const dest_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(dest_dir);

    var static_ctx = StaticSkillCtx{ .skills = &.{} };
    const args = try alloc.print("install {s}", .{pack_dir});
    defer alloc.free(args);

    var result = try executeCommand(alloc, parseCommand(args), staticCommandRequest(dest_dir, &static_ctx));
    defer result.deinit(alloc);

    switch (result) {
        .installed => |install_result| {
            try std.testing.expectEqual(@as(usize, 1), install_result.installed.items.len);
            try std.testing.expectEqualStrings("root-skill", install_result.installed.items[0]);
        },
        else => return error.TestExpectedEqual,
    }
}

test "built-in skills install cleans empty result before notice allocation failure" {
    const backing = testing_allocator.no_resize;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTempFile(&tmp, "pack/SKILL.md", "---\nname: root-skill\ndescription: root\n---\n\nbody\n");
    try tmp.dir.createDirPath(io_mod.getIo(), "dest");

    const pack_dir = try io_mod.dirRealpathAlloc(backing, tmp.dir, "pack");
    defer backing.free(pack_dir);
    const dest_dir = try io_mod.dirRealpathAlloc(backing, tmp.dir, "dest");
    defer backing.free(dest_dir);

    var counting = std.testing.FailingAllocator.init(backing, .{});
    var counted = try installCommandResult(
        counting.allocator(),
        dest_dir,
        .{ .source = pack_dir, .filter = "missing" },
        .{},
    );
    counted.deinit(counting.allocator());
    try std.testing.expectEqual(counting.allocated_bytes, counting.freed_bytes);

    for (0..counting.alloc_index) |fail_index| {
        var failing = std.testing.FailingAllocator.init(backing, .{ .fail_index = fail_index });
        if (installCommandResult(
            failing.allocator(),
            dest_dir,
            .{ .source = pack_dir, .filter = "missing" },
            .{},
        )) |result| {
            var owned = result;
            owned.deinit(failing.allocator());
        } else |err| switch (err) {
            error.OutOfMemory => {},
        }
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "built-in skills command creates and removes managed skills" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const skills_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(skills_dir);

    var empty_ctx = StaticSkillCtx{ .skills = &.{} };
    var created = try executeCommand(alloc, parseCommand("create exact-skill"), staticCommandRequest(skills_dir, &empty_ctx));
    defer created.deinit(alloc);
    switch (created) {
        .notice => |notice| {
            try std.testing.expect(std.mem.startsWith(u8, notice.text, "Created "));
            try std.testing.expect(notice.reload);
        },
        else => return error.TestExpectedEqual,
    }

    const skill_dir = try std.Io.Dir.path.join(alloc, &.{ skills_dir, "exact-skill" });
    defer alloc.free(skill_dir);
    const skill_file = try std.Io.Dir.path.join(alloc, &.{ skill_dir, "SKILL.md" });
    defer alloc.free(skill_file);
    const content = try readAbsoluteFile(alloc, skill_file, 1024 * 1024);
    defer alloc.free(content);
    try std.testing.expect(std.mem.find(u8, content, "name: exact-skill") != null);

    const skills = [_]StaticSkill{.{
        .name = "exact-skill",
        .info = .{
            .path = skill_dir,
            .source_label = "global ~/.fx/skills",
            .managed_install = true,
        },
    }};
    var managed_ctx = StaticSkillCtx{ .skills = &skills };

    var removed = try executeCommand(alloc, parseCommand("remove exact-skill"), staticCommandRequest(skills_dir, &managed_ctx));
    defer removed.deinit(alloc);
    switch (removed) {
        .notice => |notice| {
            try std.testing.expectEqualStrings("Removed skill 'exact-skill'.", notice.text);
            try std.testing.expect(notice.reload);
        },
        else => return error.TestExpectedEqual,
    }
    try expectNoAbsoluteFile(skill_file);
}

test "built-in skills command reports invalid create names without escaping the command boundary" {
    var empty_ctx = StaticSkillCtx{ .skills = &.{} };
    const invalid_names = [_][]const u8{ "..", "nested/name", "nested\\name", "/absolute" };

    for (invalid_names) |name| {
        var result = try executeCommand(
            std.testing.allocator,
            .{ .create = name },
            staticCommandRequest("/unused", &empty_ctx),
        );
        defer result.deinit(std.testing.allocator);

        switch (result) {
            .notice => |notice| {
                try std.testing.expectEqualStrings(
                    "Invalid skill name. Use a single directory name without '/' or '\\'.",
                    notice.text,
                );
                try std.testing.expect(!notice.reload);
            },
            else => return error.TestExpectedEqual,
        }
    }
}

test "built-in skills command creates a missing managed parent root" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const skills_dir = try std.Io.Dir.path.join(alloc, &.{ root, "home", ".fx", "skills" });
    defer alloc.free(skills_dir);

    var empty_ctx = StaticSkillCtx{ .skills = &.{} };
    var created = try executeCommand(alloc, parseCommand("create fresh-root"), staticCommandRequest(skills_dir, &empty_ctx));
    defer created.deinit(alloc);

    switch (created) {
        .notice => |notice| {
            try std.testing.expect(std.mem.startsWith(u8, notice.text, "Created "));
            try std.testing.expect(notice.reload);
        },
        else => return error.TestExpectedEqual,
    }

    const skill_file = try std.Io.Dir.path.join(alloc, &.{ skills_dir, "fresh-root", "SKILL.md" });
    defer alloc.free(skill_file);
    const content = try readAbsoluteFile(alloc, skill_file, 1024 * 1024);
    defer alloc.free(content);
    try std.testing.expect(std.mem.find(u8, content, "name: fresh-root") != null);
}

test "built-in skills command refuses to remove compatibility roots" {
    const alloc = std.testing.allocator;
    const skills = [_]StaticSkill{.{
        .name = "workspace",
        .info = .{
            .path = "/tmp/workspace/skills/workspace",
            .source_label = "workspace .fx/skills",
            .managed_install = false,
        },
    }};
    var static_ctx = StaticSkillCtx{ .skills = &skills };

    var result = try executeCommand(alloc, parseCommand("remove workspace"), staticCommandRequest("/tmp/skills", &static_ctx));
    defer result.deinit(alloc);

    switch (result) {
        .notice => |notice| {
            try std.testing.expect(std.mem.find(u8, notice.text, "not the fx managed install root") != null);
            try std.testing.expect(!notice.reload);
        },
        else => return error.TestExpectedEqual,
    }
}

const copy_race_threads = 8;
const copy_race_rounds = 100;

const CopyRacer = struct {
    alloc: Allocator,
    src_path: []const u8,
    dst_path: []const u8,
    go: *const std.atomic.Value(bool),
    err: ?anyerror = null,

    fn run(self: *CopyRacer) void {
        while (!self.go.load(.acquire)) std.atomic.spinLoopHint();
        copyFile(self.alloc, self.src_path, self.dst_path) catch |err| {
            self.err = err;
        };
    }
};

/// Copies `src_path` into `dst_dir` from several threads at once, one file
/// each. Every thread is joined before this returns, and the first error any
/// thread got is returned.
fn copyFileRace(alloc: Allocator, src_path: []const u8, dst_dir: []const u8) !void {
    var dst_paths: [copy_race_threads][]u8 = undefined;
    var made: usize = 0;
    defer for (dst_paths[0..made]) |dst_path| alloc.free(dst_path);
    for (&dst_paths, 0..) |*dst_path, i| {
        dst_path.* = try alloc.print("{s}/skill-{d}.md", .{ dst_dir, i });
        made += 1;
    }

    var go = std.atomic.Value(bool).init(false);
    var racers: [copy_race_threads]CopyRacer = undefined;
    var threads: [copy_race_threads]std.Thread = undefined;
    var started: usize = 0;
    defer {
        go.store(true, .release);
        for (threads[0..started]) |thread| thread.join();
    }
    for (&racers, &threads, dst_paths) |*racer, *thread, dst_path| {
        racer.* = .{ .alloc = alloc, .src_path = src_path, .dst_path = dst_path, .go = &go };
        thread.* = try std.Thread.spawn(.{}, CopyRacer.run, .{racer});
        started += 1;
    }
    go.store(true, .release);
    for (threads[0..started]) |thread| thread.join();
    started = 0;
    for (racers) |racer| {
        if (racer.err) |err| return err;
    }
}

test "copyFile: threads that copy into one new deep folder at once all succeed" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(&tmp, "src/SKILL.md", "skill\n");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const src_path = try std.Io.Dir.path.join(alloc, &.{ root, "src", "SKILL.md" });
    defer alloc.free(src_path);

    for (0..copy_race_rounds) |round| {
        const dst_dir = try alloc.print("{s}/round-{d}/a/b/c", .{ root, round });
        defer alloc.free(dst_dir);
        try copyFileRace(alloc, src_path, dst_dir);
        const last = try alloc.print("{s}/skill-{d}.md", .{ dst_dir, copy_race_threads - 1 });
        defer alloc.free(last);
        var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), last, .{});
        file.close(io_mod.getIo());
    }
}

const CloneTraceEvent = union(enum) {
    ready: struct { owned: bool, mode_0700: bool, path: []const u8 },
    removed: struct { owned: bool, path: []const u8 },
    failed: struct { stage: []const u8, err: []const u8, path: []const u8 },
    malformed: []const u8,
};

fn parseCloneTraceLine(line: []const u8) ?CloneTraceEvent {
    var i: usize = 0;
    if (i < line.len and line[i] == '-') i += 1;
    const digits_start = i;
    while (i < line.len and line[i] >= '0' and line[i] <= '9') i += 1;
    if (i == digits_start) return null;
    const marker = " [skills] clone temp dir ";
    if (!std.mem.startsWith(u8, line[i..], marker)) return null;
    const body = line[i + marker.len ..];
    const path_marker = " path=";
    const path_idx = std.mem.find(u8, body, path_marker) orelse return .{ .malformed = line };
    const head = body[0..path_idx];
    const path = body[path_idx + path_marker.len ..];
    if (std.mem.startsWith(u8, head, "ready owned=")) {
        const rest = head["ready owned=".len..];
        const owned = if (std.mem.startsWith(u8, rest, "true "))
            true
        else if (std.mem.startsWith(u8, rest, "false "))
            false
        else
            return .{ .malformed = line };
        const mode_part = rest[if (owned) @as(usize, 5) else 6..];
        const mode_0700 = if (std.mem.eql(u8, mode_part, "mode=0700"))
            true
        else if (std.mem.eql(u8, mode_part, "mode=none"))
            false
        else
            return .{ .malformed = line };
        return .{ .ready = .{ .owned = owned, .mode_0700 = mode_0700, .path = path } };
    }
    if (std.mem.eql(u8, head, "removed owned=true")) return .{ .removed = .{ .owned = true, .path = path } };
    if (std.mem.eql(u8, head, "removed owned=false")) return .{ .removed = .{ .owned = false, .path = path } };
    if (std.mem.startsWith(u8, head, "failed stage=")) {
        const rest = head["failed stage=".len..];
        const err_idx = std.mem.find(u8, rest, " err=") orelse return .{ .malformed = line };
        const stage = rest[0..err_idx];
        const err_name = rest[err_idx + 5 ..];
        const valid_stage = std.mem.eql(u8, stage, "entropy") or std.mem.eql(u8, stage, "resolve") or
            std.mem.eql(u8, stage, "open") or std.mem.eql(u8, stage, "create") or std.mem.eql(u8, stage, "cleanup");
        if (valid_stage and err_name.len > 0 and std.mem.findScalar(u8, err_name, ' ') == null) {
            return .{ .failed = .{ .stage = stage, .err = err_name, .path = path } };
        }
    }
    return .{ .malformed = line };
}

fn isCloneTempLeaf(leaf: []const u8) bool {
    if (!std.mem.startsWith(u8, leaf, clone_temp_dir_prefix) or leaf.len != clone_temp_dir_leaf_len) return false;
    for (leaf[clone_temp_dir_prefix.len..]) |c| {
        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    }
    return true;
}

fn clonePathAbsent(path: []const u8) bool {
    if (std.Io.Dir.cwd().statFile(io_mod.getIo(), path, .{ .follow_symlinks = false })) |_| {
        return false;
    } else |err| {
        return err == error.FileNotFound;
    }
}

fn countDirEntries(path: []const u8) !usize {
    const zio = io_mod.getIo();
    var dir = try std.Io.Dir.openDirAbsolute(zio, path, .{ .iterate = true });
    defer dir.close(zio);
    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next(zio)) |_| count += 1;
    return count;
}

fn expectPrivateCloneDir(path: []const u8, expected_base: []const u8) !void {
    const zio = io_mod.getIo();
    const stat = try std.Io.Dir.cwd().statFile(zio, path, .{ .follow_symlinks = false });
    try std.testing.expectEqual(std.Io.File.Kind.directory, stat.kind);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), stat.permissions.toMode() & 0o777);
    try std.testing.expectEqualStrings(expected_base, std.Io.Dir.path.dirname(path) orelse "");
    try std.testing.expect(isCloneTempLeaf(std.Io.Dir.path.basename(path)));
}

const CloneOccupant = enum { none, non_empty_dir, empty_dir, file, symlink_dir, dangling_symlink };

fn plantOccupant(
    alloc: Allocator,
    parent_abs: []const u8,
    leaf: []const u8,
    ext_dir: []const u8,
    dangling_target: []const u8,
    kind: CloneOccupant,
) !void {
    const zio = io_mod.getIo();
    const target = try std.Io.Dir.path.join(alloc, &.{ parent_abs, leaf });
    defer alloc.free(target);
    var parent = try std.Io.Dir.openDirAbsolute(zio, parent_abs, .{});
    defer parent.close(zio);
    switch (kind) {
        .none => {},
        .non_empty_dir => {
            try parent.createDir(zio, leaf, .default_dir);
            const child = try std.Io.Dir.path.join(alloc, &.{ target, "keep.txt" });
            defer alloc.free(child);
            var f = try std.Io.Dir.createFileAbsolute(zio, child, .{});
            defer f.close(zio);
            try f.writeStreamingAll(zio, "keep-dir\n");
        },
        .empty_dir => try parent.createDir(zio, leaf, .default_dir),
        .file => {
            var f = try std.Io.Dir.createFileAbsolute(zio, target, .{});
            defer f.close(zio);
            try f.writeStreamingAll(zio, "keep-file\n");
        },
        .symlink_dir => try parent.symLink(zio, ext_dir, leaf, .{ .is_directory = true }),
        .dangling_symlink => try parent.symLink(zio, dangling_target, leaf, .{}),
    }
}

fn verifyOccupant(
    alloc: Allocator,
    parent_abs: []const u8,
    leaf: []const u8,
    ext_dir: []const u8,
    dangling_target: []const u8,
    kind: CloneOccupant,
) !void {
    const zio = io_mod.getIo();
    const target = try std.Io.Dir.path.join(alloc, &.{ parent_abs, leaf });
    defer alloc.free(target);
    if (kind == .none) return;
    const stat = try std.Io.Dir.cwd().statFile(zio, target, .{ .follow_symlinks = false });
    switch (kind) {
        .none => unreachable,
        .non_empty_dir => {
            try std.testing.expectEqual(std.Io.File.Kind.directory, stat.kind);
            const child = try std.Io.Dir.path.join(alloc, &.{ target, "keep.txt" });
            defer alloc.free(child);
            const data = try readAbsoluteFile(alloc, child, 64);
            defer alloc.free(data);
            try std.testing.expectEqualStrings("keep-dir\n", data);
        },
        .empty_dir => {
            try std.testing.expectEqual(std.Io.File.Kind.directory, stat.kind);
            try std.testing.expectEqual(@as(usize, 0), try countDirEntries(target));
        },
        .file => {
            try std.testing.expectEqual(std.Io.File.Kind.file, stat.kind);
            const data = try readAbsoluteFile(alloc, target, 64);
            defer alloc.free(data);
            try std.testing.expectEqualStrings("keep-file\n", data);
        },
        .symlink_dir => {
            try std.testing.expectEqual(std.Io.File.Kind.sym_link, stat.kind);
            var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const n = try std.Io.Dir.readLinkAbsolute(zio, target, &buf);
            try std.testing.expectEqualStrings(ext_dir, buf[0..n]);
            const ext_keep = try std.Io.Dir.path.join(alloc, &.{ ext_dir, "keep.txt" });
            defer alloc.free(ext_keep);
            const data = try readAbsoluteFile(alloc, ext_keep, 64);
            defer alloc.free(data);
            try std.testing.expectEqualStrings("keep-ext\n", data);
        },
        .dangling_symlink => {
            try std.testing.expectEqual(std.Io.File.Kind.sym_link, stat.kind);
            var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const n = try std.Io.Dir.readLinkAbsolute(zio, target, &buf);
            try std.testing.expectEqualStrings(dangling_target, buf[0..n]);
        },
    }
}

const CloneTraceExpect = struct {
    kind: enum { ready, removed, failed },
    stage: ?[]const u8 = null,
    err: ?[]const u8 = null,
    path: []const u8,
};

const CloneTempEnv = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    ext_dir: []u8,
    dangling_target: []u8,
    prev_umask: std.c.mode_t,
    env_map: std.process.Environ.Map,
    trace: debug_trace.TestTraceFile,
    trace_offset: usize = 0,
    live: std.StringHashMap(void),
    seen: std.StringHashMap(void),

    fn init(self: *CloneTempEnv, alloc: Allocator) !void {
        const zio = io_mod.getIo();
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(zio, "ext");
        try writeTempFile(&tmp, "ext/keep.txt", "keep-ext\n");
        const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        errdefer alloc.free(root);
        const ext_dir = try std.Io.Dir.path.join(alloc, &.{ root, "ext" });
        errdefer alloc.free(ext_dir);
        const dangling = try std.Io.Dir.path.join(alloc, &.{ root, "no-such-target" });
        errdefer alloc.free(dangling);
        const trace = try debug_trace.TestTraceFile.start(alloc, "skills-clone.log", "skills");
        const prev_umask = std.c.umask(0o000);
        self.* = .{
            .tmp = tmp,
            .root = root,
            .ext_dir = ext_dir,
            .dangling_target = dangling,
            .prev_umask = prev_umask,
            .env_map = std.process.Environ.Map.init(alloc),
            .trace = trace,
            .live = std.StringHashMap(void).init(alloc),
            .seen = std.StringHashMap(void).init(alloc),
        };
        io_mod.setEnvironMap(&self.env_map);
    }

    fn deinit(self: *CloneTempEnv, alloc: Allocator) void {
        self.trace.deinit(alloc);
        io_mod.resetEnvironForTest();
        self.env_map.deinit();
        _ = std.c.umask(self.prev_umask);
        self.live.deinit();
        var it = self.seen.keyIterator();
        while (it.next()) |k| alloc.free(k.*);
        self.seen.deinit();
        alloc.free(self.dangling_target);
        alloc.free(self.ext_dir);
        alloc.free(self.root);
        self.tmp.cleanup();
    }

    fn dumpRecent(self: *CloneTempEnv, alloc: Allocator, label: []const u8) void {
        const full = self.trace.read(alloc, 1024 * 1024) catch return;
        defer alloc.free(full);
        const tail = if (full.len > 1536) full[full.len - 1536 ..] else full;
        std.debug.print("\n[clone-temp-dir] {s} trace ({s}):\n{s}\n", .{ label, self.trace.path, tail });
    }

    fn drain(self: *CloneTempEnv, alloc: Allocator, label: []const u8, allow_cleanup_fail: bool) !usize {
        const full = try self.trace.read(alloc, 1024 * 1024);
        defer alloc.free(full);
        const chunk = full[self.trace_offset..];
        self.trace_offset = full.len;
        errdefer self.dumpRecent(alloc, label);
        var count: usize = 0;
        var lines = std.mem.splitScalar(u8, chunk, '\n');
        while (lines.next()) |line| {
            const ev = parseCloneTraceLine(line) orelse continue;
            count += 1;
            switch (ev) {
                .malformed => return error.MalformedCloneTrace,
                .ready => |r| {
                    try std.testing.expect(r.owned);
                    try std.testing.expect(r.mode_0700);
                    try std.testing.expect(!self.live.contains(r.path));
                    try std.testing.expect(!self.seen.contains(r.path));
                    const key = try alloc.dupe(u8, r.path);
                    errdefer alloc.free(key);
                    try self.seen.put(key, {});
                    errdefer _ = self.seen.remove(key);
                    try self.live.put(key, {});
                },
                .removed => |r| {
                    try std.testing.expect(r.owned);
                    try std.testing.expect(self.live.remove(r.path));
                },
                .failed => |f| {
                    if (std.mem.eql(u8, f.stage, "cleanup")) {
                        try std.testing.expect(allow_cleanup_fail);
                        try std.testing.expect(self.live.remove(f.path));
                    }
                },
            }
        }
        return count;
    }

    fn expectEvents(
        self: *CloneTempEnv,
        alloc: Allocator,
        label: []const u8,
        expected: []const CloneTraceExpect,
        allow_cleanup_fail: bool,
    ) !void {
        const full = try self.trace.read(alloc, 1024 * 1024);
        defer alloc.free(full);
        const start = self.trace_offset;
        const count = try self.drain(alloc, label, allow_cleanup_fail);
        errdefer self.dumpRecent(alloc, label);
        try std.testing.expectEqual(expected.len, count);
        var idx: usize = 0;
        var lines = std.mem.splitScalar(u8, full[start..], '\n');
        while (lines.next()) |line| {
            const ev = parseCloneTraceLine(line) orelse continue;
            const want = expected[idx];
            idx += 1;
            switch (ev) {
                .ready => |r| {
                    try std.testing.expectEqual(want.kind, .ready);
                    try std.testing.expectEqualStrings(want.path, r.path);
                },
                .removed => |r| {
                    try std.testing.expectEqual(want.kind, .removed);
                    try std.testing.expectEqualStrings(want.path, r.path);
                },
                .failed => |f| {
                    try std.testing.expectEqual(want.kind, .failed);
                    if (want.stage) |s| try std.testing.expectEqualStrings(s, f.stage);
                    if (want.err) |e| try std.testing.expectEqualStrings(e, f.err);
                    try std.testing.expectEqualStrings(want.path, f.path);
                },
                .malformed => return error.MalformedCloneTrace,
            }
        }
    }
};

test "clone temp dir enforces private dir and source validation" {
    const builtin = @import("builtin");
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi or !builtin.link_libc) {
        return error.SkipZigTest;
    }
    const alloc = std.testing.allocator;
    const zio = io_mod.getIo();
    var env: CloneTempEnv = undefined;
    try env.init(alloc);
    defer env.deinit(alloc);

    // 1. formatCloneTempLeaf vectors.
    const leaf_lo = formatCloneTempLeaf(.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 });
    try std.testing.expectEqualStrings("fx-skill-install-000102030405060708090a0b0c0d0e0f", &leaf_lo);
    const leaf_hi = formatCloneTempLeaf(.{
        0xfe, 0xdc, 0xba, 0x98, 0x76, 0x54, 0x32, 0x10, 0x0f, 0x1e, 0x2d, 0x3c, 0x4b, 0x5a, 0x69, 0x78,
    });
    try std.testing.expectEqualStrings("fx-skill-install-fedcba98765432100f1e2d3c4b5a6978", &leaf_hi);

    // 2. resolveCloneTempBase table.
    const base_cases = [_]struct { val: ?[]const u8, want: []const u8 }{
        .{ .val = null, .want = "/tmp" },
        .{ .val = "", .want = "/tmp" },
        .{ .val = "rel/tmp", .want = "/tmp" },
        .{ .val = "./rel", .want = "/tmp" },
        .{ .val = ".", .want = "/tmp" },
        .{ .val = "/custom/tmp", .want = "/custom/tmp" },
        .{ .val = "/", .want = "/" },
        .{ .val = "/tmp/", .want = "/tmp/" },
    };
    for (base_cases) |c| {
        if (c.val) |v| try env.env_map.put("TMPDIR", v) else _ = env.env_map.swapRemove("TMPDIR");
        try std.testing.expectEqualStrings(c.want, resolveCloneTempBase());
    }

    // 3. createAt TMPDIR resolution table (valid and invalid).
    try env.tmp.dir.createDirPath(zio, "sub");
    try env.tmp.dir.createDirPath(zio, "dir with owned=true space");
    try env.tmp.dir.symLink(zio, "sub", "sub-link", .{ .is_directory = true });
    const sub_abs = try std.Io.Dir.path.join(alloc, &.{ env.root, "sub" });
    defer alloc.free(sub_abs);
    const sub_real = try io_mod.realpathAlloc(alloc, sub_abs);
    defer alloc.free(sub_real);
    const sub_slash = try alloc.print("{s}/", .{sub_abs});
    defer alloc.free(sub_slash);
    const sub_link = try std.Io.Dir.path.join(alloc, &.{ env.root, "sub-link" });
    defer alloc.free(sub_link);
    const space_abs = try std.Io.Dir.path.join(alloc, &.{ env.root, "dir with owned=true space" });
    defer alloc.free(space_abs);
    const space_real = try io_mod.realpathAlloc(alloc, space_abs);
    defer alloc.free(space_real);
    const valid_bases = [_]struct { raw: []const u8, real: []const u8 }{
        .{ .raw = sub_abs, .real = sub_real },
        .{ .raw = sub_slash, .real = sub_real },
        .{ .raw = sub_link, .real = sub_real },
        .{ .raw = space_abs, .real = space_real },
    };
    for (valid_bases, 0..) |c, i| {
        var dir = try CloneTempDir.createAt(alloc, c.raw, @as([16]u8, @splat(@intCast(i + 1))));
        const saved = try alloc.dupe(u8, dir.path);
        defer alloc.free(saved);
        try expectPrivateCloneDir(saved, c.real);
        dir.deinit(alloc);
        try std.testing.expect(clonePathAbsent(saved));
        try env.expectEvents(alloc, "valid-base", &.{
            .{ .kind = .ready, .path = saved },
            .{ .kind = .removed, .path = saved },
        }, false);
    }

    try writeTempFile(&env.tmp, "reg-file", "x\n");
    try env.tmp.dir.symLink(zio, "reg-file", "reg-link", .{});
    try env.tmp.dir.symLink(zio, env.dangling_target, "dangling-base", .{});
    const missing_abs = try std.Io.Dir.path.join(alloc, &.{ env.root, "missing-base" });
    defer alloc.free(missing_abs);
    const dangling_abs = try std.Io.Dir.path.join(alloc, &.{ env.root, "dangling-base" });
    defer alloc.free(dangling_abs);
    const reg_abs = try std.Io.Dir.path.join(alloc, &.{ env.root, "reg-file" });
    defer alloc.free(reg_abs);
    const reg_real = try io_mod.realpathAlloc(alloc, reg_abs);
    defer alloc.free(reg_real);
    const reg_link_abs = try std.Io.Dir.path.join(alloc, &.{ env.root, "reg-link" });
    defer alloc.free(reg_link_abs);
    const bad_bases = [_]struct { raw: []const u8, err: anyerror, stage: []const u8, path: []const u8 }{
        .{ .raw = missing_abs, .err = error.FileNotFound, .stage = "resolve", .path = missing_abs },
        .{ .raw = dangling_abs, .err = error.FileNotFound, .stage = "resolve", .path = dangling_abs },
        .{ .raw = reg_abs, .err = error.NotDir, .stage = "open", .path = reg_real },
        .{ .raw = reg_link_abs, .err = error.NotDir, .stage = "open", .path = reg_real },
        .{ .raw = "rel/tmp", .err = error.InvalidPath, .stage = "resolve", .path = "rel/tmp" },
        .{ .raw = "/tmp\x00/nope", .err = error.BadPathName, .stage = "resolve", .path = "" },
        .{ .raw = "rel\x00/x", .err = error.BadPathName, .stage = "resolve", .path = "" },
    };
    for (bad_bases) |c| {
        try std.testing.expectError(c.err, CloneTempDir.createAt(alloc, c.raw, @as([16]u8, @splat(0x20))));
        try env.expectEvents(alloc, "bad-base", &.{
            .{ .kind = .failed, .stage = c.stage, .err = @errorName(c.err), .path = c.path },
        }, false);
    }
    try std.testing.expect(clonePathAbsent(missing_abs));

    // 4. Lifecycle with nested .git/objects/pack and 0o700 under umask(0o000).
    {
        var dir = try CloneTempDir.createAt(alloc, sub_abs, @as([16]u8, @splat(0x30)));
        const saved = try alloc.dupe(u8, dir.path);
        defer alloc.free(saved);
        try expectPrivateCloneDir(saved, sub_real);
        const obj_dir = try std.Io.Dir.path.join(alloc, &.{ saved, ".git", "objects" });
        defer alloc.free(obj_dir);
        try io_mod.makeDirRecursive(obj_dir);
        const pack = try std.Io.Dir.path.join(alloc, &.{ obj_dir, "pack" });
        defer alloc.free(pack);
        var pf = try std.Io.Dir.createFileAbsolute(zio, pack, .{});
        pf.close(zio);
        dir.deinit(alloc);
        try std.testing.expect(clonePathAbsent(saved));
        try env.expectEvents(alloc, "lifecycle", &.{
            .{ .kind = .ready, .path = saved },
            .{ .kind = .removed, .path = saved },
        }, false);
    }

    // 5. Parent rename/swap proves pinned parent dirfd.
    {
        try env.tmp.dir.createDirPath(zio, "base_a");
        const base_a = try std.Io.Dir.path.join(alloc, &.{ env.root, "base_a" });
        defer alloc.free(base_a);
        const base_moved = try std.Io.Dir.path.join(alloc, &.{ env.root, "base_a_moved" });
        defer alloc.free(base_moved);
        var dir = try CloneTempDir.createAt(alloc, base_a, @as([16]u8, @splat(0x31)));
        const saved = try alloc.dupe(u8, dir.path);
        defer alloc.free(saved);
        const leaf = std.Io.Dir.path.basename(saved);
        try std.Io.Dir.renameAbsolute(base_a, base_moved, zio);
        const dec_dir = try std.Io.Dir.path.join(alloc, &.{ base_a, leaf });
        defer alloc.free(dec_dir);
        try io_mod.makeDirRecursive(dec_dir);
        const sentinel = try std.Io.Dir.path.join(alloc, &.{ dec_dir, "sentinel.txt" });
        defer alloc.free(sentinel);
        var sf = try std.Io.Dir.createFileAbsolute(zio, sentinel, .{});
        try sf.writeStreamingAll(zio, "keep-swap\n");
        sf.close(zio);
        dir.deinit(alloc);
        const moved_leaf = try std.Io.Dir.path.join(alloc, &.{ base_moved, leaf });
        defer alloc.free(moved_leaf);
        try std.testing.expect(clonePathAbsent(moved_leaf));
        const got = try readAbsoluteFile(alloc, sentinel, 64);
        defer alloc.free(got);
        try std.testing.expectEqualStrings("keep-swap\n", got);
        try env.expectEvents(alloc, "parent-swap", &.{
            .{ .kind = .ready, .path = saved },
            .{ .kind = .removed, .path = saved },
        }, false);
    }

    // 6. All 5 PathAlreadyExists entry types (no retry, no deletion).
    const occ_kinds = [_]CloneOccupant{ .non_empty_dir, .empty_dir, .file, .symlink_dir, .dangling_symlink };
    for (occ_kinds, 0..) |kind, i| {
        const tok: [16]u8 = @splat(@intCast(0x40 + i));
        const leaf = formatCloneTempLeaf(tok);
        const target = try std.Io.Dir.path.join(alloc, &.{ sub_real, &leaf });
        defer alloc.free(target);
        try plantOccupant(alloc, sub_real, &leaf, env.ext_dir, env.dangling_target, kind);
        try std.testing.expectError(error.PathAlreadyExists, CloneTempDir.createAt(alloc, sub_abs, tok));
        try verifyOccupant(alloc, sub_real, &leaf, env.ext_dir, env.dangling_target, kind);
        try env.expectEvents(alloc, "collision", &.{
            .{ .kind = .failed, .stage = "create", .err = "PathAlreadyExists", .path = target },
        }, false);
    }

    // 7. Leaf replaced by symlink before deinit leaves victim intact.
    {
        try env.tmp.dir.createDirPath(zio, "victim");
        try writeTempFile(&env.tmp, "victim/keep.txt", "keep-victim\n");
        const victim = try std.Io.Dir.path.join(alloc, &.{ env.root, "victim" });
        defer alloc.free(victim);
        var dir = try CloneTempDir.createAt(alloc, sub_abs, @as([16]u8, @splat(0x50)));
        const saved = try alloc.dupe(u8, dir.path);
        defer alloc.free(saved);
        try std.Io.Dir.deleteDirAbsolute(zio, saved);
        var parent = try std.Io.Dir.openDirAbsolute(zio, sub_real, .{});
        defer parent.close(zio);
        try parent.symLink(zio, victim, std.Io.Dir.path.basename(saved), .{ .is_directory = true });
        dir.deinit(alloc);
        try std.testing.expect(clonePathAbsent(saved));
        const vkeep = try std.Io.Dir.path.join(alloc, &.{ victim, "keep.txt" });
        defer alloc.free(vkeep);
        const got = try readAbsoluteFile(alloc, vkeep, 64);
        defer alloc.free(got);
        try std.testing.expectEqualStrings("keep-victim\n", got);
        try env.expectEvents(alloc, "leaf-symlink-swap", &.{
            .{ .kind = .ready, .path = saved },
            .{ .kind = .removed, .path = saved },
        }, false);
    }

    // 8. io.randomSecure (not io.random) failure check.
    {
        try env.tmp.dir.createDirPath(zio, "ent");
        const ent_abs = try std.Io.Dir.path.join(alloc, &.{ env.root, "ent" });
        defer alloc.free(ent_abs);
        try env.env_map.put("TMPDIR", ent_abs);
        const hooks = struct {
            fn rand(_: ?*anyopaque, buf: []u8) void {
                @memset(buf, 0);
            }
            fn randSec(_: ?*anyopaque, _: []u8) std.Io.RandomSecureError!void {
                return error.EntropyUnavailable;
            }
        };
        var vt = zio.vtable.*;
        vt.random = hooks.rand;
        vt.randomSecure = hooks.randSec;
        const prev_io = io_mod.replaceIoForTest(.{ .userdata = zio.userdata, .vtable = &vt });
        const res = CloneTempDir.create(alloc);
        io_mod.restoreIoForTest(prev_io);
        try std.testing.expectError(error.EntropyUnavailable, res);
        try std.testing.expectEqual(@as(usize, 0), try countDirEntries(ent_abs));
        try env.expectEvents(alloc, "entropy", &.{
            .{ .kind = .failed, .stage = "entropy", .err = "EntropyUnavailable", .path = "" },
        }, false);
    }

    // 8b. CloneTempDir.create does not retry and installFromGitHub does not delete on PathAlreadyExists.
    {
        try env.tmp.dir.createDirPath(zio, "no-retry");
        const nr_abs = try std.Io.Dir.path.join(alloc, &.{ env.root, "no-retry" });
        defer alloc.free(nr_abs);
        const nr_real = try io_mod.realpathAlloc(alloc, nr_abs);
        defer alloc.free(nr_real);
        const nr_skills = try std.Io.Dir.path.join(alloc, &.{ env.root, "nr-skills" });
        defer alloc.free(nr_skills);
        const tok: [16]u8 = @splat(0x5a);
        const leaf = formatCloneTempLeaf(tok);
        const target = try std.Io.Dir.path.join(alloc, &.{ nr_real, &leaf });
        defer alloc.free(target);
        try plantOccupant(alloc, nr_real, &leaf, env.ext_dir, env.dangling_target, .non_empty_dir);
        try env.env_map.put("TMPDIR", nr_abs);
        const spy = struct {
            var calls: usize = 0;
            fn randSec(_: ?*anyopaque, buf: []u8) std.Io.RandomSecureError!void {
                calls += 1;
                @memset(buf, 0x5a);
            }
        };
        spy.calls = 0;
        var vt = zio.vtable.*;
        vt.randomSecure = spy.randSec;
        const prev_io = io_mod.replaceIoForTest(.{ .userdata = zio.userdata, .vtable = &vt });
        const res = installFromGitHub(alloc, nr_skills, "owner/ok-repo", null, .{});
        io_mod.restoreIoForTest(prev_io);
        try std.testing.expectError(error.PathAlreadyExists, res);
        try std.testing.expectEqual(@as(usize, 1), spy.calls);
        try verifyOccupant(alloc, nr_real, &leaf, env.ext_dir, env.dangling_target, .non_empty_dir);
        try env.expectEvents(alloc, "no-retry-collision", &.{
            .{ .kind = .failed, .stage = "create", .err = "PathAlreadyExists", .path = target },
        }, false);
    }

    // 8c. deinit blocks cancelation across deleteTree and restores prior cancel protection.
    {
        var dir = try CloneTempDir.createAt(alloc, sub_abs, @as([16]u8, @splat(0x5b)));
        const saved = try alloc.dupe(u8, dir.path);
        defer alloc.free(saved);
        const probe = try std.Io.Dir.path.join(alloc, &.{ saved, "probe" });
        defer alloc.free(probe);
        var pf = try std.Io.Dir.createFileAbsolute(zio, probe, .{});
        pf.close(zio);
        const spy = struct {
            var inner: std.Io = undefined;
            var cur: std.Io.CancelProtection = .unblocked;
            var initial: std.Io.CancelProtection = .unblocked;
            var swaps: usize = 0;
            var deletes: usize = 0;
            var all_blocked: bool = true;
            fn swap(ud: ?*anyopaque, new: std.Io.CancelProtection) std.Io.CancelProtection {
                const prev = inner.vtable.swapCancelProtection(ud, new);
                if (swaps == 0) initial = prev;
                swaps += 1;
                cur = new;
                return prev;
            }
            fn delFile(ud: ?*anyopaque, d: std.Io.Dir, p: []const u8) std.Io.Dir.DeleteFileError!void {
                deletes += 1;
                if (cur != .blocked) all_blocked = false;
                return inner.vtable.dirDeleteFile(ud, d, p);
            }
            fn delDir(ud: ?*anyopaque, d: std.Io.Dir, p: []const u8) std.Io.Dir.DeleteDirError!void {
                deletes += 1;
                if (cur != .blocked) all_blocked = false;
                return inner.vtable.dirDeleteDir(ud, d, p);
            }
        };
        spy.inner = zio;
        spy.swaps = 0;
        spy.deletes = 0;
        spy.all_blocked = true;
        var vt = zio.vtable.*;
        vt.swapCancelProtection = spy.swap;
        vt.dirDeleteFile = spy.delFile;
        vt.dirDeleteDir = spy.delDir;
        const prev_io = io_mod.replaceIoForTest(.{ .userdata = zio.userdata, .vtable = &vt });
        dir.deinit(alloc);
        io_mod.restoreIoForTest(prev_io);
        try std.testing.expect(spy.swaps >= 2);
        try std.testing.expect(spy.deletes >= 2);
        try std.testing.expect(spy.all_blocked);
        try std.testing.expectEqual(spy.initial, spy.cur);
        try env.expectEvents(alloc, "cancel-protection", &.{
            .{ .kind = .ready, .path = saved },
            .{ .kind = .removed, .path = saved },
        }, false);
    }

    // 9. FailingAllocator OOM check (zero leaks, zero leftover dirs).
    {
        try env.tmp.dir.createDirPath(zio, "oom");
        const oom_abs = try std.Io.Dir.path.join(alloc, &.{ env.root, "oom" });
        defer alloc.free(oom_abs);
        const tok: [16]u8 = @splat(0x51);
        var fail_index: usize = 0;
        while (fail_index < 64) : (fail_index += 1) {
            var failing: std.testing.FailingAllocator = .init(alloc, .{ .fail_index = fail_index });
            if (CloneTempDir.createAt(failing.allocator(), oom_abs, tok)) |created| {
                var d = created;
                d.deinit(failing.allocator());
                try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
                try std.testing.expectEqual(@as(usize, 0), try countDirEntries(oom_abs));
                break;
            } else |err| {
                try std.testing.expectEqual(@as(anyerror, error.OutOfMemory), @as(anyerror, err));
                try std.testing.expect(failing.has_induced_failure);
                try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
                try std.testing.expectEqual(@as(usize, 0), try countDirEntries(oom_abs));
            }
        }
        try std.testing.expect(fail_index > 0 and fail_index < 64);
        _ = try env.drain(alloc, "oom", false);
        try std.testing.expectEqual(@as(usize, 0), env.live.count());
    }

    // 10. deinit cleanup failure on read-only parent (skipped when write mode bits are bypassed).
    const testing_permissions = @import("testing_permissions");
    if (!testing_permissions.canBypassWritePermissions()) {
        try env.tmp.dir.createDirPath(zio, "ro");
        const ro_abs = try std.Io.Dir.path.join(alloc, &.{ env.root, "ro" });
        defer alloc.free(ro_abs);
        const ro_z = try alloc.dupeSentinel(u8, ro_abs, 0);
        defer alloc.free(ro_z);
        var dir = try CloneTempDir.createAt(alloc, ro_abs, @as([16]u8, @splat(0x52)));
        const saved = try alloc.dupe(u8, dir.path);
        defer alloc.free(saved);
        try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(ro_z.ptr, 0o500));
        defer {
            _ = std.c.chmod(ro_z.ptr, 0o700);
            std.Io.Dir.cwd().deleteTree(zio, saved) catch {};
        }
        dir.deinit(alloc);
        try std.testing.expect(!clonePathAbsent(saved));
        try env.expectEvents(alloc, "cleanup-fail", &.{
            .{ .kind = .ready, .path = saved },
            .{ .kind = .failed, .stage = "cleanup", .path = saved },
        }, true);
    }

    // 11. installFromGitHub ordering (invalid rejected before mkdir; valid creates skills_dir).
    try env.env_map.put("TMPDIR", missing_abs);
    const bad_urls = [_][]const u8{ "git@foo", "git@:repo", "git@host:", "git@a/b:c" };
    for (bad_urls) |url| {
        const sk = try std.Io.Dir.path.join(alloc, &.{ env.root, "no-skills" });
        defer alloc.free(sk);
        try std.testing.expectError(error.InvalidSkillInstallSource, installFromGitHub(alloc, sk, url, null, .{}));
        try std.testing.expect(clonePathAbsent(sk));
        try std.testing.expect(clonePathAbsent(missing_abs));
        try env.expectEvents(alloc, "invalid-url", &.{}, false);
    }
    const ok_sk = try std.Io.Dir.path.join(alloc, &.{ env.root, "ok-skills" });
    defer alloc.free(ok_sk);
    try std.testing.expectError(error.FileNotFound, installFromGitHub(alloc, ok_sk, "owner/ok-repo", null, .{}));
    try std.testing.expect(!clonePathAbsent(ok_sk));
    try env.expectEvents(alloc, "valid-url-missing-tmp", &.{
        .{ .kind = .failed, .stage = "resolve", .err = "FileNotFound", .path = missing_abs },
    }, false);
    try std.testing.expectEqual(@as(usize, 0), env.live.count());
}

test "clone temp dir seeded fuzz preserves siblings and trace order" {
    const builtin = @import("builtin");
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi or !builtin.link_libc) {
        return error.SkipZigTest;
    }
    const alloc = std.testing.allocator;
    const zio = io_mod.getIo();
    var env: CloneTempEnv = undefined;
    try env.init(alloc);
    defer env.deinit(alloc);

    var prng: std.Random.DefaultPrng = .init(0x7a3c_91e4_2b08_5d61);
    const random = prng.random();
    const occ_all = [_]CloneOccupant{ .none, .non_empty_dir, .empty_dir, .file, .symlink_dir, .dangling_symlink };
    const bad_urls = [_][]const u8{ "git@foo", "git@a/b:c", "git@host:", "git@:r" };
    const fallback_vals = [_]?[]const u8{ null, "", "rel/tmp", "./r" };

    for (0..256) |iter| {
        const kind = random.uintLessThan(usize, 12);
        const label = try alloc.print("iter={d} kind={d}", .{ iter, kind });
        defer alloc.free(label);
        errdefer env.dumpRecent(alloc, label);

        const iter_rel = try alloc.print("it-{d}", .{iter});
        defer alloc.free(iter_rel);
        const iter_abs = try std.Io.Dir.path.join(alloc, &.{ env.root, iter_rel });
        defer alloc.free(iter_abs);
        defer env.tmp.dir.deleteTree(zio, iter_rel) catch {};

        if (kind == 10) {
            const fv = fallback_vals[random.uintLessThan(usize, fallback_vals.len)];
            if (fv) |v| try env.env_map.put("TMPDIR", v) else _ = env.env_map.swapRemove("TMPDIR");
            try std.testing.expectEqualStrings("/tmp", resolveCloneTempBase());
        } else if (kind == 11) {
            const miss = try std.Io.Dir.path.join(alloc, &.{ iter_abs, "miss" });
            defer alloc.free(miss);
            const sk = try std.Io.Dir.path.join(alloc, &.{ iter_abs, "sk" });
            defer alloc.free(sk);
            try env.env_map.put("TMPDIR", miss);
            const url = bad_urls[random.uintLessThan(usize, bad_urls.len)];
            try std.testing.expectError(error.InvalidSkillInstallSource, installFromGitHub(alloc, sk, url, null, .{}));
            try std.testing.expect(clonePathAbsent(sk));
            try env.expectEvents(alloc, label, &.{}, false);
        } else if (kind >= 5) {
            try env.tmp.dir.createDirPath(zio, iter_rel);
            const miss = try std.Io.Dir.path.join(alloc, &.{ iter_abs, "m" });
            defer alloc.free(miss);
            const reg_rel = try alloc.print("{s}/f", .{iter_rel});
            defer alloc.free(reg_rel);
            const reg_abs = try std.Io.Dir.path.join(alloc, &.{ iter_abs, "f" });
            defer alloc.free(reg_abs);
            const dlink_abs = try std.Io.Dir.path.join(alloc, &.{ iter_abs, "d" });
            defer alloc.free(dlink_abs);
            var raw: []const u8 = miss;
            var want_err: anyerror = error.FileNotFound;
            var stage: []const u8 = "resolve";
            var want_path: []const u8 = miss;
            if (kind == 6) {
                try writeTempFile(&env.tmp, reg_rel, "x");
                raw = reg_abs;
                want_err = error.NotDir;
                stage = "open";
                want_path = reg_abs;
            } else if (kind == 7) {
                const drel = try alloc.print("{s}/d", .{iter_rel});
                defer alloc.free(drel);
                try env.tmp.dir.symLink(zio, env.dangling_target, drel, .{});
                raw = dlink_abs;
                want_path = dlink_abs;
            } else if (kind == 8) {
                raw = "rel/tmp";
                want_err = error.InvalidPath;
                want_path = "rel/tmp";
            } else if (kind == 9) {
                raw = "/tmp\x00/x";
                want_err = error.BadPathName;
                want_path = "";
            }
            const real_want = if (kind == 6)
                try io_mod.realpathAlloc(alloc, want_path)
            else
                try alloc.dupe(u8, want_path);
            defer alloc.free(real_want);
            var tok: [16]u8 = undefined;
            random.bytes(&tok);
            try std.testing.expectError(want_err, CloneTempDir.createAt(alloc, raw, tok));
            try env.expectEvents(alloc, label, &.{
                .{ .kind = .failed, .stage = stage, .err = @errorName(want_err), .path = real_want },
            }, false);
        } else {
            const sub_name = if (kind == 4) "space owned=true" else "base";
            const sub_rel = try alloc.print("{s}/{s}", .{ iter_rel, sub_name });
            defer alloc.free(sub_rel);
            try env.tmp.dir.createDirPath(zio, sub_rel);
            const sub_abs = try std.Io.Dir.path.join(alloc, &.{ iter_abs, sub_name });
            defer alloc.free(sub_abs);
            const real_base = try io_mod.realpathAlloc(alloc, sub_abs);
            defer alloc.free(real_base);
            var raw_buf: ?[]u8 = null;
            defer if (raw_buf) |b| alloc.free(b);
            var raw: []const u8 = sub_abs;
            if (kind == 1) {
                const lrel = try alloc.print("{s}/l", .{iter_rel});
                defer alloc.free(lrel);
                try env.tmp.dir.symLink(zio, sub_abs, lrel, .{ .is_directory = true });
                raw_buf = try std.Io.Dir.path.join(alloc, &.{ iter_abs, "l" });
                raw = raw_buf.?;
            } else if (kind == 2) {
                const mrel = try alloc.print("{s}/m", .{iter_rel});
                defer alloc.free(mrel);
                const trel = try alloc.print("{s}/t", .{iter_rel});
                defer alloc.free(trel);
                try env.tmp.dir.symLink(zio, sub_abs, mrel, .{ .is_directory = true });
                const mabs = try std.Io.Dir.path.join(alloc, &.{ iter_abs, "m" });
                defer alloc.free(mabs);
                try env.tmp.dir.symLink(zio, mabs, trel, .{ .is_directory = true });
                raw_buf = try std.Io.Dir.path.join(alloc, &.{ iter_abs, "t" });
                raw = raw_buf.?;
            } else if (kind == 3) {
                raw_buf = try alloc.print("{s}/", .{sub_abs});
                raw = raw_buf.?;
            }

            var tok: [16]u8 = undefined;
            random.bytes(&tok);
            const leaf = formatCloneTempLeaf(tok);
            const occ = occ_all[random.uintLessThan(usize, occ_all.len)];
            const collide = occ != .none and random.boolean();
            const occ_leaf: []const u8 = if (collide) &leaf else "sib-keep";
            try plantOccupant(alloc, real_base, occ_leaf, env.ext_dir, env.dangling_target, occ);

            if (collide) {
                const target = try std.Io.Dir.path.join(alloc, &.{ real_base, &leaf });
                defer alloc.free(target);
                try std.testing.expectError(error.PathAlreadyExists, CloneTempDir.createAt(alloc, raw, tok));
                try verifyOccupant(alloc, real_base, occ_leaf, env.ext_dir, env.dangling_target, occ);
                try env.expectEvents(alloc, label, &.{
                    .{ .kind = .failed, .stage = "create", .err = "PathAlreadyExists", .path = target },
                }, false);
            } else {
                var dir = try CloneTempDir.createAt(alloc, raw, tok);
                const saved = try alloc.dupe(u8, dir.path);
                defer alloc.free(saved);
                try expectPrivateCloneDir(saved, real_base);
                dir.deinit(alloc);
                try std.testing.expect(clonePathAbsent(saved));
                try verifyOccupant(alloc, real_base, occ_leaf, env.ext_dir, env.dangling_target, occ);
                const want_count: usize = if (occ == .none) 0 else 1;
                try std.testing.expectEqual(want_count, try countDirEntries(real_base));
                try env.expectEvents(alloc, label, &.{
                    .{ .kind = .ready, .path = saved },
                    .{ .kind = .removed, .path = saved },
                }, false);
            }
        }
        try std.testing.expectEqual(@as(usize, 0), env.live.count());
    }

    // 16 live CloneTempDirs simultaneously via real CloneTempDir.create (randomSecure).
    try env.tmp.dir.createDirPath(zio, "uniq");
    try writeTempFile(&env.tmp, "uniq/keep.txt", "keep-file\n");
    const uniq_abs = try std.Io.Dir.path.join(alloc, &.{ env.root, "uniq" });
    defer alloc.free(uniq_abs);
    const uniq_real = try io_mod.realpathAlloc(alloc, uniq_abs);
    defer alloc.free(uniq_real);
    try env.env_map.put("TMPDIR", uniq_abs);
    var live_dirs: [16]CloneTempDir = undefined;
    var made: usize = 0;
    defer for (live_dirs[0..made]) |*d| d.deinit(alloc);
    for (0..16) |i| {
        live_dirs[i] = try CloneTempDir.create(alloc);
        made += 1;
        try expectPrivateCloneDir(live_dirs[i].path, uniq_real);
    }
    try std.testing.expectEqual(@as(usize, 17), try countDirEntries(uniq_real));
    try std.testing.expectEqual(@as(usize, 16), try env.drain(alloc, "uniq-create", false));
    try std.testing.expectEqual(@as(usize, 16), env.live.count());
    for (live_dirs[0..made]) |d| try std.testing.expect(env.live.contains(d.path));
    for (live_dirs[0..made]) |*d| d.deinit(alloc);
    made = 0;
    try std.testing.expectEqual(@as(usize, 16), try env.drain(alloc, "uniq-deinit", false));
    try std.testing.expectEqual(@as(usize, 0), env.live.count());
    try std.testing.expectEqual(@as(usize, 1), try countDirEntries(uniq_real));
    try verifyOccupant(alloc, uniq_real, "keep.txt", env.ext_dir, env.dangling_target, .file);
}
