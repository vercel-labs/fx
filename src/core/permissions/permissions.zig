const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const shell_resolver = @import("../terminal/shell_resolver.zig");
const shell_snapshot = @import("../terminal/shell_snapshot.zig");
const command_environment = @import("../execution/command_environment.zig");

const io_mod = @import("../shared/io.zig");
const name_fold = @import("../shared/name_fold.zig");
const hooks_host = @import("../hooks_host/hooks_host.zig");
const control_file_targets = @import("control_file_targets.zig");
const pathing = @import("../workspace/pathing.zig");
const context_contract = @import("../workspace/context_contract.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const text_utils = @import("../shared/text_utils.zig");
const url_reader = @import("../shared/url_reader.zig");
const wildcard = @import("../shared/wildcard.zig");
const file_mutation_contract = @import("../tooling/file_mutation_contract.zig");
const vision_contracts = @import("../agent/runtime/vision_contracts.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const tool_args = @import("../tooling/tool_args.zig");
const output_contracts = @import("../output/output_contracts.zig");
const types = @import("../shared/types.zig");
const tool_names = @import("../mcp/tool_names.zig");
const experiment_build = @import("../config/experiment_build.zig");
const build_options = @import("build_options");

pub const PermissionMode = types.PermissionMode;
pub const ToolPermissionDecision = types.ToolPermissionDecision;
pub const isAuthorityKey = control_file_targets.isAuthorityKey;

pub const PermissionCallTarget = struct {
    role: []const u8,
    path: []u8,
};

pub const PermissionCallTargets = struct {
    items: []PermissionCallTarget,

    pub fn deinit(self: *PermissionCallTargets, alloc: std.mem.Allocator) void {
        for (self.items) |target| alloc.free(target.path);
        alloc.free(self.items);
        self.* = .{ .items = &.{} };
    }
};

const ResolvedPermissionCallTarget = struct {
    role: []const u8,
    path: []const u8,
};

pub const PermissionEngine = struct {
    mode: types.PermissionMode = .ask,
    grants: std.ArrayList(types.PermissionGrant) = .empty,
    rules: types.PermissionRuleSet = .{},

    pub fn deinit(self: *PermissionEngine, alloc: std.mem.Allocator) void {
        clearAllowedTools(alloc, &self.grants);
        self.grants.deinit(alloc);
        self.rules.deinit(alloc);
    }

    pub fn clear(self: *PermissionEngine, alloc: std.mem.Allocator) void {
        clearAllowedTools(alloc, &self.grants);
    }

    pub fn allow(self: *PermissionEngine, alloc: std.mem.Allocator, tool_name: []const u8, target_path: []const u8, shell_epoch: u64) !void {
        try allowToolForSession(alloc, &self.grants, tool_name, target_path, shell_epoch);
    }

    pub fn replaceRules(self: *PermissionEngine, alloc: std.mem.Allocator, next_rules: types.PermissionRuleSet) void {
        self.rules.deinit(alloc);
        self.rules = next_rules;
    }
};

pub const RuleDecision = types.RuleDecision;

pub const PermissionTargetKind = enum {
    none,
    path_existing,
    path_optional_existing,
    path_create_parent,
    path_existing_parent,
    command_cwd,
    url,
};

pub const web_search_permission = "web_search";
pub const web_fetch_permission = "web_fetch";
pub const yolo_warning_text = "Full access enabled: fx permission checks disabled";

pub fn isWebSearchToolName(tool_name: []const u8) bool {
    return std.mem.eql(u8, tool_name, web_search_permission);
}

fn isWebFetchToolName(tool_name: []const u8) bool {
    return std.mem.eql(u8, tool_name, web_fetch_permission);
}

pub fn permissionModeLabel(mode: PermissionMode) []const u8 {
    return mode.label();
}

/// Human-readable name; permissionModeLabel retains the persisted and wire value.
pub fn permissionModeDisplayLabel(mode: PermissionMode) []const u8 {
    return switch (mode) {
        .ask => "ask",
        .auto => "auto",
        .yolo => "full access",
    };
}

pub fn permissionDecisionFromIndex(index: u8) ToolPermissionDecision {
    return switch (index) {
        0 => .once,
        1 => .always,
        else => .deny,
    };
}

pub fn clearAllowedTools(alloc: std.mem.Allocator, grants: *std.ArrayList(types.PermissionGrant)) void {
    for (grants.items) |grant| {
        types.freePermissionGrant(alloc, grant);
    }
    grants.clearRetainingCapacity();
}

/// Records an approval made under `shell_epoch`. A row for the same tool and
/// pattern is not added twice: a bash row made in an older epoch takes the
/// current one, since a bash approval is held only in the epoch it was made in.
pub fn allowToolForSession(
    alloc: std.mem.Allocator,
    grants: *std.ArrayList(types.PermissionGrant),
    permission_name: []const u8,
    pattern: []const u8,
    shell_epoch: u64,
) !void {
    if (isSessionMessagePermission(permission_name) and !isValidSessionMessageGrantTarget(pattern)) return;
    for (grants.items) |*entry| {
        if (!std.mem.eql(u8, entry.tool_name, permission_name) or
            !std.mem.eql(u8, entry.target_path, pattern)) continue;
        advanceGrantShellEpoch(entry, shell_epoch);
        return;
    }
    try appendOwnedGrant(alloc, grants, permission_name, pattern, shell_epoch);
}

pub fn permissionTargetForCall(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    call: types.ToolCall,
    target_kind: PermissionTargetKind,
) ![]const u8 {
    // A toolbox open or search is decided as the tool it replaced.
    if (call.toolbox_lookup) |lookup| return arena.dupe(u8, lookup.target);
    if (file_mutation_contract.isToolName(call.name)) {
        return error.TypedFileMutationTargetRequired;
    }

    if (std.mem.eql(u8, call.name, "install_skill")) {
        const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
        const source = try tool_args.requiredStringArg(args, "source");
        if (tool_args.optionalStringArg(args, "skill")) |skill| {
            return fmt_rt.allocPrint(arena, "{s}#{s}", .{ source, skill });
        }
        return arena.dupe(u8, source);
    }

    if (isWebSearchToolName(call.name)) {
        return arena.dupe(u8, web_search_permission);
    }

    if (isWebFetchToolName(call.name)) {
        const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
        return webFetchDomainTargetForUrl(arena, try tool_args.requiredStringArg(args, "url"));
    }

    if (comptime experiment_build.native and build_options.builtin_tools) {
        if (std.mem.eql(u8, call.name, "session_message")) {
            return sessionMessageTargetForCall(arena, call.arguments_json);
        }
    }

    const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);

    return switch (target_kind) {
        .command_cwd => blk: {
            const command = try tool_args.requiredStringArg(args, "command");
            const cwd = try resolveCommandCwdFromArgs(arena, workspace_root, args);
            break :blk commandTarget(arena, cwd, command);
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
    if (file_mutation_contract.isToolName(call.name)) {
        return error.TypedFileMutationTargetRequired;
    }

    var scratch_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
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
                        return error.DuplicateVisionPath;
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
    return commandTarget(arena, cwd, command);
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
    ) catch |err| {
        // A file under a path part that is not a folder is gone as surely as
        // a deleted one, so it is judged by its own path too.
        const absolute = std.mem.trim(u8, path_arg, " \t\r\n");
        if (err != error.NotDir or !allowsExternalPath(call.name) or !std.Io.Dir.path.isAbsolute(absolute)) return err;
        return pathing.resolveBelowNonFolder(arena, try std.Io.Dir.path.resolveAlloc(arena, &.{absolute}));
    };
}

/// Returns a normalized scope-checked identity for an existing-path request
/// whose filesystem lookup failed before the tool could report that failure.
/// This does not establish that the path exists or authorize execution.
pub fn unresolvedPathTargetForCallInScope(
    arena: std.mem.Allocator,
    scope: workspace_access.AccessScope,
    call: types.ToolCall,
) ![]const u8 {
    const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
    const raw = std.mem.trim(
        u8,
        try tool_args.requiredStringArg(args, "path"),
        " \t\r\n",
    );
    if (raw.len == 0 or raw.len > std.Io.Dir.max_path_bytes or
        !std.unicode.utf8ValidateSlice(raw) or
        std.mem.findScalar(u8, raw, 0) != null or
        std.mem.startsWith(u8, raw, "~"))
    {
        return error.InvalidPath;
    }
    const resolved = if (std.Io.Dir.path.isAbsolute(raw))
        try std.Io.Dir.path.resolveAlloc(arena, &.{raw})
    else
        try std.Io.Dir.path.resolveAlloc(arena, &.{ scope.primary_directory, raw });
    if (!scope.contains(resolved)) return error.PathOutsideWorkspace;
    return resolved;
}

const FileTargetEvaluationError = error{
    OutOfMemory,
    Canceled,
    Unexpected,
    SystemResources,
    ProcessFdQuotaExceeded,
    SystemFdQuotaExceeded,
};

const FileTargetResolverError = @typeInfo(@typeInfo(@TypeOf(pathing.resolveFileMutationTargetBounded)).@"fn".return_type.?).error_union.error_set;

const FileTargetDraft = struct {
    kind: file_mutation_contract.PermissionTargetKind,
    disposition: file_mutation_contract.FileTargetDisposition,
    path_end: usize,
    expected_identity: ?file_mutation_contract.FileIdentity,
    rule: types.RuleDecision = .none,
    session_grant_allowed: bool = false,
};

const FileTargetWalk = struct {
    anchor_identity: file_mutation_contract.FileIdentity,
    target_identity: ?file_mutation_contract.FileIdentity,
};

const FileTargetWalkResult = union(enum) {
    failure: file_mutation_contract.FileTargetResolutionFailure,
    ok: FileTargetWalk,
};

const FileTargetPolicyDecision = union(enum) {
    denied_target_index: usize,
    prompt_required: bool,
};

/// Whether `target`, a canonical path from the resolver, is the hooks trust file of the profile fx uses. The
/// folder is resolved the way a target is, so a symlinked parent cannot hide the file, and so is the file itself, so a
/// trust file that is a symlink is the file it points to (`control_file_targets.classify` names the other control
/// files the same two ways). A process with no home folder has no trust file, so nothing is refused. Names compare as
/// a folding file system compares them (`name_fold.zig`), because on macOS a name that differs in case, or in a letter
/// APFS reads as an ASCII one, can be the same file.
fn namesHooksTrustFile(alloc: std.mem.Allocator, target: []const u8) !bool {
    const home = io_mod.homeDir() orelse return false;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const trust_path = try hooks_host.trust.path(arena, home);
    const folder = std.Io.Dir.path.dirname(trust_path) orelse return name_fold.eql(target, trust_path);
    // The folder resolves through its nearest existing parent, as a new
    // file's target does, so a symlinked home names the file before the
    // folder exists. Out of memory is returned: the unresolved folder would
    // not name the file a target resolves to through a symlink, so the write
    // would pass. Any other failure, such as no parent that exists, compares
    // the folder as written.
    const resolved_folder = control_file_targets.resolveStored(arena, folder) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => folder,
    };
    const resolved = try std.Io.Dir.path.join(arena, &.{ resolved_folder, std.Io.Dir.path.basename(trust_path) });
    if (name_fold.eql(target, resolved)) return true;
    // A trust file fx cannot resolve, such as behind a folder it may not search, could be any file:
    // `control_file_targets.classify` makes every target `unchecked` then, so the change needs the person.
    const resolved_file = control_file_targets.resolveStored(arena, trust_path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return name_fold.eql(target, resolved_file);
}

/// The control dir's root (`--control-dir`), absolute, or empty when it is
/// off. No file tool writes under it: a command there acts for the person
/// (RULES.md S2). The control runtime sets it once at startup, before any
/// tool runs, and nothing changes it after.
var control_root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
var control_root_len: usize = 0;

pub fn protectControlRoot(absolute_root: []const u8) error{NameTooLong}!void {
    if (absolute_root.len > control_root_buf.len) return error.NameTooLong;
    @memcpy(control_root_buf[0..absolute_root.len], absolute_root);
    control_root_len = absolute_root.len;
}

/// Where a file tool's target is against the control root.
const ControlRootPlace = enum {
    outside,
    inside,
    /// fx cannot resolve the root, such as behind a folder it may not search: a link on its path could lead anywhere,
    /// so any target could be inside it.
    unchecked,
};

/// Where `target`, a canonical path from the resolver, is against the control root. The root resolves the way a
/// target does, so a symlinked parent cannot hide it, and names compare without case, as `namesHooksTrustFile` does.
/// A root fx cannot resolve is `unchecked`, so no file tool writes until it can (`RULES.md` S1).
fn controlRootPlace(alloc: std.mem.Allocator, target: []const u8) !ControlRootPlace {
    if (control_root_len == 0) return .outside;
    const root = control_root_buf[0..control_root_len];
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const resolved = control_file_targets.resolveStored(arena_state.allocator(), root) catch |err| resolved: {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        // No folder can be there, so the controller reads nothing there either; the root as written still counts.
        if (pathing.nothingCanBeThere(err)) break :resolved root;
        return .unchecked;
    };
    const trimmed = std.mem.trimEnd(u8, resolved, "/");
    if (name_fold.eql(target, trimmed) or name_fold.isInside(trimmed, target)) return .inside;
    return .outside;
}

/// The kind of control file that needs more from the person, of two spellings of one target.
fn stricterControlFile(a: file_mutation_contract.ControlFile, b: file_mutation_contract.ControlFile) file_mutation_contract.ControlFile {
    const rank = struct {
        fn of(kind: file_mutation_contract.ControlFile) u2 {
            return switch (kind) {
                .none => 0,
                .settings => 1,
                .unchecked => 2,
                .person_only => 3,
            };
        }
    }.of;
    return if (rank(b) > rank(a)) b else a;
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

    // The target's folder as the file system stores it, when the agent wrote another spelling of it, so a firmlink
    // or another Unicode form of a folder name cannot hide a control file. fx's own paths resolve the same way.
    var stored_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer stored_arena_state.deinit();
    const stored = try control_file_targets.storedSpelling(stored_arena_state.allocator(), bounded.canonical_target_path);

    // Every file tool admits its target here, before any permission mode, so full access is checked too.
    if (try namesHooksTrustFile(alloc, bounded.canonical_target_path) or
        (if (stored) |path| try namesHooksTrustFile(alloc, path) else false))
    {
        return .{ .target_resolution_failure = .hooks_trust_file };
    }
    const root_place = try controlRootPlace(alloc, bounded.canonical_target_path);
    const stored_root_place: ControlRootPlace = if (stored) |path| try controlRootPlace(alloc, path) else .outside;
    if (root_place == .inside or stored_root_place == .inside) return .{ .target_resolution_failure = .control_dir };
    if (root_place == .unchecked or stored_root_place == .unchecked) {
        return .{ .target_resolution_failure = .control_dir_unchecked };
    }
    // Checked here for the same reason: a control file asks the person in every mode (`tool_admission.zig`). The path
    // as the agent wrote it counts too, before its symlinks resolve, since it resolved once already above.
    var written_path_scratch: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const written = pathing.fileTargetWrittenPath(workspace_root, input.path(), &written_path_scratch) catch null;
    const control_file = stricterControlFile(
        try control_file_targets.classify(alloc, workspace_root, written, bounded.canonical_target_path),
        if (stored) |path| try control_file_targets.classify(alloc, workspace_root, null, path) else .none,
    );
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

    var prepared = try ownedResolvedFileTargets(
        alloc,
        bounded,
        walk.anchor_identity,
        traversal,
        drafts,
    );
    prepared.control_file = control_file;
    return .{ .prepared = prepared };
}

fn evaluatePreparedFileMutationTargets(
    alloc: std.mem.Allocator,
    workspace_root: []const u8,
    kind: file_mutation_contract.Kind,
    prepared: *file_mutation_contract.ResolvedFileMutationTargets,
    permission_mode: types.PermissionMode,
    rules: types.PermissionRuleSet,
    session_grants: []const types.PermissionGrant,
    local_grants: []const types.PermissionGrant,
) FileTargetEvaluationError!file_mutation_contract.FileTargetPolicyResult {
    return evaluatePreparedFileMutationTargetsInScope(
        alloc,
        workspace_access.AccessScope.primaryOnly(workspace_root),
        kind,
        prepared,
        permission_mode,
        rules,
        session_grants,
        local_grants,
    );
}

pub fn evaluatePreparedFileMutationTargetsInScope(
    alloc: std.mem.Allocator,
    access_scope: workspace_access.AccessScope,
    kind: file_mutation_contract.Kind,
    prepared: *file_mutation_contract.ResolvedFileMutationTargets,
    _: types.PermissionMode,
    rules: types.PermissionRuleSet,
    session_grants: []const types.PermissionGrant,
    local_grants: []const types.PermissionGrant,
) FileTargetEvaluationError!file_mutation_contract.FileTargetPolicyResult {
    const workspace_root = access_scope.primary_directory;
    var resolved = prepared.*;
    prepared.relinquish();
    defer resolved.deinit(alloc);
    if (!resolved.proofValid()) {
        return .{ .target_resolution_failure = .invalid_path };
    }

    var draft_scratch: [file_mutation_contract.max_file_target_components + 1]FileTargetDraft = undefined;
    const drafts = draft_scratch[0..resolved.items.len];
    for (resolved.items, drafts) |item, *draft| {
        draft.* = .{
            .kind = item.kind,
            .disposition = item.disposition,
            .path_end = item.path_end,
            .expected_identity = item.expected_identity,
        };
    }

    const tool_name = switch (kind) {
        .write => "write_file",
        .edit => "edit_file",
    };
    var stored_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer stored_arena_state.deinit();
    var stored_scratch: [file_mutation_contract.max_file_target_components + 1]?[]const u8 = undefined;
    const stored_paths = stored_scratch[0..drafts.len];
    for (drafts, stored_paths) |draft, *stored| {
        stored.* = try control_file_targets.storedSpelling(stored_arena_state.allocator(), resolved.canonical_target_path[0..draft.path_end]);
    }
    const prompt_required = switch (decideFileTargetPolicy(
        resolved.canonical_target_path,
        stored_paths,
        workspace_root,
        tool_name,
        rules,
        session_grants,
        local_grants,
        drafts,
    )) {
        .denied_target_index => |target_index| return .{ .policy_denied = .{ .target_index = target_index } },
        .prompt_required => |prompt| prompt,
    };

    const evaluated = try policyEvaluatedTargetsFromResolved(
        alloc,
        &resolved,
        drafts,
        prompt_required,
    );
    return .{ .evaluated = evaluated };
}

/// Consumes a structurally validated target proof and projects policy-neutral
/// execution targets for YOLO admission.
pub fn authorizePreparedFileMutationTargets(
    alloc: std.mem.Allocator,
    prepared: *file_mutation_contract.ResolvedFileMutationTargets,
) error{OutOfMemory}!file_mutation_contract.FileTargetPolicyResult {
    var resolved = prepared.*;
    prepared.relinquish();
    defer resolved.deinit(alloc);
    if (!resolved.proofValid()) {
        return .{ .target_resolution_failure = .invalid_path };
    }

    var draft_scratch: [file_mutation_contract.max_file_target_components + 1]FileTargetDraft = undefined;
    const drafts = draft_scratch[0..resolved.items.len];
    for (resolved.items, drafts) |item, *draft| {
        draft.* = .{
            .kind = item.kind,
            .disposition = item.disposition,
            .path_end = item.path_end,
            .expected_identity = item.expected_identity,
            .rule = .allow,
        };
    }

    return .{ .evaluated = try policyEvaluatedTargetsFromResolved(
        alloc,
        &resolved,
        drafts,
        false,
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

/// `stored_paths` holds, for each of `drafts`, its path with its folder as the file system stores it, when the agent
/// wrote another spelling (`control_file_targets.storedSpelling`): a deny or ask rule that names it decides that
/// target too, the stricter one wins, and an allow rule that names only that spelling never approves it, as
/// `evaluatePathRuleset` keeps allow exact.
fn decideFileTargetPolicy(
    canonical_target_path: []const u8,
    stored_paths: []const ?[]const u8,
    workspace_root: []const u8,
    tool_name: []const u8,
    rules: types.PermissionRuleSet,
    session_grants: []const types.PermissionGrant,
    local_grants: []const types.PermissionGrant,
    drafts: []FileTargetDraft,
) FileTargetPolicyDecision {
    var first_denied_index: ?usize = null;
    for (drafts, 0..) |*draft, index| {
        const target_path = canonical_target_path[0..draft.path_end];
        draft.rule = fileTargetRuleDecision(rules, workspace_root, tool_name, target_path);
        if (stored_paths[index]) |stored| {
            const stored_rule = fileTargetRuleDecision(rules, workspace_root, tool_name, stored);
            if (stored_rule == .ask or stored_rule == .deny) draft.rule = stricterRuleDecision(draft.rule, stored_rule) orelse draft.rule;
        }
        draft.session_grant_allowed =
            sessionGrantAllowed(session_grants, tool_name, target_path) or
            sessionGrantAllowed(local_grants, tool_name, target_path);
        if (draft.rule == .deny and first_denied_index == null) {
            first_denied_index = index;
        }
    }
    if (first_denied_index) |target_index| {
        return .{ .denied_target_index = target_index };
    }

    var prompt_required = false;
    for (drafts) |draft| {
        if (draft.session_grant_allowed) continue;
        switch (draft.rule) {
            .allow => {},
            .ask => prompt_required = true,
            .none => prompt_required = true,
            .deny => unreachable,
        }
    }
    return .{ .prompt_required = prompt_required };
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

fn policyEvaluatedTargetsFromResolved(
    alloc: std.mem.Allocator,
    resolved: *file_mutation_contract.ResolvedFileMutationTargets,
    drafts: []const FileTargetDraft,
    prompt_required: bool,
) error{OutOfMemory}!file_mutation_contract.PolicyEvaluatedFileTargets {
    const items = try alloc.alloc(file_mutation_contract.EvaluatedPermissionTarget, drafts.len);
    errdefer alloc.free(items);
    for (drafts, items) |draft, *item| {
        item.* = .{
            .kind = draft.kind,
            .disposition = draft.disposition,
            .path_end = draft.path_end,
            .expected_identity = draft.expected_identity,
            .rule = draft.rule,
            .session_grant_allowed = draft.session_grant_allowed,
        };
    }

    alloc.free(@constCast(resolved.items));
    const evaluated: file_mutation_contract.PolicyEvaluatedFileTargets = .{
        .canonical_target_path = resolved.canonical_target_path,
        .anchor = resolved.anchor,
        .traversal_directories = resolved.traversal_directories,
        .items = items,
        .prompt_required = prompt_required,
    };
    resolved.relinquish();
    return evaluated;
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

/// Allocation-free read-rule check for session-start instruction files.
/// Denies any path whose configured read rule is `deny` or `ask`, or when
/// `read_file` is hidden by a deny rule. Full access (`.yolo`) ignores rules.
pub const InstructionReadRules = struct {
    mode: PermissionMode,
    rules: types.PermissionRuleSet,
    workspace_root: []const u8,

    pub fn allowsPath(self: *const InstructionReadRules, path: []const u8) bool {
        if (self.mode == .yolo) return true;
        if (rulesHideTool(self.rules, "read_file")) return false;
        return switch (fileTargetRuleDecision(self.rules, self.workspace_root, "read_file", path)) {
            .allow, .none => true,
            .deny, .ask => false,
        };
    }

    fn allows(raw: *anyopaque, path: []const u8) bool {
        const self: *const InstructionReadRules = @ptrCast(@alignCast(raw));
        return self.allowsPath(path);
    }

    pub fn policy(self: *const InstructionReadRules) context_contract.InstructionReadPolicy {
        return .{ .context = @constCast(self), .allows = allows };
    }
};

fn fileTargetRuleDecision(
    rules: types.PermissionRuleSet,
    workspace_root: []const u8,
    tool_name: []const u8,
    target_path: []const u8,
) types.RuleDecision {
    const pattern = if (pathing.pathInside(workspace_root, target_path))
        workspaceRelativePermissionPath(workspace_root, target_path)
    else
        target_path;
    return evaluatePathRulesetSet(rules, permissionNameForTool(tool_name), tool_name, pattern) orelse .none;
}

fn workspaceRelativePermissionPath(workspace_root: []const u8, target_path: []const u8) []const u8 {
    if (std.mem.eql(u8, workspace_root, target_path)) return ".";
    if (std.mem.eql(u8, workspace_root, "/")) return target_path[1..];
    return target_path[workspace_root.len + 1 ..];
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

fn resolveFileToolPath(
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

const external_path_tools = [_][]const u8{
    "read_file",
    "glob_files",
    "grep_files",
    "write_file",
    "edit_file",
};

pub fn allowsExternalPath(tool_name: []const u8) bool {
    for (external_path_tools) |eligible| {
        if (std.mem.eql(u8, tool_name, eligible)) return true;
    }
    return false;
}

test "a deny keyed by a tool's name hides it, and a shell deny hides monitor too" {
    var shell_denied = [_]types.PermissionRule{.{ .permission = @constCast("shell"), .pattern = @constCast("*"), .action = .deny }};
    const denied: types.PermissionRuleSet = .{ .rules = &shell_denied };
    try std.testing.expect(rulesHideTool(denied, "shell"));
    try std.testing.expect(rulesHideTool(denied, "monitor"));
    try std.testing.expect(!rulesHideTool(denied, "read_file"));

    var monitor_denied = [_]types.PermissionRule{.{ .permission = @constCast("monitor"), .pattern = @constCast("*"), .action = .deny }};
    try std.testing.expect(rulesHideTool(.{ .rules = &monitor_denied }, "monitor"));
    try std.testing.expect(!rulesHideTool(.{ .rules = &monitor_denied }, "shell"));

    // An allow or a deny of one command hides nothing.
    var narrow = [_]types.PermissionRule{
        .{ .permission = @constCast("shell"), .pattern = @constCast("*"), .action = .allow },
        .{ .permission = @constCast("shell"), .pattern = @constCast("rm *"), .action = .deny },
    };
    try std.testing.expect(!rulesHideTool(.{ .rules = &narrow }, "shell"));
    try std.testing.expect(!rulesHideTool(.{ .rules = &narrow }, "monitor"));
    try std.testing.expect(!rulesHideTool(.{}, "shell"));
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

test "the hooks trust file named with letters a file system reads as its ASCII name is refused" {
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

    for ([_][]const u8{ ".fx/hook\u{17F}-trust.json", ".fx/hooks-tru\u{FB06}.json", ".fx/hoo\u{212A}s-trust.json", ".fx/hooks-tr\u{200C}ust.json" }) |path| {
        switch (try prepareFileMutationTargets(alloc, home, testWriteMutationInput(path))) {
            .target_resolution_failure => |failure| try std.testing.expectEqual(
                file_mutation_contract.FileTargetResolutionFailure.hooks_trust_file,
                failure,
            ),
            .prepared => |value| {
                var prepared = value;
                prepared.deinit(alloc);
                std.debug.print("path {s}\n", .{path});
                return error.TestExpectedRefusal;
            },
        }
    }
    // A fullwidth letter is another name, so the file is not the trust file.
    var other = switch (try prepareFileMutationTargets(alloc, home, testWriteMutationInput(".fx/hook\u{FF53}-trust.json"))) {
        .target_resolution_failure => return error.TestUnexpectedResult,
        .prepared => |value| value,
    };
    defer other.deinit(alloc);
}

test "a hooks trust file that is a symlink is refused at the file it points to" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "home/dotfiles");
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/dotfiles/trust-real.json", .data = "{}" });
    const top = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(top);
    const real = try std.Io.Dir.path.join(alloc, &.{ top, "home/dotfiles/trust-real.json" });
    defer alloc.free(real);
    try tmp.dir.symLink(io_mod.getIo(), real, "home/.fx/hooks-trust.json", .{});
    const home = try std.Io.Dir.path.join(alloc, &.{ top, "home" });
    defer alloc.free(home);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    switch (try prepareFileMutationTargets(alloc, top, testWriteMutationInput("home/dotfiles/trust-real.json"))) {
        .target_resolution_failure => |failure| try std.testing.expectEqual(
            file_mutation_contract.FileTargetResolutionFailure.hooks_trust_file,
            failure,
        ),
        .prepared => return error.TestExpectedRefusal,
    }
    var beside = switch (try prepareFileMutationTargets(alloc, top, testWriteMutationInput("home/dotfiles/notes.json"))) {
        .target_resolution_failure => return error.TestUnexpectedResult,
        .prepared => |value| value,
    };
    defer beside.deinit(alloc);
    try std.testing.expectEqual(file_mutation_contract.ControlFile.none, beside.control_file);
}

test "a dangling relative hooks trust file under a symlinked home is refused at the file the system would make" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    // The home folder is a symlink to `users/me`, so the link's `../..` leads from `users/me/.fx` to `users`.
    try tmp.dir.createDirPath(io, "users/me/.fx");
    try tmp.dir.symLink(io, "users/me", "home-link", .{ .is_directory = true });
    try tmp.dir.symLink(io, "../../trust-real.json", "users/me/.fx/hooks-trust.json", .{});
    const top = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(top);
    const home = try std.Io.Dir.path.join(alloc, &.{ top, "home-link" });
    defer alloc.free(home);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    switch (try prepareFileMutationTargets(alloc, top, testWriteMutationInput("users/trust-real.json"))) {
        .target_resolution_failure => |failure| try std.testing.expectEqual(
            file_mutation_contract.FileTargetResolutionFailure.hooks_trust_file,
            failure,
        ),
        .prepared => |value| {
            var prepared = value;
            prepared.deinit(alloc);
            return error.TestExpectedRefusal;
        },
    }
}

test "a dangling hooks trust file whose target passes a symlinked folder before .. is refused at the file the system would make" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    // `home/.fx/sub` links into the workspace, so the system reads `sub/..` as the workspace, not as `home/.fx`.
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.createDirPath(io, "workspace/deep");
    const top = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(top);
    const deep = try std.Io.Dir.path.join(alloc, &.{ top, "workspace/deep" });
    defer alloc.free(deep);
    try tmp.dir.symLink(io, deep, "home/.fx/sub", .{ .is_directory = true });
    try tmp.dir.symLink(io, "sub/../trust-real.json", "home/.fx/hooks-trust.json", .{});
    const home = try std.Io.Dir.path.join(alloc, &.{ top, "home" });
    defer alloc.free(home);
    const workspace = try std.Io.Dir.path.join(alloc, &.{ top, "workspace" });
    defer alloc.free(workspace);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    switch (try prepareFileMutationTargets(alloc, workspace, testWriteMutationInput("trust-real.json"))) {
        .target_resolution_failure => |failure| try std.testing.expectEqual(
            file_mutation_contract.FileTargetResolutionFailure.hooks_trust_file,
            failure,
        ),
        .prepared => |value| {
            var prepared = value;
            prepared.deinit(alloc);
            return error.TestExpectedRefusal;
        },
    }
}

test "while fx cannot resolve the control dir, no file tool writes, and once it can, a file beside it is written" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    // The control dir is reached through `locked/link`; with `locked` unsearchable, fx cannot tell where it is.
    try tmp.dir.createDirPath(io, "workspace/real/ctrl");
    try tmp.dir.createDirPath(io, "locked");
    const top = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(top);
    const real = try std.Io.Dir.path.join(alloc, &.{ top, "workspace/real" });
    defer alloc.free(real);
    try tmp.dir.symLink(io, real, "locked/link", .{ .is_directory = true });
    const root = try std.Io.Dir.path.join(alloc, &.{ top, "locked/link/ctrl" });
    defer alloc.free(root);
    const workspace = try std.Io.Dir.path.join(alloc, &.{ top, "workspace" });
    defer alloc.free(workspace);
    try protectControlRoot(root);
    defer control_root_len = 0;

    const testing_permissions = @import("testing_permissions");
    try testing_permissions.skipIfReadPermissionsBypassed();
    try tmp.dir.setFilePermissions(io, "locked", .fromMode(0o000), .{});
    var locked = true;
    // A folder left locked fails only the temporary folder's cleanup, which reports it.
    defer if (locked) tmp.dir.setFilePermissions(io, "locked", .fromMode(0o700), .{}) catch {};
    for ([_][]const u8{ "notes.txt", "real/ctrl/sess-1/inbox/cmd-1.json" }) |path| {
        switch (try prepareFileMutationTargets(alloc, workspace, testWriteMutationInput(path))) {
            .target_resolution_failure => |failure| std.testing.expectEqual(
                file_mutation_contract.FileTargetResolutionFailure.control_dir_unchecked,
                failure,
            ) catch |err| {
                std.debug.print("path {s}\n", .{path});
                return err;
            },
            .prepared => |value| {
                var prepared = value;
                prepared.deinit(alloc);
                std.debug.print("path {s}\n", .{path});
                return error.TestExpectedRefusal;
            },
        }
    }

    try tmp.dir.setFilePermissions(io, "locked", .fromMode(0o700), .{});
    locked = false;
    var beside = switch (try prepareFileMutationTargets(alloc, workspace, testWriteMutationInput("notes.txt"))) {
        .target_resolution_failure => return error.TestUnexpectedResult,
        .prepared => |value| value,
    };
    defer beside.deinit(alloc);
}

test "a control dir below a plain file can hold nothing, so it stops no write" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "plain", .data = "x" });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const root = try std.Io.Dir.path.join(alloc, &.{ workspace, "plain/ctrl" });
    defer alloc.free(root);
    try protectControlRoot(root);
    defer control_root_len = 0;

    var prepared = switch (try prepareFileMutationTargets(alloc, workspace, testWriteMutationInput("notes.txt"))) {
        .target_resolution_failure => return error.TestUnexpectedResult,
        .prepared => |value| value,
    };
    defer prepared.deinit(alloc);
}

test "fx's control files are marked as file-mutation targets, missing or not, and a plain file is not" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(top);
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx/agents/reviewer");
    try tmp.dir.createDirPath(io_mod.getIo(), "repo/.fx");
    // The home folder is reached through a symlink, so a target must resolve through it to be named.
    try tmp.dir.symLink(io_mod.getIo(), "home", "home-link", .{ .is_directory = true });
    const home = try std.Io.Dir.path.join(alloc, &.{ top, "home-link" });
    defer alloc.free(home);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    const Case = struct { path: []const u8, control: file_mutation_contract.ControlFile };
    const cases = [_]Case{
        .{ .path = "home/.fx/mcp.json", .control = .person_only },
        .{ .path = "home/.fx/MCP.json", .control = .person_only },
        .{ .path = "home/.fx/hooks.json", .control = .person_only },
        .{ .path = "home/.fx/sandbox/config.json", .control = .person_only },
        .{ .path = "home/.fx/agents/reviewer/profile.json", .control = .person_only },
        .{ .path = "home/.fx/agents/new/prompt.md", .control = .person_only },
        .{ .path = "home/.fx/settings.json", .control = .settings },
        .{ .path = "repo/.fx/hooks.json", .control = .person_only },
        .{ .path = "home/.fx/notes.txt", .control = .none },
        .{ .path = "home/.fx/agents/reviewer/notes.md", .control = .none },
        .{ .path = "repo/hooks.json", .control = .none },
    };
    for (cases) |case| {
        var prepared = switch (try prepareFileMutationTargets(alloc, top, testWriteMutationInput(case.path))) {
            .target_resolution_failure => return error.TestUnexpectedResult,
            .prepared => |value| value,
        };
        defer prepared.deinit(alloc);
        std.testing.expectEqual(case.control, prepared.control_file) catch |err| {
            std.debug.print("path {s}\n", .{case.path});
            return err;
        };
    }
}

/// Whether `a` and `b` name one folder, so a test can skip on a file system that keeps them apart.
fn testSameFolder(a: []const u8, b: []const u8) bool {
    const first = pathing.pathIdentity(a) catch return false;
    const second = pathing.pathIdentity(b) catch return false;
    return std.meta.eql(first, second);
}

test "a control file named through another spelling of its folder is still a control file" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx/monitors");
    try tmp.dir.createDirPath(io, "workspace");
    try tmp.dir.createDirPath(io, "ctl");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/mcp.json", .data = "{}" });
    const top = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(top);
    // On macOS the data volume's folders also open by their firmlinked path.
    const alias = try std.mem.concat(alloc, u8, &.{ "/System/Volumes/Data", top });
    defer alloc.free(alias);
    if (!testSameFolder(top, alias)) return error.SkipZigTest;
    const home = try std.Io.Dir.path.join(alloc, &.{ top, "home" });
    defer alloc.free(home);
    const workspace = try std.Io.Dir.path.join(alloc, &.{ top, "workspace" });
    defer alloc.free(workspace);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    const control_root = try std.Io.Dir.path.join(alloc, &.{ top, "ctl" });
    defer alloc.free(control_root);
    try protectControlRoot(control_root);
    defer control_root_len = 0;

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const Refused = file_mutation_contract.FileTargetResolutionFailure;
    for ([_]struct { rest: []const u8, refused: Refused }{
        .{ .rest = "/home/.fx/hooks-trust.json", .refused = .hooks_trust_file },
        .{ .rest = "/ctl/notes.txt", .refused = .control_dir },
    }) |case| {
        const path = try std.mem.print(&path_buf, "{s}{s}", .{ alias, case.rest });
        switch (try prepareFileMutationTargets(alloc, workspace, testWriteMutationInput(path))) {
            .target_resolution_failure => |failure| std.testing.expectEqual(case.refused, failure) catch |err| {
                std.debug.print("path {s}\n", .{path});
                return err;
            },
            .prepared => |value| {
                var prepared = value;
                prepared.deinit(alloc);
                std.debug.print("prepared {s}\n", .{path});
                return error.TestExpectedRefusal;
            },
        }
    }
    for ([_]struct { rest: []const u8, control: file_mutation_contract.ControlFile }{
        .{ .rest = "/home/.fx/mcp.json", .control = .person_only },
        .{ .rest = "/home/.fx/monitors/new.json", .control = .person_only },
        .{ .rest = "/home/.fx/settings.json", .control = .settings },
        .{ .rest = "/home/.fx/notes.txt", .control = .none },
    }) |case| {
        const path = try std.mem.print(&path_buf, "{s}{s}", .{ alias, case.rest });
        var prepared = switch (try prepareFileMutationTargets(alloc, workspace, testWriteMutationInput(path))) {
            .target_resolution_failure => return error.TestUnexpectedResult,
            .prepared => |value| value,
        };
        defer prepared.deinit(alloc);
        std.testing.expectEqual(case.control, prepared.control_file) catch |err| {
            std.debug.print("path {s}\n", .{path});
            return err;
        };
    }
    // The person's own skills and global rules still go to the reviewer in auto mode.
    const skill = try std.mem.print(&path_buf, "{s}/home/.fx/skills/new/SKILL.md", .{alias});
    try std.testing.expect(try control_file_targets.guidesAgent(alloc, null, skill));
}

