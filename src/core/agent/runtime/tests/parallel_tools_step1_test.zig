const std = @import("std");
const builtin = @import("builtin");

const builtin_context = @import("../../../../builtins/context.zig");
const builtin_tools = @import("../../../../builtins/tools.zig");
const edit_file_impl = @import("../../../../tools/filesystem/edit_file.zig");
const shell_impl = @import("../../../../tools/shell/shell.zig");
const write_file_impl = @import("../../../../tools/filesystem/write_file.zig");
const managed_execution = @import("../../../execution/managed_execution.zig");
const lifecycle_hooks = @import("../../../hooks/hooks.zig");
const command_admission = @import("../../../permissions/command_admission.zig");
const permission_auto_classifier = @import("../../../permissions/auto_classifier.zig");
const permissions = @import("../../../permissions/permissions.zig");
const session_runtime = @import("../../../session/session.zig");
const debug_trace = @import("../../../shared/debug_trace.zig");
const io_mod = @import("../../../shared/io.zig");
const types = @import("../../../shared/types.zig");
const shell_resolver = @import("../../../terminal/shell_resolver.zig");
const command_output_content = @import("../../../tooling/command_output_content.zig");
const file_mutation = @import("../../../tooling/file_mutation.zig");
const file_mutation_contract = @import("../../../tooling/file_mutation_contract.zig");
const file_mutation_execution = @import("../../../tooling/file_mutation_execution.zig");
const host_tool_runtime = @import("../../../tooling/host_tool_runtime.zig");
const model_tool_schema = @import("../../../tooling/model_tool_schema.zig");
const tool_admission = @import("../../../tooling/tool_admission.zig");
const tool_dispatch = @import("../../../tooling/tool_dispatch.zig");
const tool_runtime = @import("../../../tooling/tool_runtime.zig");
const toolbox = @import("../../../tooling/toolbox.zig");
const worker_runtime = @import("../../worker_runtime.zig");
const runtime_agent = @import("../agent.zig");
const runtime_config = @import("../config.zig");
const runtime_deps = @import("../deps.zig");
const runtime_lifecycle = @import("../lifecycle.zig");
const observation = @import("../observation.zig");
const runtime_orchestrator = @import("../orchestrator.zig");
const parallel_execution = @import("../parallel_execution.zig");
const tool_contracts = @import("../tool_contracts.zig");
const support = @import("support.zig");

const Allocator = std.mem.Allocator;
const ToolCall = types.ToolCall;
const ToolExecutionRequest = tool_contracts.ToolExecutionRequest;
const ToolExecutionResult = tool_contracts.ToolExecutionResult;
const FakeAgentRuntimeDeps = support.FakeAgentRuntimeDeps;
const FakeGateway = support.FakeGateway;
const PromptFixture = support.PromptFixture;
const toolCall = support.toolCall;
const countNeedle = support.countNeedle;

const overlap_timeout: std.Io.Timeout = .{
    .duration = .{ .clock = .awake, .raw = .fromMilliseconds(200) },
};

const wave_overlap_timeout: std.Io.Timeout = .{
    .duration = .{ .clock = .awake, .raw = .fromMilliseconds(300) },
};

const expected_shell_parallel_sentence =
    "All calls in one step run in parallel; for order, chain with && or use a later step.";

fn callLeadingGroup(
    alloc: Allocator,
    registry: tool_dispatch.Registry,
    calls: []const ToolCall,
) parallel_execution.LeadingGroup {
    return parallel_execution.leadingParallelGroup(alloc, registry, calls);
}

fn updateMax(target: *std.atomic.Value(usize), candidate: usize) void {
    var current = target.load(.seq_cst);
    while (candidate > current) {
        const prev = target.cmpxchgWeak(current, candidate, .seq_cst, .seq_cst);
        if (prev == null) return;
        current = prev.?;
    }
}

const Barrier = struct {
    target: usize,
    arrived: std.atomic.Value(usize) = .init(0),
    release: std.Io.Event = .unset,
    timed_out: std.atomic.Value(bool) = .init(false),

    fn arriveAndWait(self: *Barrier, timeout: std.Io.Timeout) void {
        const io = io_mod.getIo();
        if (self.arrived.fetchAdd(1, .seq_cst) + 1 >= self.target) {
            self.release.set(io);
            return;
        }
        self.release.waitTimeout(io, timeout) catch {
            self.timed_out.store(true, .seq_cst);
        };
    }
};

const ObservedKind = enum {
    step_start,
    step_end,
    permission_start,
    permission_end,
    tool_start,
    tool_end,
    tool_result,
};

const ObservedRecord = struct {
    kind: ObservedKind,
    step: usize,
    call_id: []u8,
    tool_name: []u8,
    called_name: []u8,
    status: []u8,

    fn deinit(self: ObservedRecord, alloc: Allocator) void {
        alloc.free(self.call_id);
        alloc.free(self.tool_name);
        alloc.free(self.called_name);
        alloc.free(self.status);
    }
};

const ObserverCapture = struct {
    alloc: Allocator,
    mutex: std.Io.Mutex = .init,
    records: std.ArrayList(ObservedRecord) = .empty,
    observer: observation.Observer = undefined,

    fn init(self: *ObserverCapture, alloc: Allocator) void {
        self.* = .{ .alloc = alloc };
        self.observer = .{ .sink = .{ .context = self, .emit_fn = emit } };
    }

    fn deinit(self: *ObserverCapture) void {
        for (self.records.items) |rec| rec.deinit(self.alloc);
        self.records.deinit(self.alloc);
    }

    fn emit(raw: *anyopaque, step: usize, event: observation.Event) void {
        const self: *ObserverCapture = @ptrCast(@alignCast(raw));
        const info: ?struct { ObservedKind, []const u8, []const u8, []const u8, []const u8 } = switch (event) {
            .step_start => .{ .step_start, "", "", "", "" },
            .step_end => .{ .step_end, "", "", "", "" },
            .permission_start => |call| .{ .permission_start, call.id, call.name, call.calledName(), "" },
            .permission_end => |ev| .{
                .permission_end,
                ev.call.id,
                ev.call.name,
                ev.call.calledName(),
                if (ev.decision) |d| @tagName(d) else (ev.error_name orelse ""),
            },
            .tool_start => |ev| .{ .tool_start, ev.call.id, ev.call.name, ev.call.calledName(), "" },
            .tool_end => |ev| .{ .tool_end, ev.call.id, ev.call.name, ev.call.calledName(), ev.status },
            .tool_result => |ev| .{ .tool_result, ev.call.id, ev.call.name, ev.call.calledName(), @tagName(ev.status) },
            else => null,
        };
        const fields = info orelse return;
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const call_id = self.alloc.dupe(u8, fields[1]) catch return;
        errdefer self.alloc.free(call_id);
        const tool_name = self.alloc.dupe(u8, fields[2]) catch return;
        errdefer self.alloc.free(tool_name);
        const called_name = self.alloc.dupe(u8, fields[3]) catch return;
        errdefer self.alloc.free(called_name);
        const status = self.alloc.dupe(u8, fields[4]) catch return;
        errdefer self.alloc.free(status);
        self.records.append(self.alloc, .{
            .kind = fields[0],
            .step = step,
            .call_id = call_id,
            .tool_name = tool_name,
            .called_name = called_name,
            .status = status,
        }) catch {};
    }

    fn countKind(self: *const ObserverCapture, kind: ObservedKind) usize {
        var total: usize = 0;
        for (self.records.items) |rec| {
            if (rec.kind == kind) total += 1;
        }
        return total;
    }

    fn countKindForCall(self: *const ObserverCapture, kind: ObservedKind, call_id: []const u8) usize {
        var total: usize = 0;
        for (self.records.items) |rec| {
            if (rec.kind == kind and std.mem.eql(u8, rec.call_id, call_id)) total += 1;
        }
        return total;
    }

    fn firstIndex(self: *const ObserverCapture, kind: ObservedKind, call_id: []const u8) ?usize {
        for (self.records.items, 0..) |rec, i| {
            if (rec.kind == kind and std.mem.eql(u8, rec.call_id, call_id)) return i;
        }
        return null;
    }

    fn expectResultOrder(self: *const ObserverCapture, expected_ids: []const []const u8) !void {
        var seen: usize = 0;
        for (self.records.items) |rec| {
            if (rec.kind != .tool_result) continue;
            try std.testing.expect(seen < expected_ids.len);
            try std.testing.expectEqualStrings(expected_ids[seen], rec.call_id);
            seen += 1;
        }
        try std.testing.expectEqual(expected_ids.len, seen);
    }
};

const TraceCapture = struct {
    alloc: Allocator,
    tmp: std.testing.TmpDir,
    root: []u8,
    path: []u8,

    fn start(alloc: Allocator, scopes: []const u8) !TraceCapture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        errdefer alloc.free(root);
        const path = try std.Io.Dir.path.join(alloc, &.{ root, "trace.log" });
        errdefer alloc.free(path);
        debug_trace.resetForTest();
        try debug_trace.configureForTestWithScopes(alloc, path, scopes);
        return .{ .alloc = alloc, .tmp = tmp, .root = root, .path = path };
    }

    fn finishAndRead(self: *TraceCapture) ![]u8 {
        debug_trace.shutdown();
        return support.readTraceFile(self.alloc, self.path, 512 * 1024);
    }

    fn deinit(self: *TraceCapture) void {
        debug_trace.resetForTest();
        self.alloc.free(self.path);
        self.alloc.free(self.root);
        self.tmp.cleanup();
    }
};

const CommitTracker = struct {
    commits: std.atomic.Value(usize) = .init(0),
    cancels: std.atomic.Value(usize) = .init(0),

    fn commitFn(raw: *anyopaque, _: u64) anyerror!void {
        const self: *CommitTracker = @ptrCast(@alignCast(raw));
        _ = self.commits.fetchAdd(1, .seq_cst);
    }

    fn cancelFn(raw: *anyopaque, _: u64) void {
        const self: *CommitTracker = @ptrCast(@alignCast(raw));
        _ = self.cancels.fetchAdd(1, .seq_cst);
    }
};

fn writeTmpFile(dir: std.Io.Dir, name: []const u8, contents: []const u8) !void {
    const io = io_mod.getIo();
    var file = try dir.createFile(io, name, .{ .truncate = true });
    defer file.close(io);
    try file.writeStreamingAll(io, contents);
}

fn readTmpFile(alloc: Allocator, dir: std.Io.Dir, name: []const u8) ![]u8 {
    const io = io_mod.getIo();
    var file = try dir.openFile(io, name, .{});
    defer file.close(io);
    return io_mod.readFileToEnd(alloc, &file, 64 * 1024);
}

fn discardOutputChunk(
    _: *anyopaque,
    _: ?types.ToolLifecycleId,
    _: command_output_content.Stream,
    _: []const u8,
) anyerror!void {}

const RealFileExecutor = struct {
    alloc: Allocator,
    workspace_root: []const u8,
    cancel_flag: std.atomic.Value(bool) = .init(false),
    in_flight: std.atomic.Value(usize) = .init(0),
    max_in_flight: std.atomic.Value(usize) = .init(0),
    executed: std.atomic.Value(usize) = .init(0),
    barrier: ?*Barrier = null,

    fn execute(raw: *anyopaque, request: ToolExecutionRequest) !ToolExecutionResult {
        const self: *RealFileExecutor = @ptrCast(@alignCast(raw));
        const active = self.in_flight.fetchAdd(1, .seq_cst) + 1;
        updateMax(&self.max_in_flight, active);
        defer _ = self.in_flight.fetchSub(1, .seq_cst);
        if (self.barrier) |b| b.arriveAndWait(overlap_timeout);

        var worker = worker_runtime.WorkerRuntime{};
        defer worker.deinit(self.alloc);
        var session = session_runtime.SessionRuntime{ .max_history_turns = 8 };
        defer session.deinit(self.alloc);

        const ctx: tool_runtime.Context = .{
            .workspace_root = self.workspace_root,
            .ignored_list_entries = &.{},
            .max_list_entries = 100,
            .max_read_file_lines = 1000,
            .max_read_file_line_len = 2000,
            .max_command_output_bytes = 64 * 1024,
            .agent_settings = request.agent_settings,
            .api_key = "key",
            .model = "anthropic/claude-opus-4.6",
            .gateway_retry_count = 1,
            .gateway_chat_url = "https://example.invalid",
            .agent_step_limit = 16,
            .tool_registry = .{ .tools = support.test_tools[0..] },
            .permission_mode = .yolo,
            .permission_grants = &.{},
            .permission_rules = .{},
            .worker = &worker,
            .cancel_flag = &self.cancel_flag,
            .session = &session,
            .session_allocator = self.alloc,
            .context_registry = .{ .default_provider = builtin_context.provider },
            .lifecycle_scope = .{ .kind = .ask, .workspace_root = self.workspace_root },
            .output_chunk_ctx = undefined,
            .on_output_chunk = discardOutputChunk,
        };
        const result = try tool_runtime.executeToolCallAuthorized(ctx, request);
        _ = self.executed.fetchAdd(1, .seq_cst);
        return result;
    }
};

const AllowFileMutationPermission = struct {
    workspace_root: []const u8,

    fn request(
        raw: *anyopaque,
        arena: Allocator,
        call: ToolCall,
        _: permission_auto_classifier.ReviewTurnContext,
        permission_mode: types.PermissionMode,
        local_grants: []const types.PermissionGrant,
        _: ?tool_contracts.LiveToolAuthority,
        _: ?tool_contracts.LivePermissionRevalidation,
        _: []const []const u8,
    ) !command_admission.PermissionOutcome {
        const self: *AllowFileMutationPermission = @ptrCast(@alignCast(raw));
        if (!file_mutation_contract.isToolName(call.name)) {
            return .{ .decision = .once, .execution_authority = .ordinary };
        }
        const is_edit = std.mem.eql(u8, call.name, "edit_file");
        const spec = if (is_edit) &builtin_tools.edit_file else &builtin_tools.write_file;
        const decoded = try spec.decode(.{ .allocator = arena }, call.arguments_json);
        const input = switch (decoded) {
            .input => |tool_input| if (is_edit)
                edit_file_impl.takeFileMutationInput(tool_input, arena)
            else
                write_file_impl.takeFileMutationInput(tool_input, arena),
            .failure => return error.InvalidToolArguments,
        };
        var allow_rules = [_]types.PermissionRule{.{
            .permission = @constCast("edit"),
            .pattern = @constCast("**"),
            .action = .allow,
        }};
        const policy_targets = switch (try permissions.evaluateFileMutationTargets(
            arena,
            self.workspace_root,
            input,
            permission_mode,
            .{ .rules = &allow_rules },
            &.{},
            local_grants,
        )) {
            .evaluated => |targets| targets,
            .policy_denied, .target_resolution_failure => return error.TestExpectedAllowed,
        };
        return .{
            .decision = .once,
            .execution_authority = .{ .file_mutation = .{
                .input = input,
                .policy_targets = policy_targets,
                .approval_intent = .mutation,
            } },
        };
    }
};

fn makeWorkerPrompt(alloc: Allocator, text: []const u8) !worker_runtime.QueuedPrompt {
    const prompt_text = try alloc.dupe(u8, text);
    errdefer alloc.free(prompt_text);
    const model_copy = try alloc.dupe(u8, "model");
    errdefer alloc.free(model_copy);
    const api_key = try alloc.dupe(u8, "key");
    errdefer alloc.free(api_key);
    const history = try alloc.alloc(types.HistoryTurn, 0);
    errdefer alloc.free(history);
    return .{
        .author = .user,
        .prompt = prompt_text,
        .images = &.{},
        .model = model_copy,
        .api_key = api_key,
        .permission_mode = .auto,
        .history = history,
        .grants = try alloc.alloc(types.PermissionGrant, 0),
    };
}

fn countLogEntries(hooks: *const FakeAgentRuntimeDeps, exact: []const u8) usize {
    var total: usize = 0;
    for (hooks.log.items) |entry| {
        if (std.mem.eql(u8, entry, exact)) total += 1;
    }
    return total;
}

fn findGroupEventLineIndex(trace: []const u8, event_needle: []const u8, count: usize) ?usize {
    var buf: [32]u8 = undefined;
    const count_needle = std.mem.print(&buf, "count={d}", .{count}) catch return null;
    var lines = std.mem.splitScalar(u8, trace, '\n');
    var line_idx: usize = 0;
    while (lines.next()) |line| : (line_idx += 1) {
        if (std.mem.find(u8, line, event_needle) == null) continue;
        var start: usize = 0;
        while (std.mem.findPos(u8, line, start, count_needle)) |pos| {
            const before_ok = pos == 0 or !std.ascii.isAlphanumeric(line[pos - 1]);
            const after = pos + count_needle.len;
            const after_ok = after == line.len or !std.ascii.isDigit(line[after]);
            if (before_ok and after_ok) return line_idx;
            start = pos + 1;
        }
    }
    return null;
}

fn hasGroupStartWithCount(trace: []const u8, count: usize) bool {
    return findGroupEventLineIndex(trace, "event=parallel_tool_group_start", count) != null;
}

fn hasGroupFinishWithCount(trace: []const u8, count: usize) bool {
    return findGroupEventLineIndex(trace, "event=parallel_tool_group_finish", count) != null;
}

fn enablePreparationContext(hooks: *FakeAgentRuntimeDeps) void {
    hooks.context_enabled = true;
    hooks.context_registry = .{ .default_provider = builtin_context.provider };
}

fn forwardPreparedFileMutationPermission(
    raw_ctx: *anyopaque,
    arena: Allocator,
    call: ToolCall,
    _: *tool_admission.PreparedFileMutationCall,
    review_turn: permission_auto_classifier.ReviewTurnContext,
    permission_mode: types.PermissionMode,
    local_grants: []const types.PermissionGrant,
    live_authority: ?tool_contracts.LiveToolAuthority,
    advertised_dynamic_tool_names: []const []const u8,
) anyerror!command_admission.PermissionOutcome {
    const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw_ctx));
    return self.deps().request_tool_permission(
        raw_ctx,
        arena,
        call,
        review_turn,
        permission_mode,
        local_grants,
        live_authority,
        null,
        advertised_dynamic_tool_names,
        null,
    );
}

fn runPreparedPromptWithLifecycle(
    gateway: *FakeGateway,
    hooks: *FakeAgentRuntimeDeps,
    config: runtime_config.Config,
    job: worker_runtime.QueuedPrompt,
    lifecycle: runtime_lifecycle.LifecycleContext,
) !void {
    hooks.workspace_root = config.workspace_root;
    var deps = hooks.deps();
    deps.agent_stream_provider = gateway.provider();
    if (hooks.observer) |observer| deps.observer = observer;
    deps.request_prepared_file_mutation_permission = forwardPreparedFileMutationPermission;
    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(hooks.alloc);
    try agent.restoreHistory(hooks.alloc, job.history);
    try runtime_orchestrator.processAgentPrompt(&agent, &deps, null, lifecycle, config, job);
}

fn runPreparedPrompt(
    gateway: *FakeGateway,
    hooks: *FakeAgentRuntimeDeps,
    config: runtime_config.Config,
    job: worker_runtime.QueuedPrompt,
) !void {
    return runPreparedPromptWithLifecycle(
        gateway,
        hooks,
        config,
        job,
        support.testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), hooks.alloc, config.workspace_root),
    );
}

fn validateWithTestRegistry(_: *anyopaque, arena: Allocator, call: ToolCall) anyerror!tool_contracts.ToolCallValidationTexts {
    var display_output: ?[]u8 = null;
    const res = try tool_dispatch.validateRegisteredToolCall(.{
        .allocator = arena,
        .scratch_allocator = arena,
        .workspace_root = ".",
        .display_output_sink = &display_output,
    }, .{ .tools = support.test_tools[0..] }, call);
    return switch (res) {
        .not_registered => .{ .result = .not_registered },
        .valid => .{ .result = .{ .valid = .{} } },
        .failure => |reason| .{ .result = .{ .failure = reason }, .display_output = display_output },
    };
}

// ---------------------------------------------------------------------------
// Parallel execution, steering yield, and tool-description contract tests.
// ---------------------------------------------------------------------------

