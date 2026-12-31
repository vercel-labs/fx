const std = @import("std");
const experiment_build = @import("../config/experiment_build.zig");
const builtin = @import("builtin");
const host_target = @import("../hosts/target.zig");
const command_admission = @import("../permissions/command_admission.zig");
const command_environment = @import("command_environment.zig");
const command_effect = @import("../shell_command/command_effect.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const local_executor = @import("local_executor.zig");
const command_runner = @import("../execution/command_runner.zig");
const launch = @import("../runner/runner.zig");

pub const PreparedCommandRoute = local_executor.PreparedCommand;
const RoutedCommandResult = local_executor.CommandResult;

/// Upper bound for raw callback bytes that can still be represented by the
/// route's ordinary foreground result. Above this bound the route either
/// rejects output or promotes it to an unordered command artifact.
pub fn foregroundResultComparisonLimit(
    route: PreparedCommandRoute,
    approved_shell_limit: usize,
) usize {
    return local_executor.foregroundResultComparisonLimit(route, approved_shell_limit);
}

pub fn prepareAuthorizedRoute(
    alloc: std.mem.Allocator,
    command_ctx: command_admission.CommandContext,
    authority: command_admission.CommandExecutionAuthority,
) !PreparedCommandRoute {
    if (command_ctx.target_os != builtin.target.os.tag) return error.CommandTargetMismatch;
    return switch (authority) {
        .direct_only => |fingerprint| blk: {
            if (!fingerprint.matches(command_ctx)) return error.CommandAdmissionChanged;
            if (!host_target.is_wasm and command_ctx.placement != .local) break :blk try placedRoute(alloc, command_ctx, null);
            var admission = command_effect.plan(
                alloc,
                command_ctx.command,
                command_ctx.resolved_cwd,
                false,
                command_ctx.target_os,
            ) catch return error.CommandAdmissionChanged;
            switch (admission) {
                .direct_read_only => |plan| {
                    debug_trace.logf("core", "shell.run authority=direct_only route=direct_read_only", .{});
                    break :blk .{ .direct_read_only = plan };
                },
                .approval_required => {
                    admission.deinit(alloc);
                    return error.CommandAdmissionChanged;
                },
            }
        },
        .shell_allowed => |shell| blk: {
            if (!shell.fingerprint.matches(command_ctx)) {
                return error.CommandAuthorityContextMismatch;
            }
            if (!host_target.is_wasm and command_ctx.placement != .local) {
                break :blk try placedRoute(alloc, command_ctx, shell.grant_epoch);
            }
            if (command_ctx.environment.requiresShellRoute()) {
                debug_trace.logf(
                    "core",
                    "shell.run authority=shell_allowed source={s} route=approved_shell environment={s}",
                    .{
                        @tagName(shell.source),
                        @tagName(std.meta.activeTag(command_ctx.environment)),
                    },
                );
                break :blk .{ .approved_shell = .{
                    .command_ctx = command_ctx,
                    .grant_epoch = shell.grant_epoch,
                    .safe_git_env = shell.source == .auto_classifier,
                } };
            }
            const admission = command_effect.plan(
                alloc,
                command_ctx.command,
                command_ctx.resolved_cwd,
                false,
                command_ctx.target_os,
            ) catch break :blk .{ .approved_shell = .{
                .command_ctx = command_ctx,
                .grant_epoch = shell.grant_epoch,
                .safe_git_env = shell.source == .auto_classifier,
            } };
            switch (admission) {
                .direct_read_only => |plan| {
                    debug_trace.logf("core", "shell.run authority=shell_allowed source={s} route=direct_read_only", .{@tagName(shell.source)});
                    break :blk .{ .direct_read_only = plan };
                },
                .approval_required => |reason| {
                    debug_trace.logf("core", "shell.run authority=shell_allowed source={s} route=approved_shell reason={s}", .{ @tagName(shell.source), @tagName(reason) });
                    break :blk .{ .approved_shell = .{
                        .command_ctx = command_ctx,
                        .grant_epoch = shell.grant_epoch,
                        .safe_git_env = shell.source == .auto_classifier,
                    } };
                },
            }
        },
    };
}

/// A placed command never takes the direct route and never runs its own text
/// here. The route runs the provider invocation, and the stop grace comes from
/// the launch. Without a launch there is no provider, so the command is refused.
fn placedRoute(
    alloc: std.mem.Allocator,
    command_ctx: command_admission.CommandContext,
    grant_epoch: ?u64,
) !PreparedCommandRoute {
    // WASM hosts never place a command (A4), so no launch exists there.
    if (comptime !experiment_build.included or host_target.is_wasm) return error.SandboxUnavailable;
    const sandbox = command_ctx.sandbox orelse return error.SandboxUnavailable;
    const run_command = try launch.invocation(
        alloc,
        sandbox,
        command_ctx.command,
        command_ctx.resolved_cwd,
        command_ctx.placement,
        command_ctx.placement_profile,
        command_ctx.timeout_ms,
    );
    debug_trace.logf(
        "core",
        "shell.run placement={s} route=approved_shell provider",
        .{@tagName(command_ctx.placement)},
    );
    return .{ .approved_shell = .{
        .command_ctx = command_ctx,
        .grant_epoch = grant_epoch,
        .run_command = run_command,
        .termination_grace_ms = @as(i64, sandbox.grace_ms),
    } };
}

pub fn executePreparedRoute(
    cfg: command_runner.Config,
    alloc: std.mem.Allocator,
    route: PreparedCommandRoute,
) !RoutedCommandResult {
    return local_executor.executePreparedCommand(cfg, alloc, route);
}

pub fn validateConfigContext(
    command_ctx: command_admission.CommandContext,
) !void {
    if (command_ctx.target_os != builtin.target.os.tag) return error.CommandTargetMismatch;
}

fn context(command: []const u8, background: bool) command_admission.CommandContext {
    _ = background;
    return .{
        .command = command,
        .resolved_cwd = "/tmp",
        .target_os = builtin.target.os.tag,
    };
}

fn directAuthority(ctx: command_admission.CommandContext) command_admission.CommandExecutionAuthority {
    return .{ .direct_only = .init(ctx) };
}

fn shellAuthority(
    ctx: command_admission.CommandContext,
    source: command_admission.ShellAuthorizationSource,
) command_admission.CommandExecutionAuthority {
    return .{ .shell_allowed = .{
        .fingerprint = .init(ctx),
        .source = source,
    } };
}

test {
    _ = @import("local_executor.zig");
}

test "router revalidates direct-only authority and rejects changed admission" {
    const ctx = context("pwd", false);
    var route = try prepareAuthorizedRoute(std.testing.allocator, ctx, directAuthority(ctx));
    defer route.deinit(std.testing.allocator);
    try std.testing.expect(route == .direct_read_only);

    var changed = ctx;
    changed.command = "touch changed";
    try std.testing.expectError(
        error.CommandAdmissionChanged,
        prepareAuthorizedRoute(std.testing.allocator, changed, directAuthority(ctx)),
    );
}

test "router keeps direct grammar on the safer route for every shell source" {
    const ctx = context("pwd", false);
    const sources = [_]command_admission.ShellAuthorizationSource{
        .configured_rule,
        .session_grant,
        .js_host,
        .interactive_once,
        .interactive_always,
        .auto_classifier,
        .yolo,
        .hook,
    };
    for (sources) |source| {
        var route = try prepareAuthorizedRoute(
            std.testing.allocator,
            ctx,
            shellAuthority(ctx, source),
        );
        defer route.deinit(std.testing.allocator);
        try std.testing.expect(route == .direct_read_only);
    }
}

test "router never sends explicit profiles through direct execution" {
    for ([_]command_environment.Environment{
        .{ .clean = "/bin/zsh" },
        .{ .user = "/bin/zsh" },
    }) |environment| {
        var ctx = context("ls -l", false);
        ctx.environment = environment;
        var route = try prepareAuthorizedRoute(
            std.testing.allocator,
            ctx,
            shellAuthority(ctx, .interactive_once),
        );
        defer route.deinit(std.testing.allocator);
        try std.testing.expect(route == .approved_shell);
    }
}

test "router permits approval-bearing grammar only with sourced shell authority" {
    const ctx = context("touch created.txt", false);
    try std.testing.expectError(
        error.CommandAdmissionChanged,
        prepareAuthorizedRoute(std.testing.allocator, ctx, directAuthority(ctx)),
    );

    var route = try prepareAuthorizedRoute(
        std.testing.allocator,
        ctx,
        shellAuthority(ctx, .configured_rule),
    );
    defer route.deinit(std.testing.allocator);
    try std.testing.expect(route == .approved_shell);
    try std.testing.expectEqual(
        @as(usize, 1024),
        foregroundResultComparisonLimit(route, 1024),
    );
}

test "router rejects shell fingerprint and target mismatches" {
    const ctx = context("git status", false);
    var changed = ctx;
    changed.resolved_cwd = "/other";
    try std.testing.expectError(
        error.CommandAuthorityContextMismatch,
        prepareAuthorizedRoute(
            std.testing.allocator,
            changed,
            shellAuthority(ctx, .interactive_once),
        ),
    );

    var changed_target = ctx;
    changed_target.target_os = if (builtin.target.os.tag == .macos) .linux else .macos;
    try std.testing.expectError(
        error.CommandTargetMismatch,
        validateConfigContext(changed_target),
    );

    var changed_environment = ctx;
    changed_environment.environment = .{ .clean = "/bin/zsh" };
    try std.testing.expectError(
        error.CommandAuthorityContextMismatch,
        prepareAuthorizedRoute(
            std.testing.allocator,
            changed_environment,
            shellAuthority(ctx, .interactive_once),
        ),
    );
}

test "router executes direct plan without consulting approved shell capacity" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx = context("printf x | wc -c", false);
    try validateConfigContext(ctx);
    const route = try prepareAuthorizedRoute(arena, ctx, directAuthority(ctx));
    const routed = try executePreparedRoute(.{
        .max_command_output_bytes = 1,
    }, arena, route);
    try std.testing.expect(std.mem.find(u8, routed.result.output, "<stdout>\n1\n</stdout>") != null);
    try std.testing.expectEqual(
        @as(?[]const u8, null),
        routed.result.command_result.?.output_file,
    );
}

