const std = @import("std");
const auto_classifier = @import("auto_classifier.zig");
const command_effect = @import("../shell_command/command_effect.zig");
const command_environment = @import("../execution/command_environment.zig");
const file_mutation_contract = @import("../tooling/file_mutation_contract.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const types = @import("../shared/types.zig");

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
    /// Pinned remote destination (such as `orgId/projectId` or `provider:dest`)
    /// bound into admission authority so a concurrent relink after approval
    /// cannot divert execution to another destination (`vercel-labs/fx/212`).
    placement_destination: []const u8 = "",
    /// The call's timeout. Null when the call sets none. It is configuration, so
    /// `AdmissionFingerprint` leaves it out.
    timeout_ms: ?usize = null,
    /// Monitor recurrence bound into the admission fingerprint so single-command
    /// approvals never authorize recurring scheduled runs (`vercel-labs/fx/92`).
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
    placement_destination: []const u8 = "",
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
            .placement_destination = ctx.placement_destination,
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
            std.mem.eql(u8, self.placement_destination, ctx.placement_destination) and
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
            .placement_destination = other.placement_destination,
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

/// Whether a run at `placement` keeps the placement that `fingerprint` admitted.
/// The rest of the context is checked where the run is routed, so a cwd that
/// resolves to another path here does not refuse it.
pub fn keepsPlacement(fingerprint: AdmissionFingerprint, placement: command_environment.Placement) bool {
    return fingerprint.placement == placement;
}

pub const ShellAuthorizationSource = enum {
    configured_rule,
    session_state,
    session_grant,
    interactive_once,
    interactive_always,
    auto_mode,
    auto_classifier,
    yolo,
    js_host,
    /// A user's PreToolUse hook approved the call.
    hook,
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
    /// person a prompt asks. Owned by the allocator passed to the permission
    /// request.
    review_explanation: ?[]const u8 = null,
    /// The permission name admission judged an MCP tool's call by
    /// (`tool_admission.withMcpPermission`), so a grant the answer keeps
    /// names the same tool. Borrowed from the permission request's allocator.
    mcp_permission: ?types.McpPermission = null,
};

pub const PermissionRequirement = enum {
    configured_rule,
    approval_required,
};

pub const DefaultApproval = union(enum) {
    direct_only: AdmissionFingerprint,
    approval_required: command_effect.ApprovalReason,
};

/// Out of memory is returned: a plan read as a planning failure loses the
/// plan's reason, such as `unsafe_git`, and an automatic routine command could
/// then be approved without it.
pub fn defaultForRunCommand(
    alloc: std.mem.Allocator,
    command_ctx: CommandContext,
    permission_mode: types.PermissionMode,
) std.mem.Allocator.Error!DefaultApproval {
    const requires_shell_authority = command_ctx.execution_mode == .tty or
        command_ctx.placement != .local or
        command_ctx.monitor_kind == .scheduled or
        switch (command_ctx.environment) {
            .user => true,
            .clean => permission_mode != .auto,
            .legacy, .workspace_clean => false,
        };
    if (requires_shell_authority) {
        return .{ .approval_required = .dynamic_shell };
    }
    var admission = try command_effect.plan(
        alloc,
        command_ctx.command,
        command_ctx.resolved_cwd,
        false,
        command_ctx.target_os,
    );
    defer admission.deinit(alloc);

    return switch (admission) {
        .direct_read_only => .{ .direct_only = .init(command_ctx) },
        .approval_required => |reason| .{ .approval_required = reason },
    };
}

test "normalized default emits direct-only only for a direct plan" {
    const direct_ctx = CommandContext{
        .command = "pwd",
        .resolved_cwd = "/workspace",
        .target_os = .macos,
    };
    const direct = try defaultForRunCommand(std.testing.allocator, direct_ctx, .ask);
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
        (try defaultForRunCommand(std.testing.allocator, write_ctx, .ask)).approval_required,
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
            (try defaultForRunCommand(std.testing.allocator, user_ctx, permission_mode)).approval_required,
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
    const automatic = try defaultForRunCommand(std.testing.allocator, clean_ctx, .auto);
    switch (automatic) {
        .direct_only => |fingerprint| try std.testing.expect(fingerprint.matches(clean_ctx)),
        .approval_required => return error.TestExpectedDirectOnly,
    }
    try std.testing.expectEqual(
        command_effect.ApprovalReason.dynamic_shell,
        (try defaultForRunCommand(std.testing.allocator, clean_ctx, .ask)).approval_required,
    );
    var write_ctx = clean_ctx;
    write_ctx.command = "touch created.txt";
    try std.testing.expectEqual(
        command_effect.ApprovalReason.filesystem_write,
        (try defaultForRunCommand(std.testing.allocator, write_ctx, .auto)).approval_required,
    );
}

fn checkCleanPlanAllocationFailures(alloc: std.mem.Allocator) !void {
    const clean_ctx = CommandContext{
        .command = "pwd",
        .resolved_cwd = "/workspace",
        .target_os = .macos,
        .environment = .{ .clean = "/bin/zsh" },
    };
    switch (try defaultForRunCommand(alloc, clean_ctx, .auto)) {
        .direct_only => {},
        .approval_required => return error.TestExpectedDirectOnly,
    }
}

test "out of memory in the plan is returned, never read as a planning failure" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, checkCleanPlanAllocationFailures, .{});
}

test "remote placement never receives direct_only authority even for read-only commands in auto mode" {
    for ([_][]const u8{ "pwd", "git status" }) |cmd| {
        for ([_]command_environment.Environment{ .legacy, .{ .clean = "/bin/zsh" } }) |env| {
            for ([_]types.PermissionMode{ .ask, .auto }) |mode| {
                const remote_ctx = CommandContext{
                    .command = cmd,
                    .resolved_cwd = "/workspace",
                    .target_os = .macos,
                    .environment = env,
                    .placement = .remote,
                };
                const approval = try defaultForRunCommand(std.testing.allocator, remote_ctx, mode);
                try std.testing.expectEqual(command_effect.ApprovalReason.dynamic_shell, approval.approval_required);
            }
        }
    }
}

test "AdmissionFingerprint binds remote placement_destination against concurrent relink (fx/212)" {
    const ctx_a: CommandContext = .{
        .command = "zig build",
        .resolved_cwd = "/workspace",
        .target_os = .macos,
        .placement = .remote,
        .placement_destination = "team_a/prj_a",
    };
    const fp = AdmissionFingerprint.init(ctx_a);
    try std.testing.expect(fp.matches(ctx_a));

    var ctx_b = ctx_a;
    ctx_b.placement_destination = "team_b/prj_b";
    try std.testing.expect(!fp.matches(ctx_b));
}
