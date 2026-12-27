const std = @import("std");
const testing_allocator = @import("../../../shared/testing_allocator.zig");
const types = @import("../../../shared/types.zig");
const io_mod = @import("../../../shared/io.zig");
const builtin_context = @import("../../../../builtins/context.zig");
const builtin_tools = @import("../../../../builtins/tools.zig");
const tool_dispatch = @import("../../../tooling/tool_dispatch.zig");
const tool_runtime = @import("../../../tooling/tool_runtime.zig");
const tooling_tool_admission = @import("../../../tooling/tool_admission.zig");
const file_mutation_contract = @import("../../../tooling/file_mutation_contract.zig");
const worker_runtime = @import("../../worker_runtime.zig");
const session_runtime = @import("../../../session/session.zig");
const session_codec = @import("../../../session/session_codec.zig");
const session_permission_state = @import("../../../permissions/session_permission_state.zig");
const command_admission = @import("../../../permissions/command_admission.zig");
const permission_auto_classifier = @import("../../../permissions/auto_classifier.zig");
const permission_prompter = @import("../../../permissions/permission_prompter.zig");
const permission_request = @import("../../../permissions/permission_request.zig");
const permissions = @import("../../../permissions/permissions.zig");
const lifecycle_hooks = @import("../../../hooks/hooks.zig");
const runtime_agent = @import("../agent.zig");
const runtime_config = @import("../config.zig");
const runtime_deps = @import("../deps.zig");
const runtime_orchestrator = @import("../orchestrator.zig");
const runtime_tool_contracts = @import("../tool_contracts.zig");
const diff = @import("../../../output/diff.zig");
const command_contract = @import("../../../execution/command_contract.zig");

const test_support = @import("support.zig");
const FakeAgentRuntimeDeps = test_support.FakeAgentRuntimeDeps;
const FakeCompletion = test_support.FakeCompletion;
const FakeGateway = test_support.FakeGateway;
const PromptFixture = test_support.PromptFixture;
const PermissionGrant = types.PermissionGrant;
const ToolCall = types.ToolCall;
const Allocator = std.mem.Allocator;

fn toolCall(id: []const u8, name: []const u8, arguments_json: []const u8) ToolCall {
    return .{ .id = id, .name = name, .arguments_json = arguments_json };
}

fn markStepArena(arena: Allocator) !void {
    const marker = try arena.alloc(u8, 4096);
    @memset(marker, 'x');
    @memcpy(marker[0.."unresolved-target".len], "unresolved-target");
}

const Poison = struct {
    memory: []align(std.heap.page_size_min) u8,
    cursor: usize = 0,
    live: std.AutoHashMapUnmanaged(usize, usize) = .{},
    freed: std.ArrayList([]const u8) = .empty,
    double_frees: usize = 0,
    saw_failure_text_freed: bool = false,

    fn init(len: usize) !@This() {
        return .{ .memory = try std.posix.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0) };
    }
    fn deinit(self: *@This()) void {
        self.live.deinit(std.heap.page_allocator);
        self.freed.deinit(std.heap.page_allocator);
        std.posix.munmap(self.memory);
    }
    fn allocator(self: *@This()) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (len == 0) return self.memory.ptr;
        const base = @intFromPtr(self.memory.ptr);
        const start = std.mem.alignForward(usize, base + self.cursor, alignment.toByteUnits()) - base;
        if (start + len > self.memory.len) return null;
        self.cursor = start + len;
        const ptr = self.memory.ptr + start;
        self.live.put(std.heap.page_allocator, @intFromPtr(ptr), len) catch return null;
        return ptr;
    }
    fn free(ctx: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize) void {
        if (memory.len == 0) return;
        const self: *@This() = @ptrCast(@alignCast(ctx));
        const held = self.live.fetchRemove(@intFromPtr(memory.ptr)) orelse {
            self.double_frees += 1;
            return;
        };
        _ = held;
        if (std.mem.find(u8, memory, "unresolved-target") != null and std.mem.find(u8, memory, "Path is not a directory") != null) self.saw_failure_text_freed = true;
        @memset(memory, 0xdd);
        self.freed.append(std.heap.page_allocator, memory) catch {};
    }
    fn isFreed(self: *@This(), ptr: [*]const u8, len: usize) bool {
        if (len == 0) return false;
        const start = @intFromPtr(ptr);
        const end = start + len;
        for (self.freed.items) |range| {
            if (start < @intFromPtr(range.ptr) + range.len and @intFromPtr(range.ptr) < end) return true;
        }
        return false;
    }
    fn expectNoFreedText(self: *@This(), text: []const u8) !void {
        if (self.isFreed(text.ptr, text.len)) return error.TestTextPointsIntoFreedMemory;
    }
};

const Guard = struct {
    saved: std.heap.SafeAllocator,
    poison: *Poison,
    active: bool = true,

    fn install(poison: *Poison) Guard {
        const saved = std.testing.allocator_instance;
        std.testing.allocator_instance = std.heap.SafeAllocator.init(poison.allocator(), .{ .bucket_size_log2 = 8, .stack_trace_frames = 0 });
        return .{ .saved = saved, .poison = poison };
    }

    fn finish(self: *@This()) void {
        self.active = false;
        const leaks = std.testing.allocator_instance.deinit();
        std.testing.allocator_instance = self.saved;
        if (leaks != 0 or self.poison.double_frees != 0) std.debug.panic("authority_lifetime: leaks={d} double_frees={d}", .{ leaks, self.poison.double_frees });
    }
};

fn hasId(ids: []const []const u8, id: []const u8) bool {
    for (ids) |candidate| if (std.mem.eql(u8, candidate, id)) return true;
    return false;
}