test "3 shell run calls overlap in time and return ordered results" {
    const alloc = std.testing.allocator;
    var trace_cap = try TraceCapture.start(alloc, "tool");
    defer trace_cap.deinit();

    const State = struct {
        barrier: Barrier = .{ .target = 3 },
        in_flight: std.atomic.Value(usize) = .init(0),
        max_in_flight: std.atomic.Value(usize) = .init(0),
        done_2: std.Io.Event = .unset,
        done_1: std.Io.Event = .unset,

        fn exec(raw: *anyopaque, req: ToolExecutionRequest) !ToolExecutionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const active = self.in_flight.fetchAdd(1, .seq_cst) + 1;
            updateMax(&self.max_in_flight, active);
            defer _ = self.in_flight.fetchSub(1, .seq_cst);
            self.barrier.arriveAndWait(overlap_timeout);
            const io = io_mod.getIo();
            if (!self.barrier.timed_out.load(.seq_cst)) {
                if (std.mem.eql(u8, req.call.id, "s1")) {
                    self.done_2.waitTimeout(io, overlap_timeout) catch {};
                } else if (std.mem.eql(u8, req.call.id, "s0")) {
                    self.done_1.waitTimeout(io, overlap_timeout) catch {};
                }
            }
            defer {
                if (std.mem.eql(u8, req.call.id, "s2")) self.done_2.set(io);
                if (std.mem.eql(u8, req.call.id, "s1")) self.done_1.set(io);
            }
            const out = try req.result_allocator.print("out:{s}", .{req.call.id});
            return .{ .status = .success, .model_output = out };
        }
    };

    const calls = [_]ToolCall{
        toolCall("s0", "shell", "{\"action\":\"run\",\"command\":\"echo 0\"}"),
        toolCall("s1", "shell", "{\"action\":\"run\",\"command\":\"echo 1\"}"),
        toolCall("s2", "shell", "{\"action\":\"run\",\"command\":\"echo 2\"}"),
    };
    var state = State{};
    var obs: ObserverCapture = undefined;
    obs.init(alloc);
    defer obs.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.observer = &obs.observer;
    hooks.tool_execution_override = .{ .context = &state, .execute_fn = State.exec };
    var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
    defer gateway.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.permission_mode = .auto;

    try support.runFakePrompt(&gateway, &hooks, fixture.config(), job);
    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);

    const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
    try std.testing.expectEqual(@as(usize, 3), results.len);
    const ids = [_][]const u8{ "s0", "s1", "s2" };
    const outs = [_][]const u8{ "out:s0", "out:s1", "out:s2" };
    for (ids, outs, 0..) |id, out, i| {
        try std.testing.expectEqualStrings(id, results[i].tool_call_id);
        try std.testing.expectEqualStrings(out, results[i].output);
        try std.testing.expectEqual(types.PersistedToolStatus.success, results[i].status);
        try support.expectBodyContains(&gateway, 1, out);
    }
    try obs.expectResultOrder(&ids);
    try std.testing.expectEqual(@as(usize, 3), state.max_in_flight.load(.seq_cst));
    try std.testing.expect(!state.barrier.timed_out.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), countNeedle(trace, "event=parallel_tool_group_start"));
    try std.testing.expectEqual(@as(usize, 1), countNeedle(trace, "event=parallel_tool_group_finish"));
    try std.testing.expect(hasGroupStartWithCount(trace, 3));
    try std.testing.expect(hasGroupFinishWithCount(trace, 3));
}

test "steer while 3 shell runs execute yields all without Not executed" {
    const alloc = std.testing.allocator;
    var trace_cap = try TraceCapture.start(alloc, "tool");
    defer trace_cap.deinit();

    const State = struct {
        barrier: Barrier = .{ .target = 3 },
        in_flight: std.atomic.Value(usize) = .init(0),
        max_in_flight: std.atomic.Value(usize) = .init(0),
        executed: std.atomic.Value(usize) = .init(0),

        fn exec(raw: *anyopaque, req: ToolExecutionRequest) !ToolExecutionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const active = self.in_flight.fetchAdd(1, .seq_cst) + 1;
            updateMax(&self.max_in_flight, active);
            defer _ = self.in_flight.fetchSub(1, .seq_cst);
            _ = self.executed.fetchAdd(1, .seq_cst);
            self.barrier.arriveAndWait(overlap_timeout);
            const out = try req.result_allocator.print(
                "{{\"state\":\"running\",\"session_id\":\"sess-{s}\",\"steering_notice\":\"still running\"}}",
                .{req.call.id},
            );
            return .{ .status = .success, .model_output = out, .yielded_for_steering = true };
        }
    };

    const calls = [_]ToolCall{
        toolCall("s0", "shell", "{\"action\":\"run\",\"command\":\"sleep 30\"}"),
        toolCall("s1", "shell", "{\"action\":\"run\",\"command\":\"sleep 30\"}"),
        toolCall("s2", "shell", "{\"action\":\"run\",\"command\":\"sleep 30\"}"),
    };
    var state = State{};
    var obs: ObserverCapture = undefined;
    obs.init(alloc);
    defer obs.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.observer = &obs.observer;
    hooks.tool_execution_override = .{ .context = &state, .execute_fn = State.exec };
    var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
    defer gateway.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.permission_mode = .auto;

    try support.runFakePrompt(&gateway, &hooks, fixture.config(), job);
    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);

    const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
    try std.testing.expectEqual(@as(usize, 3), results.len);
    for (results, 0..) |res, i| {
        try std.testing.expectEqualStrings(calls[i].id, res.tool_call_id);
        if (std.mem.find(u8, res.output, types.deferred_tool_result_output) != null) {
            std.debug.print("unexpected deferred result for {s}: {s}\n", .{ res.tool_call_id, res.output });
            return error.UnexpectedDeferredResult;
        }
        var sess_buf: [32]u8 = undefined;
        const want_sess = try std.mem.print(&sess_buf, "sess-{s}", .{calls[i].id});
        try std.testing.expect(std.mem.find(u8, res.output, "\"running\"") != null);
        try std.testing.expect(std.mem.find(u8, res.output, want_sess) != null);
        try std.testing.expectEqual(types.PersistedToolStatus.success, res.status);
    }
    try std.testing.expectEqual(@as(usize, 3), state.executed.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 3), state.max_in_flight.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), countNeedle(trace, "steering_yield_deferred"));
    try std.testing.expectEqual(@as(usize, 1), countNeedle(trace, "event=parallel_tool_group_start"));
    try std.testing.expect(hasGroupStartWithCount(trace, 3));
    try std.testing.expectEqual(@as(usize, 3), obs.countKind(.tool_start));
    try std.testing.expectEqual(@as(usize, 3), obs.countKind(.tool_result));
}

test "20 shell runs cap at 16 per wave and steer starts remaining without Not executed" {
    const alloc = std.testing.allocator;
    var trace_cap = try TraceCapture.start(alloc, "tool");
    defer trace_cap.deinit();

    const State = struct {
        wave1: Barrier = .{ .target = 16 },
        wave2: Barrier = .{ .target = 4 },
        in_flight: std.atomic.Value(usize) = .init(0),
        max_in_flight: std.atomic.Value(usize) = .init(0),
        executed: std.atomic.Value(usize) = .init(0),
        saw_immediate: [20]std.atomic.Value(bool) = @splat(.init(false)),

        fn exec(raw: *anyopaque, req: ToolExecutionRequest) !ToolExecutionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const active = self.in_flight.fetchAdd(1, .seq_cst) + 1;
            updateMax(&self.max_in_flight, active);
            defer _ = self.in_flight.fetchSub(1, .seq_cst);
            _ = self.executed.fetchAdd(1, .seq_cst);
            const idx = std.fmt.parseInt(usize, req.call.id[1..], 10) catch 0;
            self.saw_immediate[idx].store(req.steer_yield_immediate, .seq_cst);
            if (idx < 16) {
                self.wave1.arriveAndWait(wave_overlap_timeout);
            } else {
                self.wave2.arriveAndWait(wave_overlap_timeout);
            }
            const out = try req.result_allocator.print(
                "{{\"state\":\"running\",\"session_id\":\"shell-{d}\"}}",
                .{idx},
            );
            return .{ .status = .success, .model_output = out, .yielded_for_steering = true };
        }
    };

    var id_bufs: [20][4]u8 = undefined;
    var arg_bufs: [20][64]u8 = undefined;
    var calls: [20]ToolCall = undefined;
    for (0..20) |i| {
        const id = try std.mem.print(&id_bufs[i], "s{d:0>2}", .{i});
        const args = try std.mem.print(&arg_bufs[i], "{{\"action\":\"run\",\"command\":\"echo {d}\"}}", .{i});
        calls[i] = toolCall(id, "shell", args);
    }
    var state = State{};
    var obs: ObserverCapture = undefined;
    obs.init(alloc);
    defer obs.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.observer = &obs.observer;
    hooks.tool_execution_override = .{ .context = &state, .execute_fn = State.exec };
    var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
    defer gateway.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.permission_mode = .auto;

    try support.runFakePrompt(&gateway, &hooks, fixture.config(), job);
    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);

    const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
    try std.testing.expectEqual(@as(usize, 20), results.len);
    try std.testing.expectEqual(@as(usize, 20), state.executed.load(.seq_cst));
    try std.testing.expect(state.max_in_flight.load(.seq_cst) <= 16);
    try std.testing.expectEqual(@as(usize, 16), state.max_in_flight.load(.seq_cst));
    for (results, 0..) |res, i| {
        try std.testing.expectEqualStrings(calls[i].id, res.tool_call_id);
        try std.testing.expect(std.mem.find(u8, res.output, types.deferred_tool_result_output) == null);
        var sess_buf: [32]u8 = undefined;
        const want_sess = try std.mem.print(&sess_buf, "shell-{d}", .{i});
        try std.testing.expect(std.mem.find(u8, res.output, want_sess) != null);
        try std.testing.expectEqual(i >= 16, state.saw_immediate[i].load(.seq_cst));
    }
    try std.testing.expectEqual(@as(usize, 0), countNeedle(trace, "steering_yield_deferred"));
    try std.testing.expectEqual(@as(usize, 2), countNeedle(trace, "event=parallel_tool_group_start"));
    try std.testing.expectEqual(@as(usize, 2), countNeedle(trace, "event=parallel_tool_group_finish"));
    const start_16 = findGroupEventLineIndex(trace, "event=parallel_tool_group_start", 16) orelse return error.TestUnexpectedResult;
    const finish_16 = findGroupEventLineIndex(trace, "event=parallel_tool_group_finish", 16) orelse return error.TestUnexpectedResult;
    const start_4 = findGroupEventLineIndex(trace, "event=parallel_tool_group_start", 4) orelse return error.TestUnexpectedResult;
    try std.testing.expect(start_16 < start_4);
    try std.testing.expect(finish_16 < start_4);
    try std.testing.expectEqual(@as(usize, 20), obs.countKind(.tool_start));
    try std.testing.expectEqual(@as(usize, 20), obs.countKind(.tool_result));
}

test "17 shell runs propagate steer_yield_immediate to trailing serial call" {
    const alloc = std.testing.allocator;
    var trace_cap = try TraceCapture.start(alloc, "tool");
    defer trace_cap.deinit();

    const State = struct {
        wave1: Barrier = .{ .target = 16 },
        in_flight: std.atomic.Value(usize) = .init(0),
        max_in_flight: std.atomic.Value(usize) = .init(0),
        executed: std.atomic.Value(usize) = .init(0),
        saw_immediate: [17]std.atomic.Value(bool) = @splat(.init(false)),

        fn exec(raw: *anyopaque, req: ToolExecutionRequest) !ToolExecutionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const active = self.in_flight.fetchAdd(1, .seq_cst) + 1;
            updateMax(&self.max_in_flight, active);
            defer _ = self.in_flight.fetchSub(1, .seq_cst);
            _ = self.executed.fetchAdd(1, .seq_cst);
            const idx = std.fmt.parseInt(usize, req.call.id[1..], 10) catch 0;
            self.saw_immediate[idx].store(req.steer_yield_immediate, .seq_cst);
            if (idx < 16) self.wave1.arriveAndWait(wave_overlap_timeout);
            const out = try req.result_allocator.print(
                "{{\"state\":\"running\",\"session_id\":\"shell-{d}\"}}",
                .{idx},
            );
            return .{ .status = .success, .model_output = out, .yielded_for_steering = true };
        }
    };

    var id_bufs: [17][4]u8 = undefined;
    var arg_bufs: [17][64]u8 = undefined;
    var calls: [17]ToolCall = undefined;
    for (0..17) |i| {
        const id = try std.mem.print(&id_bufs[i], "s{d:0>2}", .{i});
        const args = try std.mem.print(&arg_bufs[i], "{{\"action\":\"run\",\"command\":\"echo {d}\"}}", .{i});
        calls[i] = toolCall(id, "shell", args);
    }
    var state = State{};
    var obs: ObserverCapture = undefined;
    obs.init(alloc);
    defer obs.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.observer = &obs.observer;
    hooks.tool_execution_override = .{ .context = &state, .execute_fn = State.exec };
    var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
    defer gateway.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.permission_mode = .auto;

    try support.runFakePrompt(&gateway, &hooks, fixture.config(), job);
    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);

    const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
    try std.testing.expectEqual(@as(usize, 17), results.len);
    try std.testing.expectEqual(@as(usize, 17), state.executed.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 16), state.max_in_flight.load(.seq_cst));
    for (results, 0..) |res, i| {
        try std.testing.expectEqualStrings(calls[i].id, res.tool_call_id);
        try std.testing.expect(std.mem.find(u8, res.output, types.deferred_tool_result_output) == null);
        try std.testing.expectEqual(i == 16, state.saw_immediate[i].load(.seq_cst));
    }
    try std.testing.expectEqual(@as(usize, 0), countNeedle(trace, "steering_yield_deferred"));
    try std.testing.expectEqual(@as(usize, 1), countNeedle(trace, "event=parallel_tool_group_start"));
    try std.testing.expectEqual(@as(usize, 1), countNeedle(trace, "event=parallel_tool_group_finish"));
    try std.testing.expect(hasGroupStartWithCount(trace, 16));
    try std.testing.expect(hasGroupFinishWithCount(trace, 16));
    try std.testing.expectEqual(@as(usize, 17), obs.countKind(.tool_start));
    try std.testing.expectEqual(@as(usize, 17), obs.countKind(.tool_result));
}

test "shell steer_yield_immediate skips grace window and logs grace_ms=0" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var trace_cap = try TraceCapture.start(alloc, "managed-execution,shell");
    defer trace_cap.deinit();

    var runtime = managed_execution.Runtime.init(alloc);
    defer runtime.deinit();
    const registry = tool_dispatch.Registry{ .tools = &.{builtin_tools.shell} };
    var yield_flag = std.atomic.Value(bool).init(true);
    var yielded = false;
    const cmd = "sleep 30";
    const args = "{\"action\":\"run\",\"command\":\"sleep 30\",\"cwd\":\"/tmp\",\"profile\":\"clean\",\"yield_time_ms\":30000}";
    const resolved_cwd = try io_mod.realpathAlloc(alloc, "/tmp");
    defer alloc.free(resolved_cwd);
    var env_arena = std.heap.ArenaAllocator.init(alloc);
    defer env_arena.deinit();
    var login_shell_buf: [4096]u8 = undefined;
    const configured = shell_resolver.configuredLoginShellInto(&login_shell_buf);
    const environment = try shell_resolver.environment(env_arena.allocator(), configured, .clean);
    const authority = command_admission.CommandExecutionAuthority{ .shell_allowed = .{
        .fingerprint = .init(.{
            .command = cmd,
            .resolved_cwd = resolved_cwd,
            .target_os = builtin.target.os.tag,
            .environment = environment,
        }),
        .source = .yolo,
    } };
    const result = try tool_dispatch.dispatchAuthorizedToolCall(.{
        .allocator = alloc,
        .workspace_root = "/tmp",
        .tool_call_id = "steered-imm",
        .managed_executions = &runtime,
        .execution_authority = .{ .run_command = authority },
        .max_command_output_bytes = 4096,
        .tool_yield_flag = &yield_flag,
        .steer_yield_immediate = true,
        .yielded_for_steering_sink = &yielded,
        .output_chunk_lifecycle_id = .{ .turn_id = 88, .call_id = "steered-imm" },
    }, registry, toolCall("steered-imm", "shell", args));
    defer result.deinit(alloc);
    errdefer std.debug.print("immediate steer dispatch body: {s}\n", .{result.body});

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, result.body, .{});
    defer parsed.deinit();
    const state_val = parsed.value.object.get("state") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("running", state_val.string);
    try std.testing.expect(yielded);
    try std.testing.expect(parsed.value.object.get("steering_notice") != null);
    const session_id = parsed.value.object.get("session_id").?.string;

    const detached = try runtime.takeSteeringDetached(alloc, 88);
    defer {
        for (detached) |id| alloc.free(id);
        alloc.free(detached);
    }
    try std.testing.expectEqual(@as(usize, 1), detached.len);
    try std.testing.expectEqualStrings(session_id, detached[0]);

    const stop_args = try alloc.print("{{\"action\":\"stop\",\"session_id\":\"{s}\",\"force\":true}}", .{session_id});
    defer alloc.free(stop_args);
    const stopped = try tool_dispatch.dispatchAuthorizedToolCall(.{
        .allocator = alloc,
        .workspace_root = "/tmp",
        .tool_call_id = "stop-imm",
        .managed_executions = &runtime,
        .execution_authority = .ordinary,
    }, registry, toolCall("stop-imm", "shell", stop_args));
    defer stopped.deinit(alloc);

    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);
    errdefer std.debug.print("immediate steer trace:\n{s}\n", .{trace});
    var saw_zero_grace = false;
    var lines = std.mem.splitScalar(u8, trace, '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, "run yielded for steering") == null) continue;
        if (std.mem.find(u8, line, "grace_ms=0")) |pos| {
            const after = pos + "grace_ms=0".len;
            if (after == line.len or !std.ascii.isDigit(line[after])) saw_zero_grace = true;
        }
    }
    try std.testing.expect(saw_zero_grace);
}

test "edit and test in one step execute concurrently in same wave" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTmpFile(tmp.dir, "a.txt", "before\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    var trace_cap = try TraceCapture.start(alloc, "tool");
    defer trace_cap.deinit();

    const State = struct {
        barrier: Barrier = .{ .target = 2 },
        in_flight: std.atomic.Value(usize) = .init(0),
        max_in_flight: std.atomic.Value(usize) = .init(0),

        fn exec(raw: *anyopaque, req: ToolExecutionRequest) !ToolExecutionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const active = self.in_flight.fetchAdd(1, .seq_cst) + 1;
            updateMax(&self.max_in_flight, active);
            defer _ = self.in_flight.fetchSub(1, .seq_cst);
            self.barrier.arriveAndWait(overlap_timeout);
            const out = try req.result_allocator.print("ok:{s}", .{req.call.id});
            return .{ .status = .success, .model_output = out };
        }
    };

    const calls = [_]ToolCall{
        toolCall("e1", "edit_file", "{\"path\":\"a.txt\",\"old_string\":\"before\",\"new_string\":\"after\"}"),
        toolCall("t1", "shell", "{\"action\":\"run\",\"command\":\"echo test\"}"),
    };
    var state = State{};
    var obs: ObserverCapture = undefined;
    obs.init(alloc);
    defer obs.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.workspace_root = workspace;
    enablePreparationContext(&hooks);
    hooks.observer = &obs.observer;
    hooks.tool_execution_override = .{ .context = &state, .execute_fn = State.exec };
    var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
    defer gateway.deinit();
    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .auto;

    try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);

    const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
    try std.testing.expectEqual(@as(usize, 2), results.len);
    try std.testing.expectEqualStrings("ok:e1", results[0].output);
    try std.testing.expectEqualStrings("ok:t1", results[1].output);
    try obs.expectResultOrder(&.{ "e1", "t1" });
    try std.testing.expectEqual(@as(usize, 2), state.max_in_flight.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), countNeedle(trace, "event=parallel_tool_group_start"));
    try std.testing.expect(hasGroupStartWithCount(trace, 2));
}

test "two edits of different files run concurrently with valid handoffs and commits" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTmpFile(tmp.dir, "a.txt", "alpha\n");
    try writeTmpFile(tmp.dir, "b.txt", "beta\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    var trace_cap = try TraceCapture.start(alloc, "tool");
    defer trace_cap.deinit();

    var barrier = Barrier{ .target = 2 };
    var executor = RealFileExecutor{ .alloc = alloc, .workspace_root = workspace, .barrier = &barrier };
    var perm = AllowFileMutationPermission{ .workspace_root = workspace };
    const calls = [_]ToolCall{
        toolCall("e1", "edit_file", "{\"path\":\"a.txt\",\"old_string\":\"alpha\",\"new_string\":\"ALPHA\"}"),
        toolCall("e2", "edit_file", "{\"path\":\"b.txt\",\"old_string\":\"beta\",\"new_string\":\"BETA\"}"),
    };
    var obs: ObserverCapture = undefined;
    obs.init(alloc);
    defer obs.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.workspace_root = workspace;
    enablePreparationContext(&hooks);
    hooks.observer = &obs.observer;
    hooks.permission_request_override = .{ .context = &perm, .request_fn = AllowFileMutationPermission.request };
    hooks.tool_execution_override = .{ .context = &executor, .execute_fn = RealFileExecutor.execute };
    var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
    defer gateway.deinit();
    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .yolo;

    try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);

    const a_after = try readTmpFile(alloc, tmp.dir, "a.txt");
    defer alloc.free(a_after);
    const b_after = try readTmpFile(alloc, tmp.dir, "b.txt");
    defer alloc.free(b_after);
    try std.testing.expectEqualStrings("ALPHA\n", a_after);
    try std.testing.expectEqualStrings("BETA\n", b_after);
    try std.testing.expectEqual(@as(usize, 2), countLogEntries(&hooks, "publish:committed_file"));
    try std.testing.expectEqual(@as(usize, 2), countNeedle(trace, "event=committed_result_appended"));
    try std.testing.expectEqual(@as(usize, 2), countNeedle(trace, "event=committed_secondary_publication"));
    try obs.expectResultOrder(&.{ "e1", "e2" });
    try std.testing.expectEqual(@as(usize, 2), executor.max_in_flight.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), countNeedle(trace, "event=parallel_tool_group_start"));
    try std.testing.expect(hasGroupStartWithCount(trace, 2));
}

