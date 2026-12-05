const std = @import("std");
const testing_allocator = @import("shared").testing_allocator;
const shell_snapshot = @import("../../core/terminal/shell_snapshot.zig");
const command_environment = @import("../../core/execution/command_environment.zig");

const workspace_path = @import("shared").workspace_path;
const workspace_access = @import("../workspace/workspace.zig");
const text_utils = @import("shared").text_utils;
const wildcard = @import("shared").wildcard;
const file_mutation_contract = @import("../tools/tools.zig").file_mutation_contract;
const vision_contracts = @import("../agent/agent.zig").runtime_vision_contracts;
const tool_args = @import("../tools/tools.zig").tool_args;
const output_contracts = @import("../../core/output/output_contracts.zig");
const types = @import("shared").types;
pub const approval_amendment = @import("approval_amendment.zig");
pub const approval_decision = @import("approval_decision.zig");
pub const command_admission = @import("command_admission.zig");
pub const direct_command = @import("direct_command.zig");
pub const permission_gate = @import("permission_gate.zig");
pub const permission_prompter = @import("permission_prompter.zig");
pub const permission_request = @import("permission_request.zig");
pub const review_record = @import("review_record.zig");
pub const review_retry = @import("review_retry.zig");
pub const review_verdict = @import("review_verdict.zig");
pub const call_permission = @import("call_permission.zig");
pub const session_permission_state = @import("session_permission_state.zig");