fn containsGen(text: []const u8, gen: u64) bool {
    var buf: [32]u8 = undefined;
    const marker = std.mem.print(&buf, "gen{d}", .{gen}) catch unreachable;
    return std.mem.find(u8, text, marker) != null;
}

const Obs = struct {
    gen: u64,
    slices: [8][]const u8,
};

const Auth = struct {
    poison: *Poison,
    gen: std.atomic.Value(u64) = std.atomic.Value(u64).init(1),
    gens: []const u64 = &.{},
    live_mode: types.PermissionMode = .auto,
    authority_mode: types.PermissionMode = .auto,
    gen1_mode: ?types.PermissionMode = null,
    ask_ids: []const []const u8 = &.{},
    deny_ids: []const []const u8 = &.{},
    unavailable_ids: []const []const u8 = &.{},
    resolves: usize = 0,
    checks: usize = 0,
    obs: [16]Obs = undefined,
    obs_count: usize = 0,

    fn mode(raw: *anyopaque, _: Allocator) anyerror!types.PermissionMode {
        return @as(*@This(), @ptrCast(@alignCast(raw))).live_mode;
    }

    fn resolve(raw: *anyopaque, alloc: Allocator, call: ToolCall, _: []const u8, _: []const u8, _: tool_dispatch.PermissionTargetKind) !runtime_deps.ResolvedLiveToolAuthority {
        const self: *@This() = @ptrCast(@alignCast(raw));
        const gen = if (self.resolves < self.gens.len) self.gens[self.resolves] else self.gen.load(.seq_cst);
        self.resolves += 1;
        _ = try alloc.alloc(u8, 4096);
        const root_id = try alloc.print("root-gen{d}", .{gen});
        const tools = try alloc.alloc([]const u8, 4);
        tools[0] = try alloc.dupe(u8, "read_file");
        tools[1] = try alloc.print("glob-gen{d}", .{gen});
        tools[2] = try alloc.dupe(u8, "write_file");
        tools[3] = try alloc.dupe(u8, "edit_file");
        const integrations = try alloc.alloc([]const u8, 1);
        integrations[0] = try alloc.print("mcp-gen{d}", .{gen});
        const rules = try alloc.alloc(types.PermissionRule, 1);
        rules[0] = .{ .permission = try alloc.dupe(u8, "read"), .pattern = try alloc.print("*gen{d}*", .{gen}), .action = .ask };
        const grants = try alloc.alloc(PermissionGrant, 1);
        grants[0] = .{ .tool_name = try alloc.dupe(u8, "read"), .target_path = try alloc.print("/ws/gen{d}/f.txt", .{gen}), .shell_epoch = 11 };
        const state = try alloc.create(session_permission_state.State);
        state.* = .{ .version = session_permission_state.schema_version, .next_generation = 4 };
        const canonical = try alloc.print("canon-gen{d}", .{gen});
        try state.rules.append(alloc, .{
            .id = .{ .value = 1 },
            .key = try session_permission_state.RuleKey.init(.command, canonical),
            .display_identity = try alloc.print("display-gen{d}", .{gen}),
            .decision = .deny,
            .generation = 1,
        });
        if (self.obs_count < self.obs.len) {
            self.obs[self.obs_count] = .{ .gen = gen, .slices = .{
                root_id, tools[1], tools[2], tools[3], integrations[0], rules[0].pattern, grants[0].target_path, state.rules.items[0].display_identity,
            } };
            self.obs_count += 1;
        }
        const mode_value: types.PermissionMode = if (gen == 1 and self.gen1_mode != null)
            self.gen1_mode.?
        else if (hasId(self.ask_ids, call.id))
            .ask
        else
            self.authority_mode;
        const decision: runtime_deps.LiveToolAuthorityDecision = if (hasId(self.deny_ids, call.id))
            .deny
        else if (hasId(self.unavailable_ids, call.id))
            .unavailable
        else
            .allow;
        return .{
            .authority = .{
                .generation = gen,
                .root_id = root_id,
                .tools = tools,
                .integrations = integrations,
                .rules = .{ .rules = rules },
                .grants = grants,
                .permission_state = state,
                .permission_mode = mode_value,
            },
            .decision = decision,
        };
    }

    fn provider(self: *@This()) runtime_deps.LiveToolAuthorityProvider {
        return .{ .context = self, .resolve_fn = resolve, .permission_mode_fn = mode };
    }

    fn checkLive(self: *@This(), live: runtime_tool_contracts.LiveToolAuthority, id: []const u8) !void {
        self.checks += 1;
        const gen = live.generation;
        var buf: [64]u8 = undefined;
        const expected_root = std.mem.print(&buf, "root-gen{d}", .{gen}) catch unreachable;
        if (!std.mem.eql(u8, live.root_id, expected_root) or live.tools.len != 4 or
            !std.mem.eql(u8, live.tools[0], "read_file") or !containsGen(live.tools[1], gen) or
            !std.mem.eql(u8, live.tools[2], "write_file") or !std.mem.eql(u8, live.tools[3], "edit_file") or
            live.integrations.len != 1 or !containsGen(live.integrations[0], gen) or
            live.rules.rules.len != 1 or !containsGen(live.rules.rules[0].pattern, gen) or
            live.grants.len != 1 or !containsGen(live.grants[0].target_path, gen) or
            live.grants[0].shell_epoch != 11 or live.permission_state == null or
            live.permission_state.?.rules.items.len != 1 or
            !containsGen(live.permission_state.?.rules.items[0].display_identity, gen))
        {
            std.debug.print("authority field check failed call={s} gen={d}\n", .{ id, gen });
            return error.TestAuthorityContentOrLifetime;
        }
        if (self.poison.isFreed(live.root_id.ptr, live.root_id.len)) return error.TestAuthorityContentOrLifetime;
    }

    fn expectPoisoned(self: *@This()) !void {
        if (self.obs_count == 0) return error.TestExpectedObservation;
        for (self.obs[0..self.obs_count]) |obs| {
            for (obs.slices) |slice| {
                if (!self.poison.isFreed(slice.ptr, slice.len) or slice[0] != 0xdd) return error.TestAuthorityNotPoisoned;
            }
        }
    }
};

