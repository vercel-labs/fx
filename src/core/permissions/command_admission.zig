const std = @import("std");
const builtin = @import("builtin");
const auto_classifier = @import("auto_classifier.zig");
const command_effect = @import("../shell_command/command_effect.zig");
const command_environment = @import("../execution/command_environment.zig");
const file_mutation_contract = @import("../tooling/file_mutation_contract.zig");
const launch = @import("../runner/runner.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const types = @import("../shared/types.zig");

/// Returns `tag`'s name without pulling `std.Target.Os.Tag`'s full tag table into non-test builds.
pub fn osTagName(tag: std.Target.Os.Tag) []const u8 {
    if (comptime builtin.is_test) return @tagName(tag);
    std.debug.assert(tag == builtin.target.os.tag);
    return @tagName(builtin.target.os.tag);
}

pub const CommandExecutionMode = enum {
    captured,
    tty,
};

pub const CommandContext = struct {
    command: []const u8,
    resolved_cwd: []const u8,
    target_os: std.Target.Os.Tag,
    environment: command_environment.Environment = .legacy,
    execution_mode: CommandExecutionMode = .captured,
    /// Where the command runs. Settings decide it before admission.
    placement: command_environment.Placement = .local,
    /// For `.isolated`, the profile that runs it. Null means the profile named `default`.
    placement_profile: ?[]const u8 = null,
    /// The provider launch for a placed command. It is configuration, not
    /// identity, so `AdmissionFingerprint` leaves it out.
    sandbox: ?*const launch.Launch = null,
    /// The call's timeout, passed to a built-in run (spec L1). Null when the call
    /// sets none. Like `sandbox`, it is configuration, so `AdmissionFingerprint`
    /// leaves it out.
    timeout_ms: ?usize = null,
    /// Monitor recurrence bound into the admission fingerprint so single-command
    /// approvals never authorize recurring scheduled runs.
    monitor_kind: command_environment.MonitorKind = .none,
    monitor_every: ?[]const u8 = null,
    /// Optional `until` pattern disclosed to ask prompts and auto review.
    monitor_until: ?[]const u8 = null,
};

pub const AdmissionFingerprint = struct {
    command: []const u8,
    resolved_cwd: []const u8,
    target_os: std.Target.Os.Tag,
    environment: command_environment.Environment = .legacy,
    execution_mode: CommandExecutionMode = .captured,
    placement: command_environment.Placement = .local,
    placement_profile: ?[]const u8 = null,
    monitor_kind: command_environment.MonitorKind = .none,
    monitor_every: ?[]const u8 = null,

    pub fn init(ctx: CommandContext) AdmissionFingerprint {
        return .{
            .command = ctx.command,
            .resolved_cwd = ctx.resolved_cwd,
            .target_os = ctx.target_os,
            .environment = ctx.environment,
            .execution_mode = ctx.execution_mode,
            .placement = ctx.placement,
            .placement_profile = ctx.placement_profile,
            .monitor_kind = ctx.monitor_kind,
            .monitor_every = ctx.monitor_every,
        };
    }

    pub fn matches(self: AdmissionFingerprint, ctx: CommandContext) bool {
        return std.mem.eql(u8, self.command, ctx.command) and
            std.mem.eql(u8, self.resolved_cwd, ctx.resolved_cwd) and
            self.target_os == ctx.target_os and
            self.environment.eql(ctx.environment) and
            self.execution_mode == ctx.execution_mode and
            self.placement == ctx.placement and
            sameProfile(self.placement_profile, ctx.placement_profile) and
            self.monitor_kind == ctx.monitor_kind and
            sameOptionalSlice(self.monitor_every, ctx.monitor_every);
    }

    pub fn eql(self: AdmissionFingerprint, other: AdmissionFingerprint) bool {
        return self.matches(.{
            .command = other.command,
            .resolved_cwd = other.resolved_cwd,
            .target_os = other.target_os,
            .environment = other.environment,
            .execution_mode = other.execution_mode,
            .placement = other.placement,
            .placement_profile = other.placement_profile,
            .monitor_kind = other.monitor_kind,
            .monitor_every = other.monitor_every,
        });
    }
};

fn sameOptionalSlice(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

/// Whether a run at `placement` and `profile` keeps the placement that
/// `fingerprint` admitted. The rest of the context is checked where the run
/// is routed, so a cwd that resolves to another path here does not refuse it.
pub fn keepsPlacement(
    fingerprint: AdmissionFingerprint,
    placement: command_environment.Placement,
    profile: ?[]const u8,
) bool {
    return fingerprint.placement == placement and sameProfile(fingerprint.placement_profile, profile);
}

/// A null profile is the profile named `default`, so the two match.
fn sameProfile(a: ?[]const u8, b: ?[]const u8) bool {
    return std.mem.eql(u8, a orelse "default", b orelse "default");
}

pub const ShellAuthorizationSource = enum {
    configured_rule,
    session_state,
    session_grant,
    interactive_once,
    interactive_always,
    auto_classifier,
    yolo,
    js_host,
    /// A user's PreToolUse hook approved the call.
    hook,
    /// A saved monitor restarts on reopen or Resume. The approval its start
    /// got covers the monitor until it ends (RULES S1).
    monitor_start,
};

pub const CommandExecutionAuthority = union(enum) {
    direct_only: AdmissionFingerprint,
    shell_allowed: struct {
        fingerprint: AdmissionFingerprint,
        source: ShellAuthorizationSource,
        /// Shell snapshot epoch of the remembered grant that admitted the
        /// command. Execution under a later epoch is asked again.
        grant_epoch: ?u64 = null,
    },
};

pub const VisionPathExecutionTarget = struct {
    canonical_path: []const u8,
    identity: file_mutation_contract.FileIdentity,
};

pub const VisionPathExecutionAuthority = struct {
    /// The admission allocator owns this slice and every canonical path.
    targets: []const VisionPathExecutionTarget,
};

pub const ToolExecutionAuthority = union(enum) {
    ordinary,
    run_command: CommandExecutionAuthority,
    file_mutation: file_mutation_contract.FileExecutionAuthorization,
    vision_paths: VisionPathExecutionAuthority,
};

const HumanApprovalKind = enum {
    none,
    once,
    always,
};

/// How a person answered a permission prompt, and the shell approval epoch the
/// answer was given under. A run-time recheck judges the approval by that
/// epoch, so a refresh after the answer asks again.
pub const HumanApprovalProvenance = struct {
    kind: HumanApprovalKind,
    shell_epoch: u64,
};

pub const no_human_approval: HumanApprovalProvenance = .{ .kind = .none, .shell_epoch = 0 };

pub const PermissionOutcome = struct {
    decision: types.ToolPermissionDecision = .policy_denied,
    execution_authority: ?ToolExecutionAuthority = null,
    expected_read_identity: ?*const file_mutation_contract.FileIdentity = null,
    human_approval: HumanApprovalProvenance = no_human_approval,
    denial_reason: ?types.ToolPermissionDenialReason = null,
    requirement: ?PermissionRequirement = null,
    tool_failure: ?[]const u8 = null,
    display_output: ?[]const u8 = null,
    feedback: ?[]const u8 = null,
    /// Owned by the allocator passed to the permission request.
    auto_review_result: ?auto_classifier.Result = null,
    auto_review_failure: ?auto_classifier.InvalidReason = null,
    /// For an unavailable review: why no decision came, in words for the
    /// person a prompt asks. For `review_evidence_incomplete`: optional
    /// actionable advice returned to the model (never prompts a person).
    /// Owned by the allocator passed to the permission request.
    review_explanation: ?[]const u8 = null,
    /// The permission name admission judged an MCP tool's call by
    /// (`tool_admission.withMcpPermission`), so a grant the answer keeps
    /// names the same tool. Borrowed from the permission request's allocator.
    mcp_permission: ?types.McpPermission = null,
    /// Static user-visible warning emitted once when this outcome resolves.
    warning: ?[]const u8 = null,
};

pub const PermissionRequirement = enum {
    configured_rule,
    approval_required,
};

const DefaultApproval = union(enum) {
    direct_only: AdmissionFingerprint,
    approval_required: command_effect.ApprovalReason,
};

/// Out of memory is returned: treating it as a planning failure drops the
/// plan's refusal reason, such as `unsafe_git`. When `allow_user_git` is true,
/// local `.user` `.auto` git-only plans are also admitted without shell approval.
pub fn defaultForRunCommandWithUserGit(alloc: std.mem.Allocator, command_ctx: CommandContext, permission_mode: types.PermissionMode, allow_user_git: bool, checked_cwd: ?*bool) std.mem.Allocator.Error!DefaultApproval {
    const user_git_only = command_ctx.environment == .user and allow_user_git and permission_mode == .auto and command_ctx.placement == .local;
    const requires_shell_authority = command_ctx.placement != .local or
        command_ctx.execution_mode == .tty or
        command_ctx.monitor_kind == .scheduled or
        switch (command_ctx.environment) {
            .user => !user_git_only,
            .clean => permission_mode != .auto,
            .legacy, .workspace_clean => false,
        };
    if (requires_shell_authority) {
        return .{ .approval_required = .dynamic_shell };
    }
    var admission = try command_effect.planWithCheckedGit(alloc, command_ctx.command, command_ctx.resolved_cwd, checked_cwd, command_ctx.target_os);
    defer admission.deinit(alloc);

    return switch (admission) {
        .direct_read_only => |direct| if (user_git_only and (!allStagesGitReadOnly(direct) or direct.has_git_filter)) .{ .approval_required = .dynamic_shell } else .{ .direct_only = .init(command_ctx) },
        .approval_required => |reason| .{ .approval_required = reason },
    };
}

fn allStagesGitReadOnly(direct: command_effect.DirectReadOnlyPlan) bool {
    for (direct.stages) |stage| if (stage.environment_profile != .git_read_only) return false;
    return direct.stages.len > 0;
}

test "normalized default emits direct-only only for a direct plan" {
    const direct_ctx = CommandContext{
        .command = "pwd",
        .resolved_cwd = "/workspace",
        .target_os = .macos,
    };
    const direct = try defaultForRunCommandWithUserGit(std.testing.allocator, direct_ctx, .ask, false, null);
    switch (direct) {
        .direct_only => |fingerprint| try std.testing.expect(fingerprint.matches(direct_ctx)),
        .approval_required => return error.TestExpectedDirectOnly,
    }

    const write_ctx = CommandContext{
        .command = "touch created.txt",
        .resolved_cwd = "/workspace",
        .target_os = .macos,
    };
    try std.testing.expectEqual(
        command_effect.ApprovalReason.filesystem_write,
        (try defaultForRunCommandWithUserGit(std.testing.allocator, write_ctx, .ask, false, null)).approval_required,
    );
}

test "explicit user environment always requires shell authority" {
    const user_ctx = CommandContext{
        .command = "pwd",
        .resolved_cwd = "/workspace",
        .target_os = .macos,
        .environment = .{ .user = "/bin/zsh" },
    };
    for ([_]types.PermissionMode{ .auto, .ask }) |permission_mode| {
        try std.testing.expectEqual(
            command_effect.ApprovalReason.dynamic_shell,
            (try defaultForRunCommandWithUserGit(std.testing.allocator, user_ctx, permission_mode, false, null)).approval_required,
        );
    }
}

test "explicit clean environment is direct only in automatic mode" {
    const clean_ctx = CommandContext{
        .command = "pwd",
        .resolved_cwd = "/workspace",
        .target_os = .macos,
        .environment = .{ .clean = "/bin/zsh" },
    };
    const automatic = try defaultForRunCommandWithUserGit(std.testing.allocator, clean_ctx, .auto, false, null);
    switch (automatic) {
        .direct_only => |fingerprint| try std.testing.expect(fingerprint.matches(clean_ctx)),
        .approval_required => return error.TestExpectedDirectOnly,
    }
    try std.testing.expectEqual(
        command_effect.ApprovalReason.dynamic_shell,
        (try defaultForRunCommandWithUserGit(std.testing.allocator, clean_ctx, .ask, false, null)).approval_required,
    );
    var write_ctx = clean_ctx;
    write_ctx.command = "touch created.txt";
    try std.testing.expectEqual(
        command_effect.ApprovalReason.filesystem_write,
        (try defaultForRunCommandWithUserGit(std.testing.allocator, write_ctx, .auto, false, null)).approval_required,
    );
}

fn checkCleanPlanAllocationFailures(alloc: std.mem.Allocator) !void {
    const clean_ctx = CommandContext{
        .command = "pwd",
        .resolved_cwd = "/workspace",
        .target_os = .macos,
        .environment = .{ .clean = "/bin/zsh" },
    };
    switch (try defaultForRunCommandWithUserGit(alloc, clean_ctx, .auto, false, null)) {
        .direct_only => {},
        .approval_required => return error.TestExpectedDirectOnly,
    }
}

test "out of memory in the plan is returned, never read as a planning failure" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, checkCleanPlanAllocationFailures, .{});
}