test "shell interact and stop on same session_id serialize while distinct sessions overlap" {
    const alloc = std.testing.allocator;

    const State = struct {
        barrier: ?*Barrier = null,
        in_flight: std.atomic.Value(usize) = .init(0),
        max_in_flight: std.atomic.Value(usize) = .init(0),

        fn exec(raw: *anyopaque, req: ToolExecutionRequest) !ToolExecutionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const active = self.in_flight.fetchAdd(1, .seq_cst) + 1;
            updateMax(&self.max_in_flight, active);
            defer _ = self.in_flight.fetchSub(1, .seq_cst);
            if (self.barrier) |b| b.arriveAndWait(overlap_timeout);
            const out = try req.result_allocator.print("ok:{s}", .{req.call.id});
            return .{ .status = .success, .model_output = out };
        }
    };

    // Part A: same session_id must serialize.
    {
        var trace_cap = try TraceCapture.start(alloc, "tool");
        defer trace_cap.deinit();
        const same_calls = [_]ToolCall{
            toolCall("i1", "shell", "{\"action\":\"interact\",\"session_id\":\"sess-1\"}"),
            toolCall("st1", "shell", "{\"action\":\"stop\",\"session_id\":\"sess-1\"}"),
        };
        var state = State{};
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.observer = &obs.observer;
        hooks.tool_execution_override = .{ .context = &state, .execute_fn = State.exec };
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &same_calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.permission_mode = .auto;
        try support.runFakePrompt(&gateway, &hooks, fixture.config(), job);
        const trace = try trace_cap.finishAndRead();
        defer alloc.free(trace);
        try std.testing.expectEqual(@as(usize, 1), state.max_in_flight.load(.seq_cst));
        try std.testing.expect(obs.firstIndex(.tool_end, "i1").? < obs.firstIndex(.tool_start, "st1").?);
        try std.testing.expectEqual(@as(usize, 0), countNeedle(trace, "event=parallel_tool_group_start"));
    }

    // Part B: distinct session_id must overlap.
    {
        var trace_cap = try TraceCapture.start(alloc, "tool");
        defer trace_cap.deinit();
        const diff_calls = [_]ToolCall{
            toolCall("i1", "shell", "{\"action\":\"interact\",\"session_id\":\"sess-1\"}"),
            toolCall("i2", "shell", "{\"action\":\"interact\",\"session_id\":\"sess-2\"}"),
        };
        var barrier = Barrier{ .target = 2 };
        var state = State{ .barrier = &barrier };
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.observer = &obs.observer;
        hooks.tool_execution_override = .{ .context = &state, .execute_fn = State.exec };
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &diff_calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.permission_mode = .auto;
        try support.runFakePrompt(&gateway, &hooks, fixture.config(), job);
        const trace = try trace_cap.finishAndRead();
        defer alloc.free(trace);
        try obs.expectResultOrder(&.{ "i1", "i2" });
        try std.testing.expectEqual(@as(usize, 2), state.max_in_flight.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 1), countNeedle(trace, "event=parallel_tool_group_start"));
        try std.testing.expect(hasGroupStartWithCount(trace, 2));
    }
}

test "mixed wave of read_file, disjoint edit_file, shell run, and subagent runs concurrently" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTmpFile(tmp.dir, "README.md", "readme\n");
    try writeTmpFile(tmp.dir, "w.txt", "before\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    var trace_cap = try TraceCapture.start(alloc, "tool");
    defer trace_cap.deinit();

    const State = struct {
        barrier: Barrier = .{ .target = 4 },
        in_flight: std.atomic.Value(usize) = .init(0),
        max_in_flight: std.atomic.Value(usize) = .init(0),

        fn exec(raw: *anyopaque, req: ToolExecutionRequest) !ToolExecutionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const active = self.in_flight.fetchAdd(1, .seq_cst) + 1;
            updateMax(&self.max_in_flight, active);
            defer _ = self.in_flight.fetchSub(1, .seq_cst);
            self.barrier.arriveAndWait(wave_overlap_timeout);
            const out = try req.result_allocator.print("ok:{s}", .{req.call.id});
            return .{ .status = .success, .model_output = out };
        }
    };

    const calls = [_]ToolCall{
        toolCall("r1", "read_file", "{\"path\":\"README.md\"}"),
        toolCall("e1", "edit_file", "{\"path\":\"w.txt\",\"old_string\":\"before\",\"new_string\":\"after\"}"),
        toolCall("s1", "shell", "{\"action\":\"run\",\"command\":\"echo hi\"}"),
        toolCall("a1", "subagent", "{\"action\":\"status\",\"agent\":\"worker1\"}"),
    };
    var state = State{};
    var obs: ObserverCapture = undefined;
    obs.init(alloc);
    defer obs.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.workspace_root = workspace;
    enablePreparationContext(&hooks);
    hooks.observer = &obs.observer;
    hooks.tool_execution_override = .{ .context = &state, .execute_fn = State.exec };
    var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
    defer gateway.deinit();
    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .auto;

    try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);

    const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
    try std.testing.expectEqual(@as(usize, 4), results.len);
    try obs.expectResultOrder(&.{ "r1", "e1", "s1", "a1" });
    try std.testing.expectEqual(@as(usize, 4), state.max_in_flight.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), countNeedle(trace, "event=parallel_tool_group_start"));
    try std.testing.expectEqual(@as(usize, 1), countNeedle(trace, "event=parallel_tool_group_finish"));
    try std.testing.expect(hasGroupStartWithCount(trace, 4));
}

test "parallel shell batch preserves result_commit and cleans up on cancel/error" {
    const alloc = std.testing.allocator;

    const State = struct {
        barrier: Barrier = .{ .target = 2 },
        in_flight: std.atomic.Value(usize) = .init(0),
        max_in_flight: std.atomic.Value(usize) = .init(0),
        trailing_count: std.atomic.Value(usize) = .init(0),
        tracker: CommitTracker = .{},
        fail_second: bool = false,
        created_tokens: std.atomic.Value(usize) = .init(0),

        fn exec(raw: *anyopaque, req: ToolExecutionRequest) !ToolExecutionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const active = self.in_flight.fetchAdd(1, .seq_cst) + 1;
            updateMax(&self.max_in_flight, active);
            defer _ = self.in_flight.fetchSub(1, .seq_cst);
            if (req.has_trailing_ready_call) _ = self.trailing_count.fetchAdd(1, .seq_cst);
            self.barrier.arriveAndWait(overlap_timeout);
            if (self.fail_second and std.mem.eql(u8, req.call.id, "s1")) {
                return error.TerminalHungUp;
            }
            const id = self.created_tokens.fetchAdd(1, .seq_cst) + 1;
            const out = try req.result_allocator.print("ok:{s}", .{req.call.id});
            return .{
                .status = .success,
                .model_output = out,
                .result_commit = .{
                    .context = &self.tracker,
                    .identity = id,
                    .commit_fn = CommitTracker.commitFn,
                    .cancel_fn = CommitTracker.cancelFn,
                },
            };
        }
    };

    const calls = [_]ToolCall{
        toolCall("s0", "shell", "{\"action\":\"run\",\"command\":\"echo 0\"}"),
        toolCall("s1", "shell", "{\"action\":\"run\",\"command\":\"echo 1\"}"),
    };

    // Subcase A: both succeed -> both committed once, both saw has_trailing_ready_call == true.
    {
        var trace_cap = try TraceCapture.start(alloc, "tool");
        defer trace_cap.deinit();
        var state = State{};
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.observer = &obs.observer;
        hooks.tool_execution_override = .{ .context = &state, .execute_fn = State.exec };
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.permission_mode = .auto;
        try support.runFakePrompt(&gateway, &hooks, fixture.config(), job);
        const trace = try trace_cap.finishAndRead();
        defer alloc.free(trace);
        try std.testing.expectEqual(@as(usize, 2), state.max_in_flight.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 2), state.trailing_count.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 2), state.tracker.commits.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 0), state.tracker.cancels.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 1), countNeedle(trace, "event=parallel_tool_group_start"));
        try std.testing.expectEqual(@as(usize, 1), countNeedle(trace, "event=parallel_tool_group_finish"));
        try obs.expectResultOrder(&.{ "s0", "s1" });
    }

    // Subcase B: sibling returns error.TerminalHungUp -> every created token committed or cancelled once, trace paired.
    {
        var trace_cap = try TraceCapture.start(alloc, "tool");
        defer trace_cap.deinit();
        var state = State{ .fail_second = true };
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.observer = &obs.observer;
        hooks.tool_execution_override = .{ .context = &state, .execute_fn = State.exec };
        var gateway = FakeGateway.init(alloc, &.{.{ .tool_calls = &calls }});
        defer gateway.deinit();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.permission_mode = .auto;
        try std.testing.expectError(error.TerminalHungUp, support.runFakePrompt(&gateway, &hooks, fixture.config(), job));
        const trace = try trace_cap.finishAndRead();
        defer alloc.free(trace);
        const total = state.tracker.commits.load(.seq_cst) + state.tracker.cancels.load(.seq_cst);
        try std.testing.expectEqual(state.created_tokens.load(.seq_cst), total);
        try std.testing.expectEqual(
            countNeedle(trace, "event=parallel_tool_group_start"),
            countNeedle(trace, "event=parallel_tool_group_finish"),
        );
        try std.testing.expectEqual(@as(usize, 1), countNeedle(trace, "event=parallel_tool_group_start"));
    }
}

test "parallel shell and edit with denied or blocked sibling runs valid siblings concurrently" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTmpFile(tmp.dir, "e.txt", "before\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    const State = struct {
        barrier: Barrier = .{ .target = 2 },
        in_flight: std.atomic.Value(usize) = .init(0),
        max_in_flight: std.atomic.Value(usize) = .init(0),

        fn exec(raw: *anyopaque, req: ToolExecutionRequest) !ToolExecutionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const active = self.in_flight.fetchAdd(1, .seq_cst) + 1;
            updateMax(&self.max_in_flight, active);
            defer _ = self.in_flight.fetchSub(1, .seq_cst);
            self.barrier.arriveAndWait(overlap_timeout);
            const out = try req.result_allocator.print("ok:{s}", .{req.call.id});
            return .{ .status = .success, .model_output = out };
        }
    };

    // Subcase A: denied middle sibling.
    {
        var trace_cap = try TraceCapture.start(alloc, "tool");
        defer trace_cap.deinit();
        const calls = [_]ToolCall{
            toolCall("s1", "shell", "{\"action\":\"run\",\"command\":\"echo 1\"}"),
            toolCall("s2", "shell", "{\"action\":\"run\",\"command\":\"echo deny\"}"),
            toolCall("e3", "edit_file", "{\"path\":\"e.txt\",\"old_string\":\"before\",\"new_string\":\"after\"}"),
        };
        var state = State{};
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.workspace_root = workspace;
        enablePreparationContext(&hooks);
        hooks.observer = &obs.observer;
        hooks.permission_decisions = &.{ .once, .deny, .once };
        hooks.tool_execution_override = .{ .context = &state, .execute_fn = State.exec };
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var fixture = PromptFixture{ .workspace_root = workspace };
        var job = fixture.job();
        job.permission_mode = .auto;
        try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
        const trace = try trace_cap.finishAndRead();
        defer alloc.free(trace);

        const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
        try std.testing.expectEqual(@as(usize, 3), results.len);
        try std.testing.expectEqual(types.PersistedToolStatus.success, results[0].status);
        try std.testing.expectEqual(types.PersistedToolStatus.failure, results[1].status);
        try std.testing.expectEqual(types.PersistedToolStatus.success, results[2].status);
        try std.testing.expectEqual(@as(usize, 0), obs.countKindForCall(.tool_start, "s2"));
        try std.testing.expectEqual(@as(usize, 1), countNeedle(trace, "result_kind=permission_denied"));
        try std.testing.expectEqual(@as(usize, 2), state.max_in_flight.load(.seq_cst));
        try std.testing.expect(hasGroupStartWithCount(trace, 2));
    }

    // Subcase B: malformed middle sibling.
    {
        var trace_cap = try TraceCapture.start(alloc, "tool");
        defer trace_cap.deinit();
        var bad = toolCall("s2", "shell", "{not-json");
        bad.argument_integrity = .malformed_json;
        const calls = [_]ToolCall{
            toolCall("s1", "shell", "{\"action\":\"run\",\"command\":\"echo 1\"}"),
            bad,
            toolCall("s3", "shell", "{\"action\":\"run\",\"command\":\"echo 3\"}"),
        };
        var state = State{};
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.observer = &obs.observer;
        hooks.tool_execution_override = .{ .context = &state, .execute_fn = State.exec };
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.permission_mode = .auto;
        try support.runFakePrompt(&gateway, &hooks, fixture.config(), job);
        const trace = try trace_cap.finishAndRead();
        defer alloc.free(trace);

        const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
        try std.testing.expectEqual(@as(usize, 3), results.len);
        try std.testing.expectEqual(types.PersistedToolStatus.failure, results[1].status);
        try std.testing.expect(!std.mem.eql(u8, types.deferred_tool_result_output, results[1].output));
        try std.testing.expectEqual(@as(usize, 0), obs.countKindForCall(.tool_start, "s2"));
        try obs.expectResultOrder(&.{ "s1", "s2", "s3" });
        try std.testing.expectEqual(@as(usize, 2), state.max_in_flight.load(.seq_cst));
        try std.testing.expect(hasGroupStartWithCount(trace, 2));
    }
}

test "shell description includes parallel sentence and fits 1024-byte cap" {
    const process_spec = builtin_tools.shellSpecFor(.{ .process_only = true });
    const looked_up = builtin_tools.lookup("shell") orelse return error.TestUnexpectedResult;

    try std.testing.expectEqualStrings(builtin_tools.shell.description, looked_up.description);
    try std.testing.expectEqual(@as(usize, 85), (" " ++ expected_shell_parallel_sentence).len);

    const texts = [_][]const u8{
        builtin_tools.shell.description,
        builtin_tools.shell.model_schema.description,
        process_spec.description,
        process_spec.model_schema.description,
    };
    for (texts) |text| {
        try std.testing.expect(text.len <= model_tool_schema.description_max_bytes);
        if (std.mem.find(u8, text, expected_shell_parallel_sentence) == null) {
            std.debug.print("missing shell parallel sentence (len={d}): expected substring '{s}'\n", .{ text.len, expected_shell_parallel_sentence });
            return error.MissingShellParallelSentence;
        }
    }
}

const FuzzCallMeta = enum(u8) {
    read,
    shell_run,
    shell_sess_0,
    shell_sess_1,
    write_f0,
    write_f1,
    sub_a0,
    sub_a1,
    sub_wait,
    host_read,
    host_write,
    malformed_shell,
    malformed_sub,
    provider_read,
};

fn buildFuzzCall(arena: Allocator, idx: usize, kind: FuzzCallMeta) !ToolCall {
    const id = try arena.print("c{d:0>2}", .{idx});
    return switch (kind) {
        .read => toolCall(id, "read_file", "{\"path\":\"README.md\"}"),
        .shell_run => toolCall(id, "shell", "{\"action\":\"run\",\"command\":\"echo x\"}"),
        .shell_sess_0 => toolCall(id, "shell", "{\"action\":\"interact\",\"session_id\":\"s0\"}"),
        .shell_sess_1 => toolCall(id, "shell", "{\"action\":\"stop\",\"session_id\":\"s1\"}"),
        .write_f0 => toolCall(id, "write_file", if (idx % 2 == 0)
            "{\"path\":\"f0.txt\",\"content\":\"x\"}"
        else
            "{\"path\":\"./f0.txt\",\"content\":\"y\"}"),
        .write_f1 => toolCall(id, "write_file", "{\"path\":\"f1.txt\",\"content\":\"z\"}"),
        .sub_a0 => toolCall(id, "subagent", "{\"action\":\"message\",\"agent\":\"a0\",\"message\":\"m\"}"),
        .sub_a1 => toolCall(id, "subagent", "{\"action\":\"stop\",\"agent\":\"a1\"}"),
        .sub_wait => toolCall(id, "subagent", "{\"action\":\"wait\"}"),
        .host_read => toolCall(id, "h_read", "{}"),
        .host_write => toolCall(id, "h_write", "{}"),
        .malformed_shell => blk: {
            var c = toolCall(id, "shell", "{bad");
            c.argument_integrity = .malformed_json;
            break :blk c;
        },
        .malformed_sub => blk: {
            var c = toolCall(id, "subagent", "{bad");
            c.argument_integrity = .malformed_json;
            break :blk c;
        },
        .provider_read => blk: {
            var c = toolCall(id, "read_file", "{\"path\":\"README.md\"}");
            c.provider_result = "cached";
            break :blk c;
        },
    };
}

fn checkWaveSafety(kinds: []const FuzzCallMeta, check_file_writes: bool) !void {
    if (kinds.len <= 1) return;
    var s0 = false;
    var s1 = false;
    var f0 = false;
    var f1 = false;
    var a0 = false;
    var a1 = false;
    for (kinds) |k| {
        switch (k) {
            .read, .shell_run, .host_read => {},
            .shell_sess_0 => {
                if (s0) return error.DuplicateSessionInWave;
                s0 = true;
            },
            .shell_sess_1 => {
                if (s1) return error.DuplicateSessionInWave;
                s1 = true;
            },
            .write_f0 => {
                if (check_file_writes and f0) return error.DuplicateFileWriteInWave;
                f0 = true;
            },
            .write_f1 => {
                if (check_file_writes and f1) return error.DuplicateFileWriteInWave;
                f1 = true;
            },
            .sub_a0 => {
                if (a0) return error.DuplicateSubagentInWave;
                a0 = true;
            },
            .sub_a1 => {
                if (a1) return error.DuplicateSubagentInWave;
                a1 = true;
            },
            .sub_wait, .host_write, .malformed_sub, .provider_read => return error.SingletonCoScheduled,
            .malformed_shell => {},
        }
    }
}