pub const PermissionMode = types.PermissionMode;
pub const ToolPermissionDecision = types.ToolPermissionDecision;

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

    pub fn configuredRuleDecision(self: PermissionEngine, alloc: std.mem.Allocator, workspace_root: []const u8, tool_name: []const u8, target_path: []const u8, target_kind: PermissionTargetKind) !RuleDecision {
        return ruleDecisionFor(alloc, self.rules, workspace_root, tool_name, target_path, target_kind);
    }

    pub fn formatPermissionsText(self: PermissionEngine, alloc: std.mem.Allocator, workspace_root: []const u8) ![]u8 {
        return formatPermissionsStatus(alloc, workspace_root, self.mode, self.grants.items, self.rules);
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

pub fn isWebFetchToolName(tool_name: []const u8) bool {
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
        alloc.free(grant.tool_name);
        alloc.free(grant.target_path);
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
    for (grants.items) |*entry| {
        if (!std.mem.eql(u8, entry.tool_name, permission_name) or
            !std.mem.eql(u8, entry.target_path, pattern)) continue;
        advanceGrantShellEpoch(entry, shell_epoch);
        return;
    }
    try appendOwnedGrant(alloc, grants, permission_name, pattern, shell_epoch);
}

/// The permission target of a call that names no path on disk: a toolbox
/// open or search, a skill install, a web search or a web fetch. Null for
/// every other call. A typed file mutation has no single target.
pub fn staticPermissionTargetForCall(
    arena: std.mem.Allocator,
    call: types.ToolCall,
) !?[]const u8 {
    // A toolbox open or search is decided as the tool it replaced.
    if (call.toolbox_lookup) |lookup| return try arena.dupe(u8, lookup.target);
    if (isTypedFileMutationTool(call.name)) {
        return error.TypedFileMutationTargetRequired;
    }

    if (std.mem.eql(u8, call.name, "install_skill")) {
        const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
        const source = try tool_args.requiredStringArg(args, "source");
        if (tool_args.optionalStringArg(args, "skill")) |skill| {
            return try arena.print("{s}#{s}", .{ source, skill });
        }
        return try arena.dupe(u8, source);
    }

    if (isWebSearchToolName(call.name)) {
        return try arena.dupe(u8, web_search_permission);
    }

    if (isWebFetchToolName(call.name)) {
        const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
        return try webFetchDomainTargetForUrl(arena, try tool_args.requiredStringArg(args, "url"));
    }
    return null;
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

pub fn isTypedFileMutationTool(tool_name: []const u8) bool {
    return std.mem.eql(u8, tool_name, "write_file") or
        std.mem.eql(u8, tool_name, "edit_file");
}

pub const FileTargetEvaluationError = error{
    OutOfMemory,
    Canceled,
    Unexpected,
    SystemResources,
    ProcessFdQuotaExceeded,
    SystemFdQuotaExceeded,
};

pub const FileTargetDraft = struct {
    kind: file_mutation_contract.PermissionTargetKind,
    disposition: file_mutation_contract.FileTargetDisposition,
    path_end: usize,
    expected_identity: ?file_mutation_contract.FileIdentity,
    rule: types.RuleDecision = .none,
    session_grant_allowed: bool = false,
};

const FileTargetPolicyDecision = union(enum) {
    denied_target_index: usize,
    prompt_required: bool,
};

pub fn evaluatePreparedFileMutationTargets(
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
    const prompt_required = switch (decideFileTargetPolicy(
        resolved.canonical_target_path,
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

fn decideFileTargetPolicy(
    canonical_target_path: []const u8,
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

fn fileTargetRuleDecision(
    rules: types.PermissionRuleSet,
    workspace_root: []const u8,
    tool_name: []const u8,
    target_path: []const u8,
) types.RuleDecision {
    const pattern = if (workspace_path.pathInside(workspace_root, target_path))
        workspaceRelativePermissionPath(workspace_root, target_path)
    else
        target_path;
    return evaluateRulesetForTool(rules.rules, permissionNameForTool(tool_name), tool_name, pattern) orelse .none;
}

fn workspaceRelativePermissionPath(workspace_root: []const u8, target_path: []const u8) []const u8 {
    if (std.mem.eql(u8, workspace_root, target_path)) return ".";
    if (std.mem.eql(u8, workspace_root, "/")) return target_path[1..];
    return target_path[workspace_root.len + 1 ..];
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

pub fn isFilesystemMutationTool(tool_name: []const u8) bool {
    return std.mem.eql(u8, tool_name, "write_file") or
        std.mem.eql(u8, tool_name, "edit_file");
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

    return evaluateRulesetForTool(rules.rules, permission, tool_name, pattern) orelse .none;
}

pub fn ruleDecisionForPermissionPattern(rules: types.PermissionRuleSet, permission: []const u8, pattern: []const u8, fallback: RuleDecision) RuleDecision {
    return evaluateRuleset(rules.rules, permission, pattern) orelse fallback;
}

/// The permission rules every MCP path uses for an agent running in `mode`: none in full access, the
/// host's `rules` otherwise. Each reader passes the mode of the agent that uses the tool. The model is
/// tests/tla/mcp_host/McpRules.tla (`FullAccessIgnoresRules`, `DenyHoldsOutside`, `PathsAgree`).
pub fn mcpRules(mode: types.PermissionMode, rules: types.PermissionRuleSet) types.PermissionRuleSet {
    return if (mode == .yolo) .{} else rules;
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
/// rule (FXC-2496). Only a deny counts, so no allow gets wider.
pub fn rulesHideTool(rules: types.PermissionRuleSet, tool_name: []const u8) bool {
    if (rulesDenyAllTargetsForTool(rules, tool_name)) return true;
    return std.mem.eql(u8, tool_name, "monitor") and rulesDenyAllTargetsForTool(rules, "shell");
}

fn rulesDenyAllTargetsForPermissionAndTool(rules: types.PermissionRuleSet, permission: []const u8, tool_name: ?[]const u8) bool {
    var last_global_deny_index: ?usize = null;
    for (rules.rules, 0..) |rule, index| {
        if (!ruleMatchesPermission(rule.permission, permission, tool_name)) continue;
        if (!isGlobalTargetPattern(rule.pattern)) continue;
        last_global_deny_index = switch (rule.action) {
            .allow, .ask => null,
            .deny => index,
        };
    }

    const deny_index = last_global_deny_index orelse return false;
    for (rules.rules[deny_index + 1 ..]) |rule| {
        if (!ruleMatchesPermission(rule.permission, permission, tool_name)) continue;
        switch (rule.action) {
            .deny => {},
            .allow, .ask => {
                const decision = evaluateRulesetForTool(rules.rules, permission, tool_name, rule.pattern) orelse .none;
                if (decision == .allow or decision == .ask) return false;
            },
        }
    }

    return true;
}

pub fn sessionGrantAllowed(grants: []const types.PermissionGrant, tool_name: []const u8, target_path: []const u8) bool {
    return sessionGrantMatch(grants, tool_name, target_path) != null;
}

/// Whether a remembered grant applies in shell approval epoch `shell_epoch`.
/// Only a bash grant depends on the epoch: a shell refresh retires it. Every
/// other grant applies in any epoch.
pub fn grantAppliesInShellEpoch(grant: types.PermissionGrant, shell_epoch: u64) bool {
    if (!std.mem.eql(u8, permissionNameForTool(grant.tool_name), "bash")) return true;
    return grant.shell_epoch == shell_epoch;
}

/// Moves a bash grant to a newer shell approval epoch. A record from an older
/// epoch never moves a live grant back, so a late write cannot revive a retired
/// approval. Other grants apply in every epoch and keep theirs.
pub fn advanceGrantShellEpoch(grant: *types.PermissionGrant, shell_epoch: u64) void {
    if (!std.mem.eql(u8, permissionNameForTool(grant.tool_name), "bash")) return;
    if (shell_epoch > grant.shell_epoch) grant.shell_epoch = shell_epoch;
}

/// The remembered grant that authorizes `target_path`, or null. A bash grant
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

    const shell_epoch = shell_snapshot.processOwner().approvalEpoch();
    for (grants) |grant| {
        if (!permissionPatternMatchesTool(grant.tool_name, permission, tool_name)) continue;
        if (std.mem.eql(u8, permission, "bash")) {
            if (!std.mem.eql(u8, grant.target_path, pattern)) continue;
        } else if (!permissionPatternMatchesTarget(grant.target_path, pattern)) continue;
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

/// The always grants to offer for one call's target. `target_is_folder` says
/// whether `target_path` names an existing folder; the host knows it from the
/// target it resolved, and this code reads no disk. For a path outside the
/// workspace it picks the grant's root: the folder itself, or the target's
/// parent.
pub fn suggestedSessionGrants(alloc: std.mem.Allocator, workspace_root: []const u8, tool_name: []const u8, target_path: []const u8, target_kind: PermissionTargetKind, shell_epoch: u64, target_is_folder: bool) ![]types.PermissionGrant {
    const permission = permissionNameForTool(tool_name);
    var grants: std.ArrayList(types.PermissionGrant) = .empty;
    errdefer {
        clearAllowedTools(alloc, &grants);
        grants.deinit(alloc);
    }

    if (std.mem.eql(u8, permission, "bash")) {
        const command = patternForSessionGrantMatch(tool_name, target_path);

        try appendOwnedGrant(alloc, &grants, "bash", command, shell_epoch);
        return grants.toOwnedSlice(alloc);
    }

    if (isPathBasedTool(target_kind) and workspace_root.len > 0 and workspace_path.pathInside(workspace_root, target_path)) {
        const workspace_pattern = try directoryTreePattern(alloc, workspace_root);
        defer alloc.free(workspace_pattern);

        for (path_always_permissions) |path_permission| {
            try appendOwnedGrant(alloc, &grants, path_permission, workspace_pattern, shell_epoch);
        }
        return grants.toOwnedSlice(alloc);
    }

    if (isPathBasedTool(target_kind)) {
        if (externalPathGrantRoot(alloc, workspace_root, target_path, target_is_folder)) |external_root| {
            defer alloc.free(external_root);
            const external_pattern = try directoryTreePattern(alloc, external_root);
            defer alloc.free(external_pattern);

            try appendOwnedGrant(alloc, &grants, permission, external_pattern, shell_epoch);
            return grants.toOwnedSlice(alloc);
        }
    }

    try appendOwnedGrant(alloc, &grants, permission, patternForSessionGrantMatch(tool_name, target_path), shell_epoch);
    return grants.toOwnedSlice(alloc);
}

/// Whether a file change's target names an existing folder, as the host's
/// walk found it: an existing parent is one, a parent still to make is not,
/// and the target entry is one only if its identity says so.
fn fileTargetIsFolder(target: file_mutation_contract.EvaluatedPermissionTarget) bool {
    return switch (target.disposition) {
        .existing_parent => true,
        .create_parent => false,
        .target_entry => if (target.expected_identity) |identity| identity.kind == .directory else false,
    };
}

pub const FileGrantOfferError = error{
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
            fileTargetIsFolder(target),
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
            alloc.free(removed.tool_name);
            alloc.free(removed.target_path);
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
        workspace_path.pathInside(broader_root, narrower_root);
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
    const owned_permission = try alloc.dupe(u8, permission_name);
    errdefer alloc.free(owned_permission);

    const owned_pattern = try alloc.dupe(u8, pattern);
    errdefer alloc.free(owned_pattern);

    try grants.append(alloc, .{
        .tool_name = owned_permission,
        .target_path = owned_pattern,
        .shell_epoch = shell_epoch,
    });
}

pub fn formatPermissionsStatus(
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
pub fn sessionGrantIsLive(grant: types.PermissionGrant) bool {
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
    if (std.mem.eql(u8, tool_name, "write_file") or std.mem.eql(u8, tool_name, "edit_file")) return "edit";
    if (std.mem.eql(u8, tool_name, "glob_files")) return "glob";
    if (std.mem.eql(u8, tool_name, "grep_files")) return "grep";
    if (std.mem.eql(u8, tool_name, "run_command")) return "bash";
    if (isWebFetchToolName(tool_name)) return web_fetch_permission;
    if (std.mem.eql(u8, tool_name, "skill") or std.mem.eql(u8, tool_name, "install_skill")) return "skill";
    return tool_name;
}

/// Returns the persistent rule pattern for a session grant. Caller owns the returned slice.
pub fn permissionRulePatternForGrant(alloc: std.mem.Allocator, workspace_root: []const u8, permission_name: []const u8, pattern: []const u8) ![]u8 {
    const permission = permissionNameForTool(permission_name);
    if (isWebSearchToolName(permission)) return alloc.dupe(u8, "*");
    if (std.mem.eql(u8, permission, web_fetch_permission)) return canonicalWebFetchDomainPattern(alloc, pattern);
    if (std.mem.eql(u8, permission, "bash")) {
        if (command_environment.isExplicitPermissionCommandIdentity(pattern)) {
            return alloc.dupe(u8, pattern);
        }
        if (std.mem.find(u8, pattern, "::")) |separator| {
            return alloc.dupe(u8, pattern[separator + 2 ..]);
        }
        return alloc.dupe(u8, pattern);
    }

    if (std.mem.eql(u8, permission, "url") or
        std.mem.eql(u8, permission, "skill"))
    {
        return alloc.dupe(u8, pattern);
    }

    if (std.Io.Dir.path.isAbsolute(pattern) and workspace_path.pathInside(workspace_root, pattern)) {
        if (directoryTreePatternMatches(pattern, workspace_root)) return alloc.dupe(u8, "*");

        const relative = std.Io.Dir.path.relativeAlloc(alloc, "/", null, workspace_root, pattern) catch return alloc.dupe(u8, pattern);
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
        const identity = if (command_environment.isExplicitPermissionCommandIdentity(target_path))
            target_path
        else if (std.mem.find(u8, target_path, "::")) |separator|
            target_path[separator + 2 ..]
        else
            target_path;
        return alloc.dupe(u8, command_environment.commandFromPermissionIdentity(identity));
    }
    return displayTargetForPolicy(alloc, workspace_root, target_path, target_kind);
}

pub fn patternForSessionGrantMatch(tool_name: []const u8, target_path: []const u8) []const u8 {
    const permission = permissionNameForTool(tool_name);
    if (std.mem.eql(u8, permission, "bash")) {
        if (command_environment.isExplicitPermissionCommandIdentity(target_path)) {
            return target_path;
        }
        if (std.mem.find(u8, target_path, "::")) |separator| return target_path[separator + 2 ..];
    }
    return target_path;
}

fn isPathBasedTool(target_kind: PermissionTargetKind) bool {
    return switch (target_kind) {
        .path_existing, .path_optional_existing, .path_create_parent, .path_existing_parent => true,
        else => false,
    };
}

fn externalPathGrantRoot(alloc: std.mem.Allocator, workspace_root: []const u8, target_path: []const u8, target_is_folder: bool) ?[]u8 {
    if (!std.Io.Dir.path.isAbsolute(target_path)) return null;
    if (workspace_root.len > 0 and workspace_path.pathInside(workspace_root, target_path)) return null;
    if (target_is_folder) return alloc.dupe(u8, target_path) catch null;

    const parent = std.Io.Dir.path.dirname(target_path) orelse return null;
    return alloc.dupe(u8, parent) catch null;
}

fn directoryTreePattern(alloc: std.mem.Allocator, dir_path: []const u8) ![]u8 {
    if (std.mem.endsWith(u8, dir_path, "/")) return alloc.print("{s}**", .{dir_path});
    return alloc.print("{s}/**", .{dir_path});
}

fn evaluateRuleset(rules: []const types.PermissionRule, permission: []const u8, pattern: []const u8) ?RuleDecision {
    return evaluateRulesetForTool(rules, permission, null, pattern);
}

fn evaluateRulesetForTool(rules: []const types.PermissionRule, permission: []const u8, tool_name: ?[]const u8, pattern: []const u8) ?RuleDecision {
    if (std.mem.eql(u8, permission, web_fetch_permission)) {
        return evaluateWebFetchRuleset(rules, pattern);
    }

    var matched: ?RuleDecision = null;
    for (rules) |rule| {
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

pub fn webFetchDomainTargetForUrl(alloc: std.mem.Allocator, url: []const u8) ![]u8 {
    const scheme_end = std.mem.find(u8, url, "://") orelse return error.InvalidToolArguments;
    const authority_start = scheme_end + "://".len;
    const authority_end = authorityEnd(url, authority_start);
    if (authority_end == authority_start) return error.InvalidToolArguments;

    const authority = url[authority_start..authority_end];
    if (std.mem.findScalar(u8, authority, '@') != null) return error.InvalidToolArguments;
    const host = hostFromAuthority(authority) orelse return error.InvalidToolArguments;
    return canonicalWebFetchDomainPattern(alloc, host);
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

fn authorityEnd(url: []const u8, start: usize) usize {
    var index = start;
    while (index < url.len) : (index += 1) {
        switch (url[index]) {
            '/', '?', '#' => return index,
            else => {},
        }
    }
    return url.len;
}

fn hostFromAuthority(authority: []const u8) ?[]const u8 {
    if (authority.len == 0) return null;
    if (authority[0] == '[') {
        const end = std.mem.findScalar(u8, authority, ']') orelse return null;
        if (end == 1) return null;
        if (end + 1 < authority.len and authority[end + 1] != ':') return null;
        return authority[0 .. end + 1];
    }

    const colon = std.mem.findScalarLast(u8, authority, ':') orelse authority.len;
    if (colon == 0) return null;
    return authority[0..colon];
}

fn displayPathTarget(alloc: std.mem.Allocator, workspace_root: []const u8, target_path: []const u8) ![]u8 {
    if (std.Io.Dir.path.isAbsolute(target_path) and workspace_path.pathInside(workspace_root, target_path)) {
        const relative = std.Io.Dir.path.relativeAlloc(alloc, "/", null, workspace_root, target_path) catch return alloc.dupe(u8, target_path);
        if (relative.len == 0) {
            alloc.free(relative);
            return alloc.dupe(u8, ".");
        }
        return relative;
    }
    return alloc.dupe(u8, target_path);
}

fn displayCommandTarget(alloc: std.mem.Allocator, workspace_root: []const u8, target_path: []const u8) ![]u8 {
    const separator = std.mem.find(u8, target_path, "::") orelse return alloc.dupe(u8, target_path);
    const cwd = target_path[0..separator];
    const command = command_environment.commandFromPermissionIdentity(
        target_path[separator + 2 ..],
    );

    const display_cwd = try (if (std.mem.eql(u8, cwd, workspace_root))
        alloc.dupe(u8, ".")
    else if (std.Io.Dir.path.isAbsolute(cwd) and workspace_path.pathInside(workspace_root, cwd))
        (std.Io.Dir.path.relativeAlloc(alloc, "/", null, workspace_root, cwd) catch alloc.dupe(u8, cwd))
    else
        alloc.dupe(u8, cwd));
    defer alloc.free(display_cwd);

    return alloc.print("{s}::{s}", .{ display_cwd, command });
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

fn freeGrants(alloc: std.mem.Allocator, grants: []types.PermissionGrant) void {
    for (grants) |grant| {
        alloc.free(grant.tool_name);
        alloc.free(grant.target_path);
    }
    alloc.free(grants);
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
    const command_grants = try suggestedSessionGrants(alloc, "/tmp/workspace", "run_command", "/tmp/workspace::git status --short", .command_cwd, shell_snapshot.processOwner().approvalEpoch(), false);
    defer freeGrants(alloc, command_grants);

    const path_grants = try suggestedSessionGrants(alloc, "/tmp/workspace", "write_file", "/tmp/workspace/src/main.zig", .path_create_parent, shell_snapshot.processOwner().approvalEpoch(), false);
    defer freeGrants(alloc, path_grants);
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

// #2153 and spec A2: a configured rule matches the command with its placement stripped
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

    const grants = try suggestedSessionGrants(alloc, "/tmp/workspace", "run_command", "/tmp/workspace::git status --short", .command_cwd, shell_snapshot.processOwner().approvalEpoch(), false);
    defer freeGrants(alloc, grants);

    try std.testing.expectEqual(@as(usize, 1), grants.len);
    try expectGrant(grants[0], "bash", "git status --short");
}

test "suggestedSessionGrants returns exact broad workspace path suggestions" {
    const alloc = std.testing.allocator;

    const grants = try suggestedSessionGrants(alloc, "/tmp/workspace", "write_file", "/tmp/workspace/src/main.zig", .path_create_parent, shell_snapshot.processOwner().approvalEpoch(), false);
    defer freeGrants(alloc, grants);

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
        false,
    );
    defer freeGrants(alloc, grants);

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
        false,
    );
    defer freeGrants(alloc, unknown);
    try std.testing.expectEqual(@as(usize, 1), unknown.len);
    try expectGrant(unknown[0], "unknown_tool", "/tmp/workspace/src");
}

test "suggestedSessionGrants returns external directory tree read grant" {
    const alloc = std.testing.allocator;

    const grants = try suggestedSessionGrants(alloc, "/tmp/workspace", "read_file", "/tmp/external/hosts", .path_existing, shell_snapshot.processOwner().approvalEpoch(), false);
    defer freeGrants(alloc, grants);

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

test "an external file change's grant root comes from its targets, with no read of the disk" {
    const alloc = std.testing.allocator;
    // Nothing here is on this disk: only the host's walk knows that the
    // parent folder exists.
    const canonical = "/host/only/ext/notes/new.txt";
    const parent_end = "/host/only/ext/notes".len;
    const items = [_]file_mutation_contract.EvaluatedPermissionTarget{
        .{
            .kind = .target,
            .disposition = .target_entry,
            .path_end = canonical.len,
            .expected_identity = null,
            .rule = .ask,
            .session_grant_allowed = false,
        },
        .{
            .kind = .parent,
            .disposition = .existing_parent,
            .path_end = parent_end,
            .expected_identity = .{ .device = 1, .inode = 2, .kind = .directory },
            .rule = .ask,
            .session_grant_allowed = false,
        },
    };
    const offer = try structuredFileGrantOffer(alloc, "/tmp/workspace", "write_file", .{
        .canonical_target_path = canonical,
        .anchor = .{
            .scope = .external,
            .path_end = parent_end,
            .identity = .{ .device = 1, .inode = 2, .kind = .directory },
            .relative_components = &.{.{ .start = parent_end + 1, .end = canonical.len }},
        },
        .traversal_directories = &.{},
        .items = &items,
        .prompt_required = true,
    });
    defer deinitTestFileGrantOffer(alloc, offer);
    try std.testing.expectEqualStrings("/host/only/ext/notes", offer.scope.external_tree);
    for (offer.grants) |grant| {
        try std.testing.expectEqualStrings("/host/only/ext/notes/**", grant.target_path);
    }
}

test "an external grant's root comes from the host's answer, with no read of the disk" {
    const alloc = std.testing.allocator;
    // Neither path is on this disk; only the host knows the first is a folder.
    const folder = try suggestedSessionGrants(alloc, "/tmp/workspace", "read_file", "/host/only/external/dir", .path_existing, 0, true);
    defer freeGrants(alloc, folder);
    try std.testing.expectEqual(@as(usize, 1), folder.len);
    try expectGrant(folder[0], "read", "/host/only/external/dir/**");

    const file = try suggestedSessionGrants(alloc, "/tmp/workspace", "read_file", "/host/only/external/dir/notes.txt", .path_existing, 0, false);
    defer freeGrants(alloc, file);
    try std.testing.expectEqual(@as(usize, 1), file.len);
    try expectGrant(file[0], "read", "/host/only/external/dir/**");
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

    var grants = [_]types.PermissionGrant{.{
        .shell_epoch = 0,
        .tool_name = try alloc.dupe(u8, "edit"),
        .target_path = try alloc.dupe(u8, "/tmp/workspace/src/main.zig"),
    }};
    defer {
        alloc.free(grants[0].tool_name);
        alloc.free(grants[0].target_path);
    }

    var rules = types.PermissionRuleSet{
        .rules = try alloc.alloc(types.PermissionRule, 1),
    };
    defer rules.deinit(alloc);
    rules.rules[0] = .{
        .permission = try alloc.dupe(u8, "edit"),
        .pattern = try alloc.dupe(u8, "src/*"),
        .action = .allow,
    };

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