test "a symlinked guidance file's destination named in another Unicode form still guides the agent" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx");
    // The dotfiles folder is made with its accent as one letter (NFC), and the link names it with a separate one.
    try tmp.dir.createDirPath(io, "dotfiles/Caf\u{E9}");
    try tmp.dir.writeFile(io, .{ .sub_path = "dotfiles/Caf\u{E9}/AGENTS.md", .data = "rules\n" });
    const top = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(top);
    const nfc = try std.Io.Dir.path.join(alloc, &.{ top, "dotfiles/Caf\u{E9}" });
    defer alloc.free(nfc);
    const nfd = try std.Io.Dir.path.join(alloc, &.{ top, "dotfiles/Cafe\u{301}" });
    defer alloc.free(nfd);
    if (!testSameFolder(nfc, nfd)) return error.SkipZigTest;
    const destination = try std.Io.Dir.path.join(alloc, &.{ nfd, "AGENTS.md" });
    defer alloc.free(destination);
    try tmp.dir.symLink(io, destination, "home/.fx/AGENTS.md", .{});
    const home = try std.Io.Dir.path.join(alloc, &.{ top, "home" });
    defer alloc.free(home);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    // An edit of the file the link leads to, named as the link names it, changes the person's global rules.
    try std.testing.expect(try control_file_targets.guidesAgent(alloc, null, destination));
    const nfc_destination = try std.Io.Dir.path.join(alloc, &.{ nfc, "AGENTS.md" });
    defer alloc.free(nfc_destination);
    try std.testing.expect(try control_file_targets.guidesAgent(alloc, null, nfc_destination));
    const beside = try std.Io.Dir.path.join(alloc, &.{ nfd, "notes.md" });
    defer alloc.free(beside);
    try std.testing.expect(!try control_file_targets.guidesAgent(alloc, null, beside));
}

test "a FIFO where a control file goes does not hold up a file tool's check" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.createDirPath(io, "workspace/.fx");
    const top = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(top);
    const home = try std.Io.Dir.path.join(alloc, &.{ top, "home" });
    defer alloc.free(home);
    const workspace = try std.Io.Dir.path.join(alloc, &.{ top, "workspace" });
    defer alloc.free(workspace);
    const fifo_c = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    };
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    // Nothing ever opens these to write, so opening one to read would wait for good.
    for ([_][]const u8{ "workspace/.fx/hooks.json", "home/.fx/mcp.json" }) |rest| {
        const fifo = try std.mem.printSentinel(&path_buf, "{s}/{s}", .{ top, rest }, 0);
        if (fifo_c.mkfifo(fifo, 0o600) != 0) return error.SkipZigTest;
    }
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    // The check finishes, and the project's hooks file is still a control file. On a system with no firmlinks, such
    // as Linux, fx opens no folder here, so this guards the check's other opens.
    for ([_]struct { target: []const u8, control: file_mutation_contract.ControlFile }{
        .{ .target = "notes.md", .control = .none },
        .{ .target = ".fx/hooks.json", .control = .person_only },
    }) |case| {
        var prepared = switch (try prepareFileMutationTargets(alloc, workspace, testWriteMutationInput(case.target))) {
            .target_resolution_failure => |failure| {
                std.debug.print("target {s} refused: {s}\n", .{ case.target, @tagName(failure) });
                return error.TestUnexpectedResult;
            },
            .prepared => |value| value,
        };
        defer prepared.deinit(alloc);
        try std.testing.expectEqual(case.control, prepared.control_file);
    }
}

test "a deny path rule holds for a target named through another spelling of the workspace, and an allow does not widen" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/secrets");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const alias = try std.mem.concat(alloc, u8, &.{ "/System/Volumes/Data", workspace });
    defer alloc.free(alias);
    if (!testSameFolder(workspace, alias)) return error.SkipZigTest;
    const target = try std.mem.concat(alloc, u8, &.{ alias, "/secrets/key.txt" });
    defer alloc.free(target);

    var deny = [_]types.PermissionRule{.{ .permission = @constCast("edit"), .pattern = @constCast("secrets/**"), .action = .deny }};
    switch (try evaluateFileMutationTargets(arena, workspace, testWriteMutationInput(target), .yolo, .{ .rules = &deny }, &.{}, &.{})) {
        .policy_denied => {},
        else => return error.TestExpectedPolicyDenied,
    }
    // A deny for a folder the write creates holds too.
    var folder_deny = [_]types.PermissionRule{.{ .permission = @constCast("edit"), .pattern = @constCast("secrets/*"), .action = .deny }};
    const nested = try std.mem.concat(alloc, u8, &.{ alias, "/secrets/new/key.txt" });
    defer alloc.free(nested);
    switch (try evaluateFileMutationTargets(arena, workspace, testWriteMutationInput(nested), .yolo, .{ .rules = &folder_deny }, &.{}, &.{})) {
        .policy_denied => {},
        else => return error.TestExpectedPolicyDenied,
    }
    // An allow rule names only the path as written; the other spelling still asks.
    var allow = [_]types.PermissionRule{.{ .permission = @constCast("edit"), .pattern = @constCast("secrets/**"), .action = .allow }};
    switch (try evaluateFileMutationTargets(arena, workspace, testWriteMutationInput(target), .ask, .{ .rules = &allow }, &.{}, &.{})) {
        .evaluated => |evaluated| try std.testing.expect(evaluated.prompt_required),
        else => return error.TestUnexpectedResult,
    }
}

test "a control file under a folder named in another Unicode form is still a control file" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // The home folder is made with its accent as one letter (NFC) and named with a separate accent (NFD).
    try tmp.dir.createDirPath(io, "Jos\u{E9}/.fx");
    try tmp.dir.createDirPath(io, "workspace");
    const top = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(top);
    const home = try std.Io.Dir.path.join(alloc, &.{ top, "Jos\u{E9}" });
    defer alloc.free(home);
    const other_form = try std.Io.Dir.path.join(alloc, &.{ top, "Jose\u{301}" });
    defer alloc.free(other_form);
    if (!testSameFolder(home, other_form)) return error.SkipZigTest;
    const workspace = try std.Io.Dir.path.join(alloc, &.{ top, "workspace" });
    defer alloc.free(workspace);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const trust = try std.mem.print(&path_buf, "{s}/.fx/hooks-trust.json", .{other_form});
    switch (try prepareFileMutationTargets(alloc, workspace, testWriteMutationInput(trust))) {
        .target_resolution_failure => |failure| try std.testing.expectEqual(file_mutation_contract.FileTargetResolutionFailure.hooks_trust_file, failure),
        .prepared => |value| {
            var prepared = value;
            prepared.deinit(alloc);
            return error.TestExpectedRefusal;
        },
    }
    const mcp = try std.mem.print(&path_buf, "{s}/.fx/mcp.json", .{other_form});
    var prepared = switch (try prepareFileMutationTargets(alloc, workspace, testWriteMutationInput(mcp))) {
        .target_resolution_failure => return error.TestUnexpectedResult,
        .prepared => |value| value,
    };
    defer prepared.deinit(alloc);
    try std.testing.expectEqual(file_mutation_contract.ControlFile.person_only, prepared.control_file);
}

test "no file tool writes inside the control dir, and a file beside it is written" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    try tmp.dir.createDirPath(io_mod.getIo(), "ctrl/sess-1/inbox");
    const root = try std.Io.Dir.path.join(alloc, &.{ workspace, "ctrl" });
    defer alloc.free(root);
    try protectControlRoot(root);
    defer control_root_len = 0;

    for ([_][]const u8{ "ctrl/sess-1/inbox/cmd-1.json", "ctrl/sess-1/wait.json", "ctrl/new-session/inbox/cmd-2.json" }) |path| {
        switch (try prepareFileMutationTargets(alloc, workspace, testWriteMutationInput(path))) {
            .target_resolution_failure => |failure| try std.testing.expectEqual(
                file_mutation_contract.FileTargetResolutionFailure.control_dir,
                failure,
            ),
            .prepared => |value| {
                var prepared = value;
                prepared.deinit(alloc);
                return error.TestExpectedRefusal;
            },
        }
    }
    // A name that only starts like the root is not inside it.
    var beside = switch (try prepareFileMutationTargets(alloc, workspace, testWriteMutationInput("ctrl-notes.txt"))) {
        .target_resolution_failure => return error.TestUnexpectedResult,
        .prepared => |value| value,
    };
    defer beside.deinit(alloc);
}

test "no file tool writes inside the control dir named with letters a file system reads as its ASCII name" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    try tmp.dir.createDirPath(io_mod.getIo(), "tasks");
    const root = try std.Io.Dir.path.join(alloc, &.{ workspace, "tasks" });
    defer alloc.free(root);
    try protectControlRoot(root);
    defer control_root_len = 0;

    for ([_][]const u8{ "ta\u{17F}ks/inbox/cmd-1.json", "ta\u{17F}\u{212A}s/wait.json", "task\u{17F}/wait.json" }) |path| {
        switch (try prepareFileMutationTargets(alloc, workspace, testWriteMutationInput(path))) {
            .target_resolution_failure => |failure| try std.testing.expectEqual(
                file_mutation_contract.FileTargetResolutionFailure.control_dir,
                failure,
            ),
            .prepared => |value| {
                var prepared = value;
                prepared.deinit(alloc);
                std.debug.print("path {s}\n", .{path});
                return error.TestExpectedRefusal;
            },
        }
    }
    // A name that only starts like the root, after folding, is not inside it.
    var beside = switch (try prepareFileMutationTargets(alloc, workspace, testWriteMutationInput("ta\u{17F}ks-notes.txt"))) {
        .target_resolution_failure => return error.TestUnexpectedResult,
        .prepared => |value| value,
    };
    defer beside.deinit(alloc);
}