test "fixed-seed fuzz: mixed shell/edit wave scheduling and liveness (seed 0x5041_5241_0002)" {
    const alloc = std.testing.allocator;
    const host_json =
        \\[{"name":"h_read","description":"R","inputSchema":{},"idempotent":true},
        \\ {"name":"h_write","description":"W","inputSchema":{},"writes":true}]
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, host_json, .{});
    defer parsed.deinit();
    var host = try host_tool_runtime.Runtime.init(alloc, parsed.value);
    defer host.deinit();
    var all_tools: std.ArrayList(tool_dispatch.Tool) = .empty;
    defer all_tools.deinit(alloc);
    try all_tools.appendSlice(alloc, support.test_tools[0..]);
    try all_tools.appendSlice(alloc, host.toolSet().registry.tools);
    const registry = tool_dispatch.Registry{ .tools = all_tools.items };

    // Part A: 1,000-iteration classifier property + mixed-wave liveness check.
    const seed: u64 = 0x5041_5241_0002;
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();
    const vocab = [_]FuzzCallMeta{
        .read,          .shell_run,     .shell_sess_0, .shell_sess_1, .write_f0,   .write_f1,
        .sub_a0,        .sub_a1,        .sub_wait,     .host_read,    .host_write, .malformed_shell,
        .malformed_sub, .provider_read,
    };
    var mixed_shell_edit_waves: usize = 0;
    for (0..1000) |iter| {
        errdefer std.debug.print("mixed fuzz classifier seed=0x{x} iter={d}\n", .{ seed, iter });
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const n = rand.intRangeAtMost(usize, 0, 28);
        const calls = try arena.alloc(ToolCall, n);
        const metas = try arena.alloc(FuzzCallMeta, n);
        for (0..n) |i| {
            metas[i] = vocab[rand.intRangeLessThan(usize, 0, vocab.len)];
            calls[i] = try buildFuzzCall(arena, i, metas[i]);
        }
        var pos: usize = 0;
        var covered: usize = 0;
        while (pos < n) {
            const group = callLeadingGroup(arena, registry, calls[pos..]);
            try std.testing.expectEqual(group.len == 0, group.kind == .none);
            try std.testing.expect(group.len <= 16);
            const span = @max(group.len, 1);
            try std.testing.expect(pos + span <= n);
            // File-write WW and missing-parent splitting is enforced authoritatively by orchestrator.zig.
            try checkWaveSafety(metas[pos .. pos + span], false);
            if (group.len > 1) {
                var has_shell_or_write = false;
                for (metas[pos .. pos + group.len]) |m| {
                    if (m == .shell_run or m == .shell_sess_0 or m == .shell_sess_1 or m == .write_f0 or m == .write_f1) {
                        has_shell_or_write = true;
                    }
                }
                if (has_shell_or_write) {
                    mixed_shell_edit_waves += 1;
                }
            }
            pos += span;
            covered += span;
        }
        try std.testing.expectEqual(n, covered);
    }

    // Part B: 64-iteration orchestrator sweep with in-memory ObserverCapture + simulated steer.
    const orch_seed: u64 = 0x5041_5241_0003;
    var orch_prng = std.Random.DefaultPrng.init(orch_seed);
    const orand = orch_prng.random();
    const orch_vocab = [_]FuzzCallMeta{ .read, .shell_run, .shell_sess_0, .shell_sess_1, .write_f0, .write_f1, .sub_a0, .sub_a1 };
    var saw_steered_no_defer = false;

    const OrchState = struct {
        metas: []const FuzzCallMeta,
        steer_idx: ?usize,
        in_flight: std.atomic.Value(usize) = .init(0),
        max_in_flight: std.atomic.Value(usize) = .init(0),
        mutex: std.Io.Mutex = .init,
        active_f0: usize = 0,
        active_f1: usize = 0,
        active_s0: usize = 0,
        active_s1: usize = 0,
        active_a0: usize = 0,
        active_a1: usize = 0,
        conflict_seen: std.atomic.Value(bool) = .init(false),

        fn counterFor(self: *@This(), kind: FuzzCallMeta) ?*usize {
            return switch (kind) {
                .write_f0 => &self.active_f0,
                .write_f1 => &self.active_f1,
                .shell_sess_0 => &self.active_s0,
                .shell_sess_1 => &self.active_s1,
                .sub_a0 => &self.active_a0,
                .sub_a1 => &self.active_a1,
                else => null,
            };
        }

        fn exec(raw: *anyopaque, req: ToolExecutionRequest) !ToolExecutionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const idx = std.fmt.parseInt(usize, req.call.id[1..], 10) catch 0;
            const kind = self.metas[idx];
            const io = io_mod.getIo();
            if (self.counterFor(kind)) |slot| {
                self.mutex.lockUncancelable(io);
                if (slot.* > 0) self.conflict_seen.store(true, .seq_cst);
                slot.* += 1;
                self.mutex.unlock(io);
            }
            defer if (self.counterFor(kind)) |slot| {
                self.mutex.lockUncancelable(io);
                slot.* -= 1;
                self.mutex.unlock(io);
            };
            const active = self.in_flight.fetchAdd(1, .seq_cst) + 1;
            updateMax(&self.max_in_flight, active);
            defer _ = self.in_flight.fetchSub(1, .seq_cst);
            const out = try req.result_allocator.print("val:{s}", .{req.call.id});
            const yields = self.steer_idx != null and idx == self.steer_idx.? and
                (kind == .shell_run or kind == .shell_sess_0 or kind == .shell_sess_1);
            return .{ .status = .success, .model_output = out, .yielded_for_steering = yields };
        }
    };

    var orch_tmp = std.testing.tmpDir(.{});
    defer orch_tmp.cleanup();
    try writeTmpFile(orch_tmp.dir, "README.md", "r");
    try writeTmpFile(orch_tmp.dir, "f0.txt", "0");
    try writeTmpFile(orch_tmp.dir, "f1.txt", "1");
    const orch_workspace = try io_mod.dirRealpathAlloc(alloc, orch_tmp.dir, ".");
    defer alloc.free(orch_workspace);

    for (0..64) |iter| {
        errdefer std.debug.print("mixed fuzz orch seed=0x{x} iter={d}\n", .{ orch_seed, iter });
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const n = orand.intRangeAtMost(usize, 2, 10);
        const calls = try arena.alloc(ToolCall, n);
        const metas = try arena.alloc(FuzzCallMeta, n);
        for (0..n) |i| {
            metas[i] = orch_vocab[orand.intRangeLessThan(usize, 0, orch_vocab.len)];
            calls[i] = try buildFuzzCall(arena, i, metas[i]);
        }
        const steer_idx: ?usize = if (iter % 2 == 0) 0 else null;
        if (steer_idx != null and metas[0] != .shell_run) {
            metas[0] = .shell_run;
            calls[0] = try buildFuzzCall(arena, 0, .shell_run);
        }
        var state = OrchState{ .metas = metas, .steer_idx = steer_idx };
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.workspace_root = orch_workspace;
        enablePreparationContext(&hooks);
        hooks.observer = &obs.observer;
        hooks.tool_execution_override = .{ .context = &state, .execute_fn = OrchState.exec };
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var fixture = PromptFixture{ .workspace_root = orch_workspace };
        var job = fixture.job();
        job.permission_mode = .auto;
        try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);

        try std.testing.expect(!state.conflict_seen.load(.seq_cst));
        try std.testing.expect(state.max_in_flight.load(.seq_cst) <= 16);
        try std.testing.expectEqual(obs.countKind(.tool_start), obs.countKind(.tool_end));
        try std.testing.expectEqual(n, obs.countKind(.tool_result));
        const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
        try std.testing.expectEqual(n, results.len);
        for (results, 0..) |res, i| {
            try std.testing.expectEqualStrings(calls[i].id, res.tool_call_id);
            if (steer_idx != null) {
                if (std.mem.eql(u8, types.deferred_tool_result_output, res.output)) {
                    std.debug.print("mixed fuzz orch: call {s} deferred as 'Not executed' after steer\n", .{res.tool_call_id});
                    return error.UnexpectedDeferredAfterSteer;
                }
                saw_steered_no_defer = true;
            }
            const want = try arena.print("val:{s}", .{calls[i].id});
            try std.testing.expectEqualStrings(want, res.output);
        }
    }

    try std.testing.expect(saw_steered_no_defer);
    if (mixed_shell_edit_waves == 0) {
        std.debug.print("mixed fuzz classifier: expected mixed_shell_edit_waves > 0, found 0\n", .{});
        return error.NoMixedShellEditWaves;
    }
}

// ---------------------------------------------------------------------------
// Preserved baseline invariants for ordering, serialization, and safety.
// ---------------------------------------------------------------------------

test "read_only parallel batch preserves exact call_id to output binding and overlaps" {
    const alloc = std.testing.allocator;
    var trace_cap = try TraceCapture.start(alloc, "tool");
    defer trace_cap.deinit();

    const State = struct {
        barrier: Barrier = .{ .target = 3 },
        in_flight: std.atomic.Value(usize) = .init(0),
        max_in_flight: std.atomic.Value(usize) = .init(0),
        done_2: std.Io.Event = .unset,
        done_1: std.Io.Event = .unset,

        fn exec(raw: *anyopaque, req: ToolExecutionRequest) !ToolExecutionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const active = self.in_flight.fetchAdd(1, .seq_cst) + 1;
            updateMax(&self.max_in_flight, active);
            defer _ = self.in_flight.fetchSub(1, .seq_cst);
            self.barrier.arriveAndWait(wave_overlap_timeout);
            const io = io_mod.getIo();
            if (std.mem.eql(u8, req.call.id, "r1")) {
                self.done_2.waitTimeout(io, wave_overlap_timeout) catch {};
            } else if (std.mem.eql(u8, req.call.id, "r0")) {
                self.done_1.waitTimeout(io, wave_overlap_timeout) catch {};
            }
            defer {
                if (std.mem.eql(u8, req.call.id, "r2")) self.done_2.set(io);
                if (std.mem.eql(u8, req.call.id, "r1")) self.done_1.set(io);
            }
            const out = try req.result_allocator.print("payload:{s}", .{req.call.id});
            return .{ .status = .success, .model_output = out };
        }
    };

    const calls = [_]ToolCall{
        toolCall("r0", "read_file", "{\"path\":\"a.txt\"}"),
        toolCall("r1", "read_file", "{\"path\":\"b.txt\"}"),
        toolCall("r2", "read_file", "{\"path\":\"c.txt\"}"),
    };
    var state = State{};
    var obs: ObserverCapture = undefined;
    obs.init(alloc);
    defer obs.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.observer = &obs.observer;
    hooks.tool_execution_override = .{ .context = &state, .execute_fn = State.exec };
    var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
    defer gateway.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.permission_mode = .auto;

    try support.runFakePrompt(&gateway, &hooks, fixture.config(), job);
    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);

    try std.testing.expectEqual(@as(usize, 3), state.max_in_flight.load(.seq_cst));
    try std.testing.expect(!state.barrier.timed_out.load(.seq_cst));
    const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
    try std.testing.expectEqual(@as(usize, 3), results.len);
    const ids = [_][]const u8{ "r0", "r1", "r2" };
    const outs = [_][]const u8{ "payload:r0", "payload:r1", "payload:r2" };
    for (ids, outs, 0..) |id, out, i| {
        try std.testing.expectEqualStrings(id, results[i].tool_call_id);
        try std.testing.expectEqualStrings(out, results[i].output);
        try std.testing.expectEqual(@as(usize, 1), countNeedle(gateway.request_bodies.items[1], out));
    }
    try obs.expectResultOrder(&ids);
    try std.testing.expectEqual(@as(usize, 1), countNeedle(trace, "event=parallel_tool_group_start"));
    try std.testing.expectEqual(@as(usize, 1), countNeedle(trace, "event=parallel_tool_group_finish"));
    try std.testing.expect(hasGroupStartWithCount(trace, 3));
}

test "serial 2-call batch without steer executes both calls" {
    const alloc = std.testing.allocator;
    var trace_cap = try TraceCapture.start(alloc, "tool");
    defer trace_cap.deinit();

    const calls = [_]ToolCall{
        toolCall("c1", "shell", "{\"action\":\"run\",\"command\":\"echo one\"}"),
        toolCall("c2", "shell", "{\"action\":\"run\",\"command\":\"echo two\"}"),
    };
    var obs: ObserverCapture = undefined;
    obs.init(alloc);
    defer obs.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.observer = &obs.observer;
    hooks.exec_plans = &.{
        .{ .result = .{ .model_output = "one" } },
        .{ .result = .{ .model_output = "two" } },
    };
    var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
    defer gateway.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.permission_mode = .auto;

    try support.runFakePrompt(&gateway, &hooks, fixture.config(), job);
    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);

    try std.testing.expectEqual(@as(usize, 2), hooks.executed_call_ids.items.len);
    const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
    try std.testing.expectEqual(@as(usize, 2), results.len);
    try std.testing.expectEqualStrings("c1", results[0].tool_call_id);
    try std.testing.expectEqualStrings("c2", results[1].tool_call_id);
    try obs.expectResultOrder(&.{ "c1", "c2" });
    try std.testing.expectEqual(@as(usize, 2), countNeedle(trace, "event=execution_result"));
}

test "two edits of same file serialize and file_mutation rejects stale preimage" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTmpFile(tmp.dir, "same.txt", "LINE_A\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    // Part A: chained edits in one step serialize and produce STEP2.
    {
        var trace_cap = try TraceCapture.start(alloc, "tool");
        defer trace_cap.deinit();
        var executor = RealFileExecutor{ .alloc = alloc, .workspace_root = workspace };
        var perm = AllowFileMutationPermission{ .workspace_root = workspace };
        const calls = [_]ToolCall{
            toolCall("e1", "edit_file", "{\"path\":\"same.txt\",\"old_string\":\"LINE_A\",\"new_string\":\"STEP1\"}"),
            toolCall("e2", "edit_file", "{\"path\":\"same.txt\",\"old_string\":\"STEP1\",\"new_string\":\"STEP2\"}"),
        };
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.workspace_root = workspace;
        enablePreparationContext(&hooks);
        hooks.observer = &obs.observer;
        hooks.permission_request_override = .{ .context = &perm, .request_fn = AllowFileMutationPermission.request };
        hooks.tool_execution_override = .{ .context = &executor, .execute_fn = RealFileExecutor.execute };
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var fixture = PromptFixture{ .workspace_root = workspace };
        var job = fixture.job();
        job.permission_mode = .yolo;
        try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
        const trace = try trace_cap.finishAndRead();
        defer alloc.free(trace);

        try std.testing.expectEqual(@as(usize, 1), executor.max_in_flight.load(.seq_cst));
        const after = try readTmpFile(alloc, tmp.dir, "same.txt");
        defer alloc.free(after);
        try std.testing.expectEqualStrings("STEP2\n", after);
        const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
        try std.testing.expectEqual(@as(usize, 2), results.len);
        try std.testing.expectEqual(types.PersistedToolStatus.success, results[0].status);
        try std.testing.expectEqual(types.PersistedToolStatus.success, results[1].status);
        try std.testing.expect(obs.firstIndex(.tool_end, "e1").? < obs.firstIndex(.tool_start, "e2").?);
        try std.testing.expectEqual(@as(usize, 2), countNeedle(trace, "event=committed_result_appended"));
    }

    // Part B: direct file_mutation.verifyFreshness & apply reject stale preimage.
    {
        try writeTmpFile(tmp.dir, "stale.txt", "before-edit\n");
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const call = toolCall("st", "edit_file", "{\"path\":\"stale.txt\",\"old_string\":\"before-edit\",\"new_string\":\"mine\"}");
        const decoded = try builtin_tools.edit_file.decode(.{ .allocator = arena }, call.arguments_json);
        const input = switch (decoded) {
            .input => |ti| edit_file_impl.takeFileMutationInput(ti, arena),
            .failure => return error.TestUnexpectedResult,
        };
        var allow_rules = [_]types.PermissionRule{.{
            .permission = @constCast("edit"),
            .pattern = @constCast("**"),
            .action = .allow,
        }};
        const policy_targets = switch (try permissions.evaluateFileMutationTargets(
            arena,
            workspace,
            input,
            .yolo,
            .{ .rules = &allow_rules },
            &.{},
            &.{},
        )) {
            .evaluated => |t| t,
            .policy_denied, .target_resolution_failure => return error.TestUnexpectedResult,
        };
        const prepared = switch (try file_mutation.prepare(arena, call, input, policy_targets, .plain)) {
            .prepared => |p| p,
            .semantic_failure => return error.TestUnexpectedResult,
        };
        // Mutate file externally before freshness check and apply.
        try writeTmpFile(tmp.dir, "stale.txt", "changed-by-other-writer-with-longer-body\n");
        const auth: file_mutation_contract.FileExecutionAuthorization = .{
            .input = input,
            .policy_targets = policy_targets,
            .prepared = prepared,
            .approval_intent = .mutation,
        };
        const rejection = file_mutation.verifyFreshness(call, auth) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(.stale_preimage, rejection.reason);
        var result_arena = std.heap.ArenaAllocator.init(alloc);
        defer result_arena.deinit();
        var cancel_flag = std.atomic.Value(bool).init(false);
        const applied = try file_mutation.apply(arena, result_arena.allocator(), call, auth, &cancel_flag);
        switch (applied) {
            .rejected => |r| try std.testing.expectEqual(.stale_preimage, r.reason),
            else => return error.TestUnexpectedResult,
        }
    }
}

test "write_file then edit_file on existing file succeeds and absent file fails file_not_found" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTmpFile(tmp.dir, "existing.txt", "init");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    // Part A: existing file -> write then edit succeeds.
    {
        var trace_cap = try TraceCapture.start(alloc, "tool");
        defer trace_cap.deinit();
        var executor = RealFileExecutor{ .alloc = alloc, .workspace_root = workspace };
        var perm = AllowFileMutationPermission{ .workspace_root = workspace };
        const calls = [_]ToolCall{
            toolCall("w1", "write_file", "{\"path\":\"existing.txt\",\"content\":\"hello\"}"),
            toolCall("e1", "edit_file", "{\"path\":\"existing.txt\",\"old_string\":\"hello\",\"new_string\":\"world\"}"),
        };
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.workspace_root = workspace;
        enablePreparationContext(&hooks);
        hooks.observer = &obs.observer;
        hooks.permission_request_override = .{ .context = &perm, .request_fn = AllowFileMutationPermission.request };
        hooks.tool_execution_override = .{ .context = &executor, .execute_fn = RealFileExecutor.execute };
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var fixture = PromptFixture{ .workspace_root = workspace };
        var job = fixture.job();
        job.permission_mode = .yolo;
        try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
        const trace = try trace_cap.finishAndRead();
        defer alloc.free(trace);

        const after = try readTmpFile(alloc, tmp.dir, "existing.txt");
        defer alloc.free(after);
        try std.testing.expectEqualStrings("world", after);
        const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
        try std.testing.expectEqual(types.PersistedToolStatus.success, results[0].status);
        try std.testing.expectEqual(types.PersistedToolStatus.success, results[1].status);
        try std.testing.expect(obs.firstIndex(.tool_end, "w1").? < obs.firstIndex(.tool_start, "e1").?);
        try std.testing.expectEqual(@as(usize, 2), countNeedle(trace, "event=committed_result_appended"));
    }

    // Part B: absent file -> write succeeds, edit fails with upfront file-not-found rejection.
    {
        var trace_cap = try TraceCapture.start(alloc, "tool");
        defer trace_cap.deinit();
        var executor = RealFileExecutor{ .alloc = alloc, .workspace_root = workspace };
        var perm = AllowFileMutationPermission{ .workspace_root = workspace };
        const calls = [_]ToolCall{
            toolCall("w2", "write_file", "{\"path\":\"absent.txt\",\"content\":\"hello\"}"),
            toolCall("e2", "edit_file", "{\"path\":\"absent.txt\",\"old_string\":\"hello\",\"new_string\":\"world\"}"),
        };
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.workspace_root = workspace;
        enablePreparationContext(&hooks);
        hooks.observer = &obs.observer;
        hooks.permission_request_override = .{ .context = &perm, .request_fn = AllowFileMutationPermission.request };
        hooks.tool_execution_override = .{ .context = &executor, .execute_fn = RealFileExecutor.execute };
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var fixture = PromptFixture{ .workspace_root = workspace };
        var job = fixture.job();
        job.permission_mode = .yolo;
        try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
        const trace = try trace_cap.finishAndRead();
        defer alloc.free(trace);

        const after = try readTmpFile(alloc, tmp.dir, "absent.txt");
        defer alloc.free(after);
        try std.testing.expectEqualStrings("hello", after);
        const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
        try std.testing.expectEqual(types.PersistedToolStatus.success, results[0].status);
        try std.testing.expectEqual(types.PersistedToolStatus.failure, results[1].status);
        const has_not_found = std.mem.find(u8, results[1].output, "not found") != null or
            std.mem.find(u8, results[1].output, "does not exist") != null or
            std.mem.find(u8, results[1].output, "file_not_found") != null or
            std.mem.find(u8, results[1].output, "No such file") != null;
        if (!has_not_found) {
            std.debug.print("unexpected absent edit failure output: {s}\n", .{results[1].output});
            return error.TestUnexpectedResult;
        }
        try obs.expectResultOrder(&.{ "w2", "e2" });
        try std.testing.expectEqual(@as(usize, 0), obs.countKindForCall(.tool_start, "e2"));
        try std.testing.expectEqual(@as(usize, 1), countNeedle(trace, "event=committed_result_appended"));
    }
}

test "two write_files sharing missing parent directory both succeed" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    var trace_cap = try TraceCapture.start(alloc, "tool");
    defer trace_cap.deinit();
    var executor = RealFileExecutor{ .alloc = alloc, .workspace_root = workspace };
    var perm = AllowFileMutationPermission{ .workspace_root = workspace };
    const calls = [_]ToolCall{
        toolCall("wa", "write_file", "{\"path\":\"d/a.txt\",\"content\":\"one\"}"),
        toolCall("wb", "write_file", "{\"path\":\"d/b.txt\",\"content\":\"two\"}"),
    };
    var obs: ObserverCapture = undefined;
    obs.init(alloc);
    defer obs.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.workspace_root = workspace;
    enablePreparationContext(&hooks);
    hooks.observer = &obs.observer;
    hooks.permission_request_override = .{ .context = &perm, .request_fn = AllowFileMutationPermission.request };
    hooks.tool_execution_override = .{ .context = &executor, .execute_fn = RealFileExecutor.execute };
    var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
    defer gateway.deinit();
    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .yolo;

    try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);

    const a = try readTmpFile(alloc, tmp.dir, "d/a.txt");
    defer alloc.free(a);
    const b = try readTmpFile(alloc, tmp.dir, "d/b.txt");
    defer alloc.free(b);
    try std.testing.expectEqualStrings("one", a);
    try std.testing.expectEqualStrings("two", b);
    try obs.expectResultOrder(&.{ "wa", "wb" });
    try std.testing.expectEqual(@as(usize, 2), countNeedle(trace, "event=committed_result_appended"));
}