const Perm = struct {
    provider: *Auth,
    check_live: bool = true,
    decision: types.ToolPermissionDecision = .once,
    deny_ids: []const []const u8 = &.{},
    deny_generation: ?u64 = null,
    waiting: ?*std.atomic.Value(bool) = null,
    release: ?*std.atomic.Value(bool) = null,
    requests: usize = 0,
    modes: [8]types.PermissionMode = @splat(.auto),
    mode_count: usize = 0,

    fn request(raw: *anyopaque, _: Allocator, call: ToolCall, _: permission_auto_classifier.ReviewTurnContext, permission_mode: types.PermissionMode, _: []const PermissionGrant, live_authority: ?runtime_tool_contracts.LiveToolAuthority, _: ?runtime_tool_contracts.LivePermissionRevalidation, _: []const []const u8) !command_admission.PermissionOutcome {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.requests += 1;
        if (self.mode_count < self.modes.len) {
            self.modes[self.mode_count] = permission_mode;
            self.mode_count += 1;
        }
        const live = live_authority orelse return error.TestExpectedLiveAuthority;
        if (self.check_live) {
            try self.provider.checkLive(live, call.id);
            if (permission_mode != live.permission_mode) return error.TestAuthorityModeMismatch;
        }
        if (self.waiting) |flag| {
            if (self.requests == 1) {
                flag.store(true, .seq_cst);
                const release = self.release orelse return error.TestUnexpectedResult;
                while (!release.load(.seq_cst)) std.Thread.yield() catch std.atomic.spinLoopHint();
                if (self.check_live) try self.provider.checkLive(live, call.id);
            }
        }
        if (hasId(self.deny_ids, call.id)) return .{ .decision = .policy_denied };
        if (self.deny_generation) |deny_gen| if (live.generation == deny_gen) return .{ .decision = .policy_denied };
        return .{ .decision = self.decision, .execution_authority = .ordinary };
    }
};

const PromptRun = struct {
    alloc: Allocator,
    deps: *runtime_deps.AgentRuntimeDeps,
    config: runtime_config.Config,
    job: worker_runtime.QueuedPrompt,
    agent: runtime_agent.Agent = .{},
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    failure: ?anyerror = null,

    fn run(self: *@This()) void {
        runtime_orchestrator.processAgentPrompt(
            &self.agent,
            self.deps,
            null,
            test_support.testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), self.alloc, self.config.workspace_root),
            self.config,
            self.job,
        ) catch |err| {
            self.failure = err;
        };
        self.done.store(true, .seq_cst);
    }

    fn deinit(self: *@This()) void {
        self.agent.deinit(self.alloc);
    }
};

fn waitBarrier(waiting: *const std.atomic.Value(bool), done: *const std.atomic.Value(bool)) !void {
    while (!waiting.load(.seq_cst) and !done.load(.seq_cst)) std.Thread.yield() catch std.atomic.spinLoopHint();
    try std.testing.expect(waiting.load(.seq_cst));
}

fn prompt(alloc: Allocator, deps: *runtime_deps.AgentRuntimeDeps, config: runtime_config.Config, job: worker_runtime.QueuedPrompt) !void {
    var run: PromptRun = .{ .alloc = alloc, .deps = deps, .config = config, .job = job };
    defer run.deinit();
    run.run();
    if (run.failure) |err| return err;
}

fn expectSessionRoundTrip(alloc: Allocator, hooks: *const FakeAgentRuntimeDeps) !void {
    for (hooks.history_turns.items) |turn| {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try session_codec.writeHistoryTurn(&out.writer, turn);
        const json = out.written();
        if (std.mem.findScalar(u8, json, 0xdd) != null) return error.TestSavedHistoryHasPoison;
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer parsed.deinit();
        const decoded = try session_codec.parseHistoryTurn(alloc, parsed.value);
        defer types.freeHistoryTurn(alloc, decoded);
        var again: std.Io.Writer.Allocating = .init(alloc);
        defer again.deinit();
        try session_codec.writeHistoryTurn(&again.writer, decoded);
        try std.testing.expectEqualStrings(json, again.written());
    }
}

fn savedResultFor(hooks: *const FakeAgentRuntimeDeps, id: []const u8) ?types.PersistedToolResult {
    for (hooks.history_turns.items) |turn| {
        const execution = switch (turn) {
            .assistant => |entry| entry.execution,
            .interrupted => |entry| entry.execution,
            .compacted_summary => continue,
        };
        for (execution.tool_steps) |step| for (step.tool_results) |result| {
            if (std.mem.eql(u8, result.tool_call_id, id)) return result;
        };
    }
    return null;
}

fn expectFreedText(poison: *Poison, result: types.PersistedToolResult) !void {
    try poison.expectNoFreedText(result.output);
    try poison.expectNoFreedText(result.display_output orelse "");
}