fn checkHooksTrustFileRefusedAllocationFailures(alloc: std.mem.Allocator, workspace: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    switch (try prepareFileMutationTargets(arena_state.allocator(), workspace, testWriteMutationInput(".fx/hooks-trust.json"))) {
        .target_resolution_failure => |failure| try std.testing.expectEqual(
            file_mutation_contract.FileTargetResolutionFailure.hooks_trust_file,
            failure,
        ),
        .prepared => return error.TestExpectedRefusal,
    }
}

test "out of memory while resolving the hooks trust folder is returned, never read as another file" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base);
    try tmp.dir.createDirPath(io_mod.getIo(), "real/.fx");
    const real = try std.Io.Dir.path.join(alloc, &.{ base, "real" });
    defer alloc.free(real);
    try tmp.dir.symLink(io_mod.getIo(), real, "link", .{ .is_directory = true });
    // HOME reaches the trust file through a symlink, so only the resolved
    // folder names the file the target resolves to.
    const home = try std.Io.Dir.path.join(alloc, &.{ base, "link" });
    defer alloc.free(home);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkHooksTrustFileRefusedAllocationFailures,
        .{real},
    );
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var once: testing_allocator.OneShotFailure = .{ .child = testing_allocator.no_resize, .fail_index = fail_index };
        if (checkHooksTrustFileRefusedAllocationFailures(once.allocator(), real)) |_| {
            if (once.induced) return error.SwallowedOutOfMemoryError;
            break;
        } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
    }
}

test "allowsExternalPath preserves the exact eligible tool set" {
    const expected = [_][]const u8{
        "read_file",
        "glob_files",
        "grep_files",
        "write_file",
        "edit_file",
    };

    try std.testing.expectEqual(expected.len, external_path_tools.len);
    for (expected, external_path_tools) |expected_name, actual_name| {
        try std.testing.expectEqualStrings(expected_name, actual_name);
        try std.testing.expect(allowsExternalPath(expected_name));
    }
    try std.testing.expect(!allowsExternalPath("run_command"));
    try std.testing.expect(!allowsExternalPath("missing_tool"));
}

pub fn displayTargetForPolicy(alloc: std.mem.Allocator, workspace_root: []const u8, target_path: []const u8, target_kind: PermissionTargetKind) ![]u8 {
    return switch (target_kind) {
        .command_cwd => displayCommandTarget(alloc, workspace_root, target_path),
        .path_existing, .path_optional_existing, .path_create_parent, .path_existing_parent => displayPathTarget(alloc, workspace_root, target_path),
        else => alloc.dupe(u8, target_path),
    };
}

pub fn ruleDecisionFor(alloc: std.mem.Allocator, rules: types.PermissionRuleSet, workspace_root: []const u8, tool_name: []const u8, target_path: []const u8, target_kind: PermissionTargetKind) !RuleDecision {
    const permission = permissionNameForTool(tool_name);
    const pattern = try patternForRuleMatch(alloc, workspace_root, tool_name, target_path, target_kind);
    defer alloc.free(pattern);

    // Vision names its image paths with target kind `.none`, so it is named here.
    if (isPathBasedTool(target_kind) or std.mem.eql(u8, permission, "vision")) {
        return evaluatePathRulesetSet(rules, permission, tool_name, pattern) orelse .none;
    }
    const decided = evaluateRulesetForToolSet(rules, permission, tool_name, pattern) orelse .none;
    if (decided == .allow and std.mem.eql(u8, permission, "bash")) {
        if (command_environment.shellPathFromPermissionIdentity(commandIdentityOfTarget(target_path))) |shell_path| {
            if (!try shell_resolver.isKnownSystemShell(alloc, shell_path)) {
                return evaluateRulesetForToolSetWithAllow(rules, permission, tool_name, pattern, false) orelse .none;
            }
        }
    }
    return decided;
}

pub fn ruleDecisionForPermissionPattern(rules: types.PermissionRuleSet, permission: []const u8, pattern: []const u8, fallback: RuleDecision) RuleDecision {
    return evaluateRulesetForToolSet(rules, permission, null, pattern) orelse fallback;
}

/// Returns `rules` with `.allow` entries removed while preserving original
/// order, so a later `.allow` rule cannot shadow an earlier `.deny` or `.ask`
/// rule (for example on a peer-tainted turn). Returns `rules` unchanged when
/// it contains no `.allow` rule; otherwise the returned slice is owned by
/// `arena` and its rule strings remain borrowed.
pub fn stripAllowRules(
    arena: std.mem.Allocator,
    rules: types.PermissionRuleSet,
) std.mem.Allocator.Error!types.PermissionRuleSet {
    var kept: usize = 0;
    for (rules.rules) |rule| {
        if (rule.action != .allow) kept += 1;
    }
    if (kept == rules.rules.len) return rules;
    if (kept == 0) return .{};
    const filtered = try arena.alloc(types.PermissionRule, kept);
    var out: usize = 0;
    for (rules.rules) |rule| {
        if (rule.action == .allow) continue;
        filtered[out] = rule;
        out += 1;
    }
    return .{ .rules = filtered };
}

/// The permission rules every MCP path uses for an agent running in `mode`: none in full access, the
/// host's `rules` otherwise. Each reader passes the mode of the agent that uses the tool. The model is
/// tests/tla/mcp_host/McpRules.tla (`FullAccessIgnoresRules`, `DenyHoldsOutside`, `PathsAgree`).
pub fn mcpRules(mode: types.PermissionMode, rules: types.PermissionRuleSet) types.PermissionRuleSet {
    return if (mode == .yolo) .{} else rules;
}

/// One MCP tool as the rules see it: the alias the model calls it by, and
/// its permission name `mcp_<server>_<tool>`. Only one tool ever has an
/// alias (`src/core/mcp/tool_names.zig`), so an allow is keyed on it; the
/// permission name can be several tools', so it can only deny or ask.
pub const McpNames = struct {
    alias: []const u8,
    permission: []const u8,

    pub fn of(permission: types.McpPermission, alias: []const u8) McpNames {
        return .{
            .alias = if (permission.alias.len > 0) permission.alias else alias,
            .permission = permission.name,
        };
    }
};

/// What `rules` decide for one MCP tool, the one matcher every rule check of
/// an MCP tool uses. `select` is the permission an open is decided as,
/// `mcp_select_tool`, whose target is the tool; null for a call, which the
/// rules name by the tool itself. A deny or ask applies when it matches
/// either name. An allow applies only as `mcpAllowStands` says; otherwise
/// it asks. The last matching rule wins within a layer; own and trailing
/// inherited layers are evaluated separately and combined as the stricter decision.
pub fn mcpRuleDecision(rules: types.PermissionRuleSet, select: ?[]const u8, names: McpNames) RuleDecision {
    const split = rules.inheritedStart();
    const own = mcpRuleDecisionSlice(rules.rules[0..split], select, names);
    if (split == rules.rules.len) return own;
    return stricterRuleDecision(own, mcpRuleDecisionSlice(rules.rules[split..], select, names)).?;
}

fn mcpRuleDecisionSlice(rules: []const types.PermissionRule, select: ?[]const u8, names: McpNames) RuleDecision {
    var decided: RuleDecision = .none;
    for (rules) |rule| {
        const on_alias = mcpRuleMatches(rule, select, names.alias);
        const on_permission = mcpRuleMatches(rule, select, names.permission);
        if (!on_alias and !on_permission and !mcpRuleNamesOlderAlias(rule, select, names)) continue;
        // A call names the tool in the rule's name; an open, in its pattern.
        const exact = !hasWildcard(if (select != null) rule.pattern else rule.permission);
        decided = switch (rule.action) {
            .deny => .deny,
            .ask => .ask,
            .allow => if (mcpAllowStands(on_alias, on_permission, exact)) .allow else .ask,
        };
    }
    return decided;
}

/// Whether an allow stands for an MCP tool, the one rule every MCP allow
/// keeps: rules, saved session rules, and hook matchers. It must match the
/// tool's alias, which names one tool. An allow written to match many names
/// (`exact` false: a wildcard, or a hook matcher that is not a list of names)
/// must match the permission name too, since a hashed alias keeps only the
/// start of its plain name and can read like another server's tool.
pub fn mcpAllowStands(on_alias: bool, on_permission: bool, exact: bool) bool {
    return on_alias and (exact or on_permission);
}

fn hasWildcard(pattern: []const u8) bool {
    return std.mem.findAny(u8, pattern, "*?") != null;
}

fn mcpRuleMatches(rule: types.PermissionRule, select: ?[]const u8, name: []const u8) bool {
    const keyed = select orelse name;
    return wildcard.match(rule.permission, keyed) and permissionPatternMatchesTarget(rule.pattern, name);
}

/// Whether a deny or ask names the tool by an alias an fx before hashed
/// aliases gave it, cut short or numbered (`tool_names.olderFxAliasOf`), as
/// one exact name: in the rule's name for a call, in its pattern for an open.
/// Such a rule keeps holding the tool after an upgrade; an allow never counts.
fn mcpRuleNamesOlderAlias(rule: types.PermissionRule, select: ?[]const u8, names: McpNames) bool {
    if (rule.action == .allow) return false;
    if (select) |permission| {
        return wildcard.match(rule.permission, permission) and !hasWildcard(rule.pattern) and
            tool_names.olderFxAliasOf(rule.pattern, names.permission);
    }
    return !hasWildcard(rule.permission) and tool_names.olderFxAliasOf(rule.permission, names.permission) and
        permissionPatternMatchesTarget(rule.pattern, rule.permission);
}

/// Whether the rules take an MCP tool away: the last rule that names it by
/// either name for every target denies, and no later rule that names it
/// allows or asks, in the order `mcpRuleDecision` reads them. Returns true if
/// either the own layer or the trailing inherited layer hides the tool.
pub fn mcpRulesHide(rules: types.PermissionRuleSet, names: McpNames) bool {
    const split = rules.inheritedStart();
    return mcpRulesHideSlice(rules.rules[0..split], names) or mcpRulesHideSlice(rules.rules[split..], names);
}

fn mcpRulesHideSlice(rules: []const types.PermissionRule, names: McpNames) bool {
    var last_global_deny: ?usize = null;
    for (rules, 0..) |rule, index| {
        if (!mcpRuleNamesTool(rule, names) or !isGlobalTargetPattern(rule.pattern)) continue;
        last_global_deny = if (rule.action == .deny) index else null;
    }
    const deny_index = last_global_deny orelse return false;
    for (rules[deny_index + 1 ..]) |rule| {
        if (mcpRuleNamesTool(rule, names) and rule.action != .deny) return false;
    }
    return true;
}

fn mcpRuleNamesTool(rule: types.PermissionRule, names: McpNames) bool {
    return wildcard.match(rule.permission, names.alias) or wildcard.match(rule.permission, names.permission) or
        mcpRuleNamesOlderAlias(rule, null, names);
}

/// The target an MCP tool's session grant keeps: its exact identity, so the
/// grant covers that tool and no other with the same name. A host with no
/// catalog has only the alias, which names one tool too.
pub fn mcpGrantTarget(permission: types.McpPermission, alias: []const u8) []const u8 {
    return if (permission.identity.len > 0) permission.identity else alias;
}

/// The grant in `grants` for exactly this tool name and identity target; no
/// pattern in either is read as a wildcard, since a server or tool name can
/// hold any byte.
pub fn mcpGrantMatch(grants: []const types.PermissionGrant, tool_name: []const u8, target: []const u8) ?types.PermissionGrant {
    for (grants) |grant| {
        if (std.mem.eql(u8, grant.tool_name, tool_name) and std.mem.eql(u8, grant.target_path, target)) return grant;
    }
    return null;
}

test "an MCP rule denies or asks by either name and allows only by the alias" {
    // `read.page` on `files`: a hashed alias, and the permission name `read_page` has too.
    const hashed: McpNames = .{ .alias = "mcp_files_read_page_1ab767d02ee36b6a", .permission = "mcp_files_read_page" };
    // `read_page` beside it: its plain alias is its permission name.
    const plain: McpNames = .{ .alias = "mcp_files_read_page", .permission = "mcp_files_read_page" };
    const rule = struct {
        fn of(permission: []const u8, pattern: []const u8, action: types.PermissionAction) types.PermissionRule {
            return .{ .permission = @constCast(permission), .pattern = @constCast(pattern), .action = action };
        }
    }.of;
    const decide = struct {
        fn run(list: []const types.PermissionRule, select: ?[]const u8, names: McpNames) RuleDecision {
            return mcpRuleDecision(.{ .rules = @constCast(list) }, select, names);
        }
    }.run;
    // A deny by the alias or by the permission name beside a broad allow.
    try std.testing.expectEqual(RuleDecision.deny, decide(&.{ rule("mcp_*", "*", .allow), rule(hashed.alias, "*", .deny) }, null, hashed));
    try std.testing.expectEqual(RuleDecision.deny, decide(&.{ rule("mcp_files_*", "*", .allow), rule("mcp_files_read_page", "*", .deny) }, null, hashed));
    try std.testing.expectEqual(RuleDecision.ask, decide(&.{ rule("mcp_files_*", "*", .allow), rule("mcp_files_read_page", "*", .ask) }, null, hashed));
    // An allow by an alias runs the tool that has it, plain or hashed.
    try std.testing.expectEqual(RuleDecision.allow, decide(&.{rule(hashed.alias, "*", .allow)}, null, hashed));
    try std.testing.expectEqual(RuleDecision.allow, decide(&.{rule("mcp_files_read_page", "*", .allow)}, null, plain));
    try std.testing.expectEqual(RuleDecision.allow, decide(&.{rule("mcp_files_*", "*", .allow)}, null, hashed));
    // An allow that matches only the permission name asks.
    try std.testing.expectEqual(RuleDecision.ask, decide(&.{rule("mcp_files_read_page", "*", .allow)}, null, hashed));
    const long: McpNames = .{ .alias = "mcp_prefix-repro-server-whose-name-is-long-enou_c4f370ec0522d66d", .permission = "mcp_prefix-repro-server-whose-name-is-long-enough-to-hash-each-tool_send_message" };
    try std.testing.expectEqual(RuleDecision.ask, decide(&.{rule(long.permission, "*", .allow)}, null, long));
    try std.testing.expectEqual(RuleDecision.ask, decide(&.{rule("mcp_prefix-repro-server-whose-name-is-long-enough-to-hash-each-tool_*", "*", .allow)}, null, long));
    try std.testing.expectEqual(RuleDecision.allow, decide(&.{rule("mcp_prefix-*", "*", .allow)}, null, long));
    // A wildcard that matches the alias but not the permission name asks (W1): T's hashed alias reads like S's tool.
    const server_s = "tttttttttttttttttttt-long-server-name-for-t";
    const w1: McpNames = .{ .alias = "mcp_" ++ server_s ++ "_039eb2aa06e6c0cf", .permission = "mcp_" ++ server_s ++ "he-gate-check-xyz_send_message" };
    try std.testing.expectEqual(RuleDecision.ask, decide(&.{rule("mcp_" ++ server_s ++ "_*", "*", .allow)}, null, w1));
    try std.testing.expectEqual(RuleDecision.allow, decide(&.{rule(w1.alias, "*", .allow)}, null, w1));
    try std.testing.expectEqual(RuleDecision.allow, decide(&.{rule("mcp_*", "*", .allow)}, null, w1));
    try std.testing.expectEqual(RuleDecision.deny, decide(&.{ rule("mcp_*", "*", .allow), rule("mcp_" ++ server_s ++ "_*", "*", .deny) }, null, w1));
    try std.testing.expect(mcpAllowStands(true, false, true) and !mcpAllowStands(true, false, false) and !mcpAllowStands(false, true, true) and mcpAllowStands(true, true, false));
    // Opens are decided as mcp_select_tool with either name as the target.
    try std.testing.expectEqual(RuleDecision.deny, decide(&.{rule("mcp_select_tool", "mcp_files_read_page", .deny)}, "mcp_select_tool", hashed));
    try std.testing.expectEqual(RuleDecision.none, decide(&.{rule("mcp_files_read_page", "*", .deny)}, "mcp_select_tool", hashed));
    // The last rule that applies decides.
    try std.testing.expectEqual(RuleDecision.allow, decide(&.{ rule("mcp_files_*", "*", .deny), rule(hashed.alias, "*", .allow) }, null, hashed));
    try std.testing.expectEqual(RuleDecision.allow, decide(&.{ rule("mcp_*", "*", .deny), rule("mcp_files_read_page", "*", .allow) }, null, plain));
    try std.testing.expect(mcpRulesHide(.{ .rules = @constCast(&[_]types.PermissionRule{rule(hashed.alias, "*", .deny)}) }, hashed));
    try std.testing.expect(mcpRulesHide(.{ .rules = @constCast(&[_]types.PermissionRule{rule("mcp_files_read_page", "*", .deny)}) }, hashed));
    // A later allow by the alias keeps the tool, as it decides the call.
    try std.testing.expect(!mcpRulesHide(.{ .rules = @constCast(&[_]types.PermissionRule{ rule("mcp_*", "*", .deny), rule(hashed.alias, "*", .allow) }) }, hashed));
    try std.testing.expect(mcpRulesHide(.{ .rules = @constCast(&[_]types.PermissionRule{ rule(hashed.alias, "*", .allow), rule("mcp_*", "*", .deny) }) }, hashed));
}

test "an MCP grant matches only its exact name and identity, with no wildcard" {
    const grants = [_]types.PermissionGrant{.{ .tool_name = @constCast("mcp_a_b_c"), .target_path = @constCast("3:a_bc"), .shell_epoch = 0 }};
    try std.testing.expect(mcpGrantMatch(&grants, "mcp_a_b_c", "3:a_bc") != null);
    try std.testing.expect(mcpGrantMatch(&grants, "mcp_a_b_c", "1:ab_c") == null);
    const star = [_]types.PermissionGrant{.{ .tool_name = @constCast("mcp_s_x"), .target_path = @constCast("1:s*"), .shell_epoch = 0 }};
    try std.testing.expect(mcpGrantMatch(&star, "mcp_s_x", "1:sx") == null);
}

pub fn rulesDenyAllTargetsForPermission(rules: types.PermissionRuleSet, permission: []const u8) bool {
    return rulesDenyAllTargetsForPermissionAndTool(rules, permission, null);
}

pub fn rulesDenyAllTargetsForTool(rules: types.PermissionRuleSet, tool_name: []const u8) bool {
    if (isWebFetchToolName(tool_name)) return false;
    return rulesDenyAllTargetsForPermissionAndTool(rules, permissionNameForTool(tool_name), tool_name);
}

/// Whether a rule takes `tool_name` away: a deny of every target keyed by the
/// tool's name, or for `monitor`, which runs commands as the shell tool
/// does, keyed by `shell`. fx leaves such a tool out of the tools it sends
/// and refuses a call of it all the same, by name or through toolbox, even
/// when the call's own permission, such as `bash` for a shell run, has no
/// rule. Only a deny counts, so no allow gets wider.
pub fn rulesHideTool(rules: types.PermissionRuleSet, tool_name: []const u8) bool {
    if (rulesDenyAllTargetsForTool(rules, tool_name)) return true;
    return std.mem.eql(u8, tool_name, "monitor") and rulesDenyAllTargetsForTool(rules, "shell");
}

fn rulesDenyAllTargetsForPermissionAndTool(rules: types.PermissionRuleSet, permission: []const u8, tool_name: ?[]const u8) bool {
    const split = rules.inheritedStart();
    return rulesDenyAllTargetsSlice(rules.rules[0..split], permission, tool_name) or
        rulesDenyAllTargetsSlice(rules.rules[split..], permission, tool_name);
}

fn rulesDenyAllTargetsSlice(rules: []const types.PermissionRule, permission: []const u8, tool_name: ?[]const u8) bool {
    var last_global_deny_index: ?usize = null;
    for (rules, 0..) |rule, index| {
        if (!ruleMatchesPermission(rule.permission, permission, tool_name)) continue;
        if (!isGlobalTargetPattern(rule.pattern)) continue;
        last_global_deny_index = switch (rule.action) {
            .allow, .ask => null,
            .deny => index,
        };
    }

    const deny_index = last_global_deny_index orelse return false;
    for (rules[deny_index + 1 ..]) |rule| {
        if (!ruleMatchesPermission(rule.permission, permission, tool_name)) continue;
        switch (rule.action) {
            .deny => {},
            .allow, .ask => {
                const decision = evaluateRulesetForTool(rules, permission, tool_name, rule.pattern) orelse .none;
                if (decision == .allow or decision == .ask) return false;
            },
        }
    }

    return true;
}

pub fn sessionGrantAllowed(grants: []const types.PermissionGrant, tool_name: []const u8, target_path: []const u8) bool {
    return sessionGrantMatch(grants, tool_name, target_path) != null;
}

/// The grant domain of one reminder (`tool_admission.reminderGrantToolName`).
/// It matches exactly, as command grants do, but no shell refresh retires it.
pub const reminder_grant_prefix = "monitor:reminder:";

/// Whether a session grant permission name belongs to a shell command or a
/// command monitor (`bash`, `monitor:stream`, `monitor:scheduled:<every>`).
/// Each lives in its own tool-name domain so grants never cross between single
/// runs, streams, and schedules while all sharing exact-command + shell-epoch
/// enforcement.
fn isCommandGrantPermission(permission: []const u8) bool {
    return std.mem.eql(u8, permission, "bash") or
        std.mem.eql(u8, permission, "monitor:stream") or
        std.mem.startsWith(u8, permission, "monitor:scheduled:");
}

/// Whether a remembered grant applies in shell approval epoch `shell_epoch`.
/// Command grants (`bash` and monitor command scopes) depend on the epoch: a
/// shell refresh retires them. Every other grant applies in any epoch.
fn grantAppliesInShellEpoch(grant: types.PermissionGrant, shell_epoch: u64) bool {
    if (!isCommandGrantPermission(permissionNameForTool(grant.tool_name))) return true;
    return grant.shell_epoch == shell_epoch;
}

/// Moves a command grant to a newer shell approval epoch. A record from an older
/// epoch never moves a live grant back, so a late write cannot revive a retired
/// approval. Other grants apply in every epoch and keep theirs.
pub fn advanceGrantShellEpoch(grant: *types.PermissionGrant, shell_epoch: u64) void {
    if (!isCommandGrantPermission(permissionNameForTool(grant.tool_name))) return;
    if (shell_epoch > grant.shell_epoch) grant.shell_epoch = shell_epoch;
}

/// The remembered grant that authorizes `target_path`, or null. A command grant
/// matches only in the shell approval epoch it was made in: a refresh retires it.
pub fn sessionGrantMatch(grants: []const types.PermissionGrant, tool_name: []const u8, target_path: []const u8) ?types.PermissionGrant {
    const permission = permissionNameForTool(tool_name);
    const pattern = patternForSessionGrantMatch(tool_name, target_path);

    if (std.mem.eql(u8, permission, web_fetch_permission)) {
        if (!isCanonicalWebFetchDomainPattern(pattern)) return null;
        for (grants) |grant| {
            if (!std.mem.eql(u8, grant.tool_name, web_fetch_permission)) continue;
            if (!isCanonicalWebFetchDomainPattern(grant.target_path)) continue;
            if (std.mem.eql(u8, grant.target_path, pattern)) return grant;
        }
        return null;
    }

    const is_session_message = isSessionMessagePermission(permission);
    if (is_session_message and !isValidSessionMessageGrantTarget(pattern)) return null;

    const shell_epoch = shell_snapshot.processOwner().approvalEpoch();
    const exact = isCommandGrantPermission(permission) or
        std.mem.startsWith(u8, permission, reminder_grant_prefix) or
        is_session_message;
    for (grants) |grant| {
        if (exact) {
            // Command, monitor command, and reminder grants match exact permission
            // domain and exact target identity, never wildcards or other monitor kinds.
            if (!std.mem.eql(u8, permissionNameForTool(grant.tool_name), permission)) continue;
            if (!std.mem.eql(u8, grant.target_path, pattern)) continue;
        } else {
            if (!permissionPatternMatchesTool(grant.tool_name, permission, tool_name)) continue;
            if (!permissionPatternMatchesTarget(grant.target_path, pattern)) continue;
        }
        if (!grantAppliesInShellEpoch(grant, shell_epoch)) continue;
        return grant;
    }
    return null;
}