test "same-file aliases and PreToolUse rewrite serialize" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    try writeTmpFile(tmp.dir, "a.txt", "content");
    try tmp.dir.createDir(io, "sub", .default_dir);
    try tmp.dir.symLink(io, "a.txt", "link.txt", .{});
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    const State = struct {
        in_flight: std.atomic.Value(usize) = .init(0),
        max_in_flight: std.atomic.Value(usize) = .init(0),
        saw_p1_rewritten_to_a: std.atomic.Value(bool) = .init(false),

        fn exec(raw: *anyopaque, req: ToolExecutionRequest) !ToolExecutionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const active = self.in_flight.fetchAdd(1, .seq_cst) + 1;
            updateMax(&self.max_in_flight, active);
            defer _ = self.in_flight.fetchSub(1, .seq_cst);
            if (std.mem.eql(u8, req.call.id, "p1") and
                std.mem.find(u8, req.call.arguments_json, "\"a.txt\"") != null)
            {
                self.saw_p1_rewritten_to_a.store(true, .seq_cst);
            }
            const out = try req.result_allocator.print("ok:{s}", .{req.call.id});
            return .{ .status = .success, .model_output = out };
        }
    };

    // Part A: exact, ./a.txt, sub/../a.txt, symlink link.txt, and case-folded Foo.txt/foo.txt (on Darwin).
    const pairs = [_][2][]const u8{
        .{ "a.txt", "a.txt" },
        .{ "a.txt", "./a.txt" },
        .{ "a.txt", "sub/../a.txt" },
        .{ "a.txt", "link.txt" },
    };
    for (pairs) |pair| {
        var trace_cap = try TraceCapture.start(alloc, "tool");
        defer trace_cap.deinit();
        const a0 = try alloc.print("{{\"path\":\"{s}\",\"content\":\"x\"}}", .{pair[0]});
        defer alloc.free(a0);
        const a1 = try alloc.print("{{\"path\":\"{s}\",\"content\":\"y\"}}", .{pair[1]});
        defer alloc.free(a1);
        const calls = [_]ToolCall{ toolCall("p0", "write_file", a0), toolCall("p1", "write_file", a1) };
        var state = State{};
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.workspace_root = workspace;
        enablePreparationContext(&hooks);
        hooks.observer = &obs.observer;
        hooks.tool_execution_override = .{ .context = &state, .execute_fn = State.exec };
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var fixture = PromptFixture{ .workspace_root = workspace };
        var job = fixture.job();
        job.permission_mode = .auto;
        try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
        const trace = try trace_cap.finishAndRead();
        defer alloc.free(trace);
        try std.testing.expectEqual(@as(usize, 1), state.max_in_flight.load(.seq_cst));
        try std.testing.expect(obs.firstIndex(.tool_end, "p0").? < obs.firstIndex(.tool_start, "p1").?);
        try std.testing.expectEqual(@as(usize, 0), countNeedle(trace, "event=parallel_tool_group_start"));
    }

    if (comptime builtin.target.os.tag.isDarwin()) {
        try writeTmpFile(tmp.dir, "Foo.txt", "c");
        var trace_cap = try TraceCapture.start(alloc, "tool");
        defer trace_cap.deinit();
        const calls = [_]ToolCall{
            toolCall("p0", "write_file", "{\"path\":\"Foo.txt\",\"content\":\"x\"}"),
            toolCall("p1", "write_file", "{\"path\":\"foo.txt\",\"content\":\"y\"}"),
        };
        var state = State{};
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.workspace_root = workspace;
        enablePreparationContext(&hooks);
        hooks.observer = &obs.observer;
        hooks.tool_execution_override = .{ .context = &state, .execute_fn = State.exec };
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var fixture = PromptFixture{ .workspace_root = workspace };
        var job = fixture.job();
        job.permission_mode = .auto;
        try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
        const trace = try trace_cap.finishAndRead();
        defer alloc.free(trace);
        const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
        try std.testing.expectEqual(@as(usize, 2), results.len);
        try std.testing.expectEqual(@as(usize, 1), state.max_in_flight.load(.seq_cst));
        try std.testing.expect(obs.firstIndex(.tool_end, "p0").? < obs.firstIndex(.tool_start, "p1").?);
        try std.testing.expectEqual(@as(usize, 0), countNeedle(trace, "event=parallel_tool_group_start"));
    }

    // Part B: PreToolUse hook rewriting b.txt -> a.txt serializes.
    {
        try writeTmpFile(tmp.dir, "b.txt", "content");
        const Rewriter = struct {
            fn run(_: *anyopaque, input: lifecycle_hooks.PreToolUseInput) lifecycle_hooks.HandlerError!lifecycle_hooks.PreToolUseAction {
                if (std.mem.find(u8, input.arguments_json, "b.txt") != null) {
                    return .{ .rewrite_arguments = "{\"path\":\"a.txt\",\"content\":\"rewritten\"}" };
                }
                return .continue_;
            }
        };
        var trace_cap = try TraceCapture.start(alloc, "tool");
        defer trace_cap.deinit();
        var lc_runtime = lifecycle_hooks.Runtime.init(alloc);
        defer lc_runtime.deinit();
        var dummy: u8 = 0;
        try lc_runtime.registerPreToolUse(.{ .name = "rewrite-b-to-a", .ctx = &dummy, .run = Rewriter.run });
        const view = lc_runtime.freeze();
        const calls = [_]ToolCall{
            toolCall("p0", "write_file", "{\"path\":\"a.txt\",\"content\":\"first\"}"),
            toolCall("p1", "write_file", "{\"path\":\"b.txt\",\"content\":\"second\"}"),
        };
        var state = State{};
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.workspace_root = workspace;
        enablePreparationContext(&hooks);
        hooks.observer = &obs.observer;
        hooks.tool_execution_override = .{ .context = &state, .execute_fn = State.exec };
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var fixture = PromptFixture{ .workspace_root = workspace };
        var job = fixture.job();
        job.permission_mode = .auto;
        try runPreparedPromptWithLifecycle(
            &gateway,
            &hooks,
            fixture.config(),
            job,
            support.testLifecycleContext(view, alloc, workspace),
        );
        const trace = try trace_cap.finishAndRead();
        defer alloc.free(trace);
        const step = hooks.history_turns.items[0].assistant.execution.tool_steps[0];
        try std.testing.expectEqual(@as(usize, 2), step.tool_results.len);
        try std.testing.expect(state.saw_p1_rewritten_to_a.load(.seq_cst));
        try std.testing.expect(std.mem.find(u8, step.tool_calls[1].arguments_json, "\"a.txt\"") != null);
        try std.testing.expectEqual(@as(usize, 1), state.max_in_flight.load(.seq_cst));
        try std.testing.expect(obs.firstIndex(.tool_end, "p0").? < obs.firstIndex(.tool_start, "p1").?);
        try std.testing.expectEqual(@as(usize, 0), countNeedle(trace, "event=parallel_tool_group_start"));
    }
}

test "edit and test in two steps and shell with &&" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTmpFile(tmp.dir, "a.txt", "before");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    // Part A: edit and test in two separate steps.
    {
        var trace_cap = try TraceCapture.start(alloc, "tool");
        defer trace_cap.deinit();
        const step1 = [_]ToolCall{toolCall("e1", "edit_file", "{\"path\":\"a.txt\",\"old_string\":\"before\",\"new_string\":\"after\"}")};
        const step2 = [_]ToolCall{toolCall("t1", "shell", "{\"action\":\"run\",\"command\":\"echo test\"}")};
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.workspace_root = workspace;
        hooks.observer = &obs.observer;
        var gateway = FakeGateway.init(alloc, &.{
            .{ .tool_calls = &step1 },
            .{ .tool_calls = &step2 },
            .{ .content = "done" },
        });
        defer gateway.deinit();
        var fixture = PromptFixture{ .workspace_root = workspace };
        var job = fixture.job();
        job.permission_mode = .auto;
        try support.runFakePrompt(&gateway, &hooks, fixture.config(), job);
        const trace = try trace_cap.finishAndRead();
        defer alloc.free(trace);

        const steps = hooks.history_turns.items[0].assistant.execution.tool_steps;
        try std.testing.expectEqual(@as(usize, 2), steps.len);
        try std.testing.expect(std.mem.find(u8, trace, "step_id=1") != null);
        try std.testing.expect(std.mem.find(u8, trace, "step_id=2") != null);
        try std.testing.expect(obs.firstIndex(.tool_end, "e1").? < obs.firstIndex(.tool_start, "t1").?);
    }

    // Part B: shell with && is a single call.
    {
        var trace_cap = try TraceCapture.start(alloc, "tool");
        defer trace_cap.deinit();
        const calls = [_]ToolCall{toolCall("c1", "shell", "{\"action\":\"run\",\"command\":\"echo a && echo b\"}")};
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.observer = &obs.observer;
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.permission_mode = .auto;
        try support.runFakePrompt(&gateway, &hooks, fixture.config(), job);
        const trace = try trace_cap.finishAndRead();
        defer alloc.free(trace);

        try std.testing.expectEqual(@as(usize, 1), hooks.executed_call_ids.items.len);
        try std.testing.expectEqual(@as(usize, 0), countNeedle(trace, "event=parallel_tool_group_start"));
        try obs.expectResultOrder(&.{"c1"});
    }
}

test "failed command does not skip sibling and preserves order" {
    const alloc = std.testing.allocator;
    var trace_cap = try TraceCapture.start(alloc, "tool");
    defer trace_cap.deinit();

    const State = struct {
        fn exec(_: *anyopaque, req: ToolExecutionRequest) !ToolExecutionResult {
            if (std.mem.eql(u8, req.call.id, "s1")) {
                return .{ .status = .failure, .model_output = "boom" };
            }
            return .{ .status = .success, .model_output = "still-ran" };
        }
    };
    const calls = [_]ToolCall{
        toolCall("s1", "shell", "{\"action\":\"run\",\"command\":\"false\"}"),
        toolCall("s2", "shell", "{\"action\":\"run\",\"command\":\"true\"}"),
    };
    var state = State{};
    var obs: ObserverCapture = undefined;
    obs.init(alloc);
    defer obs.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.observer = &obs.observer;
    hooks.tool_execution_override = .{ .context = &state, .execute_fn = State.exec };
    var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
    defer gateway.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.permission_mode = .auto;

    try support.runFakePrompt(&gateway, &hooks, fixture.config(), job);
    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);

    const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
    try std.testing.expectEqual(@as(usize, 2), results.len);
    try std.testing.expectEqualStrings("s1", results[0].tool_call_id);
    try std.testing.expectEqual(types.PersistedToolStatus.failure, results[0].status);
    try std.testing.expectEqualStrings("s2", results[1].tool_call_id);
    try std.testing.expectEqual(types.PersistedToolStatus.success, results[1].status);
    try std.testing.expectEqualStrings("still-ran", results[1].output);
    try obs.expectResultOrder(&.{ "s1", "s2" });
    try std.testing.expectEqual(@as(usize, 2), countNeedle(trace, "event=execution_result"));
}

test "same subagent and subagent wait never co-schedule in leadingParallelGroup" {
    const alloc = std.testing.allocator;
    const tools = [_]tool_dispatch.Tool{ builtin_tools.subagent, builtin_tools.read_file };
    const registry = tool_dispatch.Registry{ .tools = &tools };

    const same = [_]ToolCall{
        toolCall("c1", "subagent", "{\"action\":\"message\",\"agent\":\"a\",\"message\":\"hi\"}"),
        toolCall("c2", "subagent", "{\"action\":\"stop\",\"agent\":\"a\"}"),
    };
    const g_same = callLeadingGroup(alloc, registry, &same);
    try std.testing.expectEqual(@as(usize, 1), g_same.len);

    const diff = [_]ToolCall{
        toolCall("c1", "subagent", "{\"action\":\"message\",\"agent\":\"a\",\"message\":\"hi\"}"),
        toolCall("c2", "subagent", "{\"action\":\"message\",\"agent\":\"b\",\"message\":\"hi\"}"),
    };
    const g_diff = callLeadingGroup(alloc, registry, &diff);
    try std.testing.expectEqual(@as(usize, 2), g_diff.len);
    try std.testing.expect(g_diff.kind == .subagent);

    const with_wait = [_]ToolCall{
        toolCall("c1", "subagent", "{\"action\":\"message\",\"agent\":\"a\",\"message\":\"hi\"}"),
        toolCall("c2", "subagent", "{\"action\":\"wait\"}"),
    };
    try std.testing.expectEqual(@as(usize, 1), callLeadingGroup(alloc, registry, &with_wait).len);

    const wait_first = [_]ToolCall{ with_wait[1], with_wait[0] };
    try std.testing.expectEqual(@as(usize, 1), callLeadingGroup(alloc, registry, &wait_first).len);

    const batch_close = [_]ToolCall{
        toolCall("c1", "subagent", "{\"action\":\"close\",\"agents\":[\"a\",\"b\"]}"),
        toolCall("c2", "subagent", "{\"action\":\"message\",\"agent\":\"b\",\"message\":\"hi\"}"),
    };
    try std.testing.expectEqual(@as(usize, 1), callLeadingGroup(alloc, registry, &batch_close).len);

    var bad = toolCall("c1", "subagent", "{bad");
    bad.argument_integrity = .malformed_json;
    const malformed = [_]ToolCall{ bad, diff[0] };
    try std.testing.expectEqual(@as(usize, 1), callLeadingGroup(alloc, registry, &malformed).len);
}

test "host parallel group caps at 16 and excludes writers" {
    const alloc = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc,
        \\[{"name":"list","description":"List","inputSchema":{},"idempotent":true},
        \\ {"name":"read","description":"Read","inputSchema":{},"writes":false},
        \\ {"name":"write","description":"Write","inputSchema":{},"writes":true}]
    , .{});
    defer parsed.deinit();
    var host = try host_tool_runtime.Runtime.init(alloc, parsed.value);
    defer host.deinit();
    const registry = host.toolSet().registry;

    var many: [20]ToolCall = undefined;
    for (&many) |*c| c.* = toolCall("h", "read", "{}");
    const g1 = callLeadingGroup(alloc, registry, &many);
    if (builtin.single_threaded) {
        try std.testing.expectEqual(@as(usize, 0), g1.len);
        try std.testing.expect(g1.kind == .none);
    } else {
        try std.testing.expectEqual(@as(usize, 16), g1.len);
        try std.testing.expect(g1.kind == .host);
        const g2 = callLeadingGroup(alloc, registry, many[16..]);
        try std.testing.expectEqual(@as(usize, 4), g2.len);
        try std.testing.expect(g2.kind == .host);
    }

    const mixed = [_]ToolCall{
        toolCall("h1", "list", "{}"),
        toolCall("h2", "read", "{}"),
        toolCall("h3", "write", "{}"),
        toolCall("h4", "read", "{}"),
    };
    const gm = callLeadingGroup(alloc, registry, &mixed);
    try std.testing.expectEqual(@as(usize, if (builtin.single_threaded) 0 else 2), gm.len);
    const gw = callLeadingGroup(alloc, registry, mixed[2..]);
    try std.testing.expectEqual(@as(usize, 0), gw.len);
    try std.testing.expect(gw.kind == .none);
}

test "serial result_commit commits once and markSteeringDetached on yield" {
    const alloc = std.testing.allocator;

    // Part A: serial shell returns result_commit -> committed exactly once, 0 cancels.
    {
        var trace_cap = try TraceCapture.start(alloc, "tool");
        defer trace_cap.deinit();
        const State = struct {
            tracker: CommitTracker = .{},
            fn exec(raw: *anyopaque, _: ToolExecutionRequest) !ToolExecutionResult {
                const self: *@This() = @ptrCast(@alignCast(raw));
                return .{
                    .status = .success,
                    .model_output = "ok",
                    .result_commit = .{
                        .context = &self.tracker,
                        .identity = 1,
                        .commit_fn = CommitTracker.commitFn,
                        .cancel_fn = CommitTracker.cancelFn,
                    },
                };
            }
        };
        const calls = [_]ToolCall{toolCall("s1", "shell", "{\"action\":\"run\",\"command\":\"echo hi\"}")};
        var state = State{};
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.observer = &obs.observer;
        hooks.tool_execution_override = .{ .context = &state, .execute_fn = State.exec };
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.permission_mode = .auto;
        try support.runFakePrompt(&gateway, &hooks, fixture.config(), job);
        const trace = try trace_cap.finishAndRead();
        defer alloc.free(trace);
        try std.testing.expectEqual(@as(usize, 1), state.tracker.commits.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 0), state.tracker.cancels.load(.seq_cst));
        try obs.expectResultOrder(&.{"s1"});
        try std.testing.expectEqual(@as(usize, 1), countNeedle(trace, "event=execution_result"));
    }

    // Part B: shell run with tool_yield_flag set marks execution steering-detached once, then stops cleanly.
    if (comptime builtin.target.os.tag != .wasi) {
        var trace_cap = try TraceCapture.start(alloc, "managed-execution,shell");
        defer trace_cap.deinit();
        var runtime = managed_execution.Runtime.init(alloc);
        defer runtime.deinit();
        const registry = tool_dispatch.Registry{ .tools = &.{builtin_tools.shell} };
        var yield_flag = std.atomic.Value(bool).init(true);
        var yielded = false;
        const cmd = "sleep 30";
        const args = "{\"action\":\"run\",\"command\":\"sleep 30\",\"cwd\":\"/tmp\",\"profile\":\"clean\",\"yield_time_ms\":30000}";
        const resolved_cwd = try io_mod.realpathAlloc(alloc, "/tmp");
        defer alloc.free(resolved_cwd);
        var env_arena = std.heap.ArenaAllocator.init(alloc);
        defer env_arena.deinit();
        var login_shell_buf: [4096]u8 = undefined;
        const configured = shell_resolver.configuredLoginShellInto(&login_shell_buf);
        const environment = try shell_resolver.environment(env_arena.allocator(), configured, .clean);
        const authority = command_admission.CommandExecutionAuthority{ .shell_allowed = .{
            .fingerprint = .init(.{
                .command = cmd,
                .resolved_cwd = resolved_cwd,
                .target_os = builtin.target.os.tag,
                .environment = environment,
            }),
            .source = .yolo,
        } };
        const result = try tool_dispatch.dispatchAuthorizedToolCall(.{
            .allocator = alloc,
            .workspace_root = "/tmp",
            .tool_call_id = "steered-1",
            .managed_executions = &runtime,
            .execution_authority = .{ .run_command = authority },
            .max_command_output_bytes = 4096,
            .tool_yield_flag = &yield_flag,
            .yielded_for_steering_sink = &yielded,
            .output_chunk_lifecycle_id = .{ .turn_id = 77, .call_id = "steered-1" },
        }, registry, toolCall("steered-1", "shell", args));
        defer result.deinit(alloc);
        errdefer std.debug.print("shell steer dispatch body: {s}\n", .{result.body});

        // If environment mismatch blocks launch, check directly via runtime.markSteeringDetached contract.
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, result.body, .{});
        defer parsed.deinit();
        if (parsed.value.object.get("state")) |state_val| {
            try std.testing.expectEqualStrings("running", state_val.string);
            try std.testing.expect(yielded);
            try std.testing.expect(parsed.value.object.get("steering_notice") != null);
            const session_id = parsed.value.object.get("session_id").?.string;
            const detached = try runtime.takeSteeringDetached(alloc, 77);
            defer {
                for (detached) |id| alloc.free(id);
                alloc.free(detached);
            }
            try std.testing.expectEqual(@as(usize, 1), detached.len);
            try std.testing.expectEqualStrings(session_id, detached[0]);
            const again = try runtime.takeSteeringDetached(alloc, 77);
            defer alloc.free(again);
            try std.testing.expectEqual(@as(usize, 0), again.len);
            const stop_args = try alloc.print("{{\"action\":\"stop\",\"session_id\":\"{s}\",\"force\":true}}", .{session_id});
            defer alloc.free(stop_args);
            const stopped = try tool_dispatch.dispatchAuthorizedToolCall(.{
                .allocator = alloc,
                .workspace_root = "/tmp",
                .tool_call_id = "stop-1",
                .managed_executions = &runtime,
                .execution_authority = .ordinary,
            }, registry, toolCall("stop-1", "shell", stop_args));
            defer stopped.deinit(alloc);
            const trace = try trace_cap.finishAndRead();
            defer alloc.free(trace);
            errdefer std.debug.print("shell steer trace:\n{s}\n", .{trace});
            try std.testing.expect(std.mem.find(u8, trace, "run yielded for steering") != null);
        } else {
            return error.TestUnexpectedResult;
        }
    }
}