test "authority lifetime: serial target failure text stays in turn memory across the next step" {
    const alloc = std.testing.allocator;
    var poison = try Poison.init(64 * 1024 * 1024);
    defer poison.deinit();
    var guard = Guard.install(&poison);
    defer guard.finish();
    const bad = [_]ToolCall{toolCall("bad", "read_file", "{\"path\":\"bad\\\"dir\"}")};
    const good = [_]ToolCall{toolCall("good", "read_file", "{\"path\":\"good\"}")};
    const completions = [_]FakeCompletion{ .{ .tool_calls = &bad }, .{ .tool_calls = &good }, .{ .content = "done" } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var provider = Auth{ .poison = &poison };
    var perm = Perm{ .provider = &provider };
    hooks.permission_request_override = .{ .context = &perm, .request_fn = Perm.request };
    hooks.live_tool_authority = provider.provider();
    var exec_count: usize = 0;
    const Exec = struct {
        count: *usize,
        poison: *Poison,
        fn run(raw: *anyopaque, _: runtime_tool_contracts.ToolExecutionRequest) !runtime_tool_contracts.ToolExecutionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.count.* == 0) try std.testing.expect(!self.poison.saw_failure_text_freed);
            self.count.* += 1;
            return .{ .status = .success, .model_output = "good result" };
        }
    };
    var exec = Exec{ .count = &exec_count, .poison = &poison };
    hooks.tool_execution_override = .{ .context = &exec, .execute_fn = Exec.run };
    var deps = hooks.deps();
    deps.agent_stream_provider = gateway.provider();
    deps.live_tool_authority = provider.provider();
    const Target = struct {
        fn run(_: *anyopaque, arena: Allocator, call: ToolCall, _: []const []const u8) ![]const u8 {
            if (std.mem.eql(u8, call.id, "bad")) {
                try markStepArena(arena);
                return error.NotDir;
            }
            return arena.dupe(u8, "/tmp/workspace/file.txt");
        }
    };
    deps.permission_target_for_call = Target.run;
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.permission_mode = .auto;
    try prompt(alloc, &deps, fixture.config(), job);
    const expected = "Path is not a directory: bad&quot;dir";
    const bad_result = savedResultFor(&hooks, "bad").?;
    try std.testing.expectEqualStrings(expected, bad_result.output);
    try expectFreedText(&poison, bad_result);
    try std.testing.expectEqual(@as(usize, 1), exec_count);
    try test_support.expectBodyContains(&gateway, 1, expected);
    try test_support.expectBodyContains(&gateway, 2, "good result");
    try provider.expectPoisoned();
    try expectSessionRoundTrip(alloc, &hooks);
}

const ExecIds = struct {
    provider: *Auth,
    poison: *Poison,
    ids: [8][]const u8 = undefined,
    id_storage: [8][32]u8 = undefined,
    count: usize = 0,

    fn run(raw: *anyopaque, request: runtime_tool_contracts.ToolExecutionRequest) !runtime_tool_contracts.ToolExecutionResult {
        const self: *@This() = @ptrCast(@alignCast(raw));
        const live = request.live_authority orelse return error.TestExpectedLiveAuthority;
        try self.provider.checkLive(live, request.call.id);
        if (std.mem.eql(u8, request.call.id, "after")) try std.testing.expect(!self.poison.saw_failure_text_freed);
        if (self.count < self.ids.len) {
            // The call's own ID is freed with the turn, before the test reads it.
            const copy = self.id_storage[self.count][0..request.call.id.len];
            @memcpy(copy, request.call.id);
            self.ids[self.count] = copy;
        }
        self.count += 1;
        return .{ .status = .success, .model_output = try request.result_allocator.print("out:{s}", .{request.call.id}) };
    }
};