const path_always_permissions = [_][]const u8{
    "edit",
    "read",
    "glob",
    "grep",
};

pub fn suggestedSessionGrants(alloc: std.mem.Allocator, workspace_root: []const u8, tool_name: []const u8, target_path: []const u8, target_kind: PermissionTargetKind, shell_epoch: u64) ![]types.PermissionGrant {
    const permission = permissionNameForTool(tool_name);
    var grants: std.ArrayList(types.PermissionGrant) = .empty;
    errdefer {
        clearAllowedTools(alloc, &grants);
        grants.deinit(alloc);
    }

    if (isCommandGrantPermission(permission)) {
        const command = patternForSessionGrantMatch(tool_name, target_path);

        try appendOwnedGrant(alloc, &grants, permission, command, shell_epoch);
        return grants.toOwnedSlice(alloc);
    }

    if (isPathBasedTool(target_kind) and workspace_root.len > 0 and pathing.pathInside(workspace_root, target_path)) {
        const workspace_pattern = try directoryTreePattern(alloc, workspace_root);
        defer alloc.free(workspace_pattern);

        for (path_always_permissions) |path_permission| {
            try appendOwnedGrant(alloc, &grants, path_permission, workspace_pattern, shell_epoch);
        }
        return grants.toOwnedSlice(alloc);
    }

    if (isPathBasedTool(target_kind)) {
        if (try externalPathGrantRoot(alloc, workspace_root, target_path)) |external_root| {
            defer alloc.free(external_root);
            const external_pattern = try directoryTreePattern(alloc, external_root);
            defer alloc.free(external_pattern);

            try appendOwnedGrant(alloc, &grants, permission, external_pattern, shell_epoch);
            return grants.toOwnedSlice(alloc);
        }
    }

    const pattern = patternForSessionGrantMatch(tool_name, target_path);
    if (isSessionMessagePermission(permission) and !isValidSessionMessageGrantTarget(pattern)) {
        return grants.toOwnedSlice(alloc);
    }
    try appendOwnedGrant(alloc, &grants, permission, pattern, shell_epoch);
    return grants.toOwnedSlice(alloc);
}

fn sessionMessageTargetForCall(arena: std.mem.Allocator, arguments_json: []const u8) std.mem.Allocator.Error![]const u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, arena, arguments_json, .{
        .duplicate_field_behavior = .@"error",
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return arena.dupe(u8, "session_message"),
    };
    defer parsed.deinit();
    if (parsed.value != .object) return arena.dupe(u8, "session_message");
    if (tool_args.optionalStringArg(parsed.value.object, "action")) |action| {
        if (std.mem.eql(u8, action, "list")) return arena.dupe(u8, "list");
        if (std.mem.eql(u8, action, "status")) return arena.dupe(u8, "status");
    }
    return arena.dupe(u8, "session_message");
}

fn isSessionMessagePermission(permission: []const u8) bool {
    if (comptime !(experiment_build.native and build_options.builtin_tools)) return false;
    return std.mem.eql(u8, permission, "session_message") or std.mem.startsWith(u8, permission, "session_message:");
}

fn isValidSessionMessageGrantTarget(pattern: []const u8) bool {
    const trimmed = std.mem.trim(u8, pattern, &std.ascii.whitespace);
    if (trimmed.len == 0 or trimmed.len != pattern.len) return false;
    if (isGlobalTargetPattern(trimmed) or containsWildcard(trimmed)) return false;
    if (std.mem.eql(u8, trimmed, "list") or std.mem.eql(u8, trimmed, "status")) return true;
    if (!std.mem.startsWith(u8, trimmed, "send:")) return false;
    const recipient = trimmed["send:".len..];
    if (recipient.len == 0) return false;
    for (recipient) |byte| {
        if (std.ascii.isWhitespace(byte)) return false;
    }
    return true;
}

const FileGrantOfferError = error{
    OutOfMemory,
    UnsupportedFileGrantOffer,
    ScopeProjectionTooLarge,
};

pub fn structuredFileGrantOffer(
    alloc: std.mem.Allocator,
    workspace_root: []const u8,
    tool_name: []const u8,
    targets: file_mutation_contract.PolicyEvaluatedFileTargets,
) FileGrantOfferError!file_mutation_contract.FileGrantOffer {
    if (!file_mutation_contract.isToolName(tool_name)) {
        return error.UnsupportedFileGrantOffer;
    }

    var grants: std.ArrayList(types.PermissionGrant) = .empty;
    errdefer {
        clearAllowedTools(alloc, &grants);
        grants.deinit(alloc);
    }
    for (targets.items) |target| {
        const suggestions = suggestedSessionGrants(
            alloc,
            workspace_root,
            tool_name,
            targets.permissionPath(target),
            .path_existing,
            shell_snapshot.processOwner().approvalEpoch(),
        ) catch return error.OutOfMemory;
        defer types.freePermissionGrantSlice(alloc, suggestions);
        for (suggestions) |grant| {
            if (!isStructuredFilePermission(grant.tool_name)) {
                return error.UnsupportedFileGrantOffer;
            }
            try appendNormalizedFileGrant(
                alloc,
                &grants,
                grant.tool_name,
                grant.target_path,
            );
        }
    }
    if (grants.items.len == 0) return error.UnsupportedFileGrantOffer;

    const scope: file_mutation_contract.FileApprovalScope = switch (targets.anchor.scope) {
        .workspace => blk: {
            const workspace_pattern = directoryTreePattern(
                alloc,
                workspace_root,
            ) catch return error.OutOfMemory;
            defer alloc.free(workspace_pattern);
            _ = literalDirectoryTreeRoot(workspace_pattern) orelse
                return error.UnsupportedFileGrantOffer;
            for (grants.items) |grant| {
                if (!std.mem.eql(u8, grant.target_path, workspace_pattern)) {
                    return error.UnsupportedFileGrantOffer;
                }
            }
            break :blk .workspace_files;
        },
        .external => blk: {
            const first_root = literalDirectoryTreeRoot(
                grants.items[0].target_path,
            ) orelse return error.UnsupportedFileGrantOffer;
            for (grants.items[1..]) |grant| {
                const root = literalDirectoryTreeRoot(grant.target_path) orelse
                    return error.UnsupportedFileGrantOffer;
                if (!std.mem.eql(u8, first_root, root)) {
                    return error.UnsupportedFileGrantOffer;
                }
            }
            const encoded_root = text_utils.encodeTerminalSafePathTail(
                alloc,
                first_root,
                file_mutation_contract.max_external_scope_tail_bytes,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.PathBasenameTooLong => return error.ScopeProjectionTooLarge,
            };
            break :blk .{ .external_tree = encoded_root.bytes };
        },
    };
    errdefer switch (scope) {
        .workspace_files => {},
        .external_tree => |root_tail| alloc.free(@constCast(root_tail)),
    };

    return .{
        .grants = try grants.toOwnedSlice(alloc),
        .scope = scope,
    };
}

fn isStructuredFilePermission(permission: []const u8) bool {
    for (path_always_permissions) |candidate| {
        if (std.mem.eql(u8, permission, candidate)) return true;
    }
    return false;
}

fn appendNormalizedFileGrant(
    alloc: std.mem.Allocator,
    grants: *std.ArrayList(types.PermissionGrant),
    permission: []const u8,
    pattern: []const u8,
) error{OutOfMemory}!void {
    var index: usize = 0;
    while (index < grants.items.len) {
        const current = grants.items[index];
        if (!std.mem.eql(u8, current.tool_name, permission)) {
            index += 1;
            continue;
        }
        if (std.mem.eql(u8, current.target_path, pattern) or
            directoryTreePatternContains(current.target_path, pattern))
        {
            return;
        }
        if (directoryTreePatternContains(pattern, current.target_path)) {
            const removed = grants.orderedRemove(index);
            types.freePermissionGrant(alloc, removed);
            continue;
        }
        index += 1;
    }
    try appendOwnedGrant(alloc, grants, permission, pattern, shell_snapshot.processOwner().approvalEpoch());
}

fn directoryTreePatternContains(
    broader_pattern: []const u8,
    narrower_pattern: []const u8,
) bool {
    const broader_root = directoryTreeRoot(broader_pattern) orelse return false;
    const narrower_root = directoryTreeRoot(narrower_pattern) orelse return false;
    return std.mem.eql(u8, broader_root, narrower_root) or
        pathing.pathInside(broader_root, narrower_root);
}

fn directoryTreeRoot(pattern: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, pattern, "/**")) return null;
    const root = pattern[0 .. pattern.len - "/**".len];
    return if (root.len == 0) "/" else root;
}

fn literalDirectoryTreeRoot(pattern: []const u8) ?[]const u8 {
    const root = directoryTreeRoot(pattern) orelse return null;
    if (std.mem.findScalar(u8, root, '*') != null) return null;
    if (std.mem.findScalar(u8, root, '?') != null) return null;
    return root;
}

fn appendOwnedGrant(
    alloc: std.mem.Allocator,
    grants: *std.ArrayList(types.PermissionGrant),
    permission_name: []const u8,
    pattern: []const u8,
    shell_epoch: u64,
) !void {
    try types.appendPermissionGrantCopy(alloc, grants, .{
        .tool_name = @constCast(permission_name),
        .target_path = @constCast(pattern),
        .shell_epoch = shell_epoch,
    });
}

fn formatPermissionsStatus(
    alloc: std.mem.Allocator,
    workspace_root: []const u8,
    mode: types.PermissionMode,
    grants: []const types.PermissionGrant,
    rules: types.PermissionRuleSet,
) ![]u8 {
    const live = try liveSessionGrants(alloc, grants);
    defer alloc.free(live);
    return (output_contracts.PermissionsSnapshot{
        .workspace_root = workspace_root,
        .mode = mode,
        .grants = live,
        .rules = rules,
    }).renderText(alloc);
}

/// Reports whether a remembered session grant still applies. A shell refresh
/// retires the shell command grants made before it.
fn sessionGrantIsLive(grant: types.PermissionGrant) bool {
    return grantAppliesInShellEpoch(grant, shell_snapshot.processOwner().approvalEpoch());
}

pub fn liveSessionGrantCount(grants: []const types.PermissionGrant) usize {
    var count: usize = 0;
    for (grants) |grant| {
        if (sessionGrantIsLive(grant)) count += 1;
    }
    return count;
}

/// Copies the grants that still apply, for display. Caller frees the slice;
/// the grant strings stay borrowed.
pub fn liveSessionGrants(alloc: std.mem.Allocator, grants: []const types.PermissionGrant) ![]types.PermissionGrant {
    var live: std.ArrayList(types.PermissionGrant) = .empty;
    errdefer live.deinit(alloc);
    for (grants) |grant| {
        if (sessionGrantIsLive(grant)) try live.append(alloc, grant);
    }
    return live.toOwnedSlice(alloc);
}

pub fn permissionNameForTool(tool_name: []const u8) []const u8 {
    if (std.mem.eql(u8, tool_name, "read_file")) return "read";
    if (file_mutation_contract.isToolName(tool_name)) return "edit";
    if (std.mem.eql(u8, tool_name, "glob_files")) return "glob";
    if (std.mem.eql(u8, tool_name, "grep_files")) return "grep";
    if (std.mem.eql(u8, tool_name, "run_command")) return "bash";
    if (isWebFetchToolName(tool_name)) return web_fetch_permission;
    if (std.mem.eql(u8, tool_name, "skill") or std.mem.eql(u8, tool_name, "install_skill")) return "skill";
    return tool_name;
}

/// Returns the persistent rule pattern for a session grant. Caller owns the returned slice.
fn permissionRulePatternForGrant(alloc: std.mem.Allocator, workspace_root: []const u8, permission_name: []const u8, pattern: []const u8) ![]u8 {
    const permission = permissionNameForTool(permission_name);
    if (isWebSearchToolName(permission)) return alloc.dupe(u8, "*");
    if (std.mem.eql(u8, permission, web_fetch_permission)) return canonicalWebFetchDomainPattern(alloc, pattern);
    if (std.mem.eql(u8, permission, "bash")) {
        return alloc.dupe(u8, commandIdentityOfTarget(pattern));
    }

    if (std.mem.eql(u8, permission, "url") or
        std.mem.eql(u8, permission, "skill"))
    {
        return alloc.dupe(u8, pattern);
    }

    if (std.Io.Dir.path.isAbsolute(pattern) and pathing.pathInside(workspace_root, pattern)) {
        if (directoryTreePatternMatches(pattern, workspace_root)) return alloc.dupe(u8, "*");

        // Out of memory is returned: rules match paths relative to the
        // workspace, so the absolute pattern in its place would save a rule
        // that matches nothing.
        const relative = try std.Io.Dir.path.relativeAlloc(alloc, "/", null, workspace_root, pattern);
        if (relative.len == 0) {
            alloc.free(relative);
            return alloc.dupe(u8, "*");
        }
        return relative;
    }

    return alloc.dupe(u8, pattern);
}

fn patternForRuleMatch(alloc: std.mem.Allocator, workspace_root: []const u8, tool_name: []const u8, target_path: []const u8, target_kind: PermissionTargetKind) ![]u8 {
    const permission = permissionNameForTool(tool_name);
    if (std.mem.eql(u8, permission, web_fetch_permission)) {
        return alloc.dupe(u8, target_path);
    }
    if (std.mem.eql(u8, permission, "bash")) {
        return alloc.dupe(u8, command_environment.commandFromPermissionIdentity(commandIdentityOfTarget(target_path)));
    }
    return displayTargetForPolicy(alloc, workspace_root, target_path, target_kind);
}

pub fn patternForSessionGrantMatch(tool_name: []const u8, target_path: []const u8) []const u8 {
    const permission = permissionNameForTool(tool_name);
    if (isCommandGrantPermission(permission)) return commandIdentityOfTarget(target_path);
    return target_path;
}

/// The two parts of a command's permission target (`commandTarget`): the folder as `commandTarget` wrote it, and the
/// command identity.
const CommandTargetParts = struct { written_cwd: []const u8, identity: []const u8 };

/// A command's permission target: the folder it runs in, then `::`, then its command identity. The folder's `%` and
/// `:` are written as `%25` and `%3A`, so the first `::` always ends the folder whatever the folder is named, and the
/// command keeps any `::` of its own. A folder without either character reads as before. The caller owns the result.
pub fn commandTarget(alloc: std.mem.Allocator, cwd: []const u8, identity: []const u8) std.mem.Allocator.Error![]u8 {
    var escaped: usize = 0;
    for (cwd) |byte| escaped += @intFromBool(byte == '%' or byte == ':');
    const out = try alloc.alloc(u8, cwd.len + 2 * escaped + 2 + identity.len);
    var at: usize = 0;
    for (cwd) |byte| {
        const escape: ?*const [3]u8 = switch (byte) {
            '%' => "%25",
            ':' => "%3A",
            else => null,
        };
        if (escape) |text| {
            @memcpy(out[at..][0..3], text);
            at += 3;
        } else {
            out[at] = byte;
            at += 1;
        }
    }
    @memcpy(out[at..][0..2], "::");
    @memcpy(out[at + 2 ..], identity);
    return out;
}

/// `target`'s folder and identity, split at its first `::`, or null when it has none. Every reader of a command target
/// splits it here, so a rule, a grant, and the prompt all see the same command.
pub fn commandTargetParts(target: []const u8) ?CommandTargetParts {
    const separator = std.mem.find(u8, target, "::") orelse return null;
    return .{ .written_cwd = target[0..separator], .identity = target[separator + 2 ..] };
}

/// The folder `commandTarget` wrote as `written_cwd`, as a path. The caller owns the result.
pub fn commandTargetCwd(alloc: std.mem.Allocator, written_cwd: []const u8) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacityPrecise(alloc, written_cwd.len);
    var index: usize = 0;
    while (index < written_cwd.len) {
        const rest = written_cwd[index..];
        if (std.mem.startsWith(u8, rest, "%25")) {
            out.appendAssumeCapacity('%');
            index += 3;
        } else if (std.mem.startsWith(u8, rest, "%3A")) {
            out.appendAssumeCapacity(':');
            index += 3;
        } else {
            out.appendAssumeCapacity(written_cwd[index]);
            index += 1;
        }
    }
    return out.toOwnedSlice(alloc);
}

/// The command identity a rule or grant matches in `target`: the part after the folder of a command target, or
/// `target` itself when it is an identity or a bare command.
fn commandIdentityOfTarget(target: []const u8) []const u8 {
    if (command_environment.isExplicitPermissionCommandIdentity(target)) return target;
    const parts = commandTargetParts(target) orelse return target;
    return parts.identity;
}

fn isPathBasedTool(target_kind: PermissionTargetKind) bool {
    return switch (target_kind) {
        .path_existing, .path_optional_existing, .path_create_parent, .path_existing_parent => true,
        else => false,
    };
}

/// The folder a grant for an outside path covers, or null when the path has none. Caller owns the returned
/// slice. Out of memory is returned: null in its place would save a grant of the one file instead.
fn externalPathGrantRoot(alloc: std.mem.Allocator, workspace_root: []const u8, target_path: []const u8) std.mem.Allocator.Error!?[]u8 {
    if (!std.Io.Dir.path.isAbsolute(target_path)) return null;
    if (workspace_root.len > 0 and pathing.pathInside(workspace_root, target_path)) return null;

    const stat = std.Io.Dir.cwd().statFile(io_mod.getIo(), target_path, .{}) catch null;
    if (stat) |s| {
        if (s.kind == .directory) return try alloc.dupe(u8, target_path);
    }

    const parent = std.Io.Dir.path.dirname(target_path) orelse return null;
    return try alloc.dupe(u8, parent);
}

fn directoryTreePattern(alloc: std.mem.Allocator, dir_path: []const u8) ![]u8 {
    if (std.mem.endsWith(u8, dir_path, "/")) return alloc.print("{s}**", .{dir_path});
    return alloc.print("{s}/**", .{dir_path});
}

fn evaluateRulesetForToolSet(rules: types.PermissionRuleSet, permission: []const u8, tool_name: ?[]const u8, pattern: []const u8) ?RuleDecision {
    return evaluateRulesetForToolSetWithAllow(rules, permission, tool_name, pattern, true);
}

fn evaluateRulesetForToolSetWithAllow(rules: types.PermissionRuleSet, permission: []const u8, tool_name: ?[]const u8, pattern: []const u8, include_allow: bool) ?RuleDecision {
    const split = rules.inheritedStart();
    const own = evaluateRulesetForToolWithAllow(rules.rules[0..split], permission, tool_name, pattern, include_allow);
    if (split == rules.rules.len) return own;
    return stricterRuleDecision(own, evaluateRulesetForToolWithAllow(rules.rules[split..], permission, tool_name, pattern, include_allow));
}

fn evaluatePathRulesetSet(rules: types.PermissionRuleSet, permission: []const u8, tool_name: ?[]const u8, path: []const u8) ?RuleDecision {
    const split = rules.inheritedStart();
    const own = evaluatePathRuleset(rules.rules[0..split], permission, tool_name, path);
    if (split == rules.rules.len) return own;
    return stricterRuleDecision(own, evaluatePathRuleset(rules.rules[split..], permission, tool_name, path));
}

fn evaluateRulesetForTool(rules: []const types.PermissionRule, permission: []const u8, tool_name: ?[]const u8, pattern: []const u8) ?RuleDecision {
    return evaluateRulesetForToolWithAllow(rules, permission, tool_name, pattern, true);
}

fn evaluateRulesetForToolWithAllow(rules: []const types.PermissionRule, permission: []const u8, tool_name: ?[]const u8, pattern: []const u8, include_allow: bool) ?RuleDecision {
    if (std.mem.eql(u8, permission, web_fetch_permission)) {
        return evaluateWebFetchRuleset(rules, pattern);
    }

    var matched: ?RuleDecision = null;
    for (rules) |rule| {
        if (!include_allow and rule.action == .allow) continue;
        if (!ruleMatchesPermission(rule.permission, permission, tool_name)) continue;
        const action: RuleDecision = switch (rule.action) {
            .allow => .allow,
            .ask => .ask,
            .deny => .deny,
        };
        if (!ruleTargetMatches(permission, action, rule.pattern, pattern)) continue;
        matched = action;
    }
    return matched;
}

/// `evaluateRulesetForTool` for a file path. On a case-insensitive or folding file system, a path spelled in
/// another case, or with a letter it reads as an ASCII one, is the same file (`name_fold.zig`), so a deny or
/// ask rule also matches the folded path; an allow matches only as written, so it never covers more. The
/// result is the stricter of the exact pass and the folded pass, so a folded ask never weakens an exact deny,
/// and with nothing folded both passes agree with the exact one. The last matching rule wins in each pass.
fn evaluatePathRuleset(rules: []const types.PermissionRule, permission: []const u8, tool_name: ?[]const u8, path: []const u8) ?RuleDecision {
    const exact = evaluateRulesetForTool(rules, permission, tool_name, path);
    var folded: ?RuleDecision = null;
    for (rules) |rule| {
        if (!ruleMatchesPermission(rule.permission, permission, tool_name)) continue;
        const action: RuleDecision = switch (rule.action) {
            .allow => .allow,
            .ask => .ask,
            .deny => .deny,
        };
        const matches = ruleTargetMatches(permission, action, rule.pattern, path) or
            (action != .allow and (name_fold.directoryTreeMatches(rule.pattern, path) or name_fold.globMatch(rule.pattern, path)));
        if (matches) folded = action;
    }
    return stricterRuleDecision(exact, folded);
}

fn stricterRuleDecision(a: ?RuleDecision, b: ?RuleDecision) ?RuleDecision {
    const rank = struct {
        fn of(decision: ?RuleDecision) u2 {
            return switch (decision orelse return 0) {
                .none => 0,
                .allow => 1,
                .ask => 2,
                .deny => 3,
            };
        }
    }.of;
    return if (rank(b) > rank(a)) b else a;
}

fn evaluateWebFetchRuleset(rules: []const types.PermissionRule, pattern: []const u8) ?RuleDecision {
    if (!isCanonicalWebFetchDomainPattern(pattern)) return null;

    var matched: ?RuleDecision = null;
    for (rules) |rule| {
        if (!webFetchRuleApplies(rule, pattern)) continue;
        matched = switch (rule.action) {
            .allow => .allow,
            .ask => .ask,
            .deny => .deny,
        };
    }
    return matched;
}

/// Whether `rule` decides a web_fetch call whose target is the canonical `domain:<host>` `target`.
/// An allow matches only its exact canonical host, so a broad allow never authorizes a host.
/// A deny or ask matches through the same permission and pattern wildcards as other tools,
/// so `"*"`, `"web_fetch"`, and `domain:*` restrict every host they cover. Its `domain:`
/// pattern is compared lowercased with one trailing dot removed, as the target is.
fn webFetchRuleApplies(rule: types.PermissionRule, target: []const u8) bool {
    if (rule.action == .allow) {
        return std.mem.eql(u8, rule.permission, web_fetch_permission) and
            isCanonicalWebFetchDomainPattern(rule.pattern) and
            std.mem.eql(u8, rule.pattern, target);
    }
    if (!ruleMatchesPermission(rule.permission, web_fetch_permission, null)) return false;
    if (std.mem.eql(u8, rule.pattern, "*")) return true;
    var buf: [max_web_fetch_domain_pattern_len]u8 = undefined;
    const pattern = normalizedWebFetchDomainPattern(rule.pattern, &buf) orelse return false;
    return wildcard.match(pattern, target);
}

/// The longest host name, without its trailing dot, plus the `domain:` prefix.
const max_web_fetch_domain_pattern_len = "domain:".len + 253;

/// Writes a `domain:` pattern into `buf` with its host lowercased and one trailing dot removed,
/// the same host rule the fetch target uses. Returns null when `pattern` is not a `domain:`
/// pattern or does not fit `buf`.
fn normalizedWebFetchDomainPattern(pattern: []const u8, buf: []u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, pattern, "domain:")) return null;
    const host = stripOneRootDot(pattern["domain:".len..]);
    const len = "domain:".len + host.len;
    if (len > buf.len) return null;
    @memcpy(buf[0.."domain:".len], "domain:");
    for (host, 0..) |char, index| {
        buf["domain:".len + index] = std.ascii.toLower(char);
    }
    return buf[0..len];
}