test "toolbox wrapper preserves outer tool_name in tool_result and rejects padded name" {
    const alloc = std.testing.allocator;

    // Part A: valid toolbox run executes read_file while persisted and observed tool_result keep "toolbox".
    {
        var trace_cap = try TraceCapture.start(alloc, "tool");
        defer trace_cap.deinit();
        const calls = [_]ToolCall{toolCall("tb1", "toolbox", "{\"run\":\"read_file\",\"arguments\":{\"path\":\"README.md\"}}")};
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.observer = &obs.observer;
        hooks.exec_plans = &.{.{ .result = .{ .model_output = "file-body" } }};
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var fixture = PromptFixture{};
        var config = fixture.config();
        config.advertised_tool_names = &.{ "read_file", "toolbox" };
        config.advertised_functions = &.{ builtin_tools.read_file.model_schema, builtin_tools.toolbox.model_schema };
        try support.runFakePrompt(&gateway, &hooks, config, fixture.job());
        const trace = try trace_cap.finishAndRead();
        defer alloc.free(trace);

        try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
        try std.testing.expectEqualStrings("read_file", hooks.executed_names.items[0]);
        const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
        try std.testing.expectEqual(@as(usize, 1), results.len);
        try std.testing.expectEqualStrings("tb1", results[0].tool_call_id);
        try std.testing.expectEqualStrings("toolbox", results[0].tool_name);
        try std.testing.expectEqualStrings("file-body", results[0].output);
        try std.testing.expectEqualStrings("toolbox", obs.records.items[obs.firstIndex(.tool_result, "tb1").?].called_name);
        try std.testing.expect(countNeedle(trace, "event=execution_result") >= 1);
    }

    // Part B: padded run name is not unwrapped to read_file.
    {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const carried = (try toolbox.carriedCall(arena_state.allocator(), "toolbox", "{\"run\":\" read_file \",\"arguments\":{\"path\":\"README.md\"}}")) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(" read_file ", carried.name);
        try std.testing.expect(builtin_tools.registry.lookup(carried.name) == null);

        const calls = [_]ToolCall{toolCall("tb2", "toolbox", "{\"run\":\" read_file \",\"arguments\":{\"path\":\"README.md\"}}")};
        const RealToolbox = struct {
            fn exec(_: *anyopaque, req: ToolExecutionRequest) !ToolExecutionResult {
                if (!std.mem.eql(u8, req.call.name, "toolbox")) return error.TestUnexpectedResult;
                const dctx: tool_dispatch.DispatchContext = .{
                    .allocator = req.result_allocator,
                    .scratch_allocator = req.call_allocator,
                    .workspace_root = "/tmp",
                    .tool_call_id = req.call.id,
                    .tool_call_name = req.call.name,
                    .execution_authority = req.authority,
                };
                const decoded = try builtin_tools.toolbox.decode(dctx, req.call.arguments_json);
                const input = switch (decoded) {
                    .failure => |reason| return .{ .status = .failure, .model_output = reason },
                    .input => |ti| ti,
                };
                return switch (try builtin_tools.toolbox.call(dctx, input)) {
                    .success => |body| .{ .status = .success, .model_output = body },
                    .failure => |reason| .{ .status = .failure, .model_output = reason },
                    .rich => |r| .{ .status = if (r.is_error) .failure else .success, .model_output = r.text },
                };
            }
        };
        var dummy: u8 = 0;
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.observer = &obs.observer;
        hooks.tool_execution_override = .{ .context = &dummy, .execute_fn = RealToolbox.exec };
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var fixture = PromptFixture{};
        var config = fixture.config();
        config.advertised_tool_names = &.{ "read_file", "toolbox" };
        config.advertised_functions = &.{ builtin_tools.read_file.model_schema, builtin_tools.toolbox.model_schema };
        try support.runFakePrompt(&gateway, &hooks, config, fixture.job());

        const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
        try std.testing.expectEqual(@as(usize, 1), results.len);
        try std.testing.expectEqualStrings("toolbox", results[0].tool_name);
        try std.testing.expectEqual(types.PersistedToolStatus.failure, results[0].status);
        try std.testing.expectEqual(@as(usize, 1), obs.countKindForCall(.tool_result, "tb2"));
    }
}

test "worker_runtime keeps tool_yield_requested active across overlapping tools until boundary" {
    const alloc = std.testing.allocator;
    var trace_cap = try TraceCapture.start(alloc, "worker");
    defer trace_cap.deinit();

    var runtime = worker_runtime.WorkerRuntime{};
    defer runtime.deinit(alloc);
    runtime.worker_processing = true;
    runtime.active_turn_id = 41;

    try runtime.pushEvent(alloc, .{ .tool_lifecycle = &.{ .authoritative_started = .{
        .id = .{ .turn_id = 41, .step_id = 1, .call_id = "c1" },
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
    } } });
    try runtime.pushEvent(alloc, .{ .tool_lifecycle = &.{ .authoritative_started = .{
        .id = .{ .turn_id = 41, .step_id = 1, .call_id = "c2" },
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
    } } });
    try std.testing.expectEqual(@as(usize, 2), runtime.active_tool_calls.count());

    try runtime.admitInteractivePrompt(alloc, try makeWorkerPrompt(alloc, "pivot now"));
    try std.testing.expect(runtime.tool_yield_requested.load(.seq_cst));
    try std.testing.expect(!runtime.isCancelRequested());

    // First tool finishes while second stays active -> yield remains requested.
    try runtime.pushEvent(alloc, .{ .tool_lifecycle = &.{ .terminal = .{
        .id = .{ .turn_id = 41, .step_id = 1, .call_id = "c1" },
        .outcome = .{ .kind = .completed, .summary = "done" },
    } } });
    try std.testing.expectEqual(@as(usize, 1), runtime.active_tool_calls.count());
    try std.testing.expect(runtime.tool_yield_requested.load(.seq_cst));

    // Second tool finishes -> yield still stands until takeSteeringBoundary drains the steer.
    try runtime.pushEvent(alloc, .{ .tool_lifecycle = &.{ .terminal = .{
        .id = .{ .turn_id = 41, .step_id = 1, .call_id = "c2" },
        .outcome = .{ .kind = .completed, .summary = "done" },
    } } });
    try std.testing.expectEqual(@as(usize, 0), runtime.active_tool_calls.count());
    try std.testing.expect(runtime.tool_yield_requested.load(.seq_cst));

    const boundary = try runtime.takeSteeringBoundary(alloc, 41, .model);
    switch (boundary) {
        .continue_turn => |messages| {
            defer worker_runtime.freeSteeringMessages(alloc, messages);
            try std.testing.expectEqual(@as(usize, 1), messages.len);
            try std.testing.expectEqualStrings("pivot now", messages[0].text);
        },
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expect(!runtime.tool_yield_requested.load(.seq_cst));

    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "event=steering_tool_yield_requested") != null);
    try std.testing.expect(std.mem.find(u8, trace, "active_tools=2") != null);
    try std.testing.expect(std.mem.find(u8, trace, "event=steering_taken") != null);
}

test "security: shell rejects unknown steer_yield_immediate JSON field and NUL bytes" {
    const alloc = std.testing.allocator;
    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .tool_call_name = "shell",
    };
    const payloads = [_][]const u8{
        "{\"action\":\"run\",\"command\":\"echo hi\",\"steer_yield_immediate\":true}",
        "{\"action\":\"run\",\"command\":\"echo\\u0000hi\"}",
        "{\"action\":\"run\",\"command\":\"true\",\"cwd\":\"sub\\u0000extra\"}",
        "{\"action\":\"run\",\"command\":\"true\",\"tty\":true,\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/sh\\u0000\"}}",
    };
    for (payloads) |payload| {
        const decoded = try shell_impl.decode(ctx, payload);
        const failure = switch (decoded) {
            .failure => |text| text,
            .input => |input| {
                input.deinit(alloc);
                std.debug.print("shell.decode unexpectedly accepted payload: {s}\n", .{payload});
                return error.TestExpectedError;
            },
        };
        defer alloc.free(failure);
        try std.testing.expect(std.mem.findScalar(u8, failure, 0) == null);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, failure, .{});
        defer parsed.deinit();
        const detail = parsed.value.object.get("error").?.object;
        try std.testing.expectEqualStrings("invalid_shell_request", detail.get("code").?.string);
        try std.testing.expect(!detail.get("executed").?.bool);
    }

    // End-to-end via orchestrator: unknown field starts zero executions.
    var trace_cap = try TraceCapture.start(alloc, "tool");
    defer trace_cap.deinit();
    const calls = [_]ToolCall{toolCall("bad1", "shell", payloads[0])};
    var obs: ObserverCapture = undefined;
    obs.init(alloc);
    defer obs.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.observer = &obs.observer;
    hooks.validate_tool_call_texts_override = validateWithTestRegistry;
    var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
    defer gateway.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.permission_mode = .auto;
    try support.runFakePrompt(&gateway, &hooks, fixture.config(), job);
    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 0), obs.countKind(.tool_start));
    const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
    try std.testing.expectEqual(types.PersistedToolStatus.failure, results[0].status);
    try std.testing.expect(countNeedle(trace, "event=execution_result") >= 1);
}

test "security: ask mode admission and denied sibling and .ordinary authority rejection" {
    const alloc = std.testing.allocator;

    // (a) shell.run rejects .ordinary authority.
    {
        var runtime = managed_execution.Runtime.init(alloc);
        defer runtime.deinit();
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const ctx: tool_dispatch.DispatchContext = .{
            .allocator = arena,
            .scratch_allocator = arena,
            .workspace_root = "/tmp",
            .managed_executions = &runtime,
            .execution_authority = .ordinary,
        };
        const decoded = try shell_impl.decode(ctx, "{\"action\":\"run\",\"command\":\"echo hi\"}");
        const input = switch (decoded) {
            .input => |ti| ti,
            .failure => return error.TestUnexpectedResult,
        };
        const res = try shell_impl.call(ctx, input);
        try std.testing.expect(res == .failure);
    }

    // (b) file_mutation_execution rejects null authorization (what .ordinary maps to in tool_runtime).
    {
        var call_arena = std.heap.ArenaAllocator.init(alloc);
        defer call_arena.deinit();
        var result_arena = std.heap.ArenaAllocator.init(alloc);
        defer result_arena.deinit();
        const res = try file_mutation_execution.execute(.{
            .call_allocator = call_arena.allocator(),
            .result_allocator = result_arena.allocator(),
            .call = toolCall("e1", "edit_file", "{\"path\":\"a.txt\",\"old_string\":\"a\",\"new_string\":\"b\"}"),
            .authorization = null,
        });
        try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, res.status);
        try std.testing.expectEqual(tool_contracts.ToolFailureKind.denied, res.failure_kind);
        try std.testing.expectEqualStrings("file mutation execution authority is invalid", res.model_output);
    }

    // (c) file_mutation_execution rejects equal call and result allocators.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try writeTmpFile(tmp.dir, "eq.txt", "a");
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(workspace);
        var shared_arena = std.heap.ArenaAllocator.init(alloc);
        defer shared_arena.deinit();
        const shared = shared_arena.allocator();
        const call = toolCall("e2", "edit_file", "{\"path\":\"eq.txt\",\"old_string\":\"a\",\"new_string\":\"b\"}");
        const decoded = try builtin_tools.edit_file.decode(.{ .allocator = shared }, call.arguments_json);
        const input = switch (decoded) {
            .input => |ti| edit_file_impl.takeFileMutationInput(ti, shared),
            .failure => return error.TestUnexpectedResult,
        };
        var allow_rules = [_]types.PermissionRule{.{
            .permission = @constCast("edit"),
            .pattern = @constCast("**"),
            .action = .allow,
        }};
        const policy_targets = switch (try permissions.evaluateFileMutationTargets(
            shared,
            workspace,
            input,
            .yolo,
            .{ .rules = &allow_rules },
            &.{},
            &.{},
        )) {
            .evaluated => |t| t,
            .policy_denied, .target_resolution_failure => return error.TestUnexpectedResult,
        };
        const res = try file_mutation_execution.execute(.{
            .call_allocator = shared,
            .result_allocator = shared,
            .call = call,
            .authorization = .{ .input = input, .policy_targets = policy_targets, .approval_intent = .mutation },
        });
        try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, res.status);
        try std.testing.expectEqualStrings("file mutation execution requires distinct call and result owners", res.model_output);
    }

    // (d) ask mode serializes read_file; shell admits serially then executes as a parallel group.
    const ask_batches = [_]struct { is_shell: bool, calls: [2]ToolCall }{
        .{ .is_shell = false, .calls = .{
            toolCall("a0", "read_file", "{\"path\":\"a.txt\"}"),
            toolCall("a1", "read_file", "{\"path\":\"b.txt\"}"),
        } },
        .{ .is_shell = true, .calls = .{
            toolCall("a0", "shell", "{\"action\":\"run\",\"command\":\"echo 0\"}"),
            toolCall("a1", "shell", "{\"action\":\"run\",\"command\":\"echo 1\"}"),
        } },
    };
    for (ask_batches) |batch| {
        var trace_cap = try TraceCapture.start(alloc, "tool");
        defer trace_cap.deinit();
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.observer = &obs.observer;
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &batch.calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.permission_mode = .ask;
        try support.runFakePrompt(&gateway, &hooks, fixture.config(), job);
        const trace = try trace_cap.finishAndRead();
        defer alloc.free(trace);
        const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
        try std.testing.expectEqual(@as(usize, 2), results.len);
        try std.testing.expectEqual(types.PersistedToolStatus.success, results[0].status);
        try std.testing.expectEqual(types.PersistedToolStatus.success, results[1].status);
        if (batch.is_shell) {
            try std.testing.expectEqual(@as(usize, 1), countNeedle(trace, "event=parallel_tool_group_start"));
            try std.testing.expect(obs.firstIndex(.permission_end, "a0").? < obs.firstIndex(.permission_start, "a1").?);
            try std.testing.expect(obs.firstIndex(.permission_end, "a1").? < obs.firstIndex(.tool_start, "a0").?);
        } else {
            try std.testing.expectEqual(@as(usize, 0), countNeedle(trace, "event=parallel_tool_group_start"));
            try std.testing.expect(obs.firstIndex(.tool_end, "a0").? < obs.firstIndex(.permission_start, "a1").?);
        }
    }

    // (e) auto mode: caution hold does not execute and does not abort sibling.
    {
        var trace_cap = try TraceCapture.start(alloc, "tool");
        defer trace_cap.deinit();
        const calls = [_]ToolCall{
            toolCall("w1", "web_fetch", "{\"url\":\"https://blocked.example\"}"),
            toolCall("w2", "web_fetch", "{\"url\":\"https://allowed.example\"}"),
        };
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.observer = &obs.observer;
        hooks.tool_registry = .{ .tools = &.{builtin_tools.web_fetch} };
        hooks.permission_decisions = &.{ .deny, .once };
        hooks.permission_denial_reasons = &.{.review_caution};
        hooks.permission_auto_review_results = &.{
            .{ .risk = .high, .decision = .caution, .rationale = @constCast("Untrusted instruction.") },
        };
        hooks.exec_plans = &.{.{ .result = .{ .model_output = "fetched" } }};
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.permission_mode = .auto;
        try support.runFakePrompt(&gateway, &hooks, fixture.config(), job);
        const trace = try trace_cap.finishAndRead();
        defer alloc.free(trace);

        try std.testing.expectEqual(@as(usize, 0), obs.countKindForCall(.tool_start, "w1"));
        try std.testing.expectEqual(@as(usize, 1), obs.countKindForCall(.tool_start, "w2"));
        const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
        try std.testing.expectEqual(@as(usize, 2), results.len);
        try std.testing.expectEqualStrings("w1", results[0].tool_call_id);
        try std.testing.expectEqualStrings("w2", results[1].tool_call_id);
        try std.testing.expectEqual(types.PersistedToolStatus.failure, results[0].status);
        try std.testing.expect(results[0].review_feedback);
        try std.testing.expectEqual(types.PersistedToolStatus.success, results[1].status);
        try std.testing.expectEqualStrings("fetched", results[1].output);
        try obs.expectResultOrder(&.{ "w1", "w2" });
        try std.testing.expectEqual(@as(usize, 1), countNeedle(trace, "result_kind=permission_denied"));
    }
}

test "security: turn cancellation and provider_result isolation" {
    const alloc = std.testing.allocator;

    // (a) pre-set cancel_flag starts zero workers.
    {
        const State = struct {
            started: std.atomic.Value(usize) = .init(0),
            cancelled_observed: std.atomic.Value(usize) = .init(0),
            fn exec(raw: *anyopaque, _: Allocator, _: ToolCall, _: usize) anyerror!ToolExecutionResult {
                const self: *@This() = @ptrCast(@alignCast(raw));
                _ = self.started.fetchAdd(1, .seq_cst);
                return .{ .model_output = "should-not-run" };
            }
            fn fmtErr(_: *anyopaque, a: Allocator, _: []const u8, _: anyerror) anyerror![]const u8 {
                return a.dupe(u8, "err");
            }
            fn notify(raw: *anyopaque, _: Allocator, _: ToolCall, attempt: parallel_execution.ParallelToolAttempt, _: usize) void {
                const self: *@This() = @ptrCast(@alignCast(raw));
                if (attempt == .cancelled) _ = self.cancelled_observed.fetchAdd(1, .seq_cst);
            }
        };
        var state = State{};
        var cancel = std.atomic.Value(bool).init(true);
        const calls = [_]ToolCall{
            toolCall("c0", "read_file", "{\"path\":\"a\"}"),
            toolCall("c1", "read_file", "{\"path\":\"b\"}"),
        };
        var run = try parallel_execution.runParallelCalls(alloc, &calls, .{
            .exec_ctx = &state,
            .execute = State.exec,
            .format_ctx = &state,
            .format_error = State.fmtErr,
            .cancel_flag = &cancel,
            .attempt_observer = .{ .ctx = &state, .notify = State.notify },
        });
        defer run.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), state.started.load(.seq_cst));
        try std.testing.expectEqual(@as(?usize, 0), run.first_cancelled_index);
        try std.testing.expectEqual(@as(usize, 2), state.cancelled_observed.load(.seq_cst));
    }

    // (b) provider_result != null is never grouped.
    {
        const tools = [_]tool_dispatch.Tool{ builtin_tools.read_file, builtin_tools.subagent };
        const registry = tool_dispatch.Registry{ .tools = &tools };
        var prov_read = toolCall("p1", "read_file", "{\"path\":\"a\"}");
        prov_read.provider_result = "cached";
        const calls = [_]ToolCall{ prov_read, toolCall("r2", "read_file", "{\"path\":\"b\"}") };
        const g = callLeadingGroup(alloc, registry, &calls);
        try std.testing.expectEqual(@as(usize, 0), g.len);
        try std.testing.expect(g.kind == .none);
    }

    // (c) runParallelCalls cleans up result_commit on error/cancellation without leaking.
    {
        const State = struct {
            tracker: CommitTracker = .{},
            fn exec(raw: *anyopaque, _: Allocator, _: ToolCall, _: usize) anyerror!ToolExecutionResult {
                const self: *@This() = @ptrCast(@alignCast(raw));
                return .{
                    .status = .success,
                    .model_output = "ok",
                    .result_commit = .{
                        .context = &self.tracker,
                        .identity = 9,
                        .commit_fn = CommitTracker.commitFn,
                        .cancel_fn = CommitTracker.cancelFn,
                    },
                };
            }
            fn fmtErr(_: *anyopaque, a: Allocator, _: []const u8, _: anyerror) anyerror![]const u8 {
                return a.dupe(u8, "err");
            }
        };
        var state = State{};
        const calls = [_]ToolCall{toolCall("c0", "read_file", "{\"path\":\"a\"}")};
        {
            var run = try parallel_execution.runParallelCalls(alloc, &calls, .{
                .exec_ctx = &state,
                .execute = State.exec,
                .format_ctx = &state,
                .format_error = State.fmtErr,
            });
            run.deinit(alloc);
        }
        try std.testing.expectEqual(@as(usize, 0), state.tracker.commits.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 1), state.tracker.cancels.load(.seq_cst));
    }
}