test "authority lifetime: parallel target failure and denial let the other member run and free authority" {
    const alloc = std.testing.allocator;
    var poison = try Poison.init(64 * 1024 * 1024);
    defer poison.deinit();
    var guard = Guard.install(&poison);
    defer guard.finish();
    const calls = [_]ToolCall{
        toolCall("p_fail", "read_file", "{\"path\":\"bad\\\"dir\"}"),
        toolCall("p_deny", "read_file", "{\"path\":\"b\"}"),
        toolCall("p_ok", "read_file", "{\"path\":\"c\"}"),
    };
    const after_calls = [_]ToolCall{toolCall("after", "read_file", "{\"path\":\"d\"}")};
    const completions = [_]FakeCompletion{ .{ .tool_calls = &calls }, .{ .tool_calls = &after_calls }, .{ .content = "done" } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var provider = Auth{ .poison = &poison, .deny_ids = &.{"p_deny"} };
    var perm = Perm{ .provider = &provider };
    hooks.permission_request_override = .{ .context = &perm, .request_fn = Perm.request };
    hooks.live_tool_authority = provider.provider();
    var exec = ExecIds{ .provider = &provider, .poison = &poison };
    hooks.tool_execution_override = .{ .context = &exec, .execute_fn = ExecIds.run };
    var deps = hooks.deps();
    deps.agent_stream_provider = gateway.provider();
    deps.live_tool_authority = provider.provider();
    const Target = struct {
        fn run(_: *anyopaque, arena: Allocator, call: ToolCall, _: []const []const u8) ![]const u8 {
            if (std.mem.eql(u8, call.id, "p_fail")) {
                try markStepArena(arena);
                return error.NotDir;
            }
            return arena.dupe(u8, "/tmp/workspace/file.txt");
        }
    };
    deps.permission_target_for_call = Target.run;
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.permission_mode = .auto;
    try prompt(alloc, &deps, fixture.config(), job);
    try std.testing.expectEqual(@as(usize, 2), exec.count);
    try std.testing.expectEqualStrings("p_ok", exec.ids[0]);
    try std.testing.expectEqualStrings("after", exec.ids[1]);
    try std.testing.expectEqual(@as(usize, 2), perm.requests);
    try test_support.expectBodyContains(&gateway, 1, "Path is not a directory: bad&quot;dir");
    try test_support.expectBodyContains(&gateway, 1, "out:p_ok");
    try test_support.expectBodyContains(&gateway, 1, types.deferred_tool_result_output);
    try test_support.expectBodyContains(&gateway, 2, "out:after");
    try provider.expectPoisoned();
    try expectSessionRoundTrip(alloc, &hooks);
}

fn expectObsAlive(poison: *Poison, obs: Obs) !void {
    for (obs.slices) |slice| try std.testing.expect(!poison.isFreed(slice.ptr, slice.len));
}

test "authority lifetime: late answer re-resolves changed rules, grants, mode and tools" {
    const alloc = std.testing.allocator;
    var poison = try Poison.init(64 * 1024 * 1024);
    defer poison.deinit();
    var guard = Guard.install(&poison);
    defer guard.finish();
    const calls = [_]ToolCall{toolCall("wait-call", "read_file", "{\"path\":\"a\"}")};
    const after_calls = [_]ToolCall{toolCall("after", "read_file", "{\"path\":\"b\"}")};
    const completions = [_]FakeCompletion{ .{ .tool_calls = &calls }, .{ .tool_calls = &after_calls }, .{ .content = "done" } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var waiting = std.atomic.Value(bool).init(false);
    var release = std.atomic.Value(bool).init(false);
    var provider = Auth{ .poison = &poison, .gen1_mode = .ask, .authority_mode = .auto };
    var perm = Perm{ .provider = &provider, .waiting = &waiting, .release = &release };
    hooks.permission_request_override = .{ .context = &perm, .request_fn = Perm.request };
    hooks.live_tool_authority = provider.provider();
    var exec_count: usize = 0;
    const Exec = struct {
        count: *usize,
        provider: *Auth,
        step1_obs: usize = 0,
        fn run(raw: *anyopaque, request: runtime_tool_contracts.ToolExecutionRequest) !runtime_tool_contracts.ToolExecutionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.count.* == 0) {
                self.step1_obs = self.provider.obs_count;
            } else {
                for (self.provider.obs[0..self.step1_obs]) |obs| for (obs.slices) |slice| try std.testing.expect(self.provider.poison.isFreed(slice.ptr, slice.len));
            }
            const live = request.live_authority orelse return error.TestExpectedLiveAuthority;
            try self.provider.checkLive(live, request.call.id);
            if (live.generation != 2 or live.permission_mode != .auto) return error.TestExpectedChangedAuthority;
            self.count.* += 1;
            return .{ .status = .success, .model_output = "changed authority ran" };
        }
    };
    var exec = Exec{ .count = &exec_count, .provider = &provider };
    hooks.tool_execution_override = .{ .context = &exec, .execute_fn = Exec.run };
    var deps = hooks.deps();
    deps.agent_stream_provider = gateway.provider();
    deps.live_tool_authority = provider.provider();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.permission_mode = .auto;
    var run: PromptRun = .{ .alloc = alloc, .deps = &deps, .config = config, .job = job };
    var joined = false;
    const thread = try std.Thread.spawn(.{}, PromptRun.run, .{&run});
    defer {
        release.store(true, .seq_cst);
        if (!joined) thread.join();
        run.deinit();
    }
    try waitBarrier(&waiting, &run.done);
    try expectObsAlive(&poison, provider.obs[0]);
    provider.gen.store(2, .seq_cst);
    release.store(true, .seq_cst);
    thread.join();
    joined = true;
    if (run.failure) |err| return err;
    try std.testing.expectEqual(@as(usize, 3), perm.requests);
    try std.testing.expectEqual(types.PermissionMode.ask, perm.modes[0]);
    try std.testing.expectEqual(types.PermissionMode.auto, perm.modes[1]);
    try std.testing.expectEqual(@as(usize, 5), provider.resolves);
    try std.testing.expectEqual(@as(usize, 2), exec_count);
    try test_support.expectBodyContains(&gateway, 1, "changed authority ran");
    try provider.expectPoisoned();
    try expectSessionRoundTrip(alloc, &hooks);
}

fn noopOutput(_: *anyopaque, _: ?types.ToolLifecycleId, _: command_contract.CommandOutputStream, _: []const u8) !void {}

const NestedPrompter = struct {
    waiting: *std.atomic.Value(bool),
    release: *std.atomic.Value(bool),
    rules: types.PermissionRuleSet = .{},
    grants: []const PermissionGrant = &.{},
    integrations: []const []const u8 = &.{},
    calls: usize = 0,

    fn request(raw: *anyopaque, resp_alloc: Allocator, _: permission_request.PermissionRequest, _: ToolCall, _: ?*const diff.FileReview, _: ?[]const PermissionGrant) anyerror!permission_request.OwnedPermissionResponse {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.calls += 1;
        if (self.calls == 1) {
            self.waiting.store(true, .seq_cst);
            while (!self.release.load(.seq_cst)) std.Thread.yield() catch std.atomic.spinLoopHint();
        }
        try std.testing.expectEqual(@as(usize, 1), self.rules.rules.len);
        try std.testing.expect(containsGen(self.rules.rules[0].pattern, 1));
        try std.testing.expectEqual(@as(usize, 1), self.grants.len);
        try std.testing.expect(containsGen(self.grants[0].target_path, 1));
        try std.testing.expectEqual(@as(usize, 1), self.integrations.len);
        try std.testing.expect(containsGen(self.integrations[0], 1));
        return permission_request.OwnedPermissionResponse.init(resp_alloc, .once, null);
    }

    fn prompter(self: *@This()) permission_prompter.Prompter {
        return .{ .context = self, .request_fn = request, .person_answers = true };
    }
};