test "router sends a placed command to its provider invocation for either authority" {
    const provider = [_][]const u8{"/opt/fx/vercel.sh"};
    const sandbox: launch.Launch = .{
        .provider = &provider,
        .state_dir = "/tmp/state",
        .workspace_root = "/tmp",
        .grace_ms = 2500,
    };
    var ctx = context("pwd", false);
    ctx.placement = .remote;
    ctx.sandbox = &sandbox;

    var direct = try prepareAuthorizedRoute(std.testing.allocator, ctx, directAuthority(ctx));
    defer direct.deinit(std.testing.allocator);
    try std.testing.expect(direct == .approved_shell);
    try std.testing.expectEqualStrings(
        "exec /opt/fx/vercel.sh run --mode remote --root /tmp --cwd /tmp --state /tmp/state -- pwd",
        direct.approved_shell.run_command.?,
    );
    try std.testing.expectEqual(@as(?i64, 2500), direct.approved_shell.termination_grace_ms);
    try std.testing.expectEqualStrings("pwd", direct.approved_shell.command_ctx.command);

    var shell = try prepareAuthorizedRoute(
        std.testing.allocator,
        ctx,
        shellAuthority(ctx, .configured_rule),
    );
    defer shell.deinit(std.testing.allocator);
    try std.testing.expect(shell == .approved_shell);
    try std.testing.expectEqualStrings(direct.approved_shell.run_command.?, shell.approved_shell.run_command.?);
}