/// Counts web_fetch rules that can never decide a fetch, so `/allowlist` can warn about them.
/// An allow is ignored unless its pattern is an exact canonical `domain:<host>`. A deny or ask
/// is ignored unless its pattern is `*` or a `domain:` pattern that fits the buffer. A `domain:`
/// pattern is checked only for length, so a `domain:` deny that matches no host is not counted.
pub fn webFetchRuleWarningCount(rules: []const types.PermissionRule) usize {
    var count: usize = 0;
    var buf: [max_web_fetch_domain_pattern_len]u8 = undefined;
    for (rules) |rule| {
        if (!std.mem.eql(u8, rule.permission, web_fetch_permission)) continue;
        const never_applies = switch (rule.action) {
            .allow => !isCanonicalWebFetchDomainPattern(rule.pattern),
            .ask, .deny => !std.mem.eql(u8, rule.pattern, "*") and
                normalizedWebFetchDomainPattern(rule.pattern, &buf) == null,
        };
        if (never_applies) count += 1;
    }
    return count;
}

fn ruleMatchesPermission(rule_permission: []const u8, permission: []const u8, tool_name: ?[]const u8) bool {
    if (wildcard.match(rule_permission, permission)) return true;
    const name = tool_name orelse return false;
    if (wildcard.match(rule_permission, name)) return true;
    return false;
}

fn permissionPatternMatchesTool(pattern: []const u8, permission: []const u8, tool_name: ?[]const u8) bool {
    return ruleMatchesPermission(pattern, permission, tool_name);
}

fn permissionPatternMatchesTarget(pattern: []const u8, candidate: []const u8) bool {
    if (directoryTreePatternMatches(pattern, candidate)) return true;
    return wildcard.match(pattern, candidate);
}

fn ruleTargetMatches(permission: []const u8, action: RuleDecision, pattern: []const u8, candidate: []const u8) bool {
    if (action != .allow or
        !std.mem.eql(u8, permission, "bash"))
    {
        return permissionPatternMatchesTarget(pattern, candidate);
    }

    if (!containsWildcard(pattern)) return std.mem.eql(u8, pattern, candidate);
    if (!isStaticCommand(pattern, true) or !isStaticCommand(candidate, false)) return false;
    return staticCommandWildcardMatch(pattern, candidate);
}

fn containsWildcard(pattern: []const u8) bool {
    return std.mem.findScalar(u8, pattern, '*') != null or
        std.mem.findScalar(u8, pattern, '?') != null;
}

fn isStaticCommand(command: []const u8, allow_wildcards: bool) bool {
    if (command.len == 0) return false;
    if (firstWordIsAssignment(command)) return false;

    var index: usize = 0;
    var in_word = false;
    while (index < command.len) {
        const char = command[index];
        if (char == ' ' or char == '\t') {
            if (!in_word) return false;
            while (index < command.len and (command[index] == ' ' or command[index] == '\t')) : (index += 1) {}
            if (index == command.len) return false;
            in_word = false;
            continue;
        }

        if (char == '\'') {
            const literal_start = index + 1;
            const literal_end = std.mem.findScalarPos(u8, command, literal_start, '\'') orelse return false;
            const literal = command[literal_start..literal_end];
            if (!std.unicode.utf8ValidateSlice(literal)) return false;
            if (std.mem.findScalar(u8, literal, 0) != null or
                std.mem.findScalar(u8, literal, '\r') != null or
                std.mem.findScalar(u8, literal, '\n') != null)
            {
                return false;
            }
            in_word = true;
            index = literal_end + 1;
            continue;
        }

        if (!isStaticUnquotedByte(char) and !(allow_wildcards and (char == '*' or char == '?'))) return false;
        in_word = true;
        index += 1;
    }
    return in_word;
}

fn firstWordIsAssignment(command: []const u8) bool {
    const first_word_end = std.mem.findAny(u8, command, " \t") orelse command.len;
    const first_word = command[0..first_word_end];
    const equals = std.mem.findScalar(u8, first_word, '=') orelse return false;
    const name = first_word[0..equals];
    if (name.len == 0 or (!std.ascii.isAlphabetic(name[0]) and name[0] != '_')) return false;
    for (name[1..]) |char| {
        if (!std.ascii.isAlphanumeric(char) and char != '_') return false;
    }
    return true;
}

fn isStaticUnquotedByte(char: u8) bool {
    return std.ascii.isAlphanumeric(char) or switch (char) {
        '_', '.', '/', ',', ':', '+', '=', '%', '@', '-' => true,
        else => false,
    };
}

fn staticCommandWildcardMatch(pattern: []const u8, candidate: []const u8) bool {
    var pattern_index: usize = 0;
    var candidate_index: usize = 0;
    var in_single_quote = false;
    var star_index: ?usize = null;
    var star_candidate_index: usize = 0;

    while (candidate_index < candidate.len) {
        if (pattern_index < pattern.len) {
            const char = pattern[pattern_index];
            if (!in_single_quote and char == '*') {
                star_index = pattern_index;
                pattern_index += 1;
                star_candidate_index = candidate_index;
                continue;
            }
            if ((!in_single_quote and char == '?') or char == candidate[candidate_index]) {
                if (char == '\'') in_single_quote = !in_single_quote;
                pattern_index += 1;
                candidate_index += 1;
                continue;
            }
        }

        const star = star_index orelse return false;
        star_candidate_index += 1;
        candidate_index = star_candidate_index;
        pattern_index = star + 1;
        in_single_quote = false;
    }

    while (pattern_index < pattern.len and !in_single_quote and pattern[pattern_index] == '*') : (pattern_index += 1) {}
    return pattern_index == pattern.len;
}

fn directoryTreePatternMatches(pattern: []const u8, candidate: []const u8) bool {
    if (!std.mem.endsWith(u8, pattern, "/**")) return false;
    if (std.mem.eql(u8, pattern, "/**")) return std.mem.startsWith(u8, candidate, "/");

    const dir = pattern[0 .. pattern.len - "/**".len];
    if (std.mem.eql(u8, candidate, dir)) return true;
    return candidate.len > dir.len and
        std.mem.startsWith(u8, candidate, dir) and
        candidate[dir.len] == '/';
}

fn isGlobalTargetPattern(pattern: []const u8) bool {
    if (pattern.len == 0) return false;
    for (pattern) |char| {
        if (char != '*') return false;
    }
    return true;
}

/// The bytes `fetch_args.validate` trims from a `web_fetch` URL before it
/// fetches, so a rule judges the URL that is fetched.
const web_fetch_url_whitespace = " \t\r\n";

pub fn webFetchDomainTargetForUrl(alloc: std.mem.Allocator, raw_url: []const u8) ![]u8 {
    const url = std.mem.trim(u8, raw_url, web_fetch_url_whitespace);
    // The host comes from the reader `url_policy.normalize` fetches with, so
    // a rule judges the host that is fetched. The fetch refuses a URL the
    // reader cannot read, and one with user info.
    const parts = switch (url_reader.read(url)) {
        .url => |parts| parts,
        .unreadable => return error.InvalidToolArguments,
    };
    if (parts.has_user_info) return error.InvalidToolArguments;
    return canonicalWebFetchDomainPattern(alloc, parts.host);
}

pub fn canonicalWebFetchDomainPattern(alloc: std.mem.Allocator, raw: []const u8) ![]u8 {
    const host_raw = if (std.mem.startsWith(u8, raw, "domain:")) raw["domain:".len..] else raw;
    if (std.mem.find(u8, host_raw, "://") != null) return error.InvalidToolArguments;
    if (std.mem.findScalar(u8, host_raw, '/') != null) return error.InvalidToolArguments;
    if (std.mem.findScalar(u8, host_raw, '*') != null) return error.InvalidToolArguments;
    if (std.mem.findScalar(u8, host_raw, '?') != null) return error.InvalidToolArguments;

    const host = stripOneRootDot(host_raw);
    if (!isCanonicalizableWebFetchHost(host)) return error.InvalidToolArguments;

    const target = try alloc.alloc(u8, "domain:".len + host.len);
    errdefer alloc.free(target);
    @memcpy(target[0.."domain:".len], "domain:");
    for (host, 0..) |char, index| {
        target["domain:".len + index] = std.ascii.toLower(char);
    }
    return target;
}

pub fn isCanonicalWebFetchDomainPattern(pattern: []const u8) bool {
    if (!std.mem.startsWith(u8, pattern, "domain:")) return false;
    const host = pattern["domain:".len..];
    if (!isCanonicalizableWebFetchHost(host)) return false;
    if (std.mem.endsWith(u8, host, ".")) return false;
    for (host) |char| {
        if (std.ascii.isAlphabetic(char) and std.ascii.isUpper(char)) return false;
    }
    return true;
}

fn stripOneRootDot(host: []const u8) []const u8 {
    if (host.len > 1 and host[host.len - 1] == '.') return host[0 .. host.len - 1];
    return host;
}

fn isCanonicalizableWebFetchHost(host: []const u8) bool {
    if (host.len == 0) return false;
    if (host[0] == '[') return isCanonicalizableWebFetchIpv6Literal(host);
    if (std.mem.findScalar(u8, host, ':') != null) return false;
    var label_len: usize = 0;
    for (host) |char| {
        if (char <= 0x20 or char >= 0x7f) return false;
        if (char == '*' or char == '?' or char == '/' or char == '\\') return false;
        if (char == '.') {
            if (label_len == 0) return false;
            label_len = 0;
            continue;
        }
        if (!std.ascii.isAlphanumeric(char) and char != '-') return false;
        label_len += 1;
    }
    return label_len > 0;
}

fn isCanonicalizableWebFetchIpv6Literal(host: []const u8) bool {
    if (host.len < 3 or host[host.len - 1] != ']') return false;
    const inner = host[1 .. host.len - 1];
    if (std.mem.findScalar(u8, inner, '%') != null) return false;
    for (inner) |char| {
        if (char <= 0x20 or char >= 0x7f) return false;
        if (std.ascii.isAlphabetic(char) and std.ascii.isUpper(char)) return false;
        if (!std.ascii.isHex(char) and char != ':' and char != '.') return false;
    }
    _ = std.Io.net.Ip6Address.parse(inner, 0) catch return false;
    return true;
}

/// Rules match this text, so out of memory is returned: the absolute path in
/// its place would miss a rule written relative to the workspace.
fn displayPathTarget(alloc: std.mem.Allocator, workspace_root: []const u8, target_path: []const u8) ![]u8 {
    if (std.Io.Dir.path.isAbsolute(target_path) and pathing.pathInside(workspace_root, target_path)) {
        const relative = try std.Io.Dir.path.relativeAlloc(alloc, "/", null, workspace_root, target_path);
        if (relative.len == 0) {
            alloc.free(relative);
            return alloc.dupe(u8, ".");
        }
        return relative;
    }
    return alloc.dupe(u8, target_path);
}

/// Rules match this text, so out of memory is returned, as in `displayPathTarget`.
/// The shown folder is written as `commandTarget` writes it, so a folder whose
/// name holds `::` stays apart from the command.
fn displayCommandTarget(alloc: std.mem.Allocator, workspace_root: []const u8, target_path: []const u8) ![]u8 {
    const parts = commandTargetParts(target_path) orelse return alloc.dupe(u8, target_path);
    const cwd = try commandTargetCwd(alloc, parts.written_cwd);
    defer alloc.free(cwd);
    const command = command_environment.commandFromPermissionIdentity(parts.identity);

    const display_cwd = try (if (std.mem.eql(u8, cwd, workspace_root))
        alloc.dupe(u8, ".")
    else if (std.Io.Dir.path.isAbsolute(cwd) and pathing.pathInside(workspace_root, cwd))
        std.Io.Dir.path.relativeAlloc(alloc, "/", null, workspace_root, cwd)
    else
        alloc.dupe(u8, cwd));
    defer alloc.free(display_cwd);

    return commandTarget(alloc, display_cwd, command);
}

fn ownedRuleSet(alloc: std.mem.Allocator, permission: []const u8, pattern: []const u8, action: types.PermissionAction) !types.PermissionRuleSet {
    var rules = types.PermissionRuleSet{
        .rules = try alloc.alloc(types.PermissionRule, 1),
    };
    errdefer alloc.free(rules.rules);

    const owned_permission = try alloc.dupe(u8, permission);
    errdefer alloc.free(owned_permission);

    const owned_pattern = try alloc.dupe(u8, pattern);
    rules.rules[0] = .{
        .permission = owned_permission,
        .pattern = owned_pattern,
        .action = action,
    };
    return rules;
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.find(u8, haystack, needle) != null);
}

fn expectGrant(grant: types.PermissionGrant, permission: []const u8, pattern: []const u8) !void {
    try std.testing.expectEqualStrings(permission, grant.tool_name);
    try std.testing.expectEqualStrings(pattern, grant.target_path);
}

fn checkAllowToolForSessionAllocFailures(alloc: std.mem.Allocator) !void {
    var grants: std.ArrayList(types.PermissionGrant) = .empty;
    defer {
        clearAllowedTools(alloc, &grants);
        grants.deinit(alloc);
    }

    try allowToolForSession(alloc, &grants, "edit", "/tmp/workspace/src/main.zig", 0);
}

fn checkSuggestedSessionGrantsAllocFailures(alloc: std.mem.Allocator) !void {
    const command_grants = try suggestedSessionGrants(alloc, "/tmp/workspace", "run_command", "/tmp/workspace::git status --short", .command_cwd, shell_snapshot.processOwner().approvalEpoch());
    defer types.freePermissionGrantSlice(alloc, command_grants);

    const path_grants = try suggestedSessionGrants(alloc, "/tmp/workspace", "write_file", "/tmp/workspace/src/main.zig", .path_create_parent, shell_snapshot.processOwner().approvalEpoch());
    defer types.freePermissionGrantSlice(alloc, path_grants);
}

test "PermissionEngine stores deduplicates clears replaces and deinitializes owned state" {
    const alloc = std.testing.allocator;

    var engine = PermissionEngine{};
    defer engine.deinit(alloc);

    try engine.allow(alloc, "edit", "/tmp/workspace", 0);
    try engine.allow(alloc, "edit", "/tmp/workspace", 0);

    try std.testing.expectEqual(@as(usize, 1), engine.grants.items.len);

    var first_rules = try ownedRuleSet(alloc, "edit", "src/*", .allow);
    engine.replaceRules(alloc, first_rules);
    first_rules = .{};

    var second_rules = try ownedRuleSet(alloc, "read", "README.md", .ask);
    engine.replaceRules(alloc, second_rules);
    second_rules = .{};

    try std.testing.expectEqual(@as(usize, 1), engine.rules.rules.len);
    try std.testing.expectEqualStrings("read", engine.rules.rules[0].permission);

    engine.clear(alloc);
    try std.testing.expectEqual(@as(usize, 0), engine.grants.items.len);
    try std.testing.expectEqual(@as(usize, 1), engine.rules.rules.len);
}

test "permissionModeLabel maps active permission mode labels" {
    try std.testing.expectEqualStrings("ask", permissionModeLabel(.ask));
    try std.testing.expectEqualStrings("auto", permissionModeLabel(.auto));
    try std.testing.expectEqualStrings("full-access", permissionModeLabel(.yolo));
    try std.testing.expectEqual(PermissionMode.yolo, PermissionMode.parse(permissionModeLabel(.yolo)).?);
    try std.testing.expectEqualStrings("full access", permissionModeDisplayLabel(.yolo));
}

test "permissionDecisionFromIndex maps approval choices" {
    try std.testing.expectEqual(ToolPermissionDecision.once, permissionDecisionFromIndex(0));
    try std.testing.expectEqual(ToolPermissionDecision.always, permissionDecisionFromIndex(1));
    try std.testing.expectEqual(ToolPermissionDecision.deny, permissionDecisionFromIndex(2));
    try std.testing.expectEqual(ToolPermissionDecision.deny, permissionDecisionFromIndex(99));
}

test "sessionGrantAllowed maps tool categories and matches command grants exactly" {
    // Command grants are current only in the snapshot epoch they were made
    // in, so start from a fresh process owner.
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    const grants = [_]types.PermissionGrant{
        .{ .tool_name = @constCast("bash"), .target_path = @constCast("git status"), .shell_epoch = 0 },
        .{ .tool_name = @constCast("edit"), .target_path = @constCast("/tmp/workspace/src/*"), .shell_epoch = 0 },
        .{ .tool_name = @constCast("skill"), .target_path = @constCast("vercel-*"), .shell_epoch = 0 },
    };

    try std.testing.expect(sessionGrantAllowed(&grants, "run_command", "/tmp/workspace::git status"));
    try std.testing.expect(!sessionGrantAllowed(&grants, "run_command", "/tmp/workspace::git status --short"));
    try std.testing.expect(!sessionGrantAllowed(&grants, "run_command", "/tmp/workspace::npm test"));
    try std.testing.expect(sessionGrantAllowed(&grants, "write_file", "/tmp/workspace/src/main.zig"));
    try std.testing.expect(sessionGrantAllowed(&grants, "edit_file", "/tmp/workspace/src/main.zig"));
    try std.testing.expect(sessionGrantAllowed(&grants, "install_skill", "vercel-react-best-practices"));
}

test "session command grants treat wildcard bytes literally" {
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    const grants = [_]types.PermissionGrant{
        .{ .tool_name = @constCast("bash"), .target_path = @constCast("printf '*?'"), .shell_epoch = 0 },
    };

    try std.testing.expect(sessionGrantAllowed(&grants, "run_command", "/tmp/workspace::printf '*?'"));
    try std.testing.expect(!sessionGrantAllowed(&grants, "run_command", "/tmp/workspace::printf 'file?'"));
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

test "a command target keeps a plain folder as written and splits at the folder's end for any folder name" {
    const alloc = std.testing.allocator;
    // A folder without `:` or `%` reads as before, so targets saved before keep their meaning.
    const plain = try commandTarget(alloc, "/tmp/workspace/app", "npm test -- a::b");
    defer alloc.free(plain);
    try std.testing.expectEqualStrings("/tmp/workspace/app::npm test -- a::b", plain);
    try std.testing.expectEqualStrings("npm test -- a::b", commandTargetParts(plain).?.identity);

    for ([_][]const u8{ "/tmp/workspace/x::npm test", "/tmp/a:b/%3A/%25:", "/tmp/::", "/tmp/%" }) |cwd| {
        const target = try commandTarget(alloc, cwd, "touch build.log");
        defer alloc.free(target);
        const parts = commandTargetParts(target).?;
        try std.testing.expectEqualStrings("touch build.log", parts.identity);
        const decoded = try commandTargetCwd(alloc, parts.written_cwd);
        defer alloc.free(decoded);
        try std.testing.expectEqualStrings(cwd, decoded);
        try std.testing.expectEqualStrings("touch build.log", patternForSessionGrantMatch("run_command", target));
    }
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

test "permissionTargetsForCall keeps the parsed Vision request out of the turn arena" {
    const padded = "{\"focus\":\"x\",\"paths\":[\"a.png\"],\"pad\":[" ++ text_utils.repeat("1,", 16 * 1024) ++ "0]}";
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    try std.testing.expectError(error.InvalidToolArguments, permissionTargetsForCall(
        turn.allocator(),
        "/tmp/workspace",
        .{ .id = "vision-padded", .name = "vision", .arguments_json = padded },
        .path_existing,
    ));
    try std.testing.expect(turn.requested_bytes < 4096);
}

test "permissionTargetsForCall rejects duplicate canonical Vision paths with DuplicateVisionPath" {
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
        error.DuplicateVisionPath,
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

    const workspace = try @import("../shared/io.zig").dirRealpathAlloc(alloc, tmp.dir, "workspace");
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

    const workspace = try @import("../shared/io.zig").dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external_file = try @import("../shared/io.zig").dirRealpathAlloc(alloc, tmp.dir, "external/app.zig");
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

test "displayTargetForPolicy keeps a command apart from a folder whose name holds the target separator" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "/tmp/workspace/x::npm test", "/tmp/other::npm test", "/tmp/workspace/50%3A" }) |cwd| {
        const target = try commandTarget(alloc, cwd, "touch build.log");
        defer alloc.free(target);
        const shown = try displayTargetForPolicy(alloc, "/tmp/workspace", target, .command_cwd);
        defer alloc.free(shown);
        const parts = commandTargetParts(shown) orelse return error.TestExpectedCommandTarget;
        try std.testing.expectEqualStrings("touch build.log", parts.identity);
        const shown_cwd = try commandTargetCwd(alloc, parts.written_cwd);
        defer alloc.free(shown_cwd);
        const expected_cwd = if (std.mem.startsWith(u8, cwd, "/tmp/workspace/")) cwd["/tmp/workspace/".len..] else cwd;
        try std.testing.expectEqualStrings(expected_cwd, shown_cwd);
    }
}

test "displayTargetForPolicy renders workspace-relative paths and command cwd" {
    const alloc = std.testing.allocator;

    const root_path = try displayTargetForPolicy(alloc, "/tmp/workspace", "/tmp/workspace", .path_existing);
    defer alloc.free(root_path);
    try std.testing.expectEqualStrings(".", root_path);

    const nested_path = try displayTargetForPolicy(alloc, "/tmp/workspace", "/tmp/workspace/src/app.zig", .path_create_parent);
    defer alloc.free(nested_path);
    try std.testing.expectEqualStrings("src/app.zig", nested_path);

    const root_command = try displayTargetForPolicy(alloc, "/tmp/workspace", "/tmp/workspace::zig build test", .command_cwd);
    defer alloc.free(root_command);
    try std.testing.expectEqualStrings(".::zig build test", root_command);

    const nested_command = try displayTargetForPolicy(alloc, "/tmp/workspace", "/tmp/workspace/packages/app::npm test", .command_cwd);
    defer alloc.free(nested_command);
    try std.testing.expectEqualStrings("packages/app::npm test", nested_command);

    const external_command = try displayTargetForPolicy(alloc, "/tmp/workspace", "/tmp/other::npm test", .command_cwd);
    defer alloc.free(external_command);
    try std.testing.expectEqualStrings("/tmp/other::npm test", external_command);

    const unknown = try displayTargetForPolicy(alloc, "/tmp/workspace", "/tmp/workspace/src/app.zig", .none);
    defer alloc.free(unknown);
    try std.testing.expectEqualStrings("/tmp/workspace/src/app.zig", unknown);
}

const PathRuleCase = struct {
    rules: []const types.PermissionRule,
    target: []const u8,
    expected: RuleDecision,
};

fn pathRule(permission: []const u8, pattern: []const u8, action: types.PermissionAction) types.PermissionRule {
    return .{ .permission = @constCast(permission), .pattern = @constCast(pattern), .action = action };
}