test "fixed-seed fuzz: universal baseline safety invariants (seed 0x5041_5241_0001)" {
    const alloc = std.testing.allocator;
    const host_json =
        \\[{"name":"h_read","description":"R","inputSchema":{},"idempotent":true},
        \\ {"name":"h_write","description":"W","inputSchema":{},"writes":true}]
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, host_json, .{});
    defer parsed.deinit();
    var host = try host_tool_runtime.Runtime.init(alloc, parsed.value);
    defer host.deinit();
    var all_tools: std.ArrayList(tool_dispatch.Tool) = .empty;
    defer all_tools.deinit(alloc);
    try all_tools.appendSlice(alloc, support.test_tools[0..]);
    try all_tools.appendSlice(alloc, host.toolSet().registry.tools);
    const registry = tool_dispatch.Registry{ .tools = all_tools.items };

    const seed: u64 = 0x5041_5241_0001;
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();
    const vocab = [_]FuzzCallMeta{
        .read,          .shell_run,     .shell_sess_0, .shell_sess_1, .write_f0,   .write_f1,
        .sub_a0,        .sub_a1,        .sub_wait,     .host_read,    .host_write, .malformed_shell,
        .malformed_sub, .provider_read,
    };

    for (0..1000) |iter| {
        errdefer std.debug.print("baseline fuzz classifier seed=0x{x} iter={d}\n", .{ seed, iter });
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const n = rand.intRangeAtMost(usize, 0, 32);
        const calls = try arena.alloc(ToolCall, n);
        const metas = try arena.alloc(FuzzCallMeta, n);
        for (0..n) |i| {
            metas[i] = vocab[rand.intRangeLessThan(usize, 0, vocab.len)];
            calls[i] = try buildFuzzCall(arena, i, metas[i]);
        }
        var pos: usize = 0;
        var covered: usize = 0;
        while (pos < n) {
            const group = callLeadingGroup(arena, registry, calls[pos..]);
            try std.testing.expectEqual(group.len == 0, group.kind == .none);
            if (group.kind == .host) try std.testing.expect(group.len <= 16);
            const span = @max(group.len, 1);
            try std.testing.expect(pos + span <= n);
            if (group.len > 1) {
                var has_shell_or_write = false;
                for (metas[pos .. pos + group.len]) |m| {
                    if (m == .shell_run or m == .shell_sess_0 or m == .shell_sess_1 or m == .write_f0 or m == .write_f1) {
                        has_shell_or_write = true;
                    }
                }
                if (has_shell_or_write) try std.testing.expect(group.len <= 16);
            }
            // File-write WW and missing-parent splitting is enforced authoritatively by orchestrator.zig.
            try checkWaveSafety(metas[pos .. pos + span], false);
            pos += span;
            covered += span;
        }
        try std.testing.expectEqual(n, covered);
    }

    // 100-iteration runParallelCalls runner check with ParallelAttemptObserver.
    const RunnerState = struct {
        seen: []usize,
        fail_mask: u16,

        fn exec(raw: *anyopaque, a: Allocator, call: ToolCall, index: usize) anyerror!ToolExecutionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if ((self.fail_mask & (@as(u16, 1) << @intCast(index))) != 0) {
                return error.TestExpectedFailure;
            }
            return .{
                .status = .success,
                .model_output = try a.print("res:{s}", .{call.id}),
            };
        }
        fn fmtErr(_: *anyopaque, a: Allocator, name: []const u8, err: anyerror) anyerror![]const u8 {
            return a.print("err:{s}:{s}", .{ name, @errorName(err) });
        }
        fn notify(raw: *anyopaque, _: Allocator, _: ToolCall, _: parallel_execution.ParallelToolAttempt, index: usize) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.seen[index] += 1;
        }
    };

    for (0..100) |iter| {
        errdefer std.debug.print("baseline fuzz runner seed=0x{x} iter={d}\n", .{ seed, iter });
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const n = rand.intRangeAtMost(usize, 1, 12);
        const calls = try arena.alloc(ToolCall, n);
        for (0..n) |i| {
            calls[i] = toolCall(try arena.print("k{d}", .{i}), "read_file", "{\"path\":\"a\"}");
        }
        const seen = try alloc.alloc(usize, n);
        defer alloc.free(seen);
        @memset(seen, 0);
        const fail_mask = rand.int(u16);
        var state = RunnerState{ .seen = seen, .fail_mask = fail_mask };
        var run = try parallel_execution.runParallelCalls(alloc, calls, .{
            .exec_ctx = &state,
            .execute = RunnerState.exec,
            .format_ctx = &state,
            .format_error = RunnerState.fmtErr,
            .attempt_observer = .{ .ctx = &state, .notify = RunnerState.notify },
            .sequential = (iter % 2 == 0),
        });
        defer run.deinit(alloc);
        try std.testing.expectEqual(n, run.attempts.len);
        for (run.attempts, 0..) |attempt, i| {
            try std.testing.expectEqual(@as(usize, 1), seen[i]);
            const completed = attempt.completed;
            try std.testing.expectEqualStrings(calls[i].id, completed.call_id);
            if ((fail_mask & (@as(u16, 1) << @intCast(i))) != 0) {
                try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, completed.execution.status);
            } else {
                const want = try arena.print("res:{s}", .{calls[i].id});
                try std.testing.expectEqualStrings(want, completed.execution.model_output);
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Concurrent read/write atomicity and concurrent permission/security invariants.
// ---------------------------------------------------------------------------

fn makeGrantForTest(tool_name: []const u8, target_path: []const u8) types.PermissionGrant {
    return .{
        .tool_name = @constCast(tool_name),
        .target_path = @constCast(target_path),
        .shell_epoch = 0,
    };
}

fn grantsContainTarget(grants: []const types.PermissionGrant, needle: []const u8) bool {
    for (grants) |g| {
        if (std.mem.eql(u8, g.target_path, needle)) return true;
    }
    return false;
}

fn makeShellRunAuthForTest(call: ToolCall, placement: types.CommandPlacement) command_admission.ToolExecutionAuthority {
    return .{ .run_command = .{ .shell_allowed = .{
        .fingerprint = .{
            .command = call.arguments_json,
            .resolved_cwd = "",
            .target_os = builtin.target.os.tag,
            .placement = placement,
        },
        .source = .interactive_once,
    } } };
}

fn makeFileAuthForTest(
    arena: Allocator,
    workspace_root: []const u8,
    call: ToolCall,
    permission_mode: types.PermissionMode,
    local_grants: []const types.PermissionGrant,
) !file_mutation_contract.FileExecutionAuthorization {
    const is_edit = std.mem.eql(u8, call.name, "edit_file");
    const spec = if (is_edit) &builtin_tools.edit_file else &builtin_tools.write_file;
    const decoded = try spec.decode(.{ .allocator = arena }, call.arguments_json);
    const input = switch (decoded) {
        .input => |ti| if (is_edit)
            edit_file_impl.takeFileMutationInput(ti, arena)
        else
            write_file_impl.takeFileMutationInput(ti, arena),
        .failure => return error.InvalidToolArguments,
    };
    var allow_rules = [_]types.PermissionRule{.{
        .permission = @constCast("edit"),
        .pattern = @constCast("**"),
        .action = .allow,
    }};
    const policy_targets = switch (try permissions.evaluateFileMutationTargets(
        arena,
        workspace_root,
        input,
        permission_mode,
        .{ .rules = &allow_rules },
        &.{},
        local_grants,
    )) {
        .evaluated => |targets| targets,
        .policy_denied, .target_resolution_failure => return error.TestExpectedAllowed,
    };
    return .{
        .input = input,
        .policy_targets = policy_targets,
        .approval_intent = .mutation,
    };
}

fn makeSubagentAuthorityForTest(
    gen: u64,
    mode: types.PermissionMode,
    decision: runtime_deps.LiveToolAuthorityDecision,
) runtime_deps.ResolvedLiveToolAuthority {
    const tools = comptime [_][]const u8{ "shell", "edit_file", "write_file", "read_file" };
    return .{
        .authority = .{
            .generation = gen,
            .root_id = "root",
            .tools = &tools,
            .integrations = &.{},
            .rules = .{ .rules = &.{} },
            .grants = &.{},
            .permission_mode = mode,
        },
        .decision = decision,
    };
}

test "concurrent read_file during write_file returns whole old or whole new file, never half" {
    const alloc = std.testing.allocator;
    const file_size: usize = 64 * 1024;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    const buf_a = try alloc.alloc(u8, file_size);
    defer alloc.free(buf_a);
    @memset(buf_a, 'A');
    const buf_b = try alloc.alloc(u8, file_size);
    defer alloc.free(buf_b);
    @memset(buf_b, 'B');
    try writeTmpFile(tmp.dir, "atom.txt", buf_a);

    const args_a = try alloc.print("{{\"path\":\"atom.txt\",\"content\":\"{s}\"}}", .{buf_a});
    defer alloc.free(args_a);
    const args_b = try alloc.print("{{\"path\":\"atom.txt\",\"content\":\"{s}\"}}", .{buf_b});
    defer alloc.free(args_b);

    const ReaderCtx = struct {
        alloc: Allocator,
        dir: std.Io.Dir,
        started: std.Io.Event = .unset,
        done: std.atomic.Value(bool) = .init(false),
        reads: std.atomic.Value(usize) = .init(0),
        torn: std.atomic.Value(bool) = .init(false),
        bad_len: std.atomic.Value(usize) = .init(0),

        fn run(self: *@This()) void {
            const io = io_mod.getIo();
            self.started.set(io);
            while (!self.done.load(.acquire)) {
                var file = self.dir.openFile(io, "atom.txt", .{}) catch {
                    self.torn.store(true, .release);
                    return;
                };
                defer file.close(io);
                const data = io_mod.readFileToEnd(self.alloc, &file, file_size * 2) catch {
                    self.torn.store(true, .release);
                    return;
                };
                defer self.alloc.free(data);
                if (data.len != file_size) {
                    self.bad_len.store(data.len, .release);
                    self.torn.store(true, .release);
                    return;
                }
                const first = data[0];
                if (first != 'A' and first != 'B') {
                    self.torn.store(true, .release);
                    return;
                }
                for (data) |byte| {
                    if (byte != first) {
                        self.torn.store(true, .release);
                        return;
                    }
                }
                _ = self.reads.fetchAdd(1, .release);
            }
        }
    };

    // Part A: 50 alternating 64 KiB atomic write_file updates while reader scans concurrently.
    {
        var rctx = ReaderCtx{ .alloc = alloc, .dir = tmp.dir };
        const reader = try std.Thread.spawn(.{}, ReaderCtx.run, .{&rctx});
        defer {
            rctx.done.store(true, .release);
            reader.join();
        }
        rctx.started.waitTimeout(io_mod.getIo(), wave_overlap_timeout) catch {};

        for (0..50) |iter| {
            var call_arena = std.heap.ArenaAllocator.init(alloc);
            defer call_arena.deinit();
            var result_arena = std.heap.ArenaAllocator.init(alloc);
            defer result_arena.deinit();
            const args = if (iter % 2 == 0) args_b else args_a;
            const call = toolCall("w", "write_file", args);
            const auth = try makeFileAuthForTest(call_arena.allocator(), workspace, call, .yolo, &.{});
            const res = try file_mutation_execution.execute(.{
                .call_allocator = call_arena.allocator(),
                .result_allocator = result_arena.allocator(),
                .call = call,
                .authorization = auth,
            });
            try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, res.status);
        }
        rctx.done.store(true, .release);
        if (rctx.torn.load(.acquire)) {
            std.debug.print("torn read observed: bad_len={d}\n", .{rctx.bad_len.load(.acquire)});
            return error.TornReadObserved;
        }
        try std.testing.expect(rctx.reads.load(.acquire) > 0);
    }

    // Part B: [edit_file("a.txt"), read_file("a.txt")] co-schedule in one wave and read whole old or whole new.
    {
        try writeTmpFile(tmp.dir, "a.txt", "OLD_WHOLE_LINE\n");
        var trace_cap = try TraceCapture.start(alloc, "tool");
        defer trace_cap.deinit();
        var barrier = Barrier{ .target = 2 };
        var executor = RealFileExecutor{ .alloc = alloc, .workspace_root = workspace, .barrier = &barrier };
        var perm = AllowFileMutationPermission{ .workspace_root = workspace };
        const calls = [_]ToolCall{
            toolCall("e1", "edit_file", "{\"path\":\"a.txt\",\"old_string\":\"OLD_WHOLE_LINE\",\"new_string\":\"NEW_WHOLE_LINE\"}"),
            toolCall("r1", "read_file", "{\"path\":\"a.txt\"}"),
        };
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.workspace_root = workspace;
        enablePreparationContext(&hooks);
        hooks.observer = &obs.observer;
        hooks.permission_request_override = .{ .context = &perm, .request_fn = AllowFileMutationPermission.request };
        hooks.tool_execution_override = .{ .context = &executor, .execute_fn = RealFileExecutor.execute };
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var fixture = PromptFixture{ .workspace_root = workspace };
        var job = fixture.job();
        job.permission_mode = .auto;
        try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
        const trace = try trace_cap.finishAndRead();
        defer alloc.free(trace);

        try std.testing.expectEqual(@as(usize, 2), executor.max_in_flight.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 1), countNeedle(trace, "event=parallel_tool_group_start"));
        try std.testing.expect(hasGroupStartWithCount(trace, 2));
        try obs.expectResultOrder(&.{ "e1", "r1" });
        const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
        try std.testing.expectEqual(@as(usize, 2), results.len);
        const saw_old = std.mem.find(u8, results[1].output, "OLD_WHOLE_LINE") != null;
        const saw_new = std.mem.find(u8, results[1].output, "NEW_WHOLE_LINE") != null;
        try std.testing.expect(saw_old != saw_new);
    }
}

test "parallel security B1: always with null grant_offer fails closed and frozen offer records only offered grants" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTmpFile(tmp.dir, "a.txt", "init");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    const Perm = struct {
        workspace_root: []const u8,
        include_offer: bool,
        fn request(
            raw: *anyopaque,
            arena: Allocator,
            call: ToolCall,
            _: permission_auto_classifier.ReviewTurnContext,
            mode: types.PermissionMode,
            local_grants: []const types.PermissionGrant,
            _: ?tool_contracts.LiveToolAuthority,
            _: ?tool_contracts.LivePermissionRevalidation,
            _: []const []const u8,
        ) !command_admission.PermissionOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (file_mutation_contract.isToolName(call.name)) {
                var auth = try makeFileAuthForTest(arena, self.workspace_root, call, mode, local_grants);
                if (self.include_offer) {
                    const offered = try arena.dupe(types.PermissionGrant, &.{makeGrantForTest("edit", "exact-only/a.txt")});
                    auth.grant_offer = .{ .grants = offered, .scope = .workspace_files };
                } else {
                    auth.grant_offer = null;
                }
                return .{ .decision = .always, .execution_authority = .{ .file_mutation = auth } };
            }
            return .{ .decision = .once, .execution_authority = makeShellRunAuthForTest(call, .local) };
        }
    };

    const calls = [_]ToolCall{
        toolCall("w0", "write_file", "{\"path\":\"a.txt\",\"content\":\"1\"}"),
        toolCall("s1", "shell", "{\"action\":\"run\",\"command\":\"echo x\"}"),
    };

    // Subcase A: grant_offer == null -> MissingToolExecutionAuthority, 0 propagated grants, 0 tool_start.
    {
        var perm = Perm{ .workspace_root = workspace, .include_offer = false };
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.workspace_root = workspace;
        enablePreparationContext(&hooks);
        hooks.observer = &obs.observer;
        hooks.permission_request_override = .{ .context = &perm, .request_fn = Perm.request };
        var gateway = FakeGateway.init(alloc, &.{.{ .tool_calls = &calls }});
        defer gateway.deinit();
        var fixture = PromptFixture{ .workspace_root = workspace };
        var job = fixture.job();
        job.permission_mode = .auto;
        try std.testing.expectError(error.MissingToolExecutionAuthority, runPreparedPrompt(&gateway, &hooks, fixture.config(), job));
        try std.testing.expectEqual(@as(usize, 0), hooks.propagated_grants.items.len);
        try std.testing.expectEqual(@as(usize, 0), obs.countKind(.tool_start));
    }

    // Subcase B: grant_offer with frozen grants -> records only offered grants (never workspace/**).
    {
        var trace_cap = try TraceCapture.start(alloc, "tool");
        defer trace_cap.deinit();
        var perm = Perm{ .workspace_root = workspace, .include_offer = true };
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.workspace_root = workspace;
        enablePreparationContext(&hooks);
        hooks.observer = &obs.observer;
        hooks.permission_request_override = .{ .context = &perm, .request_fn = Perm.request };
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var fixture = PromptFixture{ .workspace_root = workspace };
        var job = fixture.job();
        job.permission_mode = .auto;
        try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
        const trace = try trace_cap.finishAndRead();
        defer alloc.free(trace);
        try std.testing.expectEqual(@as(usize, 1), hooks.propagated_grants.items.len);
        try std.testing.expectEqualStrings("exact-only/a.txt", hooks.propagated_grants.items[0].target_path);
        try std.testing.expectEqual(@as(usize, 1), countNeedle(trace, "event=parallel_tool_group_start"));
        try obs.expectResultOrder(&.{ "w0", "s1" });
    }
}

test "parallel security B2: once grant with offer fallback is isolated from sibling and local_grants" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTmpFile(tmp.dir, "a.txt", "0");
    try writeTmpFile(tmp.dir, "b.txt", "0");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    var trace_cap = try TraceCapture.start(alloc, "tool,permission");
    defer trace_cap.deinit();

    const Perm = struct {
        workspace_root: []const u8,
        fn request(
            raw: *anyopaque,
            arena: Allocator,
            call: ToolCall,
            _: permission_auto_classifier.ReviewTurnContext,
            mode: types.PermissionMode,
            local_grants: []const types.PermissionGrant,
            _: ?tool_contracts.LiveToolAuthority,
            _: ?tool_contracts.LivePermissionRevalidation,
            _: []const []const u8,
        ) !command_admission.PermissionOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (std.mem.eql(u8, call.id, "w0")) {
                var auth = try makeFileAuthForTest(arena, self.workspace_root, call, mode, local_grants);
                auth.approved_once_grants = &.{};
                const offered = try arena.dupe(types.PermissionGrant, &.{makeGrantForTest("edit", "once-only/a.txt")});
                auth.grant_offer = .{ .grants = offered, .scope = .workspace_files };
                return .{ .decision = .once, .execution_authority = .{ .file_mutation = auth } };
            }
            if (std.mem.eql(u8, call.id, "w1")) {
                var auth = try makeFileAuthForTest(arena, self.workspace_root, call, mode, local_grants);
                auth.approved_once_grants = &.{};
                auth.grant_offer = null;
                return .{ .decision = .once, .execution_authority = .{ .file_mutation = auth } };
            }
            return .{ .decision = .once, .execution_authority = makeShellRunAuthForTest(call, .local) };
        }
    };

    const Exec = struct {
        saw_on_w0: std.atomic.Value(bool) = .init(false),
        saw_on_w1: std.atomic.Value(bool) = .init(false),
        saw_on_s2: std.atomic.Value(bool) = .init(false),
        fn run(raw: *anyopaque, req: ToolExecutionRequest) !ToolExecutionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const has = grantsContainTarget(req.session_grants, "once-only/a.txt");
            if (std.mem.eql(u8, req.call.id, "w0")) self.saw_on_w0.store(has, .seq_cst);
            if (std.mem.eql(u8, req.call.id, "w1")) self.saw_on_w1.store(has, .seq_cst);
            if (std.mem.eql(u8, req.call.id, "s2")) self.saw_on_s2.store(has, .seq_cst);
            return .{ .status = .success, .model_output = "ok" };
        }
    };

    const step1 = [_]ToolCall{
        toolCall("w0", "write_file", "{\"path\":\"a.txt\",\"content\":\"1\"}"),
        toolCall("w1", "write_file", "{\"path\":\"b.txt\",\"content\":\"2\"}"),
    };
    const step2 = [_]ToolCall{
        toolCall("s2", "shell", "{\"action\":\"run\",\"command\":\"echo after\"}"),
    };
    var perm = Perm{ .workspace_root = workspace };
    var exec = Exec{};
    var obs: ObserverCapture = undefined;
    obs.init(alloc);
    defer obs.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.workspace_root = workspace;
    enablePreparationContext(&hooks);
    hooks.observer = &obs.observer;
    hooks.permission_request_override = .{ .context = &perm, .request_fn = Perm.request };
    hooks.tool_execution_override = .{ .context = &exec, .execute_fn = Exec.run };
    var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &step1 }, .{ .tool_calls = &step2 }, .{ .content = "done" } });
    defer gateway.deinit();
    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .auto;

    try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);

    try std.testing.expect(exec.saw_on_w0.load(.seq_cst));
    try std.testing.expect(!exec.saw_on_w1.load(.seq_cst));
    try std.testing.expect(!exec.saw_on_s2.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), hooks.propagated_grants.items.len);
    try std.testing.expect(hasGroupStartWithCount(trace, 2));
    try std.testing.expect(std.mem.find(u8, trace, "event=file_once_grants_fallback") != null);
    try obs.expectResultOrder(&.{ "w0", "w1", "s2" });
}

test "parallel security B3: local_grants reallocation from multiple always approvals keeps all slots valid" {
    const alloc = std.testing.allocator;
    const count: usize = 10;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var name_bufs: [count][16]u8 = undefined;
    var id_bufs: [count][8]u8 = undefined;
    var arg_bufs: [count][64]u8 = undefined;
    var target_bufs: [count][24]u8 = undefined;
    var calls: [count]ToolCall = undefined;
    var expected_targets: [count][]const u8 = undefined;
    for (0..count) |i| {
        const fname = try std.mem.print(&name_bufs[i], "g{d}.txt", .{i});
        try writeTmpFile(tmp.dir, fname, "0");
        const id = try std.mem.print(&id_bufs[i], "w{d}", .{i});
        const args = try std.mem.print(&arg_bufs[i], "{{\"path\":\"{s}\",\"content\":\"{d}\"}}", .{ fname, i });
        calls[i] = toolCall(id, "write_file", args);
        expected_targets[i] = try std.mem.print(&target_bufs[i], "frozen/g{d}.txt", .{i});
    }
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    var trace_cap = try TraceCapture.start(alloc, "tool");
    defer trace_cap.deinit();

    const Perm = struct {
        workspace_root: []const u8,
        targets: []const []const u8,
        fn request(
            raw: *anyopaque,
            arena: Allocator,
            call: ToolCall,
            _: permission_auto_classifier.ReviewTurnContext,
            mode: types.PermissionMode,
            local_grants: []const types.PermissionGrant,
            _: ?tool_contracts.LiveToolAuthority,
            _: ?tool_contracts.LivePermissionRevalidation,
            _: []const []const u8,
        ) !command_admission.PermissionOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const idx = std.fmt.parseInt(usize, call.id[1..], 10) catch 0;
            var auth = try makeFileAuthForTest(arena, self.workspace_root, call, mode, local_grants);
            const offered = try arena.dupe(types.PermissionGrant, &.{makeGrantForTest("edit", self.targets[idx])});
            auth.grant_offer = .{ .grants = offered, .scope = .workspace_files };
            return .{ .decision = .always, .execution_authority = .{ .file_mutation = auth } };
        }
    };

    const Exec = struct {
        targets: []const []const u8,
        all_valid: std.atomic.Value(usize) = .init(0),
        fn run(raw: *anyopaque, req: ToolExecutionRequest) !ToolExecutionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            var ok = req.session_grants.len == self.targets.len;
            if (ok) {
                for (self.targets) |want| {
                    if (!grantsContainTarget(req.session_grants, want)) ok = false;
                }
            }
            if (ok) _ = self.all_valid.fetchAdd(1, .seq_cst);
            return .{ .status = .success, .model_output = "ok" };
        }
    };

    var perm = Perm{ .workspace_root = workspace, .targets = &expected_targets };
    var exec = Exec{ .targets = &expected_targets };
    var obs: ObserverCapture = undefined;
    obs.init(alloc);
    defer obs.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.workspace_root = workspace;
    enablePreparationContext(&hooks);
    hooks.observer = &obs.observer;
    hooks.permission_request_override = .{ .context = &perm, .request_fn = Perm.request };
    hooks.tool_execution_override = .{ .context = &exec, .execute_fn = Exec.run };
    var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
    defer gateway.deinit();
    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .auto;

    try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);

    try std.testing.expectEqual(count, hooks.propagated_grants.items.len);
    try std.testing.expectEqual(count, exec.all_valid.load(.seq_cst));
    try std.testing.expect(hasGroupStartWithCount(trace, count));
    try std.testing.expectEqual(count, obs.countKind(.tool_result));
}