test "admission fingerprint binds the placement" {
    const local: CommandContext = .{ .command = "zig build test", .resolved_cwd = "/repo", .target_os = .linux };
    var remote = local;
    remote.placement = .remote;
    var isolated = local;
    isolated.placement = .isolated;

    const fingerprint = AdmissionFingerprint.init(local);
    try std.testing.expect(fingerprint.matches(local));
    try std.testing.expect(!fingerprint.matches(remote));
    try std.testing.expect(!fingerprint.matches(isolated));
    try std.testing.expect(!AdmissionFingerprint.init(remote).eql(AdmissionFingerprint.init(isolated)));

    var media = isolated;
    media.placement_profile = "media";
    var open = isolated;
    open.placement_profile = "open";
    var named_default = isolated;
    named_default.placement_profile = "default";

    const media_fingerprint = AdmissionFingerprint.init(media);
    try std.testing.expect(media_fingerprint.matches(media));
    try std.testing.expect(!media_fingerprint.matches(open));
    try std.testing.expect(!AdmissionFingerprint.init(isolated).matches(media));
    try std.testing.expect(AdmissionFingerprint.init(isolated).matches(named_default));
}

test "harden auto git routing: user profile default allows only local auto git-only plans when gated" {
    var user_pwd: CommandContext = .{
        .command = "pwd",
        .resolved_cwd = "/workspace",
        .target_os = .macos,
        .environment = .{ .user = "/bin/zsh" },
    };
    var checked = true;
    try std.testing.expectEqual(
        command_effect.ApprovalReason.dynamic_shell,
        (try defaultForRunCommandWithUserGit(std.testing.allocator, user_pwd, .auto, true, &checked)).approval_required,
    );
    try std.testing.expect(!checked);

    user_pwd.command = "git status";
    user_pwd.placement = .remote;
    try std.testing.expectEqual(
        command_effect.ApprovalReason.dynamic_shell,
        (try defaultForRunCommandWithUserGit(std.testing.allocator, user_pwd, .auto, true, &checked)).approval_required,
    );
}