test "a deny or ask path rule matches the path in another case or a spelling a file system reads the same, and an allow only as written" {
    const cases = [_]PathRuleCase{
        // Another letter case, or a letter a folding file system reads as ASCII, names the same file.
        .{ .rules = &.{pathRule("read", "Secrets.env", .deny)}, .target = "secrets.env", .expected = .deny },
        .{ .rules = &.{pathRule("read", "Secrets.env", .ask)}, .target = "secrets.env", .expected = .ask },
        .{ .rules = &.{pathRule("read", "secrets.env", .deny)}, .target = "secret\u{17F}.env", .expected = .deny },
        .{ .rules = &.{pathRule("read", ".ssh/**", .deny)}, .target = ".\u{DF}h/id_ed25519", .expected = .deny },
        .{ .rules = &.{pathRule("read", "Secrets/**", .deny)}, .target = "secrets", .expected = .deny },
        .{ .rules = &.{pathRule("read", "Secrets/**", .deny)}, .target = "secrets/a/b", .expected = .deny },
        .{ .rules = &.{pathRule("read", "Secrets/**", .deny)}, .target = "secretsx/a", .expected = .none },
        .{ .rules = &.{pathRule("read", "*.ENV", .deny)}, .target = "config/local.env", .expected = .deny },
        // An allow stays exact, so it never covers a file it does not name as written.
        .{ .rules = &.{pathRule("read", "Docs/**", .allow)}, .target = "docs/x", .expected = .none },
        // A fullwidth letter or a combining mark is another name.
        .{ .rules = &.{pathRule("read", "secrets.env", .deny)}, .target = "\u{FF53}ecrets.env", .expected = .none },
        .{ .rules = &.{pathRule("read", "secrets.env", .deny)}, .target = "secrets\u{307}.env", .expected = .none },
        // The last matching rule still wins, and a folded ask never weakens an exact deny.
        .{ .rules = &.{ pathRule("read", "secrets/**", .deny), pathRule("read", "Secrets/readme.md", .ask) }, .target = "secrets/readme.md", .expected = .deny },
        .{ .rules = &.{ pathRule("read", "secrets.env", .allow), pathRule("read", "Secrets.env", .deny) }, .target = "secrets.env", .expected = .deny },
        .{ .rules = &.{ pathRule("read", "Secrets.env", .deny), pathRule("read", "secrets.env", .allow) }, .target = "secrets.env", .expected = .allow },
        .{ .rules = &.{ pathRule("read", "*.ENV", .deny), pathRule("read", "config/local.env", .allow) }, .target = "config/local.env", .expected = .allow },
        .{ .rules = &.{ pathRule("read", "*.ENV", .deny), pathRule("read", "config/local.env", .allow) }, .target = "config/LOCAL.env", .expected = .deny },
        // Rules and paths in one case decide as before.
        .{ .rules = &.{ pathRule("read", "src/*", .deny), pathRule("read", "src/ok", .allow) }, .target = "src/ok", .expected = .allow },
        .{ .rules = &.{ pathRule("read", "src/*", .allow), pathRule("read", "src/secret", .deny) }, .target = "src/secret", .expected = .deny },
        .{ .rules = &.{ pathRule("read", "*", .deny), pathRule("read", "docs/**", .ask) }, .target = "docs/a", .expected = .ask },
        .{ .rules = &.{pathRule("read", "secrets/**", .deny)}, .target = "src/x", .expected = .none },
        // A `?` counts bytes as written, so an exact match holds where folding would drop a byte.
        .{ .rules = &.{pathRule("read", "?*", .deny)}, .target = "\u{200B}", .expected = .deny },
    };
    for (cases) |case| {
        const target = try std.testing.allocator.print("/tmp/workspace/{s}", .{case.target});
        defer std.testing.allocator.free(target);
        const decision = try ruleDecisionFor(std.testing.allocator, .{ .rules = @constCast(case.rules) }, "/tmp/workspace", "read_file", target, .path_existing);
        std.testing.expectEqual(case.expected, decision) catch |err| {
            std.debug.print("rules[0]={s} target={s}\n", .{ case.rules[0].pattern, case.target });
            return err;
        };
    }
}

test "folded path rules reach file changes and vision, and command rules still match as written" {
    // A new file a file tool would create, named in another case than the rule.
    var edit_deny = [_]types.PermissionRule{pathRule("edit", ".env.local", .deny)};
    try std.testing.expectEqual(RuleDecision.deny, fileTargetRuleDecision(.{ .rules = &edit_deny }, "/tmp/workspace", "write_file", "/tmp/workspace/.ENV.local"));
    // Glob and grep roots, and an absolute pattern for a path outside the workspace, fold too.
    var glob_deny = [_]types.PermissionRule{pathRule("glob", "Private/**", .deny)};
    try std.testing.expectEqual(RuleDecision.deny, try ruleDecisionFor(std.testing.allocator, .{ .rules = &glob_deny }, "/tmp/workspace", "glob_files", "/tmp/workspace/private/x", .path_optional_existing));
    var grep_ask = [_]types.PermissionRule{pathRule("grep", "Private/**", .ask)};
    try std.testing.expectEqual(RuleDecision.ask, try ruleDecisionFor(std.testing.allocator, .{ .rules = &grep_ask }, "/tmp/workspace", "grep_files", "/tmp/workspace/PRIVATE", .path_optional_existing));
    var outside_deny = [_]types.PermissionRule{pathRule("read", "/tmp/Other/**", .deny)};
    try std.testing.expectEqual(RuleDecision.deny, try ruleDecisionFor(std.testing.allocator, .{ .rules = &outside_deny }, "/tmp/workspace", "read_file", "/tmp/other/key.txt", .path_existing));
    // Vision targets stay absolute.
    var vision_deny = [_]types.PermissionRule{pathRule("vision", "/tmp/Images/**", .deny)};
    try std.testing.expectEqual(RuleDecision.deny, try ruleDecisionFor(std.testing.allocator, .{ .rules = &vision_deny }, "/tmp/workspace", "vision", "/tmp/images/a.png", .none));
    // A command rule matches the command text as written.
    var bash_deny = [_]types.PermissionRule{pathRule("bash", "rm *", .deny)};
    const target = try commandTarget(std.testing.allocator, "/tmp/workspace", "RM -rf build");
    defer std.testing.allocator.free(target);
    try std.testing.expectEqual(RuleDecision.none, try ruleDecisionFor(std.testing.allocator, .{ .rules = &bash_deny }, "/tmp/workspace", "run_command", target, .command_cwd));
}

fn checkReadDenyAllocationFailures(alloc: std.mem.Allocator, rules: types.PermissionRuleSet) !void {
    try std.testing.expectEqual(
        RuleDecision.deny,
        try ruleDecisionFor(alloc, rules, "/tmp/workspace", "read_file", "/tmp/workspace/secrets/key.txt", .path_existing),
    );
}

test "out of memory while matching a path to a configured rule is returned, never read as no rule" {
    var deny = [_]types.PermissionRule{.{ .permission = @constCast("read"), .pattern = @constCast("secrets/**"), .action = .deny }};
    const rules: types.PermissionRuleSet = .{ .rules = &deny };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, checkReadDenyAllocationFailures, .{rules});
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var once: testing_allocator.OneShotFailure = .{ .child = testing_allocator.no_resize, .fail_index = fail_index };
        if (checkReadDenyAllocationFailures(once.allocator(), rules)) |_| {
            if (once.induced) return error.SwallowedOutOfMemoryError;
            break;
        } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
    }
}

fn expectHooksTrustFileRefused(alloc: std.mem.Allocator, workspace: []const u8, path: []const u8) !void {
    switch (try prepareFileMutationTargets(alloc, workspace, testWriteMutationInput(path))) {
        .target_resolution_failure => |failure| try std.testing.expectEqual(
            file_mutation_contract.FileTargetResolutionFailure.hooks_trust_file,
            failure,
        ),
        .prepared => |value| {
            var prepared = value;
            prepared.deinit(alloc);
            return error.TestExpectedRefusal;
        },
    }
}

test "a write to the hooks trust file is refused when home is a symlink and its profile folder does not exist yet" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base);
    try tmp.dir.createDirPath(io_mod.getIo(), "real");
    const real = try std.Io.Dir.path.join(alloc, &.{ base, "real" });
    defer alloc.free(real);
    try tmp.dir.symLink(io_mod.getIo(), real, "link", .{ .is_directory = true });
    const home = try std.Io.Dir.path.join(alloc, &.{ base, "link" });
    defer alloc.free(home);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    // With no .fx folder, only the home folder resolves, so the trust file is
    // named through it, the way the write's target is.
    const through_real = try std.Io.Dir.path.join(alloc, &.{ real, ".fx", "hooks-trust.json" });
    defer alloc.free(through_real);
    try expectHooksTrustFileRefused(alloc, real, through_real);
    const through_link = try std.Io.Dir.path.join(alloc, &.{ home, ".fx", "hooks-trust.json" });
    defer alloc.free(through_link);
    try expectHooksTrustFileRefused(alloc, real, through_link);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io_mod.getIo(), "real/.fx", .{}));
}

test "out of memory while resolving a hooks trust folder that does not exist yet is returned, never read as another file" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base);
    try tmp.dir.createDirPath(io_mod.getIo(), "real");
    const real = try std.Io.Dir.path.join(alloc, &.{ base, "real" });
    defer alloc.free(real);
    try tmp.dir.symLink(io_mod.getIo(), real, "link", .{ .is_directory = true });
    const home = try std.Io.Dir.path.join(alloc, &.{ base, "link" });
    defer alloc.free(home);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    // With no .fx folder the folder resolves through its nearest existing
    // parent, the symlinked home, which the test with real/.fx never reaches.
    const through_real = try std.Io.Dir.path.join(alloc, &.{ real, ".fx", "hooks-trust.json" });
    defer alloc.free(through_real);
    try testing_allocator.expectEachAllocationFailureReturned(expectHooksTrustFileRefused, .{ real, through_real });
    const through_link = try std.Io.Dir.path.join(alloc, &.{ home, ".fx", "hooks-trust.json" });
    defer alloc.free(through_link);
    try testing_allocator.expectEachAllocationFailureReturned(expectHooksTrustFileRefused, .{ real, through_link });
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io_mod.getIo(), "real/.fx", .{}));
}

fn checkCommandTargetAllocationFailures(alloc: std.mem.Allocator) !void {
    const shown = try displayTargetForPolicy(alloc, "/tmp/workspace", "/tmp/workspace/sub::npm test", .command_cwd);
    defer alloc.free(shown);
    try std.testing.expectEqualStrings("sub::npm test", shown);
}

test "out of memory while showing a command's folder relative to the workspace is returned, never an absolute folder" {
    try testing_allocator.expectEachAllocationFailureReturned(checkCommandTargetAllocationFailures, .{});
}

fn checkGrantRulePatternAllocationFailures(alloc: std.mem.Allocator) !void {
    const pattern = try permissionRulePatternForGrant(alloc, "/tmp/workspace", "edit", "/tmp/workspace/src/*");
    defer alloc.free(pattern);
    try std.testing.expectEqualStrings("src/*", pattern);
}

test "out of memory while saving a grant's pattern relative to the workspace is returned, never an absolute pattern" {
    try testing_allocator.expectEachAllocationFailureReturned(checkGrantRulePatternAllocationFailures, .{});
}

fn checkExternalGrantAllocationFailures(alloc: std.mem.Allocator, external_path: []const u8, expected_pattern: []const u8) !void {
    const grants = try suggestedSessionGrants(alloc, "/tmp/workspace", "read_file", external_path, .path_existing, shell_snapshot.processOwner().approvalEpoch());
    defer types.freePermissionGrantSlice(alloc, grants);
    try std.testing.expectEqual(@as(usize, 1), grants.len);
    try std.testing.expectEqualStrings("read", grants[0].tool_name);
    try std.testing.expectEqualStrings(expected_pattern, grants[0].target_path);
}

test "out of memory while naming an outside path's folder for a grant is returned, never a grant of the one path" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base);
    const external_file = try std.Io.Dir.path.join(alloc, &.{ base, "app.zig" });
    defer alloc.free(external_file);
    const expected_pattern = try std.Io.Dir.path.join(alloc, &.{ base, "**" });
    defer alloc.free(expected_pattern);
    // A file's grant covers its folder, and a folder's grant covers the folder itself.
    try testing_allocator.expectEachAllocationFailureReturned(checkExternalGrantAllocationFailures, .{ external_file, expected_pattern });
    try testing_allocator.expectEachAllocationFailureReturned(checkExternalGrantAllocationFailures, .{ base, expected_pattern });
}

test "a deny or ask written with an alias an older fx cut short or numbered still holds its tool, and never allows it" {
    const long = "mcp_a-server-name-long-enough-that-an-older-fx-cut-its-tool-names_send_message";
    const names: McpNames = .{ .alias = "mcp_a-server-name-long-enough-that-an-older-fx-cut_0123456789abcdef", .permission = long };
    const Case = struct { rules: []const types.PermissionRule, decision: RuleDecision, hidden: bool };
    const cases = [_]Case{
        // A broad allow, then an exact deny of the cut alias.
        .{ .rules = &.{ .{ .permission = @constCast("mcp_*"), .pattern = @constCast("*"), .action = .allow }, .{ .permission = @constCast(long[0..64]), .pattern = @constCast("*"), .action = .deny } }, .decision = .deny, .hidden = true },
        .{ .rules = &.{ .{ .permission = @constCast("mcp_*"), .pattern = @constCast("*"), .action = .allow }, .{ .permission = @constCast(long[0..64]), .pattern = @constCast("*"), .action = .ask } }, .decision = .ask, .hidden = false },
        // A numbered alias fits the tool whose name it began with.
        .{ .rules = &.{ .{ .permission = @constCast("mcp_*"), .pattern = @constCast("*"), .action = .allow }, .{ .permission = @constCast(long[0..62] ++ "_2"), .pattern = @constCast("*"), .action = .deny } }, .decision = .deny, .hidden = true },
        // An older alias never allows: such an allow counts for nothing, and a broad allow still decides.
        .{ .rules = &.{.{ .permission = @constCast(long[0..64]), .pattern = @constCast("*"), .action = .allow }}, .decision = .none, .hidden = false },
        .{ .rules = &.{ .{ .permission = @constCast("mcp_*"), .pattern = @constCast("*"), .action = .allow }, .{ .permission = @constCast(long[0..64]), .pattern = @constCast("*"), .action = .allow } }, .decision = .allow, .hidden = false },
        // A wildcard is no older alias: it matches the names it matches.
        .{ .rules = &.{ .{ .permission = @constCast("mcp_*"), .pattern = @constCast("*"), .action = .allow }, .{ .permission = @constCast("mcp_a-server-name-long-enough-that-an-older-fx-cut-its-tool_?"), .pattern = @constCast("*"), .action = .deny } }, .decision = .allow, .hidden = false },
    };
    for (cases, 0..) |case, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        const rules: types.PermissionRuleSet = .{ .rules = @constCast(case.rules) };
        try std.testing.expectEqual(case.decision, mcpRuleDecision(rules, null, names));
        try std.testing.expectEqual(case.hidden, mcpRulesHide(rules, names));
    }
    // An open is decided as mcp_select_tool, with the tool in the pattern.
    var open_rules = [_]types.PermissionRule{
        .{ .permission = @constCast("mcp_select_tool"), .pattern = @constCast("*"), .action = .allow },
        .{ .permission = @constCast("mcp_select_tool"), .pattern = @constCast(long[0..64]), .action = .deny },
    };
    try std.testing.expectEqual(RuleDecision.deny, mcpRuleDecision(.{ .rules = &open_rules }, "mcp_select_tool", names));
}

test "a deny of an older name holds its tool whatever other servers list, beside a broader allow" {
    // docs and docs_prod overlap, so docs_prod's `delete` has a hashed alias. Whatever docs lists, such as a
    // `prod_delete_2` whose permission name is `mcp_docs_prod_delete_2`, the rule decides from this tool's own names.
    const delete: McpNames = .{ .alias = "mcp_docs_prod_delete_0123456789abcdef", .permission = "mcp_docs_prod_delete" };
    var rules = [_]types.PermissionRule{
        .{ .permission = @constCast("mcp_docs_prod_*"), .pattern = @constCast("*"), .action = .allow },
        .{ .permission = @constCast("mcp_docs_prod_delete_2"), .pattern = @constCast("*"), .action = .deny },
    };
    try std.testing.expectEqual(RuleDecision.deny, mcpRuleDecision(.{ .rules = &rules }, null, delete));
    try std.testing.expect(mcpRulesHide(.{ .rules = &rules }, delete));
}

test "mcpRules gives no rules in full access and the host's rules in every other mode" {
    var rules_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("mcp_fixture_echo"), .pattern = @constCast("*"), .action = .deny },
    };
    const rules: types.PermissionRuleSet = .{ .rules = rules_buf[0..] };

    try std.testing.expectEqual(@as(usize, 0), mcpRules(.yolo, rules).rules.len);
    for ([_]types.PermissionMode{ .ask, .auto }) |mode| {
        const used = mcpRules(mode, rules);
        try std.testing.expectEqual(@as(usize, 1), used.rules.len);
        try std.testing.expect(rulesDenyAllTargetsForPermission(used, "mcp_fixture_echo"));
    }
    // Full access sees no denial of a tool the rules name.
    try std.testing.expect(!rulesDenyAllTargetsForPermission(mcpRules(.yolo, rules), "mcp_fixture_echo"));
}

test "InstructionReadRules enforces deny, ask, tool-hide, folded paths, and full-access exemption" {
    var rules_buf = [_]types.PermissionRule{
        pathRule("read", ".env", .deny),
        pathRule("read", "private/**", .ask),
        pathRule("read", "/tmp/ext/**", .deny),
    };
    const auto_rules: InstructionReadRules = .{ .mode = .auto, .rules = .{ .rules = &rules_buf }, .workspace_root = "/tmp/ws" };
    try std.testing.expect(!auto_rules.allowsPath("/tmp/ws/.env"));
    try std.testing.expect(!auto_rules.allowsPath("/tmp/ws/.ENV"));
    try std.testing.expect(!auto_rules.allowsPath("/tmp/ws/private/note.md"));
    try std.testing.expect(!auto_rules.allowsPath("/tmp/ext/key.txt"));
    try std.testing.expect(auto_rules.allowsPath("/tmp/ws/CLAUDE.md"));
    try std.testing.expect(auto_rules.allowsPath("/tmp/other/guide.md"));

    const yolo_rules: InstructionReadRules = .{ .mode = .yolo, .rules = .{ .rules = &rules_buf }, .workspace_root = "/tmp/ws" };
    try std.testing.expect(yolo_rules.allowsPath("/tmp/ws/.env"));

    var hide_buf = [_]types.PermissionRule{pathRule("read_file", "*", .deny)};
    const hidden: InstructionReadRules = .{ .mode = .ask, .rules = .{ .rules = &hide_buf }, .workspace_root = "/tmp/ws" };
    try std.testing.expect(!hidden.allowsPath("/tmp/ws/AGENTS.md"));
}

const instruction_read_rules_fuzz_buffer_bytes: usize = 512;

fn driveInstructionReadRulesFuzz(input: []const u8) !void {
    if (input.len < 2) return;
    const mode: PermissionMode = switch (input[0] % 3) {
        0 => .ask,
        1 => .auto,
        else => .yolo,
    };
    const action: types.PermissionAction = switch (input[1] % 3) {
        0 => .allow,
        1 => .ask,
        else => .deny,
    };
    const rest = input[2..];
    const split = std.mem.findScalar(u8, rest, 0) orelse rest.len / 2;
    const pattern = rest[0..split];
    const path = if (split < rest.len) rest[split + 1 ..] else "";
    if (path.len == 0 or !std.Io.Dir.path.isAbsolute(path)) return;
    var rule_buf = [_]types.PermissionRule{.{
        .permission = @constCast("read"),
        .pattern = @constCast(pattern),
        .action = action,
    }};
    const rules: InstructionReadRules = .{
        .mode = mode,
        .rules = .{ .rules = &rule_buf },
        .workspace_root = "/tmp/ws",
    };
    const allowed = rules.allowsPath(path);
    if (mode == .yolo) try std.testing.expect(allowed);
}

fn fuzzInstructionReadRules(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [instruction_read_rules_fuzz_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    try driveInstructionReadRulesFuzz(buffer[0..len]);
}

test "instruction_read_rules: InstructionReadRules evaluates fuzzed patterns and paths safely" {
    try std.testing.fuzz({}, fuzzInstructionReadRules, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x01\x02.env\x00/tmp/ws/.env",
            "\x01\x02.env\x00/tmp/ws/.ENV",
            "\x00\x01**\x00/tmp/ws/AGENTS.md",
            "\x02\x02*\x00/tmp/ws/.env",
        }) ++ @import("fuzz_corpus").instruction_read_rules.*),
    });
}

test "instruction_read_rules: every saved input starts with its length" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").instruction_read_rules, instruction_read_rules_fuzz_buffer_bytes);
}

test "ruleDecisionForPermissionPattern matches direct inputs and fallback" {
    var rules_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("bash"), .pattern = @constCast("git *"), .action = .allow },
        .{ .permission = @constCast("bash"), .pattern = @constCast("git push *"), .action = .deny },
        .{ .permission = @constCast("edit"), .pattern = @constCast("src/?ain.zig"), .action = .ask },
    };
    const rules: types.PermissionRuleSet = .{ .rules = rules_buf[0..] };

    try std.testing.expectEqual(RuleDecision.allow, ruleDecisionForPermissionPattern(rules, "bash", "git status", .none));
    try std.testing.expectEqual(RuleDecision.deny, ruleDecisionForPermissionPattern(rules, "bash", "git push origin main", .none));
    try std.testing.expectEqual(RuleDecision.ask, ruleDecisionForPermissionPattern(rules, "edit", "src/main.zig", .none));
    try std.testing.expectEqual(RuleDecision.none, ruleDecisionForPermissionPattern(rules, "read", "README.md", .none));
    try std.testing.expectEqual(RuleDecision.ask, ruleDecisionForPermissionPattern(rules, "read", "README.md", .ask));
}

test "configured wildcard command allows only static command grammar" {
    var rules_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("*"), .pattern = @constCast("printf *"), .action = .allow },
    };
    const rules: types.PermissionRuleSet = .{ .rules = &rules_buf };

    try std.testing.expectEqual(RuleDecision.allow, ruleDecisionForPermissionPattern(rules, "bash", "printf safe", .none));
    try std.testing.expectEqual(RuleDecision.allow, ruleDecisionForPermissionPattern(rules, "bash", "printf 'safe value'", .none));
    try std.testing.expectEqual(RuleDecision.none, ruleDecisionForPermissionPattern(rules, "bash", "printf safe && touch /tmp/fx-marker", .none));
    try std.testing.expectEqual(RuleDecision.none, ruleDecisionForPermissionPattern(rules, "bash", "printf \"$(touch /tmp/fx-marker)\"", .none));
}

test "configured command rules require exact matching outside static grammar" {
    var exact_rules_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("bash"), .pattern = @constCast("printf \"$(date)\""), .action = .allow },
    };
    const exact_rules: types.PermissionRuleSet = .{ .rules = &exact_rules_buf };

    try std.testing.expectEqual(RuleDecision.allow, ruleDecisionForPermissionPattern(exact_rules, "bash", "printf \"$(date)\"", .none));
    try std.testing.expectEqual(RuleDecision.none, ruleDecisionForPermissionPattern(exact_rules, "bash", "printf \"$(touch /tmp/fx-marker)\"", .none));

    var dynamic_pattern_rules_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("bash"), .pattern = @constCast("printf \"*\""), .action = .allow },
    };
    try std.testing.expectEqual(
        RuleDecision.none,
        ruleDecisionForPermissionPattern(.{ .rules = &dynamic_pattern_rules_buf }, "bash", "printf \"safe\"", .none),
    );
}

test "configured command deny and ask retain generic wildcard matching" {
    var rules_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("bash"), .pattern = @constCast("printf *"), .action = .deny },
        .{ .permission = @constCast("custom"), .pattern = @constCast("printf *"), .action = .ask },
    };
    const rules: types.PermissionRuleSet = .{ .rules = &rules_buf };

    try std.testing.expectEqual(RuleDecision.deny, ruleDecisionForPermissionPattern(rules, "bash", "printf safe && touch /tmp/fx-marker", .none));
    try std.testing.expectEqual(RuleDecision.ask, ruleDecisionForPermissionPattern(rules, "custom", "printf \"$(touch /tmp/fx-marker)\"", .none));
}

test "static command grammar is an explicit allowlist" {
    for ([_][]const u8{
        "git status --short",
        "printf 'safe value'",
        "printf ''",
        "tool foo/bar:baz,+qux=value%@host",
        "printf 'Grüße'",
    }) |command| {
        try std.testing.expect(isStaticCommand(command, false));
    }

    for ([_][]const u8{
        "",
        " leading",
        "trailing ",
        "FOO=bar command",
        "FOO='bar' command",
        "echo \"dynamic\"",
        "echo $HOME",
        "echo `pwd`",
        "echo ~",
        "echo [ab]",
        "echo #comment",
        "echo foo\\bar",
        "echo one && echo two",
        "echo one | cat",
        "echo one > out",
        "(echo one)",
        "echo one\necho two",
        "echo 'unterminated",
    }) |command| {
        try std.testing.expect(!isStaticCommand(command, false));
    }

    try std.testing.expect(isStaticCommand("git * --?", true));
    try std.testing.expect(!isStaticCommand("git * --?", false));
    try std.testing.expect(isStaticCommand("printf '*'", false));
}