const NestedExec = struct {
    provider: *Auth,
    workspace_root: []const u8,
    prompter: *NestedPrompter,
    worker: *worker_runtime.WorkerRuntime,
    session: *session_runtime.SessionRuntime,
    executions: usize = 0,
    allowed: bool = false,

    fn run(raw: *anyopaque, request: runtime_tool_contracts.ToolExecutionRequest) !runtime_tool_contracts.ToolExecutionResult {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.executions += 1;
        const live = request.live_authority orelse return error.TestExpectedLiveAuthority;
        try self.provider.checkLive(live, request.call.id);
        self.prompter.rules = live.rules;
        self.prompter.grants = live.grants;
        self.prompter.integrations = live.integrations;
        const ctx: tool_runtime.Context = .{
            .workspace_root = self.workspace_root,
            .ignored_list_entries = &.{},
            .max_list_entries = 100,
            .max_read_file_bytes = 64 * 1024,
            .max_read_file_lines = 400,
            .max_read_file_line_len = 2000,
            .max_command_output_bytes = 4096,
            .api_key = "key",
            .model = "anthropic/claude-opus-4.6",
            .gateway_retry_count = 1,
            .gateway_chat_url = "https://example.invalid",
            .agent_step_limit = 8,
            .permission_mode = live.permission_mode,
            .permission_grants = live.grants,
            .session_grants = live.grants,
            .permission_rules = live.rules,
            .tool_registry = .{ .tools = test_support.test_tools[0..] },
            .worker = self.worker,
            .permission_prompter = self.prompter.prompter(),
            .session = self.session,
            .context_registry = .{ .default_provider = builtin_context.provider },
            .output_chunk_ctx = undefined,
            .on_output_chunk = noopOutput,
            .advertised_dynamic_tool_names = live.integrations,
        };
        var nested_arena = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
        defer nested_arena.deinit();
        const verdict = try tool_runtime.checkSubagentApprovalCall(ctx, nested_arena.allocator(), "child", toolCall("nested", "read_file", "{\"path\":\"gen1-nested.txt\"}"));
        self.allowed = switch (verdict) {
            .allow => true,
            .deny => false,
        };
        try self.provider.checkLive(live, request.call.id);
        return .{ .status = .success, .model_output = "nested ok" };
    }
};

test "authority lifetime: nested permission while tool runs keeps outer authority whole" {
    const alloc = std.testing.allocator;
    var poison = try Poison.init(64 * 1024 * 1024);
    defer poison.deinit();
    var guard = Guard.install(&poison);
    defer guard.finish();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "gen1-nested.txt", .data = "nested" });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const calls = [_]ToolCall{toolCall("outer", "read_file", "{\"path\":\"outer.txt\"}")};
    const completions = [_]FakeCompletion{ .{ .tool_calls = &calls }, .{ .content = "done" } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var provider = Auth{ .poison = &poison, .authority_mode = .ask };
    var perm = Perm{ .provider = &provider };
    hooks.permission_request_override = .{ .context = &perm, .request_fn = Perm.request };
    hooks.live_tool_authority = provider.provider();
    var nested_waiting = std.atomic.Value(bool).init(false);
    var nested_release = std.atomic.Value(bool).init(false);
    var nested = NestedPrompter{ .waiting = &nested_waiting, .release = &nested_release };
    var worker: worker_runtime.WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var session: session_runtime.SessionRuntime = .{ .max_history_turns = 1 };
    defer session.deinit(alloc);
    var exec = NestedExec{ .provider = &provider, .workspace_root = workspace, .prompter = &nested, .worker = &worker, .session = &session };
    hooks.tool_execution_override = .{ .context = &exec, .execute_fn = NestedExec.run };
    var deps = hooks.deps();
    deps.agent_stream_provider = gateway.provider();
    deps.live_tool_authority = provider.provider();
    var fixture = PromptFixture{ .workspace_root = workspace };
    const config = fixture.config();
    var job = fixture.job();
    job.permission_mode = .ask;
    var run: PromptRun = .{ .alloc = alloc, .deps = &deps, .config = config, .job = job };
    var joined = false;
    const thread = try std.Thread.spawn(.{}, PromptRun.run, .{&run});
    defer {
        nested_release.store(true, .seq_cst);
        if (!joined) thread.join();
        run.deinit();
    }
    try waitBarrier(&nested_waiting, &run.done);
    try expectObsAlive(&poison, provider.obs[0]);
    nested_release.store(true, .seq_cst);
    thread.join();
    joined = true;
    if (run.failure) |err| return err;
    try std.testing.expectEqual(@as(usize, 1), exec.executions);
    try std.testing.expect(exec.allowed);
    try std.testing.expectEqual(@as(usize, 1), nested.calls);
    try std.testing.expectEqual(@as(usize, 1), perm.requests);
    try std.testing.expectEqual(@as(usize, 2), provider.obs_count);
    try provider.expectPoisoned();
    try expectSessionRoundTrip(alloc, &hooks);
}

var file_gate_requests: usize = 0;