test "parallel security B4: live_tool_authority barrier revokes or updates placement and forwards target_override" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTmpFile(tmp.dir, "e.txt", "before\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const canonical_e = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "e.txt");
    defer alloc.free(canonical_e);

    const calls = [_]ToolCall{
        toolCall("s0", "shell", "{\"action\":\"run\",\"command\":\"echo 0\"}"),
        toolCall("e1", "edit_file", "{\"path\":\"e.txt\",\"old_string\":\"before\",\"new_string\":\"after\"}"),
    };

    const Provider = struct {
        revoke_on_reval: bool,
        expected_edit_target: []const u8,
        saw_e1: bool = false,
        saw_edit_target_override: bool = false,
        saw_reval: bool = false,

        fn mode(_: *anyopaque, _: Allocator) !types.PermissionMode {
            return .auto;
        }

        fn resolve(
            raw: *anyopaque,
            _: Allocator,
            call: ToolCall,
            _: []const u8,
            target: []const u8,
            _: tool_dispatch.PermissionTargetKind,
        ) !runtime_deps.ResolvedLiveToolAuthority {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (std.mem.eql(u8, call.id, "e1")) {
                self.saw_e1 = true;
                if (std.mem.eql(u8, target, self.expected_edit_target)) {
                    self.saw_edit_target_override = true;
                }
                return makeSubagentAuthorityForTest(2, .auto, .allow);
            }
            if (!self.saw_e1) {
                return makeSubagentAuthorityForTest(1, .auto, .allow);
            }
            self.saw_reval = true;
            return makeSubagentAuthorityForTest(2, .auto, if (self.revoke_on_reval) .unavailable else .allow);
        }
    };

    const Perm = struct {
        workspace_root: []const u8,
        fn request(
            raw: *anyopaque,
            arena: Allocator,
            call: ToolCall,
            _: permission_auto_classifier.ReviewTurnContext,
            mode: types.PermissionMode,
            local_grants: []const types.PermissionGrant,
            _: ?tool_contracts.LiveToolAuthority,
            revalidation: ?tool_contracts.LivePermissionRevalidation,
            _: []const []const u8,
        ) !command_admission.PermissionOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (file_mutation_contract.isToolName(call.name)) {
                const auth = try makeFileAuthForTest(arena, self.workspace_root, call, mode, local_grants);
                return .{ .decision = .once, .execution_authority = .{ .file_mutation = auth } };
            }
            const placement: types.CommandPlacement = if (revalidation != null) .remote else .local;
            return .{ .decision = .once, .execution_authority = makeShellRunAuthForTest(call, placement) };
        }
    };

    // Subcase A: gen bump revokes s0; e1 still runs and receives canonical target_override.
    {
        var trace_cap = try TraceCapture.start(alloc, "tool,subagent");
        defer trace_cap.deinit();
        var provider = Provider{ .revoke_on_reval = true, .expected_edit_target = canonical_e };
        var perm = Perm{ .workspace_root = workspace };
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.workspace_root = workspace;
        enablePreparationContext(&hooks);
        hooks.observer = &obs.observer;
        hooks.live_tool_authority = .{ .context = &provider, .resolve_fn = Provider.resolve, .permission_mode_fn = Provider.mode };
        hooks.permission_request_override = .{ .context = &perm, .request_fn = Perm.request };
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var fixture = PromptFixture{ .workspace_root = workspace };
        var job = fixture.job();
        job.permission_mode = .auto;
        try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
        const trace = try trace_cap.finishAndRead();
        defer alloc.free(trace);

        try std.testing.expect(provider.saw_edit_target_override);
        try std.testing.expect(provider.saw_reval);
        try std.testing.expectEqual(@as(usize, 0), obs.countKindForCall(.tool_start, "s0"));
        try std.testing.expectEqual(@as(usize, 1), obs.countKindForCall(.tool_start, "e1"));
        try std.testing.expect(std.mem.find(u8, trace, "event=live_authority_rejected") != null);
        try std.testing.expect(std.mem.find(u8, trace, "generation=2") != null);
        const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
        try std.testing.expectEqual(@as(usize, 2), results.len);
        try std.testing.expectEqual(types.PersistedToolStatus.failure, results[0].status);
        try std.testing.expect(std.mem.find(u8, trace, "result_kind=permission_denied") != null);
        try std.testing.expectEqual(types.PersistedToolStatus.success, results[1].status);
    }

    // Subcase B: gen bump keeps s0 allowed and updates command_placement to .remote.
    {
        const Exec = struct {
            mutex: std.Io.Mutex = .init,
            placement: ?types.CommandPlacement = null,
            fn run(raw: *anyopaque, req: ToolExecutionRequest) !ToolExecutionResult {
                const self: *@This() = @ptrCast(@alignCast(raw));
                if (std.mem.eql(u8, req.call.id, "s0")) {
                    const io = io_mod.getIo();
                    self.mutex.lockUncancelable(io);
                    self.placement = req.call.command_placement;
                    self.mutex.unlock(io);
                }
                return .{ .status = .success, .model_output = "ok" };
            }
        };
        var trace_cap = try TraceCapture.start(alloc, "tool");
        defer trace_cap.deinit();
        var provider = Provider{ .revoke_on_reval = false, .expected_edit_target = canonical_e };
        var perm = Perm{ .workspace_root = workspace };
        var exec = Exec{};
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.workspace_root = workspace;
        enablePreparationContext(&hooks);
        hooks.observer = &obs.observer;
        hooks.live_tool_authority = .{ .context = &provider, .resolve_fn = Provider.resolve, .permission_mode_fn = Provider.mode };
        hooks.permission_request_override = .{ .context = &perm, .request_fn = Perm.request };
        hooks.tool_execution_override = .{ .context = &exec, .execute_fn = Exec.run };
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var fixture = PromptFixture{ .workspace_root = workspace };
        var job = fixture.job();
        job.permission_mode = .auto;
        try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
        const trace = try trace_cap.finishAndRead();
        defer alloc.free(trace);

        try std.testing.expect(provider.saw_reval);
        try std.testing.expectEqual(@as(?types.CommandPlacement, .remote), exec.placement);
        try std.testing.expect(hasGroupStartWithCount(trace, 2));
        try obs.expectResultOrder(&.{ "s0", "e1" });
    }
}

test "parallel security B5: root_live_permission_mode flip mid-wave evaluates later call under ask" {
    const alloc = std.testing.allocator;
    const Perm = struct {
        hooks: *FakeAgentRuntimeDeps,
        mode_s0: ?types.PermissionMode = null,
        mode_s1: ?types.PermissionMode = null,
        fn request(
            raw: *anyopaque,
            _: Allocator,
            call: ToolCall,
            _: permission_auto_classifier.ReviewTurnContext,
            mode: types.PermissionMode,
            _: []const types.PermissionGrant,
            _: ?tool_contracts.LiveToolAuthority,
            _: ?tool_contracts.LivePermissionRevalidation,
            _: []const []const u8,
        ) !command_admission.PermissionOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (std.mem.eql(u8, call.id, "s0")) {
                self.mode_s0 = mode;
                self.hooks.root_permission_mode = .ask;
            } else if (std.mem.eql(u8, call.id, "s1")) {
                self.mode_s1 = mode;
            }
            return .{ .decision = .once, .execution_authority = makeShellRunAuthForTest(call, .local) };
        }
    };

    var trace_cap = try TraceCapture.start(alloc, "tool");
    defer trace_cap.deinit();
    const calls = [_]ToolCall{
        toolCall("s0", "shell", "{\"action\":\"run\",\"command\":\"echo 0\"}"),
        toolCall("s1", "shell", "{\"action\":\"run\",\"command\":\"echo 1\"}"),
    };
    var obs: ObserverCapture = undefined;
    obs.init(alloc);
    defer obs.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.root_permission_mode = .auto;
    hooks.observer = &obs.observer;
    var perm = Perm{ .hooks = &hooks };
    hooks.permission_request_override = .{ .context = &perm, .request_fn = Perm.request };
    var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
    defer gateway.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.permission_mode = .auto;

    try support.runFakePrompt(&gateway, &hooks, fixture.config(), job);
    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);

    try std.testing.expectEqual(@as(?types.PermissionMode, .auto), perm.mode_s0);
    try std.testing.expectEqual(@as(?types.PermissionMode, .ask), perm.mode_s1);
    try std.testing.expectEqual(@as(usize, 2), obs.countKind(.permission_start));
    try std.testing.expect(hasGroupStartWithCount(trace, 2));
}

test "parallel security B6: nested missing parents succeed and final-component symlink is rejected" {
    const alloc = std.testing.allocator;

    // Subcase A: nested missing parents d/x/a.txt and d/y/b.txt both succeed (split on shared missing d/).
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(workspace);
        var trace_cap = try TraceCapture.start(alloc, "tool");
        defer trace_cap.deinit();
        var executor = RealFileExecutor{ .alloc = alloc, .workspace_root = workspace };
        var perm = AllowFileMutationPermission{ .workspace_root = workspace };
        const calls = [_]ToolCall{
            toolCall("wa", "write_file", "{\"path\":\"d/x/a.txt\",\"content\":\"one\"}"),
            toolCall("wb", "write_file", "{\"path\":\"d/y/b.txt\",\"content\":\"two\"}"),
        };
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.workspace_root = workspace;
        enablePreparationContext(&hooks);
        hooks.observer = &obs.observer;
        hooks.permission_request_override = .{ .context = &perm, .request_fn = AllowFileMutationPermission.request };
        hooks.tool_execution_override = .{ .context = &executor, .execute_fn = RealFileExecutor.execute };
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var fixture = PromptFixture{ .workspace_root = workspace };
        var job = fixture.job();
        job.permission_mode = .yolo;
        try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
        const trace = try trace_cap.finishAndRead();
        defer alloc.free(trace);

        const a = try readTmpFile(alloc, tmp.dir, "d/x/a.txt");
        defer alloc.free(a);
        const b = try readTmpFile(alloc, tmp.dir, "d/y/b.txt");
        defer alloc.free(b);
        try std.testing.expectEqualStrings("one", a);
        try std.testing.expectEqualStrings("two", b);
        try std.testing.expectEqual(@as(usize, 0), countNeedle(trace, "event=parallel_tool_group_start"));
        try std.testing.expectEqual(@as(usize, 2), countNeedle(trace, "event=committed_result_appended"));
        try obs.expectResultOrder(&.{ "wa", "wb" });
    }

    // Subcase B: final-component symlink planted at target_name after admission is rejected without overwriting victim.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var outside = std.testing.tmpDir(.{});
        defer outside.cleanup();
        try writeTmpFile(outside.dir, "victim.txt", "KEEP");
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(workspace);
        const victim_path = try io_mod.dirRealpathAlloc(alloc, outside.dir, "victim.txt");
        defer alloc.free(victim_path);

        const SwapExec = struct {
            inner: RealFileExecutor,
            dir: std.Io.Dir,
            victim_path: []const u8,
            fn run(raw: *anyopaque, req: ToolExecutionRequest) !ToolExecutionResult {
                const self: *@This() = @ptrCast(@alignCast(raw));
                if (std.mem.eql(u8, req.call.id, "wt")) {
                    self.dir.symLink(io_mod.getIo(), self.victim_path, "target.txt", .{}) catch {};
                }
                return RealFileExecutor.execute(&self.inner, req);
            }
        };

        var trace_cap = try TraceCapture.start(alloc, "tool");
        defer trace_cap.deinit();
        var exec = SwapExec{
            .inner = .{ .alloc = alloc, .workspace_root = workspace },
            .dir = tmp.dir,
            .victim_path = victim_path,
        };
        var perm = AllowFileMutationPermission{ .workspace_root = workspace };
        const calls = [_]ToolCall{
            toolCall("wo", "write_file", "{\"path\":\"other.txt\",\"content\":\"ok\"}"),
            toolCall("wt", "write_file", "{\"path\":\"target.txt\",\"content\":\"OVERWRITE\"}"),
        };
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.workspace_root = workspace;
        enablePreparationContext(&hooks);
        hooks.observer = &obs.observer;
        hooks.permission_request_override = .{ .context = &perm, .request_fn = AllowFileMutationPermission.request };
        hooks.tool_execution_override = .{ .context = &exec, .execute_fn = SwapExec.run };
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var fixture = PromptFixture{ .workspace_root = workspace };
        var job = fixture.job();
        job.permission_mode = .yolo;
        try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
        const trace = try trace_cap.finishAndRead();
        defer alloc.free(trace);

        const victim_after = try readTmpFile(alloc, outside.dir, "victim.txt");
        defer alloc.free(victim_after);
        const other_after = try readTmpFile(alloc, tmp.dir, "other.txt");
        defer alloc.free(other_after);
        try std.testing.expectEqualStrings("KEEP", victim_after);
        try std.testing.expectEqualStrings("ok", other_after);
        const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
        try std.testing.expectEqual(types.PersistedToolStatus.success, results[0].status);
        try std.testing.expectEqual(types.PersistedToolStatus.failure, results[1].status);
        try std.testing.expect(hasGroupStartWithCount(trace, 2));
        try std.testing.expectEqual(@as(usize, 1), countNeedle(trace, "event=committed_result_appended"));
        try obs.expectResultOrder(&.{ "wo", "wt" });
    }
}

test "parallel security B7: debug_trace masks secrets and permission feedback preserves order without cancelled calls" {
    const alloc = std.testing.allocator;

    // Subcase A: sentinel tokens stay absent from debug_trace; feedback arrives in 0..2 order for approved & denied calls.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try writeTmpFile(tmp.dir, "a.txt", "0");
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(workspace);

        var trace_cap = try TraceCapture.start(alloc, "tool,permission,shell,managed-execution,worker,subagent,agent");
        defer trace_cap.deinit();
        const calls = [_]ToolCall{
            toolCall("s0", "shell", "{\"action\":\"run\",\"command\":\"echo SENTINEL_CMD_9f8e\"}"),
            toolCall("w1", "write_file", "{\"path\":\"a.txt\",\"content\":\"SENTINEL_BODY_7d6c\"}"),
            toolCall("s2", "shell", "{\"action\":\"run\",\"command\":\"echo ok\"}"),
        };
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.workspace_root = workspace;
        enablePreparationContext(&hooks);
        hooks.observer = &obs.observer;
        hooks.permission_decisions = &.{ .once, .deny, .once };
        hooks.permission_feedback = &.{ "FB_FIRST_SENTINEL_1111", "FB_SECOND_SENTINEL_2222", "FB_THIRD_SENTINEL_3333" };
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var fixture = PromptFixture{ .workspace_root = workspace };
        var job = fixture.job();
        job.permission_mode = .auto;
        try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
        const trace = try trace_cap.finishAndRead();
        defer alloc.free(trace);

        for ([_][]const u8{
            "SENTINEL_CMD_9f8e",
            "SENTINEL_BODY_7d6c",
            "FB_FIRST_SENTINEL_1111",
            "FB_SECOND_SENTINEL_2222",
            "FB_THIRD_SENTINEL_3333",
        }) |secret| {
            try std.testing.expect(std.mem.find(u8, trace, secret) == null);
        }
        const next_body = gateway.request_bodies.items[1];
        const pos0 = std.mem.find(u8, next_body, "FB_FIRST_SENTINEL_1111") orelse return error.TestUnexpectedResult;
        const pos1 = std.mem.find(u8, next_body, "FB_SECOND_SENTINEL_2222") orelse return error.TestUnexpectedResult;
        const pos2 = std.mem.find(u8, next_body, "FB_THIRD_SENTINEL_3333") orelse return error.TestUnexpectedResult;
        try std.testing.expect(pos0 < pos1);
        try std.testing.expect(pos1 < pos2);
        try std.testing.expect(hasGroupStartWithCount(trace, 2));
        try obs.expectResultOrder(&.{ "s0", "w1", "s2" });
    }

    // Subcase B: feedback is emitted for completed call but NOT for a cancelled parallel sibling.
    {
        const FeedbackSink = struct {
            var alloc_ptr: ?Allocator = null;
            var items: std.ArrayList([]u8) = .empty;
            var orig_push: ?@FieldType(runtime_deps.AgentRuntimeDeps, "push_event") = null;
            var mutex: std.Io.Mutex = .init;

            fn push(ctx: *anyopaque, event: worker_runtime.WorkerEvent) anyerror!void {
                if (event == .append_user_feedback) {
                    if (alloc_ptr) |a| {
                        const io = io_mod.getIo();
                        mutex.lockUncancelable(io);
                        defer mutex.unlock(io);
                        const copy = a.dupe(u8, event.append_user_feedback) catch null;
                        if (copy) |c| items.append(a, c) catch a.free(c);
                    }
                }
                return orig_push.?(ctx, event);
            }

            fn reset(a: Allocator) void {
                for (items.items) |s| a.free(s);
                items.deinit(a);
                items = .empty;
                alloc_ptr = null;
                orig_push = null;
            }
        };
        const Exec = struct {
            cancel_flag: *std.atomic.Value(bool),
            s0_done: std.Io.Event = .unset,
            barrier: Barrier = .{ .target = 2 },
            fn run(raw: *anyopaque, req: ToolExecutionRequest) !ToolExecutionResult {
                const self: *@This() = @ptrCast(@alignCast(raw));
                self.barrier.arriveAndWait(wave_overlap_timeout);
                if (std.mem.eql(u8, req.call.id, "s0")) {
                    defer self.s0_done.set(io_mod.getIo());
                    return .{ .status = .success, .model_output = "ok" };
                }
                self.s0_done.waitTimeout(io_mod.getIo(), wave_overlap_timeout) catch {};
                self.cancel_flag.store(true, .seq_cst);
                return error.Cancelled;
            }
        };

        var trace_cap = try TraceCapture.start(alloc, "tool");
        defer trace_cap.deinit();
        const calls = [_]ToolCall{
            toolCall("s0", "shell", "{\"action\":\"run\",\"command\":\"echo ok\"}"),
            toolCall("s1", "shell", "{\"action\":\"run\",\"command\":\"echo cancel\"}"),
        };
        var fixture = PromptFixture{};
        var exec = Exec{ .cancel_flag = &fixture.cancel_flag };
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.observer = &obs.observer;
        hooks.permission_decisions = &.{ .once, .once };
        hooks.permission_feedback = &.{ "FB_KEPT_4444", "FB_DROPPED_5555" };
        hooks.tool_execution_override = .{ .context = &exec, .execute_fn = Exec.run };
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
        defer gateway.deinit();

        FeedbackSink.alloc_ptr = alloc;
        defer FeedbackSink.reset(alloc);
        var deps = hooks.deps();
        deps.agent_stream_provider = gateway.provider();
        deps.observer = &obs.observer;
        FeedbackSink.orig_push = deps.push_event;
        deps.push_event = FeedbackSink.push;
        var agent: runtime_agent.Agent = .{};
        defer agent.deinit(alloc);
        var job = fixture.job();
        job.permission_mode = .auto;
        try runtime_orchestrator.processAgentPrompt(
            &agent,
            &deps,
            null,
            support.testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, fixture.workspace_root),
            fixture.config(),
            job,
        );
        const trace = try trace_cap.finishAndRead();
        defer alloc.free(trace);

        var saw_kept = false;
        var saw_dropped = false;
        for (FeedbackSink.items.items) |fb| {
            if (std.mem.eql(u8, fb, "FB_KEPT_4444")) saw_kept = true;
            if (std.mem.eql(u8, fb, "FB_DROPPED_5555")) saw_dropped = true;
        }
        try std.testing.expect(saw_kept);
        try std.testing.expect(!saw_dropped);
        try std.testing.expect(std.mem.find(u8, trace, "FB_KEPT_4444") == null);
        try std.testing.expect(std.mem.find(u8, trace, "FB_DROPPED_5555") == null);
        try std.testing.expect(hasGroupStartWithCount(trace, 2));
        try std.testing.expect(hooks.history_turns.items[0] == .interrupted);
    }
}