test "generic wildcard matching remains total for maximum command-sized input" {
    const candidate = try std.testing.allocator.alloc(u8, 64 * 1024);
    defer std.testing.allocator.free(candidate);
    @memset(candidate, 'x');
    try std.testing.expect(wildcard.match("*", candidate));
    try std.testing.expect(!wildcard.match("?", candidate));
}

test "rulesDenyAllTargetsForPermission honors last matching overrides" {
    var later_allow_rules = [_]types.PermissionRule{
        .{ .permission = @constCast("edit"), .pattern = @constCast("*"), .action = .deny },
        .{ .permission = @constCast("edit"), .pattern = @constCast("src/*"), .action = .allow },
    };
    try std.testing.expect(!rulesDenyAllTargetsForPermission(.{ .rules = &later_allow_rules }, "edit"));

    var later_deny_rules = [_]types.PermissionRule{
        .{ .permission = @constCast("edit"), .pattern = @constCast("src/*"), .action = .allow },
        .{ .permission = @constCast("edit"), .pattern = @constCast("*"), .action = .deny },
    };
    try std.testing.expect(rulesDenyAllTargetsForPermission(.{ .rules = &later_deny_rules }, "edit"));

    var target_deny_rules = [_]types.PermissionRule{
        .{ .permission = @constCast("edit"), .pattern = @constCast("src/*"), .action = .deny },
    };
    try std.testing.expect(!rulesDenyAllTargetsForPermission(.{ .rules = &target_deny_rules }, "edit"));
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

test "webFetchDomainTargetForUrl refuses a text before :// that is not http or https" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "a:b://host", "user:pw@x://host", "ftp://host" }) |url| {
        try std.testing.expectError(error.InvalidToolArguments, webFetchDomainTargetForUrl(alloc, url));
    }

    const kept = try webFetchDomainTargetForUrl(alloc, "https://host");
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("domain:host", kept);

    const upper = try webFetchDomainTargetForUrl(alloc, "HTTP://Host/x");
    defer alloc.free(upper);
    try std.testing.expectEqualStrings("domain:host", upper);
}

test "a web_fetch URL padded with the whitespace web_fetch trims names the same domain, so its deny and allow rules match" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plain = try webFetchDomainTargetForUrl(arena, "https://example.com");
    for ([_][]const u8{ " https://example.com ", "\t\r\nhttps://example.com\n", " \t https://example.com/x \r\n" }) |padded| {
        try std.testing.expectEqualStrings(plain, try webFetchDomainTargetForUrl(arena, padded));
    }

    const target = try permissionTargetForCall(arena, "/tmp/workspace", .{
        .id = "fetch-padded",
        .name = "web_fetch",
        .arguments_json = "{\"url\":\" https://example.com/x \"}",
    }, .none);
    try std.testing.expectEqualStrings("domain:example.com", target);
    for ([_]struct { action: types.PermissionAction, decision: RuleDecision }{
        .{ .action = .deny, .decision = .deny },
        .{ .action = .allow, .decision = .allow },
    }) |case| {
        var rules_buf = [_]types.PermissionRule{
            .{ .permission = @constCast("web_fetch"), .pattern = @constCast("domain:example.com"), .action = case.action },
        };
        try std.testing.expectEqual(case.decision, try ruleDecisionFor(arena, .{ .rules = &rules_buf }, "/tmp/workspace", "web_fetch", target, .none));
    }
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

// A configured rule matches the command with its placement stripped
// (patternForRuleMatch), so a configured allow or deny applies to local and remote runs alike.
// A remote run therefore never escapes a configured deny.
test "a configured allow or deny for make matches a remote make as well as a local one" {
    const alloc = std.testing.allocator;
    const local_target = "/tmp/workspace::make";
    const remote_target = "/tmp/workspace::@fx-placement:remote:prj_1:make";
    var allow_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("bash"), .pattern = @constCast("make"), .action = .allow },
    };
    const allow: types.PermissionRuleSet = .{ .rules = &allow_buf };
    try std.testing.expectEqual(RuleDecision.allow, try ruleDecisionFor(alloc, allow, "/tmp/workspace", "run_command", local_target, .command_cwd));
    try std.testing.expectEqual(RuleDecision.allow, try ruleDecisionFor(alloc, allow, "/tmp/workspace", "run_command", remote_target, .command_cwd));
    var deny_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("bash"), .pattern = @constCast("make"), .action = .deny },
    };
    const deny: types.PermissionRuleSet = .{ .rules = &deny_buf };
    try std.testing.expectEqual(RuleDecision.deny, try ruleDecisionFor(alloc, deny, "/tmp/workspace", "run_command", local_target, .command_cwd));
    try std.testing.expectEqual(RuleDecision.deny, try ruleDecisionFor(alloc, deny, "/tmp/workspace", "run_command", remote_target, .command_cwd));
}

test "web_fetch grants do not authorize other tools" {
    const grants = [_]types.PermissionGrant{
        .{ .tool_name = @constCast("web_fetch"), .target_path = @constCast("domain:example.com"), .shell_epoch = 0 },
    };

    try std.testing.expect(sessionGrantAllowed(&grants, "web_fetch", "domain:example.com"));
    try std.testing.expect(!sessionGrantAllowed(&grants, "web_fetch", "domain:example.org"));
    try std.testing.expect(!sessionGrantAllowed(&grants, "read_file", "https://example.com/docs"));
    try std.testing.expect(!sessionGrantAllowed(&grants, "run_command", "https://example.com/docs"));
}

test "web_fetch allowlist rejects wildcard and hand edited broad authorization" {
    const alloc = std.testing.allocator;
    var rules_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("*"), .action = .allow },
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("domain:*"), .action = .allow },
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("domain:example.?om"), .action = .allow },
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("https://example.com/*"), .action = .allow },
    };
    const rules: types.PermissionRuleSet = .{ .rules = &rules_buf };

    try std.testing.expectEqual(RuleDecision.none, try ruleDecisionFor(alloc, rules, "/tmp/workspace", "web_fetch", "domain:example.com", .none));
}

test "web_fetch malformed hand edited rules warn without disabling unrelated permissions" {
    const alloc = std.testing.allocator;
    var rules_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("*"), .action = .allow },
    };
    const rules: types.PermissionRuleSet = .{ .rules = &rules_buf };

    try std.testing.expectEqual(RuleDecision.none, try ruleDecisionFor(alloc, rules, "/tmp/workspace", "web_fetch", "domain:example.com", .none));
    try std.testing.expectEqual(@as(usize, 1), webFetchRuleWarningCount(rules.rules));
}

test "web_fetch star deny refuses every domain" {
    const alloc = std.testing.allocator;
    var rules_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("*"), .pattern = @constCast("*"), .action = .deny },
    };
    const rules: types.PermissionRuleSet = .{ .rules = &rules_buf };

    try std.testing.expectEqual(RuleDecision.deny, try ruleDecisionFor(alloc, rules, "/tmp/workspace", "web_fetch", "domain:example.com", .none));
}

test "web_fetch rule deny refuses every domain" {
    const alloc = std.testing.allocator;
    var rules_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("*"), .action = .deny },
    };
    const rules: types.PermissionRuleSet = .{ .rules = &rules_buf };

    try std.testing.expectEqual(RuleDecision.deny, try ruleDecisionFor(alloc, rules, "/tmp/workspace", "web_fetch", "domain:example.com", .none));
}

test "web_fetch rule ask asks for every domain" {
    const alloc = std.testing.allocator;
    var rules_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("*"), .action = .ask },
    };
    const rules: types.PermissionRuleSet = .{ .rules = &rules_buf };

    try std.testing.expectEqual(RuleDecision.ask, try ruleDecisionFor(alloc, rules, "/tmp/workspace", "web_fetch", "domain:example.com", .none));
}

test "web_fetch domain wildcard deny refuses matching domains" {
    const alloc = std.testing.allocator;
    var rules_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("domain:*"), .action = .deny },
    };
    const rules: types.PermissionRuleSet = .{ .rules = &rules_buf };

    try std.testing.expectEqual(RuleDecision.deny, try ruleDecisionFor(alloc, rules, "/tmp/workspace", "web_fetch", "domain:example.com", .none));
}

test "web_fetch domain allow overrides an earlier broad deny for its host only" {
    const alloc = std.testing.allocator;
    var rules_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("*"), .pattern = @constCast("*"), .action = .deny },
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("domain:example.com"), .action = .allow },
    };
    const rules: types.PermissionRuleSet = .{ .rules = &rules_buf };

    try std.testing.expectEqual(RuleDecision.allow, try ruleDecisionFor(alloc, rules, "/tmp/workspace", "web_fetch", "domain:example.com", .none));
    try std.testing.expectEqual(RuleDecision.deny, try ruleDecisionFor(alloc, rules, "/tmp/workspace", "web_fetch", "domain:example.org", .none));
}

test "web_fetch broad deny after a domain allow wins for that host" {
    const alloc = std.testing.allocator;
    var rules_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("domain:example.com"), .action = .allow },
        .{ .permission = @constCast("*"), .pattern = @constCast("*"), .action = .deny },
    };
    const rules: types.PermissionRuleSet = .{ .rules = &rules_buf };

    try std.testing.expectEqual(RuleDecision.deny, try ruleDecisionFor(alloc, rules, "/tmp/workspace", "web_fetch", "domain:example.com", .none));
}

test "wildcard permission domain allow does not authorize web_fetch" {
    const alloc = std.testing.allocator;
    var rules_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("*"), .pattern = @constCast("domain:example.com"), .action = .allow },
    };
    const rules: types.PermissionRuleSet = .{ .rules = &rules_buf };

    try std.testing.expectEqual(RuleDecision.none, try ruleDecisionFor(alloc, rules, "/tmp/workspace", "web_fetch", "domain:example.com", .none));
}

test "wildcard permission star allow does not authorize web_fetch" {
    const alloc = std.testing.allocator;
    var rules_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("*"), .pattern = @constCast("*"), .action = .allow },
    };
    const rules: types.PermissionRuleSet = .{ .rules = &rules_buf };

    try std.testing.expectEqual(RuleDecision.none, try ruleDecisionFor(alloc, rules, "/tmp/workspace", "web_fetch", "domain:example.com", .none));
}

test "web_fetch warning counts only ignored broad allows" {
    var deny_ask_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("*"), .action = .deny },
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("*"), .action = .ask },
    };
    try std.testing.expectEqual(@as(usize, 0), webFetchRuleWarningCount(&deny_ask_buf));

    var allow_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("*"), .action = .allow },
    };
    try std.testing.expectEqual(@as(usize, 1), webFetchRuleWarningCount(&allow_buf));
}

test "web_fetch warning counts a URL pattern deny that can never match" {
    const alloc = std.testing.allocator;
    var rules_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("https://example.com/*"), .action = .deny },
    };
    const rules: types.PermissionRuleSet = .{ .rules = &rules_buf };

    try std.testing.expectEqual(@as(usize, 1), webFetchRuleWarningCount(rules.rules));
    try std.testing.expectEqual(RuleDecision.none, try ruleDecisionFor(alloc, rules, "/tmp/workspace", "web_fetch", "domain:example.com", .none));
}

test "web_fetch deny matches its domain pattern without regard to case" {
    const alloc = std.testing.allocator;
    var rules_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("domain:Example.COM"), .action = .deny },
    };
    const rules: types.PermissionRuleSet = .{ .rules = &rules_buf };

    try std.testing.expectEqual(@as(usize, 0), webFetchRuleWarningCount(rules.rules));
    try std.testing.expectEqual(RuleDecision.deny, try ruleDecisionFor(alloc, rules, "/tmp/workspace", "web_fetch", "domain:example.com", .none));
}

test "web_fetch deny drops one trailing dot from its domain pattern" {
    const alloc = std.testing.allocator;
    var rules_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("domain:example.com."), .action = .deny },
    };
    const rules: types.PermissionRuleSet = .{ .rules = &rules_buf };

    try std.testing.expectEqual(@as(usize, 0), webFetchRuleWarningCount(rules.rules));
    try std.testing.expectEqual(RuleDecision.deny, try ruleDecisionFor(alloc, rules, "/tmp/workspace", "web_fetch", "domain:example.com", .none));
}

test "web_fetch ask matches an uppercase wildcard domain pattern" {
    const alloc = std.testing.allocator;
    var rules_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("domain:EXAMPLE.*"), .action = .ask },
    };
    const rules: types.PermissionRuleSet = .{ .rules = &rules_buf };

    try std.testing.expectEqual(@as(usize, 0), webFetchRuleWarningCount(rules.rules));
    try std.testing.expectEqual(RuleDecision.ask, try ruleDecisionFor(alloc, rules, "/tmp/workspace", "web_fetch", "domain:example.com", .none));
}

test "web_fetch deny whose domain pattern is too long never applies and is warned" {
    const alloc = std.testing.allocator;
    var long_pattern: [max_web_fetch_domain_pattern_len + 1]u8 = undefined;
    @memcpy(long_pattern[0.."domain:".len], "domain:");
    @memset(long_pattern["domain:".len..], 'a');
    var rules_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("web_fetch"), .pattern = &long_pattern, .action = .deny },
    };
    const rules: types.PermissionRuleSet = .{ .rules = &rules_buf };

    try std.testing.expectEqual(@as(usize, 1), webFetchRuleWarningCount(rules.rules));
    try std.testing.expectEqual(RuleDecision.none, try ruleDecisionFor(alloc, rules, "/tmp/workspace", "web_fetch", "domain:example.com", .none));
}

test "web_fetch allow with uppercase letters still authorizes nothing" {
    const alloc = std.testing.allocator;
    var rules_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("domain:Example.com"), .action = .allow },
    };
    const rules: types.PermissionRuleSet = .{ .rules = &rules_buf };

    try std.testing.expectEqual(@as(usize, 1), webFetchRuleWarningCount(rules.rules));
    try std.testing.expectEqual(RuleDecision.none, try ruleDecisionFor(alloc, rules, "/tmp/workspace", "web_fetch", "domain:example.com", .none));
}

test "permissionRulePatternForGrant preserves explicit command environment identity" {
    const alloc = std.testing.allocator;

    const command = try permissionRulePatternForGrant(alloc, "/tmp/workspace", "bash", "/tmp/workspace::zig build");
    defer alloc.free(command);
    try std.testing.expectEqualStrings("zig build", command);

    const explicit_identity = try command_environment.permissionCommandIdentity(
        alloc,
        .{ .user = "/opt/bin::zsh" },
        "zig build",
    );
    defer alloc.free(explicit_identity);
    const explicit_target = try alloc.print("/tmp/workspace::{s}", .{explicit_identity});
    defer alloc.free(explicit_target);
    const explicit_command = try permissionRulePatternForGrant(alloc, "/tmp/workspace", "bash", explicit_target);
    defer alloc.free(explicit_command);
    try std.testing.expectEqualStrings(explicit_identity, explicit_command);
    const bare_explicit_command = try permissionRulePatternForGrant(
        alloc,
        "/tmp/workspace",
        "bash",
        explicit_identity,
    );
    defer alloc.free(bare_explicit_command);
    try std.testing.expectEqualStrings(explicit_identity, bare_explicit_command);

    const path = try permissionRulePatternForGrant(alloc, "/tmp/workspace", "edit", "/tmp/workspace/src/*");
    defer alloc.free(path);
    try std.testing.expectEqualStrings("src/*", path);

    const workspace = try permissionRulePatternForGrant(alloc, "/tmp/workspace", "edit", "/tmp/workspace/**");
    defer alloc.free(workspace);
    try std.testing.expectEqualStrings("*", workspace);

    const external = try permissionRulePatternForGrant(alloc, "/tmp/workspace", "read", "/tmp/external/**");
    defer alloc.free(external);
    try std.testing.expectEqualStrings("/tmp/external/**", external);
}

test "configured command rules match explicit environments by command" {
    const alloc = std.testing.allocator;
    var rules_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("bash"), .pattern = @constCast("zig *"), .action = .allow },
    };
    const rules: types.PermissionRuleSet = .{ .rules = &rules_buf };

    const identity = try command_environment.permissionCommandIdentity(
        alloc,
        .{ .clean = "/bin/zsh" },
        "zig build test",
    );
    defer alloc.free(identity);
    const target = try alloc.print("/tmp/workspace::{s}", .{identity});
    defer alloc.free(target);

    try std.testing.expectEqual(
        RuleDecision.allow,
        try ruleDecisionFor(alloc, rules, "/tmp/workspace", "run_command", target, .command_cwd),
    );
}

test "bash allow rule covers only known system shells" {
    const alloc = std.testing.allocator;
    var allow_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("bash"), .pattern = @constCast("echo ok"), .action = .allow },
    };
    const allow: types.PermissionRuleSet = .{ .rules = &allow_buf };

    for ([_][]const u8{
        "/tmp/custom/bash",
        "/tmp/custom/zsh",
        "/nix/store/00000000000000000000000000000000-bash-5.2/bin/bash",
        "/bin/../tmp/bash",
        "/bin//bash",
        "/bin/./bash",
        "/BIN/bash",
        "/tmp/custom/sh",
    }) |shell_path| {
        const tty_id = try command_environment.ttyPermissionCommandIdentity(alloc, .{ .clean = shell_path }, "echo ok");
        defer alloc.free(tty_id);
        const tty_target = try commandTarget(alloc, "/tmp/workspace", tty_id);
        defer alloc.free(tty_target);
        try std.testing.expectEqual(RuleDecision.none, try ruleDecisionFor(alloc, allow, "/tmp/workspace", "run_command", tty_target, .command_cwd));

        const env_id = try command_environment.permissionCommandIdentity(alloc, .{ .user = shell_path }, "echo ok");
        defer alloc.free(env_id);
        const env_target = try commandTarget(alloc, "/tmp/workspace", env_id);
        defer alloc.free(env_target);
        try std.testing.expectEqual(RuleDecision.none, try ruleDecisionFor(alloc, allow, "/tmp/workspace", "run_command", env_target, .command_cwd));
    }

    // Wildcard tool allow rules also do not cover unknown shells.
    var wild_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("*"), .pattern = @constCast("*"), .action = .allow },
    };
    const custom_tty = try command_environment.ttyPermissionCommandIdentity(alloc, .{ .clean = "/tmp/custom/bash" }, "echo ok");
    defer alloc.free(custom_tty);
    const custom_target = try commandTarget(alloc, "/tmp/workspace", custom_tty);
    defer alloc.free(custom_target);
    try std.testing.expectEqual(RuleDecision.none, try ruleDecisionFor(alloc, .{ .rules = &wild_buf }, "/tmp/workspace", "run_command", custom_target, .command_cwd));

    // Deny and ask rules still match custom shells and are not overridden by allow rules.
    var deny_then_allow = [_]types.PermissionRule{
        .{ .permission = @constCast("bash"), .pattern = @constCast("*"), .action = .deny },
        .{ .permission = @constCast("bash"), .pattern = @constCast("echo ok"), .action = .allow },
    };
    try std.testing.expectEqual(RuleDecision.deny, try ruleDecisionFor(alloc, .{ .rules = &deny_then_allow }, "/tmp/workspace", "run_command", custom_target, .command_cwd));

    var ask_then_allow = [_]types.PermissionRule{
        .{ .permission = @constCast("bash"), .pattern = @constCast("*"), .action = .ask },
        .{ .permission = @constCast("bash"), .pattern = @constCast("echo ok"), .action = .allow },
    };
    try std.testing.expectEqual(RuleDecision.ask, try ruleDecisionFor(alloc, .{ .rules = &ask_then_allow }, "/tmp/workspace", "run_command", custom_target, .command_cwd));

    // Fixed system shells remain covered by bash allow rules.
    for ([_][]const u8{
        "/bin/bash",
        "/usr/bin/bash",
        "/run/current-system/sw/bin/bash",
        "/bin/zsh",
        "/usr/bin/zsh",
        "/run/current-system/sw/bin/zsh",
    }) |shell_path| {
        const tty_id = try command_environment.ttyPermissionCommandIdentity(alloc, .{ .clean = shell_path }, "echo ok");
        defer alloc.free(tty_id);
        const tty_target = try commandTarget(alloc, "/tmp/workspace", tty_id);
        defer alloc.free(tty_target);
        try std.testing.expectEqual(RuleDecision.allow, try ruleDecisionFor(alloc, allow, "/tmp/workspace", "run_command", tty_target, .command_cwd));
    }
    // The account's configured login shell (when bash or zsh) also stays covered.
    var login_buf: [4096]u8 = undefined;
    if (shell_resolver.configuredLoginShellInto(&login_buf)) |login| {
        if (shell_resolver.shellKind(login) != null) {
            const login_id = try command_environment.permissionCommandIdentity(alloc, .{ .user = login }, "echo ok");
            defer alloc.free(login_id);
            const login_target = try commandTarget(alloc, "/tmp/workspace", login_id);
            defer alloc.free(login_target);
            try std.testing.expectEqual(RuleDecision.allow, try ruleDecisionFor(alloc, allow, "/tmp/workspace", "run_command", login_target, .command_cwd));
        }
    }
}

test "bash allow rule rejects seeded custom shell paths" {
    const alloc = std.testing.allocator;
    var allow_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("bash"), .pattern = @constCast("echo ok"), .action = .allow },
    };
    const allow: types.PermissionRuleSet = .{ .rules = &allow_buf };
    var prng: std.Random.DefaultPrng = .init(0x5072f001);
    const random = prng.random();
    const prefixes = [_][]const u8{ "/tmp", "/var/tmp", "/Users/example/bin", "/workspace", "/bin/..", "/usr/bin/..", "/opt/custom" };
    const middles = [_][]const u8{ "", "/a", "/b::c", "/.", "/..", "/sub/bin", "//x" };
    const names = [_][]const u8{ "bash", "zsh", "sh", "BASH", "bash " };
    for (0..300) |_| {
        const prefix = prefixes[random.uintLessThan(usize, prefixes.len)];
        const middle = middles[random.uintLessThan(usize, middles.len)];
        const name = names[random.uintLessThan(usize, names.len)];
        const shell_path = try alloc.print("{s}{s}/{s}", .{ prefix, middle, name });
        defer alloc.free(shell_path);
        const env: command_environment.Environment = if (random.boolean()) .{ .clean = shell_path } else .{ .user = shell_path };
        const base = if (random.boolean())
            try command_environment.ttyPermissionCommandIdentity(alloc, env, "echo ok")
        else
            try command_environment.permissionCommandIdentity(alloc, env, "echo ok");
        defer alloc.free(base);
        const target = try commandTarget(alloc, "/tmp/workspace", base);
        defer alloc.free(target);
        try std.testing.expectEqual(RuleDecision.none, try ruleDecisionFor(alloc, allow, "/tmp/workspace", "run_command", target, .command_cwd));
    }
}

test "directory tree permission patterns match directory and descendants only" {
    var rules_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("read"), .pattern = @constCast("/tmp/external/**"), .action = .allow },
    };
    const rules: types.PermissionRuleSet = .{ .rules = rules_buf[0..] };

    try std.testing.expectEqual(RuleDecision.allow, try ruleDecisionFor(std.testing.allocator, rules, "/tmp/workspace", "read_file", "/tmp/external", .path_existing));
    try std.testing.expectEqual(RuleDecision.allow, try ruleDecisionFor(std.testing.allocator, rules, "/tmp/workspace", "read_file", "/tmp/external/file.txt", .path_existing));
    try std.testing.expectEqual(RuleDecision.none, try ruleDecisionFor(std.testing.allocator, rules, "/tmp/workspace", "read_file", "/tmp/external-other/file.txt", .path_existing));
}

test "suggestedSessionGrants returns exact command suggestions with stripped cwd" {
    const alloc = std.testing.allocator;

    const grants = try suggestedSessionGrants(alloc, "/tmp/workspace", "run_command", "/tmp/workspace::git status --short", .command_cwd, shell_snapshot.processOwner().approvalEpoch());
    defer types.freePermissionGrantSlice(alloc, grants);

    try std.testing.expectEqual(@as(usize, 1), grants.len);
    try expectGrant(grants[0], "bash", "git status --short");
}