test "non-local placement requires shell authority without checking local git" {
    command_effect.setGitPreparedForTest(.{ .ready = .{ .executable = "/usr/bin/git", .filter_names = &.{} } });
    defer command_effect.setGitPreparedForTest(null);

    const environments = [_]command_environment.Environment{
        .{ .clean = "/bin/zsh" },
        .legacy,
        .workspace_clean,
    };
    const placements = [_]command_environment.Placement{ .remote, .isolated };
    const modes = [_]types.PermissionMode{ .auto, .ask };
    const commands = [_][]const u8{ "pwd", "ls", "git status", "ls | cat" };

    for (environments) |environment| {
        for (placements) |placement| {
            for (modes) |permission_mode| {
                for (commands) |command| {
                    var checked = false;
                    const ctx: CommandContext = .{
                        .command = command,
                        .resolved_cwd = "/workspace",
                        .target_os = .macos,
                        .environment = environment,
                        .placement = placement,
                    };
                    const outcome = try defaultForRunCommandWithUserGit(
                        std.testing.allocator,
                        ctx,
                        permission_mode,
                        false,
                        &checked,
                    );
                    switch (outcome) {
                        .approval_required => |reason| try std.testing.expectEqual(command_effect.ApprovalReason.dynamic_shell, reason),
                        .direct_only => return error.TestExpectedApprovalRequired,
                    }
                    try std.testing.expect(!checked);
                }
            }
        }
    }
}