test "router refuses a placed command without a sandbox launch" {
    var ctx = context("zig build test", false);
    ctx.placement = .isolated;
    try std.testing.expectError(
        error.SandboxUnavailable,
        prepareAuthorizedRoute(std.testing.allocator, ctx, directAuthority(ctx)),
    );
    try std.testing.expectError(
        error.SandboxUnavailable,
        prepareAuthorizedRoute(std.testing.allocator, ctx, shellAuthority(ctx, .interactive_once)),
    );
}

test "router keeps a local command on its own route beside a sandbox launch" {
    const provider = [_][]const u8{"/opt/fx/vercel.sh"};
    const sandbox: launch.Launch = .{
        .provider = &provider,
        .state_dir = "/tmp/state",
        .workspace_root = "/tmp",
        .grace_ms = 2500,
    };
    var ctx = context("pwd", false);
    ctx.sandbox = &sandbox;
    var route = try prepareAuthorizedRoute(std.testing.allocator, ctx, directAuthority(ctx));
    defer route.deinit(std.testing.allocator);
    try std.testing.expect(route == .direct_read_only);
}

test "router enables safe_git_env only for local auto_classifier shell routes" {
    const provider = [_][]const u8{"/opt/fx/vercel.sh"};
    const sandbox: launch.Launch = .{
        .provider = &provider,
        .state_dir = "/tmp/state",
        .workspace_root = "/tmp",
        .grace_ms = 2500,
    };
    const local_ctx = context("git status", false);
    var user_ctx = local_ctx;
    user_ctx.environment = .{ .user = "/bin/zsh" };
    for ([_]command_admission.CommandContext{ user_ctx, context("echo hi", false) }) |ctx| {
        for (std.enums.values(command_admission.ShellAuthorizationSource)) |source| {
            var route = try prepareAuthorizedRoute(std.testing.allocator, ctx, shellAuthority(ctx, source));
            defer route.deinit(std.testing.allocator);
            try std.testing.expectEqual(source == .auto_classifier, route.approved_shell.safe_git_env);
        }
    }
    if (comptime experiment_build.included and !host_target.is_wasm) {
        var remote_ctx = user_ctx;
        remote_ctx.placement = .remote;
        remote_ctx.sandbox = &sandbox;
        var remote_route = try prepareAuthorizedRoute(std.testing.allocator, remote_ctx, shellAuthority(remote_ctx, .auto_classifier));
        defer remote_route.deinit(std.testing.allocator);
        try std.testing.expect(!remote_route.approved_shell.safe_git_env);
    }
}