const FileGate = struct {
    fn request(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, prepared: *tooling_tool_admission.PreparedFileMutationCall, _: permission_auto_classifier.ReviewTurnContext, permission_mode: types.PermissionMode, local_grants: []const PermissionGrant, _: ?runtime_tool_contracts.LiveToolAuthority, _: []const []const u8) !command_admission.PermissionOutcome {
        const hooks: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw_ctx));
        file_gate_requests += 1;
        const kind: file_mutation_contract.Kind = if (std.mem.eql(u8, call.name, "write_file")) .write else .edit;
        const tool = switch (kind) {
            .write => &builtin_tools.write_file,
            .edit => &builtin_tools.edit_file,
        };
        const input = switch (try tool.decode(.{ .allocator = arena }, call.arguments_json)) {
            .failure => return error.TestUnexpectedResult,
            .input => |ti| switch (kind) {
                .write => @import("../../../../tools/filesystem/write_file.zig").takeFileMutationInput(ti, arena),
                .edit => @import("../../../../tools/filesystem/edit_file.zig").takeFileMutationInput(ti, arena),
            },
        };
        var rules = [_]types.PermissionRule{.{ .permission = @constCast("edit"), .pattern = @constCast("**"), .action = .allow }};
        const targets = switch (try permissions.evaluateFileMutationTargets(arena, hooks.workspace_root, input, permission_mode, .{ .rules = &rules }, &.{}, local_grants)) {
            .evaluated => |value| value,
            else => return error.TestUnexpectedResult,
        };
        const once = try arena.alloc(PermissionGrant, 1);
        once[0] = .{ .tool_name = try arena.dupe(u8, "edit"), .target_path = try arena.dupe(u8, prepared.targetPath()), .shell_epoch = 0 };
        return .{
            .decision = .once,
            .execution_authority = .{ .file_mutation = .{ .input = input, .policy_targets = targets, .approval_intent = .mutation, .approved_once_grants = once } },
            .human_approval = .{ .kind = .once, .shell_epoch = 0 },
        };
    }
};

const FileExec = struct {
    poison: *Poison,
    executes: usize = 0,
    max_grants: usize = 0,
    watched: [4]struct { tool: []const u8, target: []const u8 } = undefined,
    watched_count: usize = 0,
    failed: bool = false,

    fn run(raw: *anyopaque, request: runtime_tool_contracts.ToolExecutionRequest) !runtime_tool_contracts.ToolExecutionResult {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (self.executes > 0) {
            if (self.watched_count == 0) self.failed = true;
            for (self.watched[0..self.watched_count]) |g| self.checkFreed(g.tool, g.target);
        }
        self.watched_count = 0;
        self.max_grants = @max(self.max_grants, request.session_grants.len);
        for (request.session_grants) |grant| {
            if (self.poison.isFreed(grant.tool_name.ptr, grant.tool_name.len) or self.poison.isFreed(grant.target_path.ptr, grant.target_path.len)) self.failed = true;
            if (grant.shell_epoch == 11 and self.watched_count < self.watched.len) {
                self.watched[self.watched_count] = .{ .tool = grant.tool_name, .target = grant.target_path };
                self.watched_count += 1;
            }
        }
        self.executes += 1;
        return .{ .status = .success, .model_output = try request.result_allocator.print("out:{s}", .{request.call.name}) };
    }

    fn checkFreed(self: *@This(), tool: []const u8, target: []const u8) void {
        if (!self.poison.isFreed(tool.ptr, tool.len) or !self.poison.isFreed(target.ptr, target.len)) self.failed = true;
    }
};

test "authority lifetime: allowed write_file and edit_file once keep authority grants until freed" {
    const alloc = std.testing.allocator;
    var poison = try Poison.init(64 * 1024 * 1024);
    defer poison.deinit();
    var guard = Guard.install(&poison);
    defer guard.finish();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "change.txt", .data = "first\n" });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const write_calls = [_]ToolCall{toolCall("w-once", "write_file", "{\"path\":\"change.txt\",\"content\":\"first\\n\"}")};
    const edit_calls = [_]ToolCall{toolCall("e-once", "edit_file", "{\"path\":\"change.txt\",\"old_string\":\"first\",\"new_string\":\"second\"}")};
    const completions = [_]FakeCompletion{ .{ .tool_calls = &write_calls }, .{ .tool_calls = &edit_calls }, .{ .content = "done" } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.workspace_root = workspace;
    hooks.context_enabled = true;
    hooks.context_registry = .{ .default_provider = builtin_context.provider };
    hooks.permission_decisions = &.{ .once, .once };
    var provider = Auth{ .poison = &poison };
    hooks.live_tool_authority = provider.provider();
    var exec = FileExec{ .poison = &poison };
    hooks.tool_execution_override = .{ .context = &exec, .execute_fn = FileExec.run };
    var deps = hooks.deps();
    deps.agent_stream_provider = gateway.provider();
    deps.live_tool_authority = provider.provider();
    deps.request_prepared_file_mutation_permission = FileGate.request;
    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .auto;
    file_gate_requests = 0;
    try prompt(alloc, &deps, fixture.config(), job);
    try std.testing.expectEqual(@as(usize, 2), file_gate_requests);
    try std.testing.expectEqual(@as(usize, 2), exec.executes);
    try std.testing.expect(exec.max_grants >= 2);
    try std.testing.expect(!exec.failed);
    for (exec.watched[0..exec.watched_count]) |g| exec.checkFreed(g.tool, g.target);
    try std.testing.expect(!exec.failed);
    try test_support.expectBodyContains(&gateway, 1, "out:write_file");
    try test_support.expectBodyContains(&gateway, 2, "out:edit_file");
    try provider.expectPoisoned();
    try expectSessionRoundTrip(alloc, &hooks);
}

const SweepCase = enum { serial, parallel };
const SweepResult = struct { induced: bool, allocations: usize, leaks: usize, double_frees: usize, ok: bool };