test "exhaustive matrix and fixed-seed commands never emit direct-only for non-local placement" {
    command_effect.setGitPreparedForTest(.{ .ready = .{ .executable = "/usr/bin/git", .filter_names = &.{} } });
    defer command_effect.setGitPreparedForTest(null);

    const placements = [_]command_environment.Placement{ .local, .remote, .isolated };
    const environments = [_]command_environment.Environment{
        .legacy,
        .workspace_clean,
        .{ .clean = "/bin/zsh" },
        .{ .user = "/bin/zsh" },
    };
    const modes = [_]types.PermissionMode{ .ask, .auto, .yolo };
    const exec_modes = [_]CommandExecutionMode{ .captured, .tty };
    const monitor_kinds = [_]command_environment.MonitorKind{ .none, .stream, .scheduled };
    const base_commands = [_][]const u8{
        "pwd",
        "ls",
        "cat",
        "printf ok",
        "git status",
        "git diff",
        "git log -n 1",
        "ls | cat",
        "pwd | wc -l",
        "git status | wc -l",
        "touch created.txt",
        "zig build",
        "git status && ls",
        "",
    };

    var local_direct_count: usize = 0;
    var non_local_count: usize = 0;

    for (placements) |placement| {
        for (environments) |environment| {
            for (modes) |permission_mode| {
                for ([_]bool{ false, true }) |allow_user_git| {
                    for (exec_modes) |execution_mode| {
                        for (monitor_kinds) |monitor_kind| {
                            for ([_][]const u8{ "pwd", "git status" }) |command| {
                                var checked = false;
                                const outcome = try defaultForRunCommandWithUserGit(
                                    std.testing.allocator,
                                    .{
                                        .command = command,
                                        .resolved_cwd = "/workspace",
                                        .target_os = .macos,
                                        .environment = environment,
                                        .execution_mode = execution_mode,
                                        .placement = placement,
                                        .monitor_kind = monitor_kind,
                                    },
                                    permission_mode,
                                    allow_user_git,
                                    &checked,
                                );
                                if (placement != .local) {
                                    non_local_count += 1;
                                    switch (outcome) {
                                        .approval_required => |reason| try std.testing.expectEqual(command_effect.ApprovalReason.dynamic_shell, reason),
                                        .direct_only => return error.TestExpectedApprovalRequired,
                                    }
                                    try std.testing.expect(!checked);
                                } else if (outcome == .direct_only) {
                                    local_direct_count += 1;
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    var prng = std.Random.DefaultPrng.init(0x2026_1229);
    const rng = prng.random();
    var buf: [128]u8 = undefined;
    for (0..512) |_| {
        const placement = placements[rng.uintLessThan(usize, placements.len)];
        const environment = environments[rng.uintLessThan(usize, environments.len)];
        const permission_mode = modes[rng.uintLessThan(usize, modes.len)];
        const allow_user_git = rng.boolean();
        const execution_mode = exec_modes[rng.uintLessThan(usize, exec_modes.len)];
        const monitor_kind = monitor_kinds[rng.uintLessThan(usize, monitor_kinds.len)];
        const head = base_commands[rng.uintLessThan(usize, base_commands.len)];
        const tail = base_commands[rng.uintLessThan(usize, base_commands.len)];
        const command = switch (rng.uintLessThan(u8, 4)) {
            0 => try std.mem.print(&buf, "{s} | {s}", .{ head, tail }),
            1 => try std.mem.print(&buf, "{s} && {s}", .{ head, tail }),
            else => head,
        };
        var checked = false;
        const outcome = try defaultForRunCommandWithUserGit(
            std.testing.allocator,
            .{
                .command = command,
                .resolved_cwd = "/workspace",
                .target_os = .macos,
                .environment = environment,
                .execution_mode = execution_mode,
                .placement = placement,
                .monitor_kind = monitor_kind,
            },
            permission_mode,
            allow_user_git,
            &checked,
        );
        if (placement != .local) {
            switch (outcome) {
                .approval_required => |reason| try std.testing.expectEqual(command_effect.ApprovalReason.dynamic_shell, reason),
                .direct_only => return error.TestExpectedApprovalRequired,
            }
            try std.testing.expect(!checked);
        }
    }
    try std.testing.expect(local_direct_count > 0);
    try std.testing.expectEqual(@as(usize, 576), non_local_count);
}