test "suggestedSessionGrants returns exact broad workspace path suggestions" {
    const alloc = std.testing.allocator;

    const grants = try suggestedSessionGrants(alloc, "/tmp/workspace", "write_file", "/tmp/workspace/src/main.zig", .path_create_parent, shell_snapshot.processOwner().approvalEpoch());
    defer types.freePermissionGrantSlice(alloc, grants);

    try std.testing.expectEqual(@as(usize, path_always_permissions.len), grants.len);
    for (path_always_permissions, 0..) |permission, i| {
        try expectGrant(grants[i], permission, "/tmp/workspace/**");
    }
}

test "suggestedSessionGrants uses registered path metadata for provider tools" {
    const alloc = std.testing.allocator;
    const grants = try suggestedSessionGrants(
        alloc,
        "/tmp/workspace",
        "provider_list",
        "/tmp/workspace/src",
        .path_optional_existing,
        shell_snapshot.processOwner().approvalEpoch(),
    );
    defer types.freePermissionGrantSlice(alloc, grants);

    try std.testing.expectEqual(@as(usize, path_always_permissions.len), grants.len);
    for (path_always_permissions, 0..) |permission, i| {
        try expectGrant(grants[i], permission, "/tmp/workspace/**");
    }

    const unknown = try suggestedSessionGrants(
        alloc,
        "/tmp/workspace",
        "unknown_tool",
        "/tmp/workspace/src",
        .none,
        shell_snapshot.processOwner().approvalEpoch(),
    );
    defer types.freePermissionGrantSlice(alloc, unknown);
    try std.testing.expectEqual(@as(usize, 1), unknown.len);
    try expectGrant(unknown[0], "unknown_tool", "/tmp/workspace/src");
}

test "suggestedSessionGrants returns external directory tree read grant" {
    const alloc = std.testing.allocator;

    const grants = try suggestedSessionGrants(alloc, "/tmp/workspace", "read_file", "/tmp/external/hosts", .path_existing, shell_snapshot.processOwner().approvalEpoch());
    defer types.freePermissionGrantSlice(alloc, grants);

    try std.testing.expectEqual(@as(usize, 1), grants.len);
    try expectGrant(grants[0], "read", "/tmp/external/**");
    try std.testing.expect(sessionGrantAllowed(grants, "read_file", "/tmp/external"));
    try std.testing.expect(sessionGrantAllowed(grants, "read_file", "/tmp/external/hosts"));
    try std.testing.expect(!sessionGrantAllowed(grants, "read_file", "/tmp/external-other/hosts"));
}

fn testFileTargets(
    canonical_path: []const u8,
    external: bool,
    items: *[1]file_mutation_contract.EvaluatedPermissionTarget,
) file_mutation_contract.PolicyEvaluatedFileTargets {
    items.* = .{.{
        .kind = .target,
        .disposition = .target_entry,
        .path_end = canonical_path.len,
        .expected_identity = null,
        .rule = .ask,
        .session_grant_allowed = true,
    }};
    return .{
        .canonical_target_path = canonical_path,
        .anchor = .{
            .scope = if (external) .external else .workspace,
            .path_end = canonical_path.len,
            .identity = .{
                .device = 0,
                .inode = 0,
                .kind = .directory,
            },
            .relative_components = &.{},
        },
        .traversal_directories = &.{},
        .items = items,
        .prompt_required = true,
    };
}

fn deinitTestFileGrantOffer(
    alloc: std.mem.Allocator,
    offer: file_mutation_contract.FileGrantOffer,
) void {
    types.freePermissionGrantSlice(alloc, @constCast(offer.grants));
    switch (offer.scope) {
        .workspace_files => {},
        .external_tree => |root_tail| alloc.free(@constCast(root_tail)),
    }
}

fn checkStructuredFileGrantOfferAllocationFailures(
    alloc: std.mem.Allocator,
) !void {
    var items: [1]file_mutation_contract.EvaluatedPermissionTarget = undefined;
    const offer = try structuredFileGrantOffer(
        alloc,
        "/tmp/workspace",
        "write_file",
        testFileTargets("/tmp/workspace/src/main.zig", false, &items),
    );
    defer deinitTestFileGrantOffer(alloc, offer);
    try std.testing.expect(offer.scope == .workspace_files);
}

fn checkExternalStructuredFileGrantOfferAllocationFailures(
    alloc: std.mem.Allocator,
) !void {
    var items: [1]file_mutation_contract.EvaluatedPermissionTarget = undefined;
    const offer = try structuredFileGrantOffer(
        alloc,
        "/tmp/workspace",
        "edit_file",
        testFileTargets("/tmp/external/project/file.txt", true, &items),
    );
    defer deinitTestFileGrantOffer(alloc, offer);
    try std.testing.expectEqualStrings(
        "/tmp/external/project",
        offer.scope.external_tree,
    );
}

test "structured file grant offer cleans partial allocations" {
    const alloc = std.testing.allocator;
    var items: [1]file_mutation_contract.EvaluatedPermissionTarget = undefined;
    const offer = try structuredFileGrantOffer(
        alloc,
        "/tmp/workspace",
        "write_file",
        testFileTargets("/tmp/workspace/src/main.zig", false, &items),
    );
    defer deinitTestFileGrantOffer(alloc, offer);

    try std.testing.expect(offer.scope == .workspace_files);
    try std.testing.expectEqual(path_always_permissions.len, offer.grants.len);
    for (offer.grants) |grant| {
        try std.testing.expectEqualStrings("/tmp/workspace/**", grant.target_path);
    }

    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkStructuredFileGrantOfferAllocationFailures,
        .{},
    );
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkExternalStructuredFileGrantOfferAllocationFailures,
        .{},
    );
}

test "structured file grant offer rejects a scope that understates its grants" {
    var items: [1]file_mutation_contract.EvaluatedPermissionTarget = undefined;
    try std.testing.expectError(
        error.UnsupportedFileGrantOffer,
        structuredFileGrantOffer(
            std.testing.allocator,
            "/tmp/workspace",
            "write_file",
            testFileTargets("/tmp/external/file.txt", false, &items),
        ),
    );
}

test "structured file grant offer rejects wildcard-bearing literal roots" {
    const Scope = enum { workspace, external };
    const tools = [_]struct {
        name: []const u8,
        basename: []const u8,
    }{
        .{ .name = "write_file", .basename = "write.txt" },
        .{ .name = "edit_file", .basename = "edit.txt" },
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_]u8{ '*', '?' }) |wildcard_byte| {
        for ([_]Scope{ .workspace, .external }) |scope| {
            const external = scope == .external;
            const root_prefix = if (external) "external" else "workspace";
            const literal_root = try arena.print(
                "/tmp/{s}{c}literal",
                .{ root_prefix, wildcard_byte },
            );
            const workspace_root = if (external) "/tmp/workspace" else literal_root;

            for (tools) |tool| {
                var items: [1]file_mutation_contract.EvaluatedPermissionTarget = undefined;
                const target_path = try std.Io.Dir.path.join(
                    arena,
                    &.{ literal_root, tool.basename },
                );
                try std.testing.expectError(
                    error.UnsupportedFileGrantOffer,
                    structuredFileGrantOffer(
                        arena,
                        workspace_root,
                        tool.name,
                        testFileTargets(target_path, external, &items),
                    ),
                );
            }
        }
    }
}

test "generic session matcher retains wildcard tree semantics" {
    const grants = [_]types.PermissionGrant{.{
        .shell_epoch = 0,
        .tool_name = @constCast("edit"),
        .target_path = @constCast("/tmp/workspace*literal/**"),
    }};

    try std.testing.expect(sessionGrantAllowed(
        &grants,
        "write_file",
        "/tmp/workspaceZZliteral/escaped.txt",
    ));
}

test "formatPermissionsStatus adapts core grants and rules without taking field ownership" {
    const alloc = std.testing.allocator;

    var grants = [_]types.PermissionGrant{try types.dupePermissionGrant(alloc, .{
        .shell_epoch = 0,
        .tool_name = @constCast("edit"),
        .target_path = @constCast("/tmp/workspace/src/main.zig"),
    })};
    defer types.freePermissionGrant(alloc, grants[0]);

    var rules = try ownedRuleSet(alloc, "edit", "src/*", .allow);
    defer rules.deinit(alloc);

    const text = try formatPermissionsStatus(alloc, "/tmp/workspace", .ask, grants[0..], rules);
    defer alloc.free(text);

    try expectContains(text, "[permissions] mode=ask\n");
    try expectContains(text, "[permissions] configured rules:\n");
    try expectContains(text, " - allow edit -> src/*\n");
    try expectContains(text, "[permissions] session grants:\n");
    try expectContains(text, " - edit -> src/main.zig\n");
}

test "allowToolForSession cleans up all partial allocation failures" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, checkAllowToolForSessionAllocFailures, .{});
}

test "suggestedSessionGrants cleans up all partial allocation failures" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, checkSuggestedSessionGrantsAllocFailures, .{});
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

test "a shell refresh resets remembered command grants only" {
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    const owner = shell_snapshot.processOwner();
    const command = "@fx-terminal-env:user:8:/bin/zsh::npm test";
    var grants = [_]types.PermissionGrant{
        .{ .tool_name = @constCast("bash"), .target_path = @constCast(command), .shell_epoch = owner.approvalEpoch() },
        .{ .tool_name = @constCast("edit"), .target_path = @constCast("/tmp/workspace/**"), .shell_epoch = 0 },
    };
    try std.testing.expect(sessionGrantAllowed(&grants, "run_command", command));
    try std.testing.expect(sessionGrantAllowed(&grants, "edit_file", "/tmp/workspace/a.zig"));

    owner.markDirty(.user_reload);
    try std.testing.expect(!sessionGrantAllowed(&grants, "run_command", command));
    try std.testing.expect(sessionGrantAllowed(&grants, "edit_file", "/tmp/workspace/a.zig"));

    // Listings and counts show only the grants that still apply.
    try std.testing.expectEqual(@as(usize, 1), liveSessionGrantCount(&grants));
    const listing = try formatPermissionsStatus(std.testing.allocator, "/tmp/workspace", .ask, &grants, .{});
    defer std.testing.allocator.free(listing);
    try std.testing.expect(std.mem.find(u8, listing, " - bash -> ") == null);
    try std.testing.expect(std.mem.find(u8, listing, " - edit -> ") != null);

    // A grant made after the refresh carries the new epoch and matches again.
    const later = [_]types.PermissionGrant{.{ .tool_name = @constCast("bash"), .target_path = @constCast(command), .shell_epoch = owner.approvalEpoch() }};
    try std.testing.expect(sessionGrantAllowed(&later, "run_command", command));
    try std.testing.expectEqual(@as(usize, 1), liveSessionGrantCount(&later));
}

test "a shell command grant made before a refresh stays dead after another session records the same command" {
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    const owner = shell_snapshot.processOwner();

    var session_b = [_]types.PermissionGrant{.{ .tool_name = @constCast("bash"), .target_path = @constCast("echo x"), .shell_epoch = owner.approvalEpoch() }};
    try std.testing.expect(sessionGrantAllowed(&session_b, "run_command", "echo x"));

    owner.markDirty(.user_reload);
    try std.testing.expect(!sessionGrantAllowed(&session_b, "run_command", "echo x"));

    var session_a: std.ArrayList(types.PermissionGrant) = .empty;
    defer {
        clearAllowedTools(std.testing.allocator, &session_a);
        session_a.deinit(std.testing.allocator);
    }
    try allowToolForSession(std.testing.allocator, &session_a, "bash", "echo x", owner.approvalEpoch());
    try std.testing.expect(sessionGrantAllowed(session_a.items, "run_command", "echo x"));

    try std.testing.expect(!sessionGrantAllowed(&session_b, "run_command", "echo x"));
}

test "an approval is recorded once per shell epoch" {
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    const alloc = std.testing.allocator;
    var grants: std.ArrayList(types.PermissionGrant) = .empty;
    defer {
        clearAllowedTools(alloc, &grants);
        grants.deinit(alloc);
    }

    try allowToolForSession(alloc, &grants, "bash", "echo x", 0);
    try allowToolForSession(alloc, &grants, "bash", "echo x", 0);
    try std.testing.expectEqual(@as(usize, 1), grants.items.len);

    try allowToolForSession(alloc, &grants, "bash", "echo x", 1);
    try std.testing.expectEqual(@as(usize, 1), grants.items.len);
    try std.testing.expectEqual(@as(u64, 1), grants.items[0].shell_epoch);
}

test "a late bash approval from an older shell epoch leaves a newer row at its epoch" {
    const alloc = std.testing.allocator;
    var grants: std.ArrayList(types.PermissionGrant) = .empty;
    defer {
        clearAllowedTools(alloc, &grants);
        grants.deinit(alloc);
    }

    try allowToolForSession(alloc, &grants, "bash", "echo x", 1);
    try allowToolForSession(alloc, &grants, "bash", "echo x", 0);
    try std.testing.expectEqual(@as(usize, 1), grants.items.len);
    try std.testing.expectEqual(@as(u64, 1), grants.items[0].shell_epoch);
}

test "a non-bash approval made again after a shell refresh adds no second row" {
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    const alloc = std.testing.allocator;
    var grants: std.ArrayList(types.PermissionGrant) = .empty;
    defer {
        clearAllowedTools(alloc, &grants);
        grants.deinit(alloc);
    }
    const owner = shell_snapshot.processOwner();

    try allowToolForSession(alloc, &grants, "edit", "/tmp/workspace/a.zig", owner.approvalEpoch());
    owner.markDirty(.user_reload);
    try allowToolForSession(alloc, &grants, "edit", "/tmp/workspace/a.zig", owner.approvalEpoch());

    try std.testing.expectEqual(@as(usize, 1), grants.items.len);
    try std.testing.expect(sessionGrantAllowed(grants.items, "edit_file", "/tmp/workspace/a.zig"));
}

test "session_message session grants require exact non-wildcard targets" {
    if (comptime !(experiment_build.native and build_options.builtin_tools)) return;
    const alloc = std.testing.allocator;
    const grants = [_]types.PermissionGrant{
        .{ .tool_name = @constCast("*"), .target_path = @constCast("*"), .shell_epoch = 0 },
        .{ .tool_name = @constCast("session_message"), .target_path = @constCast("*"), .shell_epoch = 0 },
        .{ .tool_name = @constCast("session_message"), .target_path = @constCast(""), .shell_epoch = 0 },
        .{ .tool_name = @constCast("session_message"), .target_path = @constCast("session_message"), .shell_epoch = 0 },
        .{ .tool_name = @constCast("session_message"), .target_path = @constCast("peer-a"), .shell_epoch = 0 },
        .{ .tool_name = @constCast("session_message"), .target_path = @constCast("peer-*"), .shell_epoch = 0 },
        .{ .tool_name = @constCast("session_message"), .target_path = @constCast("send:"), .shell_epoch = 0 },
        .{ .tool_name = @constCast("session_message"), .target_path = @constCast("send:*"), .shell_epoch = 0 },
        .{ .tool_name = @constCast("session_message"), .target_path = @constCast("send:peer-*"), .shell_epoch = 0 },
        .{ .tool_name = @constCast("session_message"), .target_path = @constCast("send:peer-a"), .shell_epoch = 0 },
        .{ .tool_name = @constCast("session_message"), .target_path = @constCast("list"), .shell_epoch = 0 },
        .{ .tool_name = @constCast("session_message"), .target_path = @constCast("status"), .shell_epoch = 0 },
        .{ .tool_name = @constCast("session_message:*"), .target_path = @constCast("send:peer-a"), .shell_epoch = 0 },
        .{ .tool_name = @constCast("session_message:peer-a"), .target_path = @constCast("send:peer-a"), .shell_epoch = 0 },
    };
    try std.testing.expect(sessionGrantMatch(&grants, "session_message", "send:peer-a") != null);
    try std.testing.expect(sessionGrantMatch(&grants, "session_message", "list") != null);
    try std.testing.expect(sessionGrantMatch(&grants, "session_message", "status") != null);
    try std.testing.expect(sessionGrantMatch(&grants, "session_message:peer-a", "send:peer-a") != null);
    try std.testing.expect(sessionGrantMatch(&grants, "session_message", "send:peer-b") == null);
    try std.testing.expect(sessionGrantMatch(&grants, "session_message:peer-b", "send:peer-a") == null);

    const list_only = [_]types.PermissionGrant{
        .{ .tool_name = @constCast("session_message"), .target_path = @constCast("list"), .shell_epoch = 0 },
    };
    const status_only = [_]types.PermissionGrant{
        .{ .tool_name = @constCast("session_message"), .target_path = @constCast("status"), .shell_epoch = 0 },
    };
    try std.testing.expect(sessionGrantMatch(&list_only, "session_message", "send:peer-a") == null);
    try std.testing.expect(sessionGrantMatch(&status_only, "session_message", "send:peer-a") == null);

    const invalid_targets = [_][]const u8{
        "",
        "   ",
        "*",
        "**",
        " * ",
        "session_message",
        "peer-a",
        "peer-*",
        "peer-?",
        " peer-a ",
        " list",
        "status ",
        "send:",
        "send:*",
        "send:peer-*",
        "send:peer-?",
        "send:peer a",
        "send:peer\ta",
        " send:peer-a ",
    };
    var stored: std.ArrayList(types.PermissionGrant) = .empty;
    defer {
        clearAllowedTools(alloc, &stored);
        stored.deinit(alloc);
    }
    for (invalid_targets) |target| {
        const single = [_]types.PermissionGrant{
            .{ .tool_name = @constCast("session_message"), .target_path = @constCast(target), .shell_epoch = 0 },
        };
        try std.testing.expect(sessionGrantMatch(&single, "session_message", target) == null);
        try allowToolForSession(alloc, &stored, "session_message", target, 0);
        try std.testing.expectEqual(@as(usize, 0), stored.items.len);
        const suggested = try suggestedSessionGrants(alloc, "/tmp/workspace", "session_message", target, .none, 0);
        defer types.freePermissionGrantSlice(alloc, suggested);
        try std.testing.expectEqual(@as(usize, 0), suggested.len);
    }

    for ([_][]const u8{ "list", "status", "send:peer-a" }) |target| {
        try allowToolForSession(alloc, &stored, "session_message", target, 0);
        const suggested = try suggestedSessionGrants(alloc, "/tmp/workspace", "session_message", target, .none, 0);
        defer types.freePermissionGrantSlice(alloc, suggested);
        try std.testing.expectEqual(@as(usize, 1), suggested.len);
        try std.testing.expectEqualStrings(target, suggested[0].target_path);
    }
    try std.testing.expectEqual(@as(usize, 3), stored.items.len);
    try std.testing.expect(sessionGrantMatch(stored.items, "session_message", "send:peer-a") != null);
    try std.testing.expect(sessionGrantMatch(stored.items, "session_message", "send:peer-b") == null);
}

test "permissionTargetForCall scopes session_message list and status without granting send" {
    if (comptime !(experiment_build.native and build_options.builtin_tools)) return;
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const list_target = try permissionTargetForCall(arena, "/tmp/workspace", .{
        .id = "sm-list",
        .name = "session_message",
        .arguments_json = "{\"action\":\"list\",\"to\":null,\"message\":null}",
    }, .none);
    try std.testing.expectEqualStrings("list", list_target);
    const list_grants = try suggestedSessionGrants(alloc, "/tmp/workspace", "session_message", list_target, .none, 0);
    defer types.freePermissionGrantSlice(alloc, list_grants);
    try std.testing.expectEqual(@as(usize, 1), list_grants.len);
    try std.testing.expectEqualStrings("list", list_grants[0].target_path);

    const status_target = try permissionTargetForCall(arena, "/tmp/workspace", .{
        .id = "sm-status",
        .name = "session_message",
        .arguments_json = "{\"action\":\"status\",\"message_id\":\"m1\"}",
    }, .none);
    try std.testing.expectEqualStrings("status", status_target);
    const status_grants = try suggestedSessionGrants(alloc, "/tmp/workspace", "session_message", status_target, .none, 0);
    defer types.freePermissionGrantSlice(alloc, status_grants);
    try std.testing.expectEqual(@as(usize, 1), status_grants.len);
    try std.testing.expectEqualStrings("status", status_grants[0].target_path);

    try std.testing.expect(sessionGrantMatch(list_grants, "session_message", list_target) != null);
    try std.testing.expect(sessionGrantMatch(list_grants, "session_message", status_target) == null);
    try std.testing.expect(sessionGrantMatch(status_grants, "session_message", list_target) == null);

    const ungrantable_args = [_][]const u8{
        "{\"action\":\"send\",\"to\":\"@amber-acorn\",\"message\":\"hi\"}",
        "{\"action\":\"list\",\"action\":\"send\"}",
        "{\"action\":\"send\",\"action\":\"list\"}",
        "{\"action\":\" list \"}",
        "{\"action\":\"LIST\"}",
        "{\"action\":null}",
        "{\"action\":1}",
        "{}",
        "[]",
        "{not-json",
        "{\"action\":\"list\"} trailing",
    };
    for (ungrantable_args) |args_json| {
        const target = try permissionTargetForCall(arena, "/tmp/workspace", .{
            .id = "sm-other",
            .name = "session_message",
            .arguments_json = args_json,
        }, .none);
        try std.testing.expectEqualStrings("session_message", target);
        try std.testing.expect(sessionGrantMatch(list_grants, "session_message", target) == null);
        try std.testing.expect(sessionGrantMatch(status_grants, "session_message", target) == null);
        const suggested = try suggestedSessionGrants(alloc, "/tmp/workspace", "session_message", target, .none, 0);
        defer types.freePermissionGrantSlice(alloc, suggested);
        try std.testing.expectEqual(@as(usize, 0), suggested.len);
    }
}

test "inherited rules combine as stricter across path, web_fetch, MCP, and hidden tool checks" {
    const alloc = std.testing.allocator;
    const mk = struct {
        fn r(perm: []const u8, pat: []const u8, act: types.PermissionAction, inherited: bool) types.PermissionRule {
            return .{ .permission = @constCast(perm), .pattern = @constCast(pat), .action = act, .inherited = inherited };
        }
    }.r;
    try std.testing.expectEqual(@sizeOf([]types.PermissionRule), @sizeOf(types.PermissionRuleSet));
    try std.testing.expectEqual(2 * @sizeOf([]u8) + @alignOf([]u8), @sizeOf(types.PermissionRule));

    var path_rules = [_]types.PermissionRule{ mk("edit", "*", .allow, false), mk("edit", ".env", .deny, true) };
    const ps: types.PermissionRuleSet = .{ .rules = &path_rules };
    try std.testing.expectEqual(RuleDecision.deny, fileTargetRuleDecision(ps, "/tmp/ws", "write_file", "/tmp/ws/.env"));
    try std.testing.expectEqual(RuleDecision.allow, fileTargetRuleDecision(ps, "/tmp/ws", "write_file", "/tmp/ws/a.txt"));
    try std.testing.expectEqual(RuleDecision.deny, try ruleDecisionFor(alloc, ps, "/tmp/ws", "edit_file", "/tmp/ws/.env", .path_existing));

    var ask_vs_deny = [_]types.PermissionRule{ mk("edit", "*", .deny, false), mk("*", "*", .ask, true) };
    const ad: types.PermissionRuleSet = .{ .rules = &ask_vs_deny };
    try std.testing.expectEqual(RuleDecision.deny, fileTargetRuleDecision(ad, "/tmp/ws", "write_file", "/tmp/ws/a.txt"));
    try std.testing.expect(rulesHideTool(ad, "edit_file"));

    var wf_rules = [_]types.PermissionRule{ mk("web_fetch", "domain:a.example", .allow, false), mk("web_fetch", "domain:a.example", .deny, true) };
    const wf: types.PermissionRuleSet = .{ .rules = &wf_rules };
    try std.testing.expectEqual(RuleDecision.deny, try ruleDecisionFor(alloc, wf, "/tmp/ws", "web_fetch", "domain:a.example", .none));

    var mcp_rules = [_]types.PermissionRule{ mk("mcp_files_read", "*", .allow, false), mk("mcp_files_read", "*", .deny, true) };
    const ms: types.PermissionRuleSet = .{ .rules = &mcp_rules };
    const names: McpNames = .{ .alias = "mcp_files_read", .permission = "mcp_files_read" };
    try std.testing.expectEqual(RuleDecision.deny, mcpRuleDecision(ms, null, names));
    try std.testing.expect(mcpRulesHide(ms, names));
}
