const std = @import("std");
const context_contract = @import("../../workspace/context_contract.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const types = @import("../../shared/types.zig");
const testing_allocator = @import("../../shared/testing_allocator.zig");
const tool_admission = @import("../../tooling/tool_admission.zig");
const deps_mod = @import("deps.zig");

const Allocator = std.mem.Allocator;

/// The read policy a turn's context selections ask before they touch an
/// `AGENTS.md` outside the workspace. It judges the file as this agent's own
/// `read_file` call of it, as the agent loop admits that call: the agent's
/// tool set must hold fx's read, a child's live authority must not refuse it,
/// and the host admits it under the child's or the root's mode and grants,
/// with no prompt and no review. It must outlive every selection that holds
/// its policy.
pub const InstructionReadCheck = struct {
    deps: *const deps_mod.AgentRuntimeDeps,
    workspace_root: []const u8,
    captured_permission_mode: types.PermissionMode,
    local_grants: *const std.ArrayList(types.PermissionGrant),
    force_auto: bool = false,

    /// Null when the host cannot check a read, so no file outside the
    /// workspace loads.
    pub fn policy(self: *InstructionReadCheck) ?context_contract.InstructionReadPolicy {
        if (self.deps.instruction_read_allowed == null) return null;
        return .{ .context = self, .allows = allows };
    }

    fn allows(context: *anyopaque, path: []const u8) bool {
        const self: *InstructionReadCheck = @ptrCast(@alignCast(context));
        return self.readAllowed(path) catch |err| {
            // A check that cannot finish leaves the file out, as a refusal does.
            debug_trace.logf("context", "instruction read check failed err={t}", .{err});
            return false;
        };
    }

    fn readAllowed(self: *InstructionReadCheck, path: []const u8) !bool {
        const host_check = self.deps.instruction_read_allowed orelse return false;
        const read_tool = self.deps.tool_registry.lookup("read_file") orelse return false;
        if (read_tool.executor_kind != .read_file) return false;
        var arena_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const call = try tool_admission.instructionReadCall(arena, path);
        var live_authority: ?deps_mod.LiveToolAuthority = null;
        if (self.deps.live_tool_authority) |provider| {
            const target = self.deps.permission_target_for_call(self.deps.ctx, arena, call, &.{}) catch return false;
            const resolved = try provider.resolve(arena, call, self.workspace_root, target, read_tool.permission_target_kind);
            if (resolved.decision == .deny or resolved.decision == .unavailable) return false;
            live_authority = resolved.authority;
        }
        const root_live: ?types.PermissionMode = if (self.deps.snapshot_root_permission_mode) |snapshot| snapshot(self.deps.ctx) else null;
        const mode = if (self.force_auto) .auto else deps_mod.permissionModeForAction(
            self.captured_permission_mode,
            root_live,
            if (live_authority) |authority| authority.permission_mode else null,
        );
        const grants = if (live_authority) |authority| authority.grants else self.local_grants.items;
        return host_check(self.deps.ctx, arena, path, mode, grants, live_authority);
    }
};

const builtin = @import("builtin");
const test_support = if (builtin.is_test) @import("tests/support.zig") else struct {};
const tool_dispatch = @import("../../tooling/tool_dispatch.zig");

/// The host check as the agent loop calls it: what it was asked, how often.
const TestHost = struct {
    var calls: usize = 0;
    var mode: ?types.PermissionMode = null;
    var grants: []const types.PermissionGrant = &.{};
    var had_live_authority = false;

    fn reset() void {
        calls = 0;
        mode = null;
        grants = &.{};
        had_live_authority = false;
    }

    fn check(
        _: *anyopaque,
        _: Allocator,
        _: []const u8,
        permission_mode: types.PermissionMode,
        granted: []const types.PermissionGrant,
        live_authority: ?deps_mod.LiveToolAuthority,
    ) anyerror!bool {
        calls += 1;
        mode = permission_mode;
        grants = granted;
        had_live_authority = live_authority != null;
        return true;
    }
};

/// A child's live authority, as a subagent host resolves it.
const TestChildAuthority = struct {
    decision: deps_mod.LiveToolAuthorityDecision,
    permission_mode: types.PermissionMode,
    grants: []const types.PermissionGrant,

    fn provider(self: *TestChildAuthority) deps_mod.LiveToolAuthorityProvider {
        return .{ .context = self, .resolve_fn = resolve };
    }

    fn resolve(
        raw: *anyopaque,
        _: Allocator,
        _: types.ToolCall,
        _: []const u8,
        _: []const u8,
        _: tool_dispatch.PermissionTargetKind,
    ) anyerror!deps_mod.ResolvedLiveToolAuthority {
        const self: *TestChildAuthority = @ptrCast(@alignCast(raw));
        return .{
            .authority = .{
                .generation = 1,
                .root_id = "root",
                .tools = &.{"glob_files"},
                .integrations = &.{},
                .rules = .{},
                .grants = self.grants,
                .permission_mode = self.permission_mode,
            },
            .decision = self.decision,
        };
    }
};

const rules_path_for_test = "/Users/example/code/front/AGENTS.md";

fn testCheck(
    deps: *const deps_mod.AgentRuntimeDeps,
    local_grants: *const std.ArrayList(types.PermissionGrant),
) InstructionReadCheck {
    return .{
        .deps = deps,
        .workspace_root = "/Users/example/code/api",
        .captured_permission_mode = .auto,
        .local_grants = local_grants,
    };
}

test "a child's outside rule file is judged under the child's own mode, grants, and authority, not the root's" {
    var fake = test_support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    // The root runs with full access; the child runs in ask mode.
    fake.root_permission_mode = .yolo;
    fake.permission_target = rules_path_for_test;
    const child_grants = [_]types.PermissionGrant{.{ .tool_name = @constCast("read"), .target_path = @constCast("/Users/example/other"), .shell_epoch = 0 }};
    var child: TestChildAuthority = .{ .decision = .ask, .permission_mode = .ask, .grants = &child_grants };
    fake.live_tool_authority = child.provider();
    var deps = fake.deps();
    deps.instruction_read_allowed = TestHost.check;
    const root_grants = [_]types.PermissionGrant{
        .{ .tool_name = @constCast("read"), .target_path = @constCast("/a"), .shell_epoch = 0 },
        .{ .tool_name = @constCast("read"), .target_path = @constCast("/b"), .shell_epoch = 0 },
    };
    var local_grants: std.ArrayList(types.PermissionGrant) = .empty;
    defer local_grants.deinit(std.testing.allocator);
    try local_grants.appendSlice(std.testing.allocator, &root_grants);
    var check = testCheck(&deps, &local_grants);
    const policy = check.policy().?;

    TestHost.reset();
    try std.testing.expect(policy.allows(policy.context, rules_path_for_test));
    try std.testing.expectEqual(@as(usize, 1), TestHost.calls);
    try std.testing.expectEqual(types.PermissionMode.ask, TestHost.mode.?);
    try std.testing.expectEqual(@as(usize, 1), TestHost.grants.len);
    try std.testing.expect(TestHost.had_live_authority);

    // A child whose live authority refuses the read never reaches the host.
    for ([_]deps_mod.LiveToolAuthorityDecision{ .deny, .unavailable }) |decision| {
        child.decision = decision;
        TestHost.reset();
        try std.testing.expect(!policy.allows(policy.context, rules_path_for_test));
        try std.testing.expectEqual(@as(usize, 0), TestHost.calls);
    }
}

test "an agent whose tool set has no built-in read_file loads no outside rule file" {
    var fake = test_support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const glob_only = [_]tool_dispatch.Tool{test_support.test_tools[0]};
    fake.tool_registry = .{ .tools = &glob_only };
    var deps = fake.deps();
    deps.instruction_read_allowed = TestHost.check;
    var local_grants: std.ArrayList(types.PermissionGrant) = .empty;
    var check = testCheck(&deps, &local_grants);
    const policy = check.policy().?;

    TestHost.reset();
    try std.testing.expect(!policy.allows(policy.context, rules_path_for_test));
    try std.testing.expectEqual(@as(usize, 0), TestHost.calls);

    // A host tool named read_file is not fx's read either.
    var host_read = test_support.test_tools[2];
    host_read.executor_kind = .host;
    const host_only = [_]tool_dispatch.Tool{host_read};
    deps.tool_registry = .{ .tools = &host_only };
    try std.testing.expect(!policy.allows(policy.context, rules_path_for_test));
    try std.testing.expectEqual(@as(usize, 0), TestHost.calls);
}

test "a root agent's outside rule file is judged under the live root mode and the turn's grants" {
    var fake = test_support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    fake.root_permission_mode = .ask;
    var deps = fake.deps();
    deps.instruction_read_allowed = TestHost.check;
    var local_grants: std.ArrayList(types.PermissionGrant) = .empty;
    defer local_grants.deinit(std.testing.allocator);
    try local_grants.append(std.testing.allocator, .{ .tool_name = @constCast("read"), .target_path = @constCast("/a"), .shell_epoch = 0 });
    var check = testCheck(&deps, &local_grants);
    const policy = check.policy().?;

    TestHost.reset();
    try std.testing.expect(policy.allows(policy.context, rules_path_for_test));
    try std.testing.expectEqual(types.PermissionMode.ask, TestHost.mode.?);
    try std.testing.expectEqual(@as(usize, 1), TestHost.grants.len);
    try std.testing.expect(!TestHost.had_live_authority);
}

const ReadAuthorityContent = struct {
    fn resolve(_: *anyopaque, alloc: Allocator, call: types.ToolCall, _: []const u8, _: []const u8, _: tool_dispatch.PermissionTargetKind) anyerror!deps_mod.ResolvedLiveToolAuthority {
        if (!std.mem.eql(u8, call.name, "read_file")) return error.TestUnexpectedCall;
        _ = try alloc.alloc(u8, 64 * 1024);
        const root_id = try alloc.dupe(u8, "read-root");
        const tools = try alloc.alloc([]const u8, 1);
        tools[0] = try alloc.dupe(u8, "read_file");
        const integrations = try alloc.alloc([]const u8, 1);
        integrations[0] = try alloc.dupe(u8, "mcp__server__tool");
        const grants = try alloc.alloc(types.PermissionGrant, 1);
        grants[0] = .{ .tool_name = try alloc.dupe(u8, "read"), .target_path = try alloc.dupe(u8, rules_path_for_test), .shell_epoch = 9 };
        return .{ .authority = .{ .generation = 1, .root_id = root_id, .tools = tools, .integrations = integrations, .rules = .{}, .grants = grants, .permission_mode = .auto }, .decision = .allow };
    }
};

const ReadAuthorityHost = struct {
    var content_ok: bool = false;
    fn check(_: *anyopaque, _: Allocator, path: []const u8, mode: types.PermissionMode, granted: []const types.PermissionGrant, live_opt: ?deps_mod.LiveToolAuthority) anyerror!bool {
        const live = live_opt orelse return error.TestExpectedLiveAuthority;
        content_ok = std.mem.eql(u8, live.root_id, "read-root") and live.tools.len == 1 and std.mem.eql(u8, live.tools[0], "read_file") and
            live.integrations.len == 1 and std.mem.eql(u8, live.integrations[0], "mcp__server__tool") and
            live.grants.len == 1 and std.mem.eql(u8, live.grants[0].tool_name, "read") and std.mem.eql(u8, live.grants[0].target_path, rules_path_for_test) and
            live.grants[0].shell_epoch == 9 and granted.ptr == live.grants.ptr and live.permission_mode == .auto and mode == .auto and
            std.mem.eql(u8, path, rules_path_for_test);
        return true;
    }
};

fn stopReadAllocator(saved: std.heap.SafeAllocator) usize {
    const leaks = std.testing.allocator_instance.deinit();
    std.testing.allocator_instance = saved;
    return leaks;
}

test "an instruction read check returns its authority memory to the backing allocator" {
    const alloc = std.testing.allocator;
    var live_bytes = testing_allocator.LiveBytes{ .child = std.heap.page_allocator };
    const saved = std.testing.allocator_instance;
    std.testing.allocator_instance = std.heap.SafeAllocator.init(live_bytes.allocator(), .{ .bucket_size_log2 = 8, .stack_trace_frames = 0 });
    var stopped = false;
    defer {
        if (!stopped) _ = stopReadAllocator(saved);
    }

    const warm = try std.testing.allocator.alloc(u8, 64 * 1024);
    std.testing.allocator.free(warm);
    var fake = test_support.FakeAgentRuntimeDeps.init(alloc);
    var fake_deinited = false;
    defer {
        if (!fake_deinited) fake.deinit();
    }
    fake.permission_target = rules_path_for_test;
    var provider: ReadAuthorityContent = .{};
    fake.live_tool_authority = .{ .context = &provider, .resolve_fn = ReadAuthorityContent.resolve };
    var deps = fake.deps();
    deps.instruction_read_allowed = ReadAuthorityHost.check;
    var local_grants: std.ArrayList(types.PermissionGrant) = .empty;
    var check = testCheck(&deps, &local_grants);
    const policy = check.policy().?;
    const before = live_bytes.live;
    ReadAuthorityHost.content_ok = false;
    try std.testing.expect(policy.allows(policy.context, rules_path_for_test));
    try std.testing.expect(ReadAuthorityHost.content_ok);
    const after = live_bytes.live;
    local_grants.deinit(alloc);
    fake.deinit();
    fake_deinited = true;
    const leaks = stopReadAllocator(saved);
    stopped = true;
    try std.testing.expectEqual(before, after);
    try std.testing.expectEqual(@as(usize, 0), leaks);
}