fn sweepRun(case_kind: SweepCase, fail_offset: ?usize) !SweepResult {
    var harness_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer harness_arena.deinit();
    const harness = harness_arena.allocator();
    var poison = try Poison.init(64 * 1024 * 1024);
    defer poison.deinit();
    var once: testing_allocator.OneShotFailure = .{ .child = poison.allocator(), .fail_index = std.math.maxInt(usize) };
    const saved = std.testing.allocator_instance;
    std.testing.allocator_instance = std.heap.SafeAllocator.init(once.allocator(), .{ .bucket_size_log2 = 8, .stack_trace_frames = 0 });
    var allocations: usize = 0;
    var ok = true;
    {
        const serial = [_]ToolCall{toolCall("s", "read_file", "{\"path\":\"a\"}")};
        const parallel = [_]ToolCall{ toolCall("p1", "read_file", "{\"path\":\"a\"}"), toolCall("p2", "read_file", "{\"path\":\"b\"}") };
        const calls: []const ToolCall = if (case_kind == .parallel) &parallel else &serial;
        const completions = [_]FakeCompletion{ .{ .tool_calls = calls }, .{ .content = "done" } };
        var gateway = FakeGateway.init(harness, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(harness);
        defer hooks.deinit();
        hooks.permission_decisions = &.{ .once, .once };
        var provider = Auth{ .poison = &poison };
        hooks.live_tool_authority = provider.provider();
        const Exec = struct {
            fn run(_: *anyopaque, _: runtime_tool_contracts.ToolExecutionRequest) !runtime_tool_contracts.ToolExecutionResult {
                return .{ .status = .success, .model_output = "ok" };
            }
        };
        var exec: struct {} = .{};
        hooks.tool_execution_override = .{ .context = &exec, .execute_fn = Exec.run };
        var deps = hooks.deps();
        deps.agent_stream_provider = gateway.provider();
        deps.live_tool_authority = provider.provider();
        var fixture = PromptFixture{};
        const config = fixture.config();
        var job = fixture.job();
        job.permission_mode = .auto;
        var run: PromptRun = .{ .alloc = harness, .deps = &deps, .config = config, .job = job };
        defer run.deinit();
        const start = once.index;
        if (fail_offset) |offset| once.fail_index = start + offset;
        run.run();
        allocations = once.index - start;
        if (run.failure) |err| {
            if (err != error.OutOfMemory) ok = false;
        }
    }
    const leaks = std.testing.allocator_instance.deinit();
    std.testing.allocator_instance = saved;
    return .{ .induced = once.induced, .allocations = allocations, .leaks = leaks, .double_frees = poison.double_frees, .ok = ok };
}

// Checks cleanup after a failed allocation; it does not detect the
// live-authority copies retained until the turn ends.
test "authority lifetime: failed allocation at every allocation of serial and parallel steps" {
    for ([_]SweepCase{ .serial, .parallel }) |case_kind| {
        const baseline = try sweepRun(case_kind, null);
        try std.testing.expectEqual(@as(usize, 0), baseline.leaks);
        try std.testing.expectEqual(@as(usize, 0), baseline.double_frees);
        try std.testing.expect(baseline.allocations > 0);
        var k: usize = 0;
        while (k < baseline.allocations) : (k += 1) {
            const r = try sweepRun(case_kind, k);
            try std.testing.expect(r.induced);
            try std.testing.expect(r.ok);
            try std.testing.expectEqual(@as(usize, 0), r.leaks);
            try std.testing.expectEqual(@as(usize, 0), r.double_frees);
        }
    }
}

test "authority lifetime: two permission changes in one wait re-ask and the second denial blocks the call" {
    const alloc = std.testing.allocator;
    var poison = try Poison.init(64 * 1024 * 1024);
    defer poison.deinit();
    var guard = Guard.install(&poison);
    defer guard.finish();
    const calls = [_]ToolCall{toolCall("two-changes", "read_file", "{\"path\":\"a\"}")};
    const completions = [_]FakeCompletion{ .{ .tool_calls = &calls }, .{ .content = "done" } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var waiting = std.atomic.Value(bool).init(false);
    var release = std.atomic.Value(bool).init(false);
    var provider = Auth{ .poison = &poison, .gens = &.{ 1, 2, 3, 3, 3, 3 }, .gen1_mode = .ask, .authority_mode = .auto };
    var perm = Perm{ .provider = &provider, .waiting = &waiting, .release = &release, .deny_generation = 3 };
    hooks.permission_request_override = .{ .context = &perm, .request_fn = Perm.request };
    hooks.live_tool_authority = provider.provider();
    var exec_count: usize = 0;
    const Exec = struct {
        count: *usize,
        fn run(raw: *anyopaque, _: runtime_tool_contracts.ToolExecutionRequest) !runtime_tool_contracts.ToolExecutionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.count.* += 1;
            return .{ .status = .success, .model_output = "ran" };
        }
    };
    var exec = Exec{ .count = &exec_count };
    hooks.tool_execution_override = .{ .context = &exec, .execute_fn = Exec.run };
    var deps = hooks.deps();
    deps.agent_stream_provider = gateway.provider();
    deps.live_tool_authority = provider.provider();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.permission_mode = .auto;
    var run: PromptRun = .{ .alloc = alloc, .deps = &deps, .config = config, .job = job };
    var joined = false;
    const thread = try std.Thread.spawn(.{}, PromptRun.run, .{&run});
    defer {
        release.store(true, .seq_cst);
        if (!joined) thread.join();
        run.deinit();
    }
    try waitBarrier(&waiting, &run.done);
    release.store(true, .seq_cst);
    thread.join();
    joined = true;
    if (run.failure) |err| return err;
    try std.testing.expectEqual(@as(usize, 0), exec_count);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_call_ids.items.len);
    try std.testing.expectEqual(@as(usize, 3), perm.requests);
    try std.testing.expectEqual(@as(usize, 3), provider.resolves);
    try std.testing.expectEqual(types.PermissionMode.ask, perm.modes[0]);
    try std.testing.expectEqual(types.PermissionMode.auto, perm.modes[1]);
    try std.testing.expectEqual(types.PermissionMode.auto, perm.modes[2]);
    try provider.expectPoisoned();
    try expectSessionRoundTrip(alloc, &hooks);
}
