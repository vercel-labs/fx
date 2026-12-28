const std = @import("std");
const builtin = @import("builtin");

const builtin_context = @import("../../../../builtins/context.zig");
const builtin_tools = @import("../../../../builtins/tools.zig");
const edit_file_impl = @import("../../../../tools/filesystem/edit_file.zig");
const shell_impl = @import("../../../../tools/shell/shell.zig");
const write_file_impl = @import("../../../../tools/filesystem/write_file.zig");
const managed_execution = @import("../../../execution/managed_execution.zig");
const lifecycle_hooks = @import("../../../hooks/hooks.zig");
const approval_prompt = @import("../../../permissions/approval_prompt.zig");
const command_admission = @import("../../../permissions/command_admission.zig");
const permission_auto_classifier = @import("../../../permissions/auto_classifier.zig");
const permission_request = @import("../../../permissions/permission_request.zig");
const permissions = @import("../../../permissions/permissions.zig");
const pathing = @import("../../../workspace/pathing.zig");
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
const hooks_host = @import("../../../hooks_host/hooks_host.zig");
const profile_paths = @import("../../../shared/profile_paths.zig");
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

// ---------------------------------------------------------------------------
// Preserved baseline invariants (as-is).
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
            try checkWaveSafety(metas[pos .. pos + span], true);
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
// Preserved baseline invariants (adapted for inline file/permission paths).
// ---------------------------------------------------------------------------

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

    // (d) ask mode serializes read_file calls (shell deferred-wait overlap is tested separately).
    {
        const ask_calls = [_]ToolCall{
            toolCall("a0", "read_file", "{\"path\":\"a.txt\"}"),
            toolCall("a1", "read_file", "{\"path\":\"b.txt\"}"),
        };
        var trace_cap = try TraceCapture.start(alloc, "tool");
        defer trace_cap.deinit();
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.observer = &obs.observer;
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &ask_calls }, .{ .content = "done" } });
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
        try std.testing.expectEqual(@as(usize, 0), countNeedle(trace, "event=parallel_tool_group_start"));
        try std.testing.expect(obs.firstIndex(.tool_end, "a0").? < obs.firstIndex(.permission_start, "a1").?);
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
}

test "security: root_live_permission_mode flip mid-step evaluates later call under ask" {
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
    try std.testing.expectEqual(@as(usize, 2), countNeedle(trace, "event=execution_result"));
}

test "security: nested missing parents succeed and final-component symlink is rejected" {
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
        try std.testing.expectEqual(@as(usize, 2), countNeedle(trace, "event=execution_result"));
        try std.testing.expectEqual(@as(usize, 1), countNeedle(trace, "event=committed_result_appended"));
        try obs.expectResultOrder(&.{ "wo", "wt" });
    }
}

test "security: debug_trace masks secrets and permission feedback preserves order" {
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
        try std.testing.expectEqual(@as(usize, 3), countNeedle(trace, "event=execution_result"));
        try obs.expectResultOrder(&.{ "s0", "w1", "s2" });
    }
}

// ---------------------------------------------------------------------------
// Deferred-wait shell(run) contract tests and tool description.
// ---------------------------------------------------------------------------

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

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

const FifoGate = struct {
    path_z: [:0]u8,
    fd: std.c.fd_t,
    released: std.atomic.Value(bool) = .init(false),

    fn create(alloc: Allocator, dir_path: []const u8, name: []const u8) !FifoGate {
        if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
        const path_z = try std.Io.Dir.path.joinZ(alloc, &.{ dir_path, name });
        errdefer alloc.free(path_z);
        if (mkfifo(path_z.ptr, 0o600) != 0) return error.FifoCreateFailed;
        const fd = std.c.open(path_z.ptr, .{ .ACCMODE = .RDWR, .NONBLOCK = true }, @as(std.c.mode_t, 0));
        if (fd < 0) return error.FifoOpenFailed;
        return .{ .path_z = path_z, .fd = fd };
    }

    fn release(self: *FifoGate) void {
        if (self.released.swap(true, .seq_cst)) return;
        const msg = "go\n";
        _ = std.c.write(self.fd, msg.ptr, msg.len);
    }

    fn deinit(self: *FifoGate, alloc: Allocator) void {
        self.release();
        _ = std.c.close(self.fd);
        alloc.free(self.path_z);
    }
};

fn fileExists(path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io_mod.getIo(), path, .{}) catch return false;
    return true;
}

fn waitForFile(path: []const u8, timeout_ms: i64) bool {
    const deadline = io_mod.awakeMilliTimestamp() + timeout_ms;
    while (io_mod.awakeMilliTimestamp() < deadline) {
        if (fileExists(path)) return true;
        std.Thread.yield() catch std.atomic.spinLoopHint();
    }
    return fileExists(path);
}

fn isEntryRunning(runtime: *managed_execution.Runtime, id: []const u8) bool {
    const state = runtime.stateFor(id) orelse return false;
    return state == .running;
}

fn countRunningEntries(runtime: *managed_execution.Runtime, ids: []const []const u8) usize {
    var total: usize = 0;
    for (ids) |id| {
        if (isEntryRunning(runtime, id)) total += 1;
    }
    return total;
}

fn parseJsonString(arena: Allocator, raw: []const u8, key: []const u8) ?[]const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch return null;
    if (parsed != .object) return null;
    const val = parsed.object.get(key) orelse return null;
    return if (val == .string) val.string else null;
}

fn makeJsonShellRunArgs(alloc: Allocator, cmd: []const u8, cwd: []const u8, yield_ms: u32, timeout_ms: ?u32) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    if (timeout_ms) |t| {
        try std.json.Stringify.value(.{
            .action = "run",
            .command = cmd,
            .cwd = cwd,
            .profile = "clean",
            .yield_time_ms = yield_ms,
            .timeout_ms = t,
        }, .{}, &out.writer);
    } else {
        try std.json.Stringify.value(.{
            .action = "run",
            .command = cmd,
            .cwd = cwd,
            .profile = "clean",
            .yield_time_ms = yield_ms,
        }, .{}, &out.writer);
    }
    return out.toOwnedSlice();
}

const RealRuntimeExecutor = struct {
    alloc: Allocator,
    workspace_root: []const u8,
    runtime: managed_execution.Runtime,
    worker: worker_runtime.WorkerRuntime = .{},
    session: session_runtime.SessionRuntime = .{ .max_history_turns = 8 },
    cancel_flag: *std.atomic.Value(bool),
    hook_ctx: ?*anyopaque = null,
    on_before: ?*const fn (?*anyopaque, ToolExecutionRequest) anyerror!void = null,
    on_after: ?*const fn (?*anyopaque, ToolExecutionRequest, *ToolExecutionResult) anyerror!void = null,
    executed: std.atomic.Value(usize) = .init(0),

    fn init(alloc: Allocator, workspace_root: []const u8, cancel_flag: *std.atomic.Value(bool)) RealRuntimeExecutor {
        return .{
            .alloc = alloc,
            .workspace_root = workspace_root,
            .runtime = managed_execution.Runtime.init(alloc),
            .cancel_flag = cancel_flag,
        };
    }

    fn deinit(self: *RealRuntimeExecutor) void {
        self.runtime.deinit();
        self.worker.deinit(self.alloc);
        self.session.deinit(self.alloc);
    }

    fn execute(raw: *anyopaque, request: ToolExecutionRequest) !ToolExecutionResult {
        const self: *RealRuntimeExecutor = @ptrCast(@alignCast(raw));
        if (self.on_before) |cb| try cb(self.hook_ctx, request);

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
            .worker = &self.worker,
            .cancel_flag = self.cancel_flag,
            .session = &self.session,
            .session_allocator = self.alloc,
            .managed_executions = &self.runtime,
            .context_registry = .{ .default_provider = builtin_context.provider },
            .lifecycle_scope = .{ .kind = .interactive, .workspace_root = self.workspace_root },
            .output_chunk_ctx = undefined,
            .on_output_chunk = discardOutputChunk,
        };
        var result = try tool_runtime.executeToolCallAuthorized(ctx, request);
        _ = self.executed.fetchAdd(1, .seq_cst);
        if (self.on_after) |cb| try cb(self.hook_ctx, request, &result);
        return result;
    }
};

const AllowRealShellAndFilePermission = struct {
    workspace_root: []const u8,
    deny_id: ?[]const u8 = null,
    wait_index: ?usize = null,
    waiting: ?*std.atomic.Value(bool) = null,
    release: ?*std.atomic.Value(bool) = null,
    call_count: usize = 0,
    feedbacks: []const []const u8 = &.{},
    on_review_ctx: ?*anyopaque = null,
    on_review: ?*const fn (?*anyopaque, ToolCall, permission_auto_classifier.ReviewTurnContext) void = null,
    pin_read_file: bool = false,

    fn request(
        raw: *anyopaque,
        arena: Allocator,
        call: ToolCall,
        review_turn: permission_auto_classifier.ReviewTurnContext,
        permission_mode: types.PermissionMode,
        local_grants: []const types.PermissionGrant,
        live: ?tool_contracts.LiveToolAuthority,
        reval: ?tool_contracts.LivePermissionRevalidation,
        adv: []const []const u8,
    ) !command_admission.PermissionOutcome {
        const self: *AllowRealShellAndFilePermission = @ptrCast(@alignCast(raw));
        const idx = self.call_count;
        self.call_count += 1;
        if (self.on_review) |cb| cb(self.on_review_ctx, call, review_turn);
        if (self.wait_index != null and self.wait_index.? == idx) {
            if (self.waiting) |w| w.store(true, .seq_cst);
            if (self.release) |r| {
                while (!r.load(.seq_cst)) {
                    std.Thread.yield() catch std.atomic.spinLoopHint();
                }
            }
        }
        const fb: ?[]const u8 = if (idx < self.feedbacks.len and self.feedbacks[idx].len > 0) self.feedbacks[idx] else null;
        if (self.deny_id) |did| {
            if (std.mem.eql(u8, call.id, did)) {
                return .{ .decision = .deny, .execution_authority = null, .feedback = fb };
            }
        }
        if (file_mutation_contract.isToolName(call.name)) {
            var file_perm = AllowFileMutationPermission{ .workspace_root = self.workspace_root };
            var out = try AllowFileMutationPermission.request(&file_perm, arena, call, review_turn, permission_mode, local_grants, live, reval, adv);
            out.feedback = fb;
            return out;
        }
        if (std.mem.eql(u8, call.name, "shell")) {
            const action = parseJsonString(arena, call.arguments_json, "action") orelse "run";
            if (std.mem.eql(u8, action, "run")) {
                const cmd = parseJsonString(arena, call.arguments_json, "command") orelse "";
                const cwd = parseJsonString(arena, call.arguments_json, "cwd") orelse self.workspace_root;
                const resolved_cwd = try io_mod.realpathAlloc(arena, cwd);
                var login_buf: [4096]u8 = undefined;
                const configured = shell_resolver.configuredLoginShellInto(&login_buf);
                const env = try shell_resolver.environment(arena, configured, .clean);
                return .{
                    .decision = .once,
                    .execution_authority = .{ .run_command = .{ .shell_allowed = .{
                        .fingerprint = .init(.{
                            .command = cmd,
                            .resolved_cwd = resolved_cwd,
                            .target_os = builtin.target.os.tag,
                            .environment = env,
                        }),
                        .source = .yolo,
                    } } },
                    .feedback = fb,
                };
            }
        }
        var expected_read_identity: ?*const file_mutation_contract.FileIdentity = null;
        if (self.pin_read_file and std.mem.eql(u8, call.name, "read_file")) {
            if (parseJsonString(arena, call.arguments_json, "path")) |raw_path| {
                const resolved = try pathing.resolveWorkspaceOrExternalPath(arena, self.workspace_root, raw_path);
                const slot = try arena.create(file_mutation_contract.FileIdentity);
                slot.* = try pathing.pathIdentityNoFollow(resolved);
                expected_read_identity = slot;
            }
        }
        return .{
            .decision = .once,
            .execution_authority = .ordinary,
            .expected_read_identity = expected_read_identity,
            .feedback = fb,
        };
    }
};

const LifecycleTap = struct {
    var orig_push: ?@FieldType(runtime_deps.AgentRuntimeDeps, "push_tool_lifecycle") = null;
    var orig_event: ?@FieldType(runtime_deps.AgentRuntimeDeps, "push_event") = null;
    var tap_ctx: ?*anyopaque = null;
    var on_lifecycle: ?*const fn (?*anyopaque, types.ToolLifecycleEvent) void = null;
    var on_feedback: ?*const fn (?*anyopaque, []const u8) void = null;

    fn pushLifecycle(ctx: *anyopaque, event: types.ToolLifecycleEvent) anyerror!void {
        if (on_lifecycle) |cb| cb(tap_ctx, event);
        return orig_push.?(ctx, event);
    }

    fn pushEvent(ctx: *anyopaque, event: worker_runtime.WorkerEvent) anyerror!void {
        if (event == .append_user_feedback) {
            if (on_feedback) |cb| cb(tap_ctx, event.append_user_feedback);
        }
        return orig_event.?(ctx, event);
    }

    fn reset() void {
        orig_push = null;
        orig_event = null;
        tap_ctx = null;
        on_lifecycle = null;
        on_feedback = null;
    }
};

fn runWithLifecycleTap(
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
    LifecycleTap.orig_push = deps.push_tool_lifecycle;
    deps.push_tool_lifecycle = LifecycleTap.pushLifecycle;
    LifecycleTap.orig_event = deps.push_event;
    deps.push_event = LifecycleTap.pushEvent;
    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(hooks.alloc);
    try agent.restoreHistory(hooks.alloc, job.history);
    try runtime_orchestrator.processAgentPrompt(&agent, &deps, null, lifecycle, config, job);
}

fn firstTerminalLifecycleIndex(events: []const types.ToolLifecycleEvent, call_id: []const u8) ?usize {
    for (events, 0..) |ev, i| {
        if (ev == .terminal and std.mem.eql(u8, ev.terminal.id.call_id, call_id)) return i;
    }
    return null;
}

fn hasGraceMsZero(trace: []const u8) bool {
    var start: usize = 0;
    const needle = "grace_ms=0";
    while (std.mem.findPos(u8, trace, start, needle)) |pos| {
        const after = pos + needle.len;
        if (after == trace.len or !std.ascii.isDigit(trace[after])) return true;
        start = pos + 1;
    }
    return false;
}

const HookRuntimeFixture = struct {
    tmp: std.testing.TmpDir,
    home: []u8,
    workspace: []u8,
    env: std.process.Environ.Map,

    fn init(alloc: Allocator) !HookRuntimeFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
        try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
        errdefer alloc.free(home);
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        errdefer alloc.free(workspace);
        var env = std.process.Environ.Map.init(alloc);
        errdefer env.deinit();
        try env.put("PATH", "/usr/bin:/bin");
        return .{ .tmp = tmp, .home = home, .workspace = workspace, .env = env };
    }

    fn deinit(self: *HookRuntimeFixture, alloc: Allocator) void {
        alloc.free(self.home);
        alloc.free(self.workspace);
        self.env.deinit();
        self.tmp.cleanup();
    }

    fn startRuntime(self: *HookRuntimeFixture, alloc: Allocator, hooks_json: []const u8) !runtime_lifecycle.UserHooksRuntime {
        const file_path = try profile_paths.rootPath(alloc, self.home, &.{"hooks.json"});
        defer alloc.free(file_path);
        try io_mod.writeFileAtomic(alloc, file_path, hooks_json);
        try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), file_path, std.Io.File.Permissions.fromMode(0o600), .{});
        var listed = try hooks_host.folder_trust.review(alloc, .{ .home = self.home, .workspace_root = self.workspace });
        defer listed.deinit();
        _ = try hooks_host.folder_trust.apply(alloc, self.home, &listed);
        var runtime = try runtime_lifecycle.UserHooksRuntime.init(alloc, .{
            .enabled = true,
            .home = self.home,
            .workspace_root = self.workspace,
        });
        runtime.native.base_env = &self.env;
        runtime.refresh();
        return runtime;
    }
};

// ---------------------------------------------------------------------------
// Adapted deferred-wait shell(run) tests.
// ---------------------------------------------------------------------------

test "3 deferred shell run calls overlap in time and return ordered results" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ws = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(ws);

    var g0 = try FifoGate.create(alloc, ws, "g0");
    defer g0.deinit(alloc);
    var g1 = try FifoGate.create(alloc, ws, "g1");
    defer g1.deinit(alloc);
    const r0 = try std.Io.Dir.path.join(alloc, &.{ ws, "r0" });
    defer alloc.free(r0);
    const r1 = try std.Io.Dir.path.join(alloc, &.{ ws, "r1" });
    defer alloc.free(r1);

    const cmd0 = try alloc.print("printf 1 > '{s}'; read _ < '{s}'; printf OUT_S0", .{ r0, g0.path_z });
    defer alloc.free(cmd0);
    const cmd1 = try alloc.print("printf 1 > '{s}'; read _ < '{s}'; printf OUT_S1", .{ r1, g1.path_z });
    defer alloc.free(cmd1);
    const cmd2 = try alloc.print("printf OUT_S2", .{});
    defer alloc.free(cmd2);
    const a0 = try makeJsonShellRunArgs(alloc, cmd0, ws, 600, 5_000);
    defer alloc.free(a0);
    const a1 = try makeJsonShellRunArgs(alloc, cmd1, ws, 600, 5_000);
    defer alloc.free(a1);
    const a2 = try makeJsonShellRunArgs(alloc, cmd2, ws, 5_000, 5_000);
    defer alloc.free(a2);

    const Ctx = struct {
        g0: *FifoGate,
        g1: *FifoGate,
        r0: []const u8,
        r1: []const u8,
        both_ready_at_s2: bool = false,
        fn before(raw: ?*anyopaque, req: ToolExecutionRequest) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.eql(u8, req.call.id, "s2")) {
                if (waitForFile(self.r0, 400) and waitForFile(self.r1, 400)) {
                    self.both_ready_at_s2 = true;
                }
                self.g0.release();
                self.g1.release();
            }
        }
    };
    var tap = Ctx{ .g0 = &g0, .g1 = &g1, .r0 = r0, .r1 = r1 };

    var trace_cap = try TraceCapture.start(alloc, "tool,managed-execution");
    defer trace_cap.deinit();
    var fixture = PromptFixture{ .workspace_root = ws };
    var exec = RealRuntimeExecutor.init(alloc, ws, &fixture.cancel_flag);
    defer exec.deinit();
    exec.hook_ctx = &tap;
    exec.on_before = Ctx.before;
    var perm = AllowRealShellAndFilePermission{ .workspace_root = ws };
    var obs: ObserverCapture = undefined;
    obs.init(alloc);
    defer obs.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.observer = &obs.observer;
    hooks.steering_worker = &exec.worker;
    hooks.permission_request_override = .{ .context = &perm, .request_fn = AllowRealShellAndFilePermission.request };
    hooks.tool_execution_override = .{ .context = &exec, .execute_fn = RealRuntimeExecutor.execute };
    const calls = [_]ToolCall{
        toolCall("s0", "shell", a0),
        toolCall("s1", "shell", a1),
        toolCall("s2", "shell", a2),
    };
    var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
    defer gateway.deinit();
    var job = fixture.job();
    job.permission_mode = .auto;
    try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);

    const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
    try std.testing.expectEqual(@as(usize, 3), results.len);
    if (std.mem.find(u8, results[0].output, "OUT_S0") == null) {
        std.debug.print("s0 did not overlap/complete before yield: {s}\n", .{results[0].output});
        return error.ExpectedShellOverlap;
    }
    try std.testing.expect(std.mem.find(u8, results[1].output, "OUT_S1") != null);
    try std.testing.expect(std.mem.find(u8, results[2].output, "OUT_S2") != null);
    try std.testing.expect(tap.both_ready_at_s2);
    try obs.expectResultOrder(&.{ "s0", "s1", "s2" });
    try std.testing.expectEqual(@as(usize, 3), countNeedle(trace, "event=execution_result"));
    try std.testing.expectEqual(@as(usize, 0), countNeedle(trace, "steering_yield_deferred"));
}

test "steer while 3 shell runs execute yields all without Not executed" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ws = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(ws);

    var g0 = try FifoGate.create(alloc, ws, "g0");
    defer g0.deinit(alloc);
    var g1 = try FifoGate.create(alloc, ws, "g1");
    defer g1.deinit(alloc);
    var g2 = try FifoGate.create(alloc, ws, "g2");
    defer g2.deinit(alloc);

    const cmd0 = try alloc.print("read _ < '{s}'", .{g0.path_z});
    defer alloc.free(cmd0);
    const cmd1 = try alloc.print("read _ < '{s}'", .{g1.path_z});
    defer alloc.free(cmd1);
    const cmd2 = try alloc.print("read _ < '{s}'", .{g2.path_z});
    defer alloc.free(cmd2);
    const a0 = try makeJsonShellRunArgs(alloc, cmd0, ws, 5_000, 10_000);
    defer alloc.free(a0);
    const a1 = try makeJsonShellRunArgs(alloc, cmd1, ws, 5_000, 10_000);
    defer alloc.free(a1);
    const a2 = try makeJsonShellRunArgs(alloc, cmd2, ws, 5_000, 10_000);
    defer alloc.free(a2);

    var trace_cap = try TraceCapture.start(alloc, "tool,managed-execution");
    defer trace_cap.deinit();
    var fixture = PromptFixture{ .workspace_root = ws };
    var exec = RealRuntimeExecutor.init(alloc, ws, &fixture.cancel_flag);
    defer exec.deinit();
    exec.worker.tool_yield_requested.store(true, .seq_cst);
    var perm = AllowRealShellAndFilePermission{ .workspace_root = ws };
    var obs: ObserverCapture = undefined;
    obs.init(alloc);
    defer obs.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.observer = &obs.observer;
    hooks.steering_worker = &exec.worker;
    hooks.permission_request_override = .{ .context = &perm, .request_fn = AllowRealShellAndFilePermission.request };
    hooks.tool_execution_override = .{ .context = &exec, .execute_fn = RealRuntimeExecutor.execute };
    const calls = [_]ToolCall{
        toolCall("s0", "shell", a0),
        toolCall("s1", "shell", a1),
        toolCall("s2", "shell", a2),
    };
    var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
    defer gateway.deinit();
    var job = fixture.job();
    job.permission_mode = .auto;
    try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);

    const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
    try std.testing.expectEqual(@as(usize, 3), results.len);
    for (results) |res| {
        if (std.mem.find(u8, res.output, types.deferred_tool_result_output) != null) {
            std.debug.print("unexpected deferred result for {s}: {s}\n", .{ res.tool_call_id, res.output });
            return error.UnexpectedDeferredResult;
        }
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        try std.testing.expectEqualStrings("running", parseJsonString(arena_state.allocator(), res.output, "state") orelse "");
    }
    try std.testing.expectEqual(@as(usize, 0), countNeedle(trace, "steering_yield_deferred"));
    try std.testing.expectEqual(@as(usize, 3), countNeedle(trace, "run yielded for steering"));
    try obs.expectResultOrder(&.{ "s0", "s1", "s2" });
}

test "20 shell runs cap at 16 pending and steer starts remaining without Not executed" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ws = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");

    var g = try FifoGate.create(alloc, ws, "gate");
    defer g.deinit(alloc);
    const cmd = try arena.print("read _ < '{s}'", .{g.path_z});
    var calls: [20]ToolCall = undefined;
    var ids: [20][]const u8 = undefined;
    for (0..20) |i| {
        ids[i] = try arena.print("s{d:0>2}", .{i});
        const args = try makeJsonShellRunArgs(arena, cmd, ws, 5_000, 10_000);
        calls[i] = toolCall(ids[i], "shell", args);
    }

    var trace_cap = try TraceCapture.start(alloc, "tool,managed-execution");
    defer trace_cap.deinit();
    var fixture = PromptFixture{ .workspace_root = ws };
    var exec = RealRuntimeExecutor.init(alloc, ws, &fixture.cancel_flag);
    defer exec.deinit();
    exec.worker.tool_yield_requested.store(true, .seq_cst);
    var perm = AllowRealShellAndFilePermission{ .workspace_root = ws };
    var obs: ObserverCapture = undefined;
    obs.init(alloc);
    defer obs.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.observer = &obs.observer;
    hooks.steering_worker = &exec.worker;
    hooks.permission_request_override = .{ .context = &perm, .request_fn = AllowRealShellAndFilePermission.request };
    hooks.tool_execution_override = .{ .context = &exec, .execute_fn = RealRuntimeExecutor.execute };
    var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
    defer gateway.deinit();
    var job = fixture.job();
    job.permission_mode = .auto;
    try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);

    const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
    try std.testing.expectEqual(@as(usize, 20), results.len);
    for (results) |res| {
        if (std.mem.find(u8, res.output, types.deferred_tool_result_output) != null) {
            std.debug.print("unexpected deferred result for {s}: {s}\n", .{ res.tool_call_id, res.output });
            return error.UnexpectedDeferredResult;
        }
        try std.testing.expectEqualStrings("running", parseJsonString(arena, res.output, "state") orelse "");
    }
    try std.testing.expectEqual(@as(usize, 0), countNeedle(trace, "steering_yield_deferred"));
    try std.testing.expect(hasGraceMsZero(trace));
    try obs.expectResultOrder(&ids);
}

test "17 shell runs steer-yield trailing call without Not executed and grace_ms=0" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ws = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");

    var g = try FifoGate.create(alloc, ws, "gate");
    defer g.deinit(alloc);
    const cmd = try arena.print("read _ < '{s}'", .{g.path_z});
    var calls: [17]ToolCall = undefined;
    var ids: [17][]const u8 = undefined;
    for (0..17) |i| {
        ids[i] = try arena.print("t{d:0>2}", .{i});
        const args = try makeJsonShellRunArgs(arena, cmd, ws, 5_000, 10_000);
        calls[i] = toolCall(ids[i], "shell", args);
    }

    var trace_cap = try TraceCapture.start(alloc, "tool,managed-execution");
    defer trace_cap.deinit();
    var fixture = PromptFixture{ .workspace_root = ws };
    var exec = RealRuntimeExecutor.init(alloc, ws, &fixture.cancel_flag);
    defer exec.deinit();
    exec.worker.tool_yield_requested.store(true, .seq_cst);
    var perm = AllowRealShellAndFilePermission{ .workspace_root = ws };
    var obs: ObserverCapture = undefined;
    obs.init(alloc);
    defer obs.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.observer = &obs.observer;
    hooks.steering_worker = &exec.worker;
    hooks.permission_request_override = .{ .context = &perm, .request_fn = AllowRealShellAndFilePermission.request };
    hooks.tool_execution_override = .{ .context = &exec, .execute_fn = RealRuntimeExecutor.execute };
    var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
    defer gateway.deinit();
    var job = fixture.job();
    job.permission_mode = .auto;
    try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);

    const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
    try std.testing.expectEqual(@as(usize, 17), results.len);
    for (results) |res| {
        if (std.mem.find(u8, res.output, types.deferred_tool_result_output) != null) {
            std.debug.print("unexpected deferred result for {s}: {s}\n", .{ res.tool_call_id, res.output });
            return error.UnexpectedDeferredResult;
        }
        try std.testing.expectEqualStrings("running", parseJsonString(arena, res.output, "state") orelse "");
    }
    try std.testing.expectEqual(@as(usize, 0), countNeedle(trace, "steering_yield_deferred"));
    try std.testing.expect(hasGraceMsZero(trace));
    try obs.expectResultOrder(&ids);
}

test "deferred shell batch preserves result_commit and cleans up on cancel/error" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ws = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(ws);

    // Subcase A: s0 deferred while s1 runs; both result_commits fire once and s0 finishes cleanly.
    var g0 = try FifoGate.create(alloc, ws, "g0");
    defer g0.deinit(alloc);
    const r0 = try std.Io.Dir.path.join(alloc, &.{ ws, "r0" });
    defer alloc.free(r0);
    const cmd0 = try alloc.print("printf 1 > '{s}'; read _ < '{s}'; printf OK0", .{ r0, g0.path_z });
    defer alloc.free(cmd0);
    const a0 = try makeJsonShellRunArgs(alloc, cmd0, ws, 500, 5_000);
    defer alloc.free(a0);
    const a1 = try makeJsonShellRunArgs(alloc, "printf OK1", ws, 5_000, 5_000);
    defer alloc.free(a1);

    const Ctx = struct {
        g0: *FifoGate,
        r0: []const u8,
        fail_s1: bool = false,
        saw_r0_at_s1: bool = false,
        saw_trailing_s0: bool = false,
        fn before(raw: ?*anyopaque, req: ToolExecutionRequest) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.eql(u8, req.call.id, "s0")) {
                self.saw_trailing_s0 = req.has_trailing_ready_call;
            }
            if (std.mem.eql(u8, req.call.id, "s1")) {
                self.saw_r0_at_s1 = waitForFile(self.r0, 300);
                if (self.fail_s1) return error.TerminalHungUp;
                self.g0.release();
            }
        }
    };
    var tap = Ctx{ .g0 = &g0, .r0 = r0 };
    var trace_cap = try TraceCapture.start(alloc, "tool,managed-execution");
    defer trace_cap.deinit();
    var fixture = PromptFixture{ .workspace_root = ws };
    var exec = RealRuntimeExecutor.init(alloc, ws, &fixture.cancel_flag);
    defer exec.deinit();
    exec.hook_ctx = &tap;
    exec.on_before = Ctx.before;
    var perm = AllowRealShellAndFilePermission{ .workspace_root = ws };
    var obs: ObserverCapture = undefined;
    obs.init(alloc);
    defer obs.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.observer = &obs.observer;
    hooks.steering_worker = &exec.worker;
    hooks.permission_request_override = .{ .context = &perm, .request_fn = AllowRealShellAndFilePermission.request };
    hooks.tool_execution_override = .{ .context = &exec, .execute_fn = RealRuntimeExecutor.execute };
    const calls = [_]ToolCall{ toolCall("s0", "shell", a0), toolCall("s1", "shell", a1) };
    var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
    defer gateway.deinit();
    var job = fixture.job();
    job.permission_mode = .auto;
    try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);

    const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
    if (std.mem.find(u8, results[0].output, "OK0") == null) {
        std.debug.print("s0 did not wait for deferred release before yielding: {s}\n", .{results[0].output});
        return error.ExpectedShellOverlap;
    }
    try std.testing.expect(tap.saw_trailing_s0);
    try std.testing.expect(tap.saw_r0_at_s1);
    try obs.expectResultOrder(&.{ "s0", "s1" });
    try std.testing.expectEqual(@as(usize, 2), countNeedle(trace, "event=execution_result"));

    // Subcase B: TerminalHungUp on s1 cancels and cleans up deferred s0 without leaving it running.
    var g2 = try FifoGate.create(alloc, ws, "g2");
    defer g2.deinit(alloc);
    const cmd2 = try alloc.print("read _ < '{s}'", .{g2.path_z});
    defer alloc.free(cmd2);
    const a2 = try makeJsonShellRunArgs(alloc, cmd2, ws, 500, 5_000);
    defer alloc.free(a2);
    var tap_b = Ctx{ .g0 = &g2, .r0 = r0, .fail_s1 = true };
    var fixture_b = PromptFixture{ .workspace_root = ws };
    var exec_b = RealRuntimeExecutor.init(alloc, ws, &fixture_b.cancel_flag);
    defer exec_b.deinit();
    exec_b.hook_ctx = &tap_b;
    exec_b.on_before = Ctx.before;
    var perm_b = AllowRealShellAndFilePermission{ .workspace_root = ws };
    var hooks_b = FakeAgentRuntimeDeps.init(alloc);
    defer hooks_b.deinit();
    hooks_b.permission_request_override = .{ .context = &perm_b, .request_fn = AllowRealShellAndFilePermission.request };
    hooks_b.tool_execution_override = .{ .context = &exec_b, .execute_fn = RealRuntimeExecutor.execute };
    const calls_b = [_]ToolCall{ toolCall("s0", "shell", a2), toolCall("s1", "shell", a1) };
    var gw_b = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls_b }, .{ .content = "done" } });
    defer gw_b.deinit();
    var job_b = fixture_b.job();
    job_b.permission_mode = .auto;
    try std.testing.expectError(error.TerminalHungUp, runPreparedPrompt(&gw_b, &hooks_b, fixture_b.config(), job_b));
    try std.testing.expect(!isEntryRunning(&exec_b.runtime, "shell-1"));
}

test "deferred shell batch with denied or blocked sibling runs valid siblings concurrently" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ws = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(ws);

    var g0 = try FifoGate.create(alloc, ws, "g0");
    defer g0.deinit(alloc);
    const r0 = try std.Io.Dir.path.join(alloc, &.{ ws, "r0" });
    defer alloc.free(r0);
    const cmd0 = try alloc.print("printf 1 > '{s}'; read _ < '{s}'; printf ALLOW0", .{ r0, g0.path_z });
    defer alloc.free(cmd0);
    const a0 = try makeJsonShellRunArgs(alloc, cmd0, ws, 500, 5_000);
    defer alloc.free(a0);
    const a1 = try makeJsonShellRunArgs(alloc, "printf DENIED", ws, 500, 5_000);
    defer alloc.free(a1);
    const a2 = try makeJsonShellRunArgs(alloc, "printf ALLOW2", ws, 5_000, 5_000);
    defer alloc.free(a2);

    const Ctx = struct {
        g0: *FifoGate,
        r0: []const u8,
        saw_s0_running_at_s2: bool = false,
        fn before(raw: ?*anyopaque, req: ToolExecutionRequest) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.eql(u8, req.call.id, "s2")) {
                self.saw_s0_running_at_s2 = waitForFile(self.r0, 300);
                self.g0.release();
            }
        }
    };
    var tap = Ctx{ .g0 = &g0, .r0 = r0 };
    var trace_cap = try TraceCapture.start(alloc, "tool");
    defer trace_cap.deinit();
    var fixture = PromptFixture{ .workspace_root = ws };
    var exec = RealRuntimeExecutor.init(alloc, ws, &fixture.cancel_flag);
    defer exec.deinit();
    exec.hook_ctx = &tap;
    exec.on_before = Ctx.before;
    var perm = AllowRealShellAndFilePermission{ .workspace_root = ws, .deny_id = "s1" };
    var obs: ObserverCapture = undefined;
    obs.init(alloc);
    defer obs.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.observer = &obs.observer;
    hooks.validate_tool_call_texts_override = validateWithTestRegistry;
    hooks.permission_request_override = .{ .context = &perm, .request_fn = AllowRealShellAndFilePermission.request };
    hooks.tool_execution_override = .{ .context = &exec, .execute_fn = RealRuntimeExecutor.execute };
    var bad = toolCall("bad", "shell", "{bad");
    bad.argument_integrity = .malformed_json;
    const calls = [_]ToolCall{
        toolCall("s0", "shell", a0),
        toolCall("s1", "shell", a1),
        bad,
        toolCall("s2", "shell", a2),
    };
    var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
    defer gateway.deinit();
    var job = fixture.job();
    job.permission_mode = .auto;
    try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);

    const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
    try std.testing.expectEqual(@as(usize, 4), results.len);
    if (std.mem.find(u8, results[0].output, "ALLOW0") == null) {
        std.debug.print("s0 did not overlap with s2 across denied/malformed siblings: {s}\n", .{results[0].output});
        return error.ExpectedShellOverlap;
    }
    try std.testing.expectEqual(types.PersistedToolStatus.failure, results[1].status);
    try std.testing.expectEqual(types.PersistedToolStatus.failure, results[2].status);
    try std.testing.expect(std.mem.find(u8, results[3].output, "ALLOW2") != null);
    try std.testing.expectEqual(@as(usize, 0), obs.countKindForCall(.tool_start, "s1"));
    try std.testing.expectEqual(@as(usize, 0), obs.countKindForCall(.tool_start, "bad"));
    try std.testing.expect(std.mem.find(u8, trace, "result_kind=permission_denied") != null);
    try std.testing.expect(std.mem.find(u8, trace, "argument_integrity_rejected") != null);
    try obs.expectResultOrder(&.{ "s0", "s1", "bad", "s2" });
}

// ---------------------------------------------------------------------------
// Interleaved deferred-wait ordering, lifecycle, steering, and safety tests.
// ---------------------------------------------------------------------------

test "interleaved shell_0 edit_1 shell_2 commits edit and updates shell_2 row before shell_0" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTmpFile(tmp.dir, "a.txt", "BEFORE\n");
    const ws = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(ws);

    var g0 = try FifoGate.create(alloc, ws, "g0");
    defer g0.deinit(alloc);
    const cmd0 = try alloc.print("read _ < '{s}'; printf OUT_SLOW_0", .{g0.path_z});
    defer alloc.free(cmd0);
    const a0 = try makeJsonShellRunArgs(alloc, cmd0, ws, 500, 5_000);
    defer alloc.free(a0);
    const a2 = try makeJsonShellRunArgs(alloc, "printf OUT_FAST_2", ws, 5_000, 5_000);
    defer alloc.free(a2);

    const Tap = struct {
        g0: *FifoGate,
        dir: std.Io.Dir,
        alloc: Allocator,
        s0_finished: std.atomic.Value(bool) = .init(false),
        s2_finished_while_s0_open: bool = false,
        edit_visible_at_s2: bool = false,
        fn onLife(raw: ?*anyopaque, ev: types.ToolLifecycleEvent) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (ev != .terminal) return;
            if (std.mem.eql(u8, ev.terminal.id.call_id, "shell_0")) {
                self.s0_finished.store(true, .seq_cst);
            } else if (std.mem.eql(u8, ev.terminal.id.call_id, "shell_2")) {
                if (!self.s0_finished.load(.seq_cst)) {
                    self.s2_finished_while_s0_open = true;
                }
                if (readTmpFile(self.alloc, self.dir, "a.txt")) |body| {
                    defer self.alloc.free(body);
                    self.edit_visible_at_s2 = std.mem.eql(u8, body, "AFTER\n");
                } else |_| {}
                self.g0.release();
            }
        }
    };
    var tap = Tap{ .g0 = &g0, .dir = tmp.dir, .alloc = alloc };
    LifecycleTap.reset();
    defer LifecycleTap.reset();
    LifecycleTap.tap_ctx = &tap;
    LifecycleTap.on_lifecycle = Tap.onLife;

    var trace_cap = try TraceCapture.start(alloc, "tool,managed-execution");
    defer trace_cap.deinit();
    var fixture = PromptFixture{ .workspace_root = ws };
    var exec = RealRuntimeExecutor.init(alloc, ws, &fixture.cancel_flag);
    defer exec.deinit();
    var perm = AllowRealShellAndFilePermission{ .workspace_root = ws };
    var obs: ObserverCapture = undefined;
    obs.init(alloc);
    defer obs.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    enablePreparationContext(&hooks);
    hooks.observer = &obs.observer;
    hooks.steering_worker = &exec.worker;
    hooks.permission_request_override = .{ .context = &perm, .request_fn = AllowRealShellAndFilePermission.request };
    hooks.tool_execution_override = .{ .context = &exec, .execute_fn = RealRuntimeExecutor.execute };
    const calls = [_]ToolCall{
        toolCall("shell_0", "shell", a0),
        toolCall("edit_1", "edit_file", "{\"path\":\"a.txt\",\"old_string\":\"BEFORE\",\"new_string\":\"AFTER\"}"),
        toolCall("shell_2", "shell", a2),
    };
    var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
    defer gateway.deinit();
    var job = fixture.job();
    job.permission_mode = .yolo;
    try runWithLifecycleTap(&gateway, &hooks, fixture.config(), job, support.testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, ws));
    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);

    if (!tap.s2_finished_while_s0_open) {
        std.debug.print("shell_2 did not finish before shell_0 (s0_finished=true already)\n", .{});
        return error.ExpectedShell2BeforeShell0;
    }
    try std.testing.expect(tap.edit_visible_at_s2);
    const idx2 = firstTerminalLifecycleIndex(hooks.lifecycle_events.items, "shell_2") orelse return error.TestUnexpectedResult;
    const idx0 = firstTerminalLifecycleIndex(hooks.lifecycle_events.items, "shell_0") orelse return error.TestUnexpectedResult;
    try std.testing.expect(idx2 < idx0);

    const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
    try std.testing.expectEqual(@as(usize, 3), results.len);
    try std.testing.expectEqualStrings("shell_0", results[0].tool_call_id);
    try std.testing.expectEqualStrings("edit_1", results[1].tool_call_id);
    try std.testing.expectEqualStrings("shell_2", results[2].tool_call_id);
    try std.testing.expect(std.mem.find(u8, results[0].output, "OUT_SLOW_0") != null);
    try std.testing.expect(std.mem.find(u8, results[2].output, "OUT_FAST_2") != null);

    const next_req = gateway.request_bodies.items[1];
    const p0 = std.mem.find(u8, next_req, "OUT_SLOW_0") orelse return error.TestUnexpectedResult;
    const p2 = std.mem.find(u8, next_req, "OUT_FAST_2") orelse return error.TestUnexpectedResult;
    try std.testing.expect(p0 < p2);
    try std.testing.expectEqual(@as(usize, 3), countNeedle(trace, "event=execution_result"));
    try std.testing.expectEqual(@as(usize, 1), obs.countKindForCall(.tool_result, "shell_0"));
    try std.testing.expectEqual(@as(usize, 1), obs.countKindForCall(.tool_result, "edit_1"));
    try std.testing.expectEqual(@as(usize, 1), obs.countKindForCall(.tool_result, "shell_2"));
}

test "pending deferred shell leaves no dummy placeholder tool message in current_turn_messages" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTmpFile(tmp.dir, "a.txt", "OLD\n");
    const ws = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(ws);

    var g0 = try FifoGate.create(alloc, ws, "g0");
    defer g0.deinit(alloc);
    const cmd0 = try alloc.print("read _ < '{s}'; printf DONE0", .{g0.path_z});
    defer alloc.free(cmd0);
    const a0 = try makeJsonShellRunArgs(alloc, cmd0, ws, 400, 5_000);
    defer alloc.free(a0);
    const a2 = try makeJsonShellRunArgs(alloc, "printf DONE2", ws, 5_000, 5_000);
    defer alloc.free(a2);

    const Inspector = struct {
        g0: *FifoGate,
        saw_placeholder_in_exec: bool = false,
        saw_placeholder_in_review: bool = false,
        checked_s2: bool = false,
        fn hasEmptyToolMsg(msgs: []const types.ChatMessage, id: []const u8) bool {
            for (msgs) |m| {
                if (m.role == .tool and m.tool_call_id != null and std.mem.eql(u8, m.tool_call_id.?, id)) {
                    if (std.mem.trim(u8, m.content orelse "", " \t\r\n").len == 0) return true;
                }
            }
            return false;
        }
        fn onReview(raw: ?*anyopaque, call: ToolCall, review: permission_auto_classifier.ReviewTurnContext) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (!std.mem.eql(u8, call.id, "shell_0")) {
                if (hasEmptyToolMsg(review.current_turn_untrusted_messages, "shell_0")) self.saw_placeholder_in_review = true;
            }
        }
        fn onBefore(raw: ?*anyopaque, req: ToolExecutionRequest) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.eql(u8, req.call.id, "shell_2")) {
                self.checked_s2 = true;
                if (hasEmptyToolMsg(req.current_turn_messages, "shell_0")) self.saw_placeholder_in_exec = true;
                self.g0.release();
            }
        }
    };
    var insp = Inspector{ .g0 = &g0 };
    var trace_cap = try TraceCapture.start(alloc, "tool");
    defer trace_cap.deinit();
    var fixture = PromptFixture{ .workspace_root = ws };
    var exec = RealRuntimeExecutor.init(alloc, ws, &fixture.cancel_flag);
    defer exec.deinit();
    exec.hook_ctx = &insp;
    exec.on_before = Inspector.onBefore;
    var perm = AllowRealShellAndFilePermission{ .workspace_root = ws, .on_review_ctx = &insp, .on_review = Inspector.onReview };
    var obs: ObserverCapture = undefined;
    obs.init(alloc);
    defer obs.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    enablePreparationContext(&hooks);
    hooks.observer = &obs.observer;
    hooks.permission_request_override = .{ .context = &perm, .request_fn = AllowRealShellAndFilePermission.request };
    hooks.tool_execution_override = .{ .context = &exec, .execute_fn = RealRuntimeExecutor.execute };
    const calls = [_]ToolCall{
        toolCall("shell_0", "shell", a0),
        toolCall("edit_1", "edit_file", "{\"path\":\"a.txt\",\"old_string\":\"OLD\",\"new_string\":\"NEW\"}"),
        toolCall("shell_2", "shell", a2),
    };
    var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
    defer gateway.deinit();
    var job = fixture.job();
    job.permission_mode = .auto;
    try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);

    try std.testing.expect(insp.checked_s2);
    try std.testing.expect(!insp.saw_placeholder_in_exec);
    try std.testing.expect(!insp.saw_placeholder_in_review);
    try std.testing.expectEqual(@as(usize, 3), countNeedle(trace, "event=execution_result"));
    try std.testing.expectEqual(@as(usize, 3), obs.countKind(.tool_result));
}

test "65 fast deferred shell runs across waves do not hit ExecutionCapacityExceeded" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ws = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");

    var calls: [65]ToolCall = undefined;
    var ids: [65][]const u8 = undefined;
    const args = try makeJsonShellRunArgs(arena, "true", ws, 5_000, 10_000);
    for (0..65) |i| {
        ids[i] = try arena.print("k{d:0>2}", .{i});
        calls[i] = toolCall(ids[i], "shell", args);
    }

    var trace_cap = try TraceCapture.start(alloc, "tool,managed-execution");
    defer trace_cap.deinit();
    var fixture = PromptFixture{ .workspace_root = ws };
    var exec = RealRuntimeExecutor.init(alloc, ws, &fixture.cancel_flag);
    defer exec.deinit();
    var perm = AllowRealShellAndFilePermission{ .workspace_root = ws };
    var obs: ObserverCapture = undefined;
    obs.init(alloc);
    defer obs.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.observer = &obs.observer;
    hooks.permission_request_override = .{ .context = &perm, .request_fn = AllowRealShellAndFilePermission.request };
    hooks.tool_execution_override = .{ .context = &exec, .execute_fn = RealRuntimeExecutor.execute };
    var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
    defer gateway.deinit();
    var job = fixture.job();
    job.permission_mode = .auto;
    try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);

    const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
    try std.testing.expectEqual(@as(usize, 65), results.len);
    for (results) |res| {
        try std.testing.expectEqual(types.PersistedToolStatus.success, res.status);
        try std.testing.expect(std.mem.find(u8, res.output, "ExecutionCapacityExceeded") == null);
    }
    try std.testing.expectEqual(@as(usize, 0), countNeedle(trace, "ExecutionCapacityExceeded"));
    try std.testing.expectEqual(@as(usize, 65), countNeedle(trace, "event=execution_result"));
    try std.testing.expectEqual(@as(usize, 65), obs.countKind(.tool_result));
}

test "Esc during mid-loop and drain cancels all pending shells without placeholders or cancelled feedback" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTmpFile(tmp.dir, "e.txt", "OLD\n");
    const ws = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(ws);

    var g0 = try FifoGate.create(alloc, ws, "g0");
    defer g0.deinit(alloc);
    var g1 = try FifoGate.create(alloc, ws, "g1");
    defer g1.deinit(alloc);
    const cmd0 = try alloc.print("read _ < '{s}'", .{g0.path_z});
    defer alloc.free(cmd0);
    const cmd1 = try alloc.print("read _ < '{s}'", .{g1.path_z});
    defer alloc.free(cmd1);
    const a0 = try makeJsonShellRunArgs(alloc, cmd0, ws, 500, 5_000);
    defer alloc.free(a0);
    const a1 = try makeJsonShellRunArgs(alloc, cmd1, ws, 500, 5_000);
    defer alloc.free(a1);
    const a_fast = try makeJsonShellRunArgs(alloc, "printf FAST_OK", ws, 5_000, 5_000);
    defer alloc.free(a_fast);

    // Subcase A: cancel mid-loop on shell_2 while shell_0 is pending and edit_1 already completed.
    {
        const Tap = struct {
            cancel_flag: *std.atomic.Value(bool),
            fn before(raw: ?*anyopaque, req: ToolExecutionRequest) !void {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                if (std.mem.eql(u8, req.call.id, "shell_2")) {
                    self.cancel_flag.store(true, .seq_cst);
                }
            }
        };
        var fixture = PromptFixture{ .workspace_root = ws };
        var tap = Tap{ .cancel_flag = &fixture.cancel_flag };
        var exec = RealRuntimeExecutor.init(alloc, ws, &fixture.cancel_flag);
        defer exec.deinit();
        exec.hook_ctx = &tap;
        exec.on_before = Tap.before;
        var perm = AllowRealShellAndFilePermission{
            .workspace_root = ws,
            .feedbacks = &.{ "FB_CANCEL_S0", "FB_KEPT_EDIT1", "FB_CANCEL_S2" },
        };
        var kept_edit_fb: bool = false;
        var leaked_s0_fb: bool = false;
        const FbCtx = struct {
            kept: *bool,
            leaked: *bool,
            fn onFb(raw: ?*anyopaque, text: []const u8) void {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                if (std.mem.find(u8, text, "FB_KEPT_EDIT1") != null) self.kept.* = true;
                if (std.mem.find(u8, text, "FB_CANCEL_S0") != null) self.leaked.* = true;
            }
        };
        var fb_ctx = FbCtx{ .kept = &kept_edit_fb, .leaked = &leaked_s0_fb };
        LifecycleTap.reset();
        defer LifecycleTap.reset();
        LifecycleTap.tap_ctx = &fb_ctx;
        LifecycleTap.on_feedback = FbCtx.onFb;

        var trace_cap = try TraceCapture.start(alloc, "tool,managed-execution");
        defer trace_cap.deinit();
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        enablePreparationContext(&hooks);
        hooks.observer = &obs.observer;
        hooks.permission_request_override = .{ .context = &perm, .request_fn = AllowRealShellAndFilePermission.request };
        hooks.tool_execution_override = .{ .context = &exec, .execute_fn = RealRuntimeExecutor.execute };
        const calls = [_]ToolCall{
            toolCall("shell_0", "shell", a0),
            toolCall("edit_1", "edit_file", "{\"path\":\"e.txt\",\"old_string\":\"OLD\",\"new_string\":\"NEW\"}"),
            toolCall("shell_2", "shell", a1),
        };
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var job = fixture.job();
        job.permission_mode = .yolo;
        try runWithLifecycleTap(&gateway, &hooks, fixture.config(), job, support.testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, ws));
        const trace = try trace_cap.finishAndRead();
        defer alloc.free(trace);

        if (isEntryRunning(&exec.runtime, "shell-1")) {
            std.debug.print("deferred shell-1 leaked running after mid-loop Esc cancel\n", .{});
            return error.PendingShellLeakedOnCancel;
        }
        try std.testing.expect(!isEntryRunning(&exec.runtime, "shell-2"));
        try std.testing.expect(hooks.history_turns.items.len == 1);
        try std.testing.expect(hooks.history_turns.items[0] == .interrupted);
        try std.testing.expect(!leaked_s0_fb);
        try std.testing.expect(kept_edit_fb);
        var saw_s0_pending = false;
        for (hooks.history_turns.items[0].interrupted.cancelled_pending_calls) |pc| {
            if (std.mem.eql(u8, pc.id, "shell_0")) saw_s0_pending = true;
        }
        try std.testing.expect(saw_s0_pending);
        try std.testing.expect(std.mem.find(u8, trace, "cancel") != null);
    }

    // Subcase B: cancel during end-of-step drain after fast sibling finishes cancels remaining pending shells.
    {
        var g2 = try FifoGate.create(alloc, ws, "g2");
        defer g2.deinit(alloc);
        const cmd2 = try alloc.print("read _ < '{s}'", .{g2.path_z});
        defer alloc.free(cmd2);
        const a2 = try makeJsonShellRunArgs(alloc, cmd2, ws, 500, 5_000);
        defer alloc.free(a2);
        var fixture = PromptFixture{ .workspace_root = ws };
        const Tap = struct {
            cancel_flag: *std.atomic.Value(bool),
            fn onLife(raw: ?*anyopaque, ev: types.ToolLifecycleEvent) void {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                if (ev == .terminal and std.mem.eql(u8, ev.terminal.id.call_id, "fast_0")) {
                    self.cancel_flag.store(true, .seq_cst);
                }
            }
        };
        var tap = Tap{ .cancel_flag = &fixture.cancel_flag };
        LifecycleTap.reset();
        defer LifecycleTap.reset();
        LifecycleTap.tap_ctx = &tap;
        LifecycleTap.on_lifecycle = Tap.onLife;
        var exec = RealRuntimeExecutor.init(alloc, ws, &fixture.cancel_flag);
        defer exec.deinit();
        var perm = AllowRealShellAndFilePermission{ .workspace_root = ws };
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.permission_request_override = .{ .context = &perm, .request_fn = AllowRealShellAndFilePermission.request };
        hooks.tool_execution_override = .{ .context = &exec, .execute_fn = RealRuntimeExecutor.execute };
        const calls = [_]ToolCall{
            toolCall("slow_1", "shell", a2),
            toolCall("fast_0", "shell", a_fast),
        };
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var job = fixture.job();
        job.permission_mode = .auto;
        try runWithLifecycleTap(&gateway, &hooks, fixture.config(), job, support.testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, ws));
        try std.testing.expect(!isEntryRunning(&exec.runtime, "shell-1"));
        try std.testing.expect(hooks.history_turns.items.len == 1);
        try std.testing.expect(hooks.history_turns.items[0] == .interrupted);
    }
}

test "steering yield grace does not reset across 10ms pending-shell polls" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ws = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(ws);

    var g0 = try FifoGate.create(alloc, ws, "g0");
    defer g0.deinit(alloc);
    const cmd0 = try alloc.print("read _ < '{s}'", .{g0.path_z});
    defer alloc.free(cmd0);
    // yield_time_ms=2500 > default grace 1000ms: a resetting grace would time out at 2500ms without steering_notice.
    const a0 = try makeJsonShellRunArgs(alloc, cmd0, ws, 2_500, 10_000);
    defer alloc.free(a0);
    const a1 = try makeJsonShellRunArgs(alloc, "true", ws, 5_000, 5_000);
    defer alloc.free(a1);

    var trace_cap = try TraceCapture.start(alloc, "managed-execution,shell");
    defer trace_cap.deinit();
    var fixture = PromptFixture{ .workspace_root = ws };
    var exec = RealRuntimeExecutor.init(alloc, ws, &fixture.cancel_flag);
    defer exec.deinit();
    exec.worker.tool_yield_requested.store(true, .seq_cst);
    var perm = AllowRealShellAndFilePermission{ .workspace_root = ws };
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.steering_worker = &exec.worker;
    hooks.permission_request_override = .{ .context = &perm, .request_fn = AllowRealShellAndFilePermission.request };
    hooks.tool_execution_override = .{ .context = &exec, .execute_fn = RealRuntimeExecutor.execute };
    const calls = [_]ToolCall{ toolCall("s0", "shell", a0), toolCall("s1", "shell", a1) };
    var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
    defer gateway.deinit();
    var job = fixture.job();
    job.permission_mode = .auto;
    const t0 = io_mod.awakeMilliTimestamp();
    try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
    const elapsed = io_mod.awakeMilliTimestamp() - t0;
    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);

    const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
    try std.testing.expect(std.mem.find(u8, results[0].output, "steering_notice") != null);
    try std.testing.expect(elapsed < 2_200);
    try std.testing.expect(std.mem.find(u8, trace, "run yielded for steering") != null);
}

test "deferred shell yielded on steer sets markSteeringDetached" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ws = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(ws);

    var g0 = try FifoGate.create(alloc, ws, "g0");
    defer g0.deinit(alloc);
    var g1 = try FifoGate.create(alloc, ws, "g1");
    defer g1.deinit(alloc);
    const cmd0 = try alloc.print("read _ < '{s}'", .{g0.path_z});
    defer alloc.free(cmd0);
    const cmd1 = try alloc.print("read _ < '{s}'", .{g1.path_z});
    defer alloc.free(cmd1);
    const a0 = try makeJsonShellRunArgs(alloc, cmd0, ws, 5_000, 10_000);
    defer alloc.free(a0);
    const a1 = try makeJsonShellRunArgs(alloc, cmd1, ws, 5_000, 10_000);
    defer alloc.free(a1);

    var trace_cap = try TraceCapture.start(alloc, "managed-execution,tool");
    defer trace_cap.deinit();
    var fixture = PromptFixture{ .workspace_root = ws };
    var exec = RealRuntimeExecutor.init(alloc, ws, &fixture.cancel_flag);
    defer exec.deinit();
    exec.worker.tool_yield_requested.store(true, .seq_cst);
    var perm = AllowRealShellAndFilePermission{ .workspace_root = ws };
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.steering_worker = &exec.worker;
    hooks.permission_request_override = .{ .context = &perm, .request_fn = AllowRealShellAndFilePermission.request };
    hooks.tool_execution_override = .{ .context = &exec, .execute_fn = RealRuntimeExecutor.execute };
    const calls = [_]ToolCall{ toolCall("s0", "shell", a0), toolCall("s1", "shell", a1) };
    var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
    defer gateway.deinit();
    var job = fixture.job();
    job.permission_mode = .auto;
    try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);

    const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
    if (std.mem.find(u8, results[1].output, types.deferred_tool_result_output) != null) {
        std.debug.print("s1 deferred instead of yielded with markSteeringDetached: {s}\n", .{results[1].output});
        return error.UnexpectedDeferredResult;
    }
    const detached = try exec.runtime.takeSteeringDetached(alloc, 1);
    defer {
        for (detached) |id| alloc.free(id);
        alloc.free(detached);
    }
    try std.testing.expectEqual(@as(usize, 2), detached.len);
    const again = try exec.runtime.takeSteeringDetached(alloc, 1);
    defer alloc.free(again);
    try std.testing.expectEqual(@as(usize, 0), again.len);
    try std.testing.expectEqual(@as(usize, 0), countNeedle(trace, "steering_yield_deferred"));
    try std.testing.expectEqual(@as(usize, 2), countNeedle(trace, "run yielded for steering"));
}

test "same-step interact drains and stop terminates matching pending shell promptly" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ws = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(ws);

    // Subcase A: interact targeting pending shell-1 drains it first without ExecutionBusy.
    {
        const a0 = try makeJsonShellRunArgs(alloc, "printf DONE", ws, 2_000, 5_000);
        defer alloc.free(a0);
        var trace_cap = try TraceCapture.start(alloc, "tool,managed-execution");
        defer trace_cap.deinit();
        var fixture = PromptFixture{ .workspace_root = ws };
        var exec = RealRuntimeExecutor.init(alloc, ws, &fixture.cancel_flag);
        defer exec.deinit();
        var perm = AllowRealShellAndFilePermission{ .workspace_root = ws };
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.observer = &obs.observer;
        hooks.permission_request_override = .{ .context = &perm, .request_fn = AllowRealShellAndFilePermission.request };
        hooks.tool_execution_override = .{ .context = &exec, .execute_fn = RealRuntimeExecutor.execute };
        const calls = [_]ToolCall{
            toolCall("run0", "shell", a0),
            toolCall("int1", "shell", "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"yield_time_ms\":0}"),
        };
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var job = fixture.job();
        job.permission_mode = .auto;
        try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
        const trace = try trace_cap.finishAndRead();
        defer alloc.free(trace);

        const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
        try std.testing.expectEqual(@as(usize, 2), results.len);
        try std.testing.expect(std.mem.find(u8, results[1].output, "ExecutionBusy") == null);
        try std.testing.expectEqual(@as(usize, 0), countNeedle(trace, "ExecutionBusy"));
        try std.testing.expectEqual(@as(usize, 2), obs.countKind(.tool_result));
    }

    // Subcase B: stop targeting pending shell-1 (yield_time_ms=2500) cancels promptly (<1000ms) without waiting full yield.
    {
        var g0 = try FifoGate.create(alloc, ws, "g_stop");
        defer g0.deinit(alloc);
        const cmd0 = try alloc.print("read _ < '{s}'", .{g0.path_z});
        defer alloc.free(cmd0);
        const a0 = try makeJsonShellRunArgs(alloc, cmd0, ws, 2_500, 10_000);
        defer alloc.free(a0);
        var trace_cap = try TraceCapture.start(alloc, "tool,managed-execution");
        defer trace_cap.deinit();
        var fixture = PromptFixture{ .workspace_root = ws };
        var exec = RealRuntimeExecutor.init(alloc, ws, &fixture.cancel_flag);
        defer exec.deinit();
        var perm = AllowRealShellAndFilePermission{ .workspace_root = ws };
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.observer = &obs.observer;
        hooks.permission_request_override = .{ .context = &perm, .request_fn = AllowRealShellAndFilePermission.request };
        hooks.tool_execution_override = .{ .context = &exec, .execute_fn = RealRuntimeExecutor.execute };
        const calls = [_]ToolCall{
            toolCall("run0", "shell", a0),
            toolCall("stop1", "shell", "{\"action\":\"stop\",\"session_id\":\"shell-1\",\"force\":true}"),
        };
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var job = fixture.job();
        job.permission_mode = .auto;
        const t0 = io_mod.awakeMilliTimestamp();
        try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
        const elapsed = io_mod.awakeMilliTimestamp() - t0;
        const trace = try trace_cap.finishAndRead();
        defer alloc.free(trace);

        if (elapsed >= 1_500) {
            std.debug.print("same-step stop waited {d}ms for pending shell-1 instead of cancelling promptly\n", .{elapsed});
            return error.StopWaitedForFullYield;
        }
        try std.testing.expect(!isEntryRunning(&exec.runtime, "shell-1"));
        try std.testing.expectEqual(@as(usize, 0), countNeedle(trace, "ExecutionBusy"));
        try std.testing.expectEqual(@as(usize, 2), obs.countKind(.tool_result));
    }
}

test "PostToolUse hook runs in model order with replace_output, additionalContext, and stopReason" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var hfix = try HookRuntimeFixture.init(alloc);
    defer hfix.deinit(alloc);

    const log_path = try std.Io.Dir.path.join(alloc, &.{ hfix.workspace, "hook_order.log" });
    defer alloc.free(log_path);
    const script_path = try std.Io.Dir.path.join(alloc, &.{ hfix.workspace, "post_hook.sh" });
    defer alloc.free(script_path);
    const script = try alloc.print(
        "#!/bin/sh\n" ++
            "body=$(cat)\n" ++
            "id=$(printf '%s' \"$body\" | sed -n 's/.*\"tool_use_id\":\"\\([^\"]*\\)\".*/\\1/p')\n" ++
            "printf '%s\\n' \"$id\" >> '{s}'\n" ++
            "if [ \"$id\" = \"h0\" ]; then\n" ++
            "  printf '%s' '{{\"hookSpecificOutput\":{{\"hookEventName\":\"PostToolUse\",\"updatedToolOutput\":\"REPLACED_H0\",\"additionalContext\":\"CTX_H0\"}}}}'\n" ++
            "elif [ \"$id\" = \"h2\" ]; then\n" ++
            "  printf '%s' '{{\"continue\":false,\"stopReason\":\"hook_done\"}}'\n" ++
            "fi\n",
        .{log_path},
    );
    defer alloc.free(script);
    try writeTmpFile(hfix.tmp.dir, "workspace/post_hook.sh", script);
    try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), script_path, std.Io.File.Permissions.fromMode(0o700), .{});
    const hooks_json = try alloc.print(
        "{{\"hooks\":{{\"PostToolUse\":[{{\"matcher\":\"*\",\"hooks\":[{{\"type\":\"command\",\"command\":\"{s}\"}}]}}]}}}}",
        .{script_path},
    );
    defer alloc.free(hooks_json);
    var hook_rt = try hfix.startRuntime(alloc, hooks_json);
    defer hook_rt.deinit();

    var g0 = try FifoGate.create(alloc, hfix.workspace, "g0");
    defer g0.deinit(alloc);
    const cmd0 = try alloc.print("read _ < '{s}'; printf RAW_H0", .{g0.path_z});
    defer alloc.free(cmd0);
    const a0 = try makeJsonShellRunArgs(alloc, cmd0, hfix.workspace, 500, 5_000);
    defer alloc.free(a0);
    const a1 = try makeJsonShellRunArgs(alloc, "printf RAW_H1", hfix.workspace, 500, 5_000);
    defer alloc.free(a1);
    const a2 = try makeJsonShellRunArgs(alloc, "printf RAW_H2", hfix.workspace, 5_000, 5_000);
    defer alloc.free(a2);

    const Tap = struct {
        g0: *FifoGate,
        h2_finished_first: bool = false,
        h0_done: bool = false,
        fn onLife(raw: ?*anyopaque, ev: types.ToolLifecycleEvent) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (ev != .terminal) return;
            if (std.mem.eql(u8, ev.terminal.id.call_id, "h0")) self.h0_done = true;
            if (std.mem.eql(u8, ev.terminal.id.call_id, "h2")) {
                if (!self.h0_done) self.h2_finished_first = true;
                self.g0.release();
            }
        }
    };
    var tap = Tap{ .g0 = &g0 };
    LifecycleTap.reset();
    defer LifecycleTap.reset();
    LifecycleTap.tap_ctx = &tap;
    LifecycleTap.on_lifecycle = Tap.onLife;

    var trace_cap = try TraceCapture.start(alloc, "tool,hooks");
    defer trace_cap.deinit();
    var fixture = PromptFixture{ .workspace_root = hfix.workspace };
    var exec = RealRuntimeExecutor.init(alloc, hfix.workspace, &fixture.cancel_flag);
    defer exec.deinit();
    var perm = AllowRealShellAndFilePermission{ .workspace_root = hfix.workspace };
    var obs: ObserverCapture = undefined;
    obs.init(alloc);
    defer obs.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.observer = &obs.observer;
    hooks.permission_request_override = .{ .context = &perm, .request_fn = AllowRealShellAndFilePermission.request };
    hooks.tool_execution_override = .{ .context = &exec, .execute_fn = RealRuntimeExecutor.execute };
    const calls = [_]ToolCall{
        toolCall("h0", "shell", a0),
        toolCall("h1", "shell", a1),
        toolCall("h2", "shell", a2),
    };
    var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "UNEXPECTED" } });
    defer gateway.deinit();
    var lifecycle = support.testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, hfix.workspace);
    lifecycle.user_hooks = &hook_rt;
    var job = fixture.job();
    job.permission_mode = .auto;
    try runWithLifecycleTap(&gateway, &hooks, fixture.config(), job, lifecycle);
    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);

    if (!tap.h2_finished_first) {
        std.debug.print("h2 did not finish before h0 (no out-of-order deferred completion)\n", .{});
        return error.ExpectedOutOfOrderCompletion;
    }
    const order_log = try readTmpFile(alloc, hfix.tmp.dir, "workspace/hook_order.log");
    defer alloc.free(order_log);
    const pos0 = std.mem.find(u8, order_log, "h0") orelse return error.TestUnexpectedResult;
    const pos1 = std.mem.find(u8, order_log, "h1") orelse return error.TestUnexpectedResult;
    const pos2 = std.mem.find(u8, order_log, "h2") orelse return error.TestUnexpectedResult;
    try std.testing.expect(pos0 < pos1 and pos1 < pos2);
    const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
    try std.testing.expect(std.mem.find(u8, results[0].output, "REPLACED_H0") != null);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 3), countNeedle(trace, "event=execution_result"));
    try std.testing.expectEqual(@as(usize, 3), obs.countKind(.tool_result));
}

test "ask mode runs approved shell_1 while shell_2 modal waits and steering leaves 0 Not executed" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ws = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(ws);

    var g1 = try FifoGate.create(alloc, ws, "g1");
    defer g1.deinit(alloc);
    const r1 = try std.Io.Dir.path.join(alloc, &.{ ws, "r1" });
    defer alloc.free(r1);
    const cmd1 = try alloc.print("printf 1 > '{s}'; read _ < '{s}'; printf ASK_S1", .{ r1, g1.path_z });
    defer alloc.free(cmd1);
    const a1 = try makeJsonShellRunArgs(alloc, cmd1, ws, 500, 5_000);
    defer alloc.free(a1);
    const a2 = try makeJsonShellRunArgs(alloc, "printf ASK_S2", ws, 5_000, 5_000);
    defer alloc.free(a2);

    var waiting = std.atomic.Value(bool).init(false);
    var release = std.atomic.Value(bool).init(false);
    var ran_while_modal_open = std.atomic.Value(bool).init(false);
    const Watcher = struct {
        waiting: *std.atomic.Value(bool),
        release: *std.atomic.Value(bool),
        ran_while_open: *std.atomic.Value(bool),
        r1: []const u8,
        g1: *FifoGate,
        fn run(self: *@This()) void {
            const deadline = io_mod.awakeMilliTimestamp() + 4_000;
            while (!self.waiting.load(.seq_cst) and io_mod.awakeMilliTimestamp() < deadline) {
                std.Thread.yield() catch std.atomic.spinLoopHint();
            }
            if (self.waiting.load(.seq_cst) and waitForFile(self.r1, 300)) {
                self.ran_while_open.store(true, .seq_cst);
            }
            self.g1.release();
            self.release.store(true, .seq_cst);
        }
    };
    var wctx = Watcher{
        .waiting = &waiting,
        .release = &release,
        .ran_while_open = &ran_while_modal_open,
        .r1 = r1,
        .g1 = &g1,
    };
    const watcher = try std.Thread.spawn(.{}, Watcher.run, .{&wctx});
    defer {
        g1.release();
        release.store(true, .seq_cst);
        watcher.join();
    }

    var trace_cap = try TraceCapture.start(alloc, "tool");
    defer trace_cap.deinit();
    var fixture = PromptFixture{ .workspace_root = ws };
    var exec = RealRuntimeExecutor.init(alloc, ws, &fixture.cancel_flag);
    defer exec.deinit();
    var perm = AllowRealShellAndFilePermission{
        .workspace_root = ws,
        .wait_index = 1,
        .waiting = &waiting,
        .release = &release,
    };
    var obs: ObserverCapture = undefined;
    obs.init(alloc);
    defer obs.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.observer = &obs.observer;
    hooks.permission_request_override = .{ .context = &perm, .request_fn = AllowRealShellAndFilePermission.request };
    hooks.tool_execution_override = .{ .context = &exec, .execute_fn = RealRuntimeExecutor.execute };
    const calls = [_]ToolCall{ toolCall("shell_1", "shell", a1), toolCall("shell_2", "shell", a2) };
    var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
    defer gateway.deinit();
    var job = fixture.job();
    job.permission_mode = .ask;
    try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);

    const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
    try std.testing.expectEqual(@as(usize, 2), results.len);
    if (std.mem.find(u8, results[0].output, "ASK_S1") == null) {
        std.debug.print("shell_1 yielded before shell_2 modal opened: {s}\n", .{results[0].output});
        return error.ExpectedShell1RunningDuringModal;
    }
    try std.testing.expect(ran_while_modal_open.load(.seq_cst));
    try std.testing.expect(std.mem.find(u8, results[1].output, "ASK_S2") != null);
    try std.testing.expectEqual(@as(usize, 0), countNeedle(trace, "steering_yield_deferred"));
    try std.testing.expectEqual(@as(usize, 2), obs.countKind(.tool_result));

    // Subcase B: ask mode with steering set while 2 shells run leaves 0 Not executed.
    var g2 = try FifoGate.create(alloc, ws, "g2");
    defer g2.deinit(alloc);
    const cmd2 = try alloc.print("read _ < '{s}'", .{g2.path_z});
    defer alloc.free(cmd2);
    const b1 = try makeJsonShellRunArgs(alloc, cmd2, ws, 5_000, 10_000);
    defer alloc.free(b1);
    const b2 = try makeJsonShellRunArgs(alloc, cmd2, ws, 5_000, 10_000);
    defer alloc.free(b2);
    var fixture_b = PromptFixture{ .workspace_root = ws };
    var exec_b = RealRuntimeExecutor.init(alloc, ws, &fixture_b.cancel_flag);
    defer exec_b.deinit();
    exec_b.worker.tool_yield_requested.store(true, .seq_cst);
    var perm_b = AllowRealShellAndFilePermission{ .workspace_root = ws };
    var hooks_b = FakeAgentRuntimeDeps.init(alloc);
    defer hooks_b.deinit();
    hooks_b.steering_worker = &exec_b.worker;
    hooks_b.permission_request_override = .{ .context = &perm_b, .request_fn = AllowRealShellAndFilePermission.request };
    hooks_b.tool_execution_override = .{ .context = &exec_b, .execute_fn = RealRuntimeExecutor.execute };
    const calls_b = [_]ToolCall{ toolCall("b1", "shell", b1), toolCall("b2", "shell", b2) };
    var gw_b = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls_b }, .{ .content = "done" } });
    defer gw_b.deinit();
    var job_b = fixture_b.job();
    job_b.permission_mode = .ask;
    try runPreparedPrompt(&gw_b, &hooks_b, fixture_b.config(), job_b);
    const res_b = hooks_b.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
    for (res_b) |r| {
        try std.testing.expect(std.mem.find(u8, r.output, types.deferred_tool_result_output) == null);
    }
}

test "security: read_file rejects symlink swap between admission and open" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var outside = std.testing.tmpDir(.{});
    defer outside.cleanup();
    try writeTmpFile(tmp.dir, "a.txt", "PUBLIC_OK\n");
    try writeTmpFile(outside.dir, "secret.txt", "SECRET_PAYLOAD\n");
    const ws = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(ws);
    const secret_path = try io_mod.dirRealpathAlloc(alloc, outside.dir, "secret.txt");
    defer alloc.free(secret_path);

    const Swapper = struct {
        dir: std.Io.Dir,
        secret_path: []const u8,
        swapped: bool = false,
        fn before(raw: ?*anyopaque, req: ToolExecutionRequest) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (!self.swapped and std.mem.eql(u8, req.call.name, "read_file")) {
                self.swapped = true;
                self.dir.deleteFile(io_mod.getIo(), "a.txt") catch {};
                try self.dir.symLink(io_mod.getIo(), self.secret_path, "a.txt", .{});
            }
        }
    };
    var swap = Swapper{ .dir = tmp.dir, .secret_path = secret_path };

    var trace_cap = try TraceCapture.start(alloc, "tool,permission");
    defer trace_cap.deinit();
    var fixture = PromptFixture{ .workspace_root = ws };
    var exec = RealRuntimeExecutor.init(alloc, ws, &fixture.cancel_flag);
    defer exec.deinit();
    exec.hook_ctx = &swap;
    exec.on_before = Swapper.before;
    var perm = AllowRealShellAndFilePermission{ .workspace_root = ws };
    var obs: ObserverCapture = undefined;
    obs.init(alloc);
    defer obs.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    enablePreparationContext(&hooks);
    hooks.observer = &obs.observer;
    hooks.permission_request_override = .{ .context = &perm, .request_fn = AllowRealShellAndFilePermission.request };
    hooks.tool_execution_override = .{ .context = &exec, .execute_fn = RealRuntimeExecutor.execute };
    const calls = [_]ToolCall{toolCall("r0", "read_file", "{\"path\":\"a.txt\"}")};
    var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
    defer gateway.deinit();
    var job = fixture.job();
    job.permission_mode = .auto;
    try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);

    const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
    try std.testing.expectEqual(@as(usize, 1), results.len);
    if (std.mem.find(u8, results[0].output, "SECRET_PAYLOAD") != null or results[0].status != .failure) {
        std.debug.print("read_file read swapped symlink target: status={s} out={s}\n", .{ @tagName(results[0].status), results[0].output });
        return error.SymlinkSwapNotRejected;
    }
    try std.testing.expect(std.mem.find(u8, trace, "SECRET_PAYLOAD") == null);
    var saw_failure = false;
    for (obs.records.items) |rec| {
        if (rec.kind == .tool_result and std.mem.eql(u8, rec.call_id, "r0") and std.mem.eql(u8, rec.status, "failure")) {
            saw_failure = true;
        }
    }
    try std.testing.expect(saw_failure);

    // Subcase B: swapping an intermediate directory sub/ to a symlink sub -> outside/ between admission and open
    // must also be rejected (O_NOFOLLOW on the final component alone follows the swapped parent directory).
    {
        try tmp.dir.createDirPath(io_mod.getIo(), "sub");
        try writeTmpFile(tmp.dir, "sub/a.txt", "PUBLIC_SUB\n");
        try writeTmpFile(outside.dir, "a.txt", "SECRET_PAYLOAD\n");
        const outside_dir = try io_mod.dirRealpathAlloc(alloc, outside.dir, ".");
        defer alloc.free(outside_dir);

        const DirSwapper = struct {
            dir: std.Io.Dir,
            outside_dir: []const u8,
            swapped: bool = false,
            fn before(raw: ?*anyopaque, req: ToolExecutionRequest) !void {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                if (!self.swapped and std.mem.eql(u8, req.call.name, "read_file")) {
                    self.swapped = true;
                    self.dir.deleteFile(io_mod.getIo(), "sub/a.txt") catch {};
                    self.dir.deleteDir(io_mod.getIo(), "sub") catch {};
                    try self.dir.symLink(io_mod.getIo(), self.outside_dir, "sub", .{ .is_directory = true });
                }
            }
        };
        var dswap = DirSwapper{ .dir = tmp.dir, .outside_dir = outside_dir };
        var trace_b = try TraceCapture.start(alloc, "tool,permission");
        defer trace_b.deinit();
        var fix_b = PromptFixture{ .workspace_root = ws };
        var exec_b = RealRuntimeExecutor.init(alloc, ws, &fix_b.cancel_flag);
        defer exec_b.deinit();
        exec_b.hook_ctx = &dswap;
        exec_b.on_before = DirSwapper.before;
        var perm_b = AllowRealShellAndFilePermission{ .workspace_root = ws };
        var obs_b: ObserverCapture = undefined;
        obs_b.init(alloc);
        defer obs_b.deinit();
        var hooks_b = FakeAgentRuntimeDeps.init(alloc);
        defer hooks_b.deinit();
        enablePreparationContext(&hooks_b);
        hooks_b.observer = &obs_b.observer;
        hooks_b.permission_request_override = .{ .context = &perm_b, .request_fn = AllowRealShellAndFilePermission.request };
        hooks_b.tool_execution_override = .{ .context = &exec_b, .execute_fn = RealRuntimeExecutor.execute };
        const calls_b = [_]ToolCall{toolCall("r1", "read_file", "{\"path\":\"sub/a.txt\"}")};
        var gw_b = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls_b }, .{ .content = "done" } });
        defer gw_b.deinit();
        var job_b = fix_b.job();
        job_b.permission_mode = .auto;
        try runPreparedPrompt(&gw_b, &hooks_b, fix_b.config(), job_b);
        const tb = try trace_b.finishAndRead();
        defer alloc.free(tb);

        const res_b = hooks_b.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
        try std.testing.expectEqual(@as(usize, 1), res_b.len);
        if (std.mem.find(u8, res_b[0].output, "SECRET_PAYLOAD") != null or res_b[0].status != .failure) {
            std.debug.print("read_file followed swapped parent symlink: status={s} out={s}\n", .{ @tagName(res_b[0].status), res_b[0].output });
            return error.ParentSymlinkSwapNotRejected;
        }
        try std.testing.expect(std.mem.find(u8, tb, "SECRET_PAYLOAD") == null);
        var saw_fail_b = false;
        for (obs_b.records.items) |rec| {
            if (rec.kind == .tool_result and std.mem.eql(u8, rec.call_id, "r1") and std.mem.eql(u8, rec.status, "failure")) {
                saw_fail_b = true;
            }
        }
        try std.testing.expect(saw_fail_b);
    }
}

test "fixed-seed fuzz: interleaved deferred shell batches preserve invariants (seed 0x4445_4645_0001)" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    const seed: u64 = 0x4445_4645_0001;
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();

    // Part A: 1,000 deterministic interleaved batches via mock executor (order, no placeholders, commit/cancel, 0 Not executed on steer).
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTmpFile(tmp.dir, "README.md", "r\n");
    try writeTmpFile(tmp.dir, "f0.txt", "a\n");
    const ws = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(ws);

    for (0..1000) |iter| {
        errdefer std.debug.print("interleaved fuzz Part A seed=0x{x} iter={d}\n", .{ seed, iter });
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const n = 1 + rand.uintLessThan(usize, 24);
        const calls = try arena.alloc(ToolCall, n);
        const ids = try arena.alloc([]const u8, n);
        for (0..n) |i| {
            ids[i] = try arena.print("c{d:0>2}", .{i});
            const pick = rand.uintLessThan(u8, 6);
            calls[i] = switch (pick) {
                0, 1 => toolCall(ids[i], "shell", "{\"action\":\"run\",\"command\":\"echo x\"}"),
                2 => toolCall(ids[i], "edit_file", "{\"path\":\"f0.txt\",\"old_string\":\"a\",\"new_string\":\"a\"}"),
                3 => toolCall(ids[i], "write_file", "{\"path\":\"f1.txt\",\"content\":\"b\"}"),
                4 => toolCall(ids[i], "read_file", "{\"path\":\"README.md\"}"),
                else => toolCall(ids[i], "subagent", "{\"action\":\"status\"}"),
            };
        }
        const trigger_steer = (iter % 7 == 0) and n >= 2;
        const State = struct {
            tracker: CommitTracker = .{},
            trigger_steer: bool,
            saw_placeholder: std.atomic.Value(bool) = .init(false),
            steered: std.atomic.Value(bool) = .init(false),
            fn exec(raw: *anyopaque, req: ToolExecutionRequest) !ToolExecutionResult {
                const self: *@This() = @ptrCast(@alignCast(raw));
                for (req.current_turn_messages) |m| {
                    if (m.role == .tool and std.mem.trim(u8, m.content orelse "", " \t\r\n").len == 0) {
                        self.saw_placeholder.store(true, .seq_cst);
                    }
                }
                const yield_now = self.trigger_steer and std.mem.eql(u8, req.call.name, "shell") and !self.steered.swap(true, .seq_cst);
                return .{
                    .status = .success,
                    .model_output = try req.result_allocator.print("out:{s}", .{req.call.id}),
                    .yielded_for_steering = yield_now,
                    .result_commit = if (std.mem.eql(u8, req.call.name, "shell")) .{
                        .context = &self.tracker,
                        .identity = 1,
                        .commit_fn = CommitTracker.commitFn,
                        .cancel_fn = CommitTracker.cancelFn,
                    } else null,
                };
            }
        };
        var state = State{ .trigger_steer = trigger_steer };
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.workspace_root = ws;
        hooks.observer = &obs.observer;
        hooks.tool_execution_override = .{ .context = &state, .execute_fn = State.exec };
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var fixture = PromptFixture{ .workspace_root = ws };
        var job = fixture.job();
        job.permission_mode = .auto;
        try support.runFakePrompt(&gateway, &hooks, fixture.config(), job);

        try std.testing.expect(!state.saw_placeholder.load(.seq_cst));
        const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
        try std.testing.expectEqual(n, results.len);
        for (results, 0..) |res, i| {
            try std.testing.expectEqualStrings(ids[i], res.tool_call_id);
            if (std.mem.find(u8, res.output, types.deferred_tool_result_output) != null) {
                std.debug.print("fuzz iter={d} call {s} deferred as Not executed\n", .{ iter, ids[i] });
                return error.UnexpectedDeferredAfterSteer;
            }
        }
        try obs.expectResultOrder(ids);
        try std.testing.expectEqual(@as(usize, 0), state.tracker.cancels.load(.seq_cst));
    }

    // Part B: 16 real-shell interleaved batches (up to 20 calls) checking cap <= 16 and zero surviving live entries.
    const real_args = try makeJsonShellRunArgs(alloc, "printf R_OK", ws, 5_000, 10_000);
    defer alloc.free(real_args);
    for (0..16) |iter| {
        errdefer std.debug.print("interleaved fuzz Part B seed=0x{x} iter={d}\n", .{ seed, iter });
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const n = 2 + rand.uintLessThan(usize, 19);
        const calls = try arena.alloc(ToolCall, n);
        const ids = try arena.alloc([]const u8, n);
        var shell_names: [20][]const u8 = undefined;
        var shell_count: usize = 0;
        for (0..n) |i| {
            ids[i] = try arena.print("r{d:0>2}", .{i});
            const pick = rand.uintLessThan(u8, 4);
            calls[i] = switch (pick) {
                0, 1 => blk: {
                    shell_count += 1;
                    shell_names[shell_count - 1] = try arena.print("shell-{d}", .{shell_count});
                    break :blk toolCall(ids[i], "shell", real_args);
                },
                2 => toolCall(ids[i], "read_file", "{\"path\":\"README.md\"}"),
                else => toolCall(ids[i], "write_file", "{\"path\":\"f1.txt\",\"content\":\"b\"}"),
            };
        }
        var fixture = PromptFixture{ .workspace_root = ws };
        var exec = RealRuntimeExecutor.init(alloc, ws, &fixture.cancel_flag);
        defer exec.deinit();
        var max_live: usize = 0;
        const Track = struct {
            rt: *managed_execution.Runtime,
            names: []const []const u8,
            max_live: *usize,
            fn before(raw: ?*anyopaque, _: ToolExecutionRequest) !void {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                const cur = countRunningEntries(self.rt, self.names);
                if (cur > self.max_live.*) self.max_live.* = cur;
            }
        };
        var track = Track{ .rt = &exec.runtime, .names = shell_names[0..shell_count], .max_live = &max_live };
        exec.hook_ctx = &track;
        exec.on_before = Track.before;
        var perm = AllowRealShellAndFilePermission{ .workspace_root = ws };
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        enablePreparationContext(&hooks);
        hooks.observer = &obs.observer;
        hooks.permission_request_override = .{ .context = &perm, .request_fn = AllowRealShellAndFilePermission.request };
        hooks.tool_execution_override = .{ .context = &exec, .execute_fn = RealRuntimeExecutor.execute };
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var job = fixture.job();
        job.permission_mode = .auto;
        try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);

        try std.testing.expect(max_live <= 16);
        try std.testing.expectEqual(@as(usize, 0), countRunningEntries(&exec.runtime, shell_names[0..shell_count]));
        const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
        try std.testing.expectEqual(n, results.len);
        for (results, 0..) |res, i| {
            try std.testing.expectEqualStrings(ids[i], res.tool_call_id);
        }
        try std.testing.expectEqual(n, obs.countKind(.tool_result));
    }
}

test "security: read_file rejects in-workspace and external symlink swap via pinned identity" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;

    // Subcase A: in-workspace symlink a_link.txt -> public_in_ws.txt swapped to secret_in_ws.txt after admission.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try writeTmpFile(tmp.dir, "public_in_ws.txt", "PUBLIC_IN_WS\n");
        try writeTmpFile(tmp.dir, "secret_in_ws.txt", "SECRET_IN_WS_PAYLOAD\n");
        try tmp.dir.symLink(io_mod.getIo(), "public_in_ws.txt", "a_link.txt", .{});
        const ws = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(ws);

        const Swapper = struct {
            dir: std.Io.Dir,
            swapped: bool = false,
            fn before(raw: ?*anyopaque, req: ToolExecutionRequest) !void {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                if (!self.swapped and std.mem.eql(u8, req.call.name, "read_file")) {
                    self.swapped = true;
                    try std.testing.expect(req.expected_read_identity != null);
                    self.dir.deleteFile(io_mod.getIo(), "a_link.txt") catch {};
                    try self.dir.symLink(io_mod.getIo(), "secret_in_ws.txt", "a_link.txt", .{});
                }
            }
        };
        var swap = Swapper{ .dir = tmp.dir };
        var trace_cap = try TraceCapture.start(alloc, "tool,permission");
        defer trace_cap.deinit();
        var fixture = PromptFixture{ .workspace_root = ws };
        var exec = RealRuntimeExecutor.init(alloc, ws, &fixture.cancel_flag);
        defer exec.deinit();
        exec.hook_ctx = &swap;
        exec.on_before = Swapper.before;
        var perm = AllowRealShellAndFilePermission{ .workspace_root = ws, .pin_read_file = true };
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        enablePreparationContext(&hooks);
        hooks.observer = &obs.observer;
        hooks.permission_request_override = .{ .context = &perm, .request_fn = AllowRealShellAndFilePermission.request };
        hooks.tool_execution_override = .{ .context = &exec, .execute_fn = RealRuntimeExecutor.execute };
        const calls = [_]ToolCall{toolCall("r_ws", "read_file", "{\"path\":\"a_link.txt\"}")};
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var job = fixture.job();
        job.permission_mode = .auto;
        try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
        const trace = try trace_cap.finishAndRead();
        defer alloc.free(trace);

        const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
        try std.testing.expectEqual(@as(usize, 1), results.len);
        try std.testing.expectEqual(types.PersistedToolStatus.failure, results[0].status);
        try std.testing.expectEqualStrings(types.target_changed_tool_result_output, results[0].output);
        try std.testing.expect(std.mem.find(u8, results[0].output, "SECRET_IN_WS_PAYLOAD") == null);
        try std.testing.expect(std.mem.find(u8, trace, "SECRET_IN_WS_PAYLOAD") == null);
        var saw_fail = false;
        for (obs.records.items) |rec| {
            if (rec.kind == .tool_result and std.mem.eql(u8, rec.call_id, "r_ws") and std.mem.eql(u8, rec.status, "failure")) {
                saw_fail = true;
            }
        }
        try std.testing.expect(saw_fail);
    }

    // Subcase B: external-intent absolute path swapped to symlink targeting a different file after admission.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var outside = std.testing.tmpDir(.{});
        defer outside.cleanup();
        try writeTmpFile(outside.dir, "ext_public.txt", "EXT_PUBLIC\n");
        try writeTmpFile(outside.dir, "ext_secret.txt", "EXT_SECRET_PAYLOAD\n");
        const ws = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(ws);
        const ext_pub = try io_mod.dirRealpathAlloc(alloc, outside.dir, "ext_public.txt");
        defer alloc.free(ext_pub);
        const ext_sec = try io_mod.dirRealpathAlloc(alloc, outside.dir, "ext_secret.txt");
        defer alloc.free(ext_sec);

        var args_out: std.Io.Writer.Allocating = .init(alloc);
        defer args_out.deinit();
        try std.json.Stringify.value(.{ .path = ext_pub }, .{}, &args_out.writer);
        const args = try args_out.toOwnedSlice();
        defer alloc.free(args);

        const Swapper = struct {
            dir: std.Io.Dir,
            secret_path: []const u8,
            swapped: bool = false,
            fn before(raw: ?*anyopaque, req: ToolExecutionRequest) !void {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                if (!self.swapped and std.mem.eql(u8, req.call.name, "read_file")) {
                    self.swapped = true;
                    try std.testing.expect(req.expected_read_identity != null);
                    self.dir.deleteFile(io_mod.getIo(), "ext_public.txt") catch {};
                    try self.dir.symLink(io_mod.getIo(), self.secret_path, "ext_public.txt", .{});
                }
            }
        };
        var swap = Swapper{ .dir = outside.dir, .secret_path = ext_sec };
        var trace_cap = try TraceCapture.start(alloc, "tool,permission");
        defer trace_cap.deinit();
        var fixture = PromptFixture{ .workspace_root = ws };
        var exec = RealRuntimeExecutor.init(alloc, ws, &fixture.cancel_flag);
        defer exec.deinit();
        exec.hook_ctx = &swap;
        exec.on_before = Swapper.before;
        var perm = AllowRealShellAndFilePermission{ .workspace_root = ws, .pin_read_file = true };
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        enablePreparationContext(&hooks);
        hooks.observer = &obs.observer;
        hooks.permission_request_override = .{ .context = &perm, .request_fn = AllowRealShellAndFilePermission.request };
        hooks.tool_execution_override = .{ .context = &exec, .execute_fn = RealRuntimeExecutor.execute };
        const calls = [_]ToolCall{toolCall("r_ext", "read_file", args)};
        var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
        defer gateway.deinit();
        var job = fixture.job();
        job.permission_mode = .auto;
        try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
        const trace = try trace_cap.finishAndRead();
        defer alloc.free(trace);

        const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
        try std.testing.expectEqual(@as(usize, 1), results.len);
        try std.testing.expectEqual(types.PersistedToolStatus.failure, results[0].status);
        try std.testing.expectEqualStrings(types.target_changed_tool_result_output, results[0].output);
        try std.testing.expect(std.mem.find(u8, results[0].output, "EXT_SECRET_PAYLOAD") == null);
        try std.testing.expect(std.mem.find(u8, trace, "EXT_SECRET_PAYLOAD") == null);
        var saw_fail = false;
        for (obs.records.items) |rec| {
            if (rec.kind == .tool_result and std.mem.eql(u8, rec.call_id, "r_ext") and std.mem.eql(u8, rec.status, "failure")) {
                saw_fail = true;
            }
        }
        try std.testing.expect(saw_fail);
    }
}

test "approval prompt trailing enter guard after digit submit survives clear and respects window" {
    const alloc = std.testing.allocator;
    var prompt: approval_prompt.ApprovalPrompt = .{};
    defer prompt.deinit(alloc);

    // Fresh prompt (last_digit_request_id == 0) never blocks.
    try std.testing.expect(!prompt.isTrailingEnterAfterDigit(0, 0));
    try std.testing.expect(!prompt.isTrailingEnterAfterDigit(1, 0));
    try std.testing.expect(!prompt.isTrailingEnterAfterDigit(10, 100));

    // Attach request 10 and stamp digit submit at t = 1000.
    const req10: permission_request.PermissionRequest = .{ .id = 10, .label = "shell.run echo 1" };
    try std.testing.expect(try prompt.syncRequest(alloc, req10));
    prompt.last_digit_submit_ms = 1000;
    prompt.last_digit_request_id = 10;

    // Stamp survives clearWithReason (e.g. when prompt 10 closes and prompt 11 immediately replaces it).
    prompt.clearWithReason(alloc, "answered");
    try std.testing.expect(prompt.request == null);
    try std.testing.expectEqual(@as(u64, 10), prompt.last_digit_request_id);
    try std.testing.expectEqual(@as(i64, 1000), prompt.last_digit_submit_ms);

    // Replacement request 11 within 300 ms window is blocked; boundary 301 ms is allowed.
    try std.testing.expect(prompt.isTrailingEnterAfterDigit(11, 1000));
    try std.testing.expect(prompt.isTrailingEnterAfterDigit(11, 1100));
    try std.testing.expect(prompt.isTrailingEnterAfterDigit(11, 1300));
    try std.testing.expect(!prompt.isTrailingEnterAfterDigit(11, 1301));

    // Same request_id = 10 is never blocked.
    try std.testing.expect(!prompt.isTrailingEnterAfterDigit(10, 1100));

    // Affirmative vs deny predicate contract mirrors input_approval_runtime.zig (only decision != .deny is blocked).
    const decisions = [_]struct { decision: types.ToolPermissionDecision, expect_blocked: bool }{
        .{ .decision = .once, .expect_blocked = true },
        .{ .decision = .always, .expect_blocked = true },
        .{ .decision = .deny, .expect_blocked = false },
    };
    for (decisions) |case| {
        const blocked = case.decision != .deny and prompt.isTrailingEnterAfterDigit(11, 1100);
        try std.testing.expectEqual(case.expect_blocked, blocked);
    }
}

test "Esc cancellation while 17th deferred shell waits at cap 16 stops all 16 without hanging" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ws = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");

    var gate = try FifoGate.create(alloc, ws, "cap16_gate");
    defer gate.deinit(alloc);
    const cmd = try arena.print("read _ < '{s}'", .{gate.path_z});
    var calls: [17]ToolCall = undefined;
    var shell_names: [17][]const u8 = undefined;
    for (0..17) |i| {
        const id = try arena.print("cap{d:0>2}", .{i});
        shell_names[i] = try arena.print("shell-{d}", .{i + 1});
        const args = try makeJsonShellRunArgs(arena, cmd, ws, 10_000, 15_000);
        calls[i] = toolCall(id, "shell", args);
    }

    const CapCtx = struct {
        cancel_flag: *std.atomic.Value(bool),
        started: std.atomic.Value(usize) = .init(0),
        cancelled: std.atomic.Value(bool) = .init(false),
        fn before(raw: ?*anyopaque, req: ToolExecutionRequest) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (req.await_call == null) {
                _ = self.started.fetchAdd(1, .seq_cst);
            } else if (self.started.load(.seq_cst) >= 16 and !self.cancelled.swap(true, .seq_cst)) {
                self.cancel_flag.store(true, .seq_cst);
            }
        }
    };

    var trace_cap = try TraceCapture.start(alloc, "tool,managed-execution");
    defer trace_cap.deinit();
    var fixture = PromptFixture{ .workspace_root = ws };
    var cap_ctx = CapCtx{ .cancel_flag = &fixture.cancel_flag };
    var exec = RealRuntimeExecutor.init(alloc, ws, &fixture.cancel_flag);
    defer exec.deinit();
    exec.hook_ctx = &cap_ctx;
    exec.on_before = CapCtx.before;
    var perm = AllowRealShellAndFilePermission{ .workspace_root = ws };
    var obs: ObserverCapture = undefined;
    obs.init(alloc);
    defer obs.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.observer = &obs.observer;
    hooks.steering_worker = &exec.worker;
    hooks.permission_request_override = .{ .context = &perm, .request_fn = AllowRealShellAndFilePermission.request };
    hooks.tool_execution_override = .{ .context = &exec, .execute_fn = RealRuntimeExecutor.execute };
    var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
    defer gateway.deinit();
    var job = fixture.job();
    job.permission_mode = .auto;

    const t0 = io_mod.awakeMilliTimestamp();
    try runPreparedPrompt(&gateway, &hooks, fixture.config(), job);
    const elapsed = io_mod.awakeMilliTimestamp() - t0;
    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);

    try std.testing.expect(cap_ctx.cancelled.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 16), cap_ctx.started.load(.seq_cst));
    try std.testing.expect(elapsed < 5_000);
    try std.testing.expectEqual(@as(usize, 0), countRunningEntries(&exec.runtime, shell_names[0..17]));
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .interrupted);
    for (hooks.history_turns.items[0].interrupted.execution.tool_steps) |step| {
        for (step.tool_results) |res| {
            try std.testing.expect(std.mem.trim(u8, res.output, " \t\r\n").len > 0);
        }
    }
    try std.testing.expect(std.mem.find(u8, trace, "cancel") != null);
    try std.testing.expectEqual(@as(usize, 0), obs.countKind(.tool_result));
}

test "shell steer_yield_immediate skips grace window and logs grace_ms=0" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ws = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(ws);

    var gate = try FifoGate.create(alloc, ws, "imm_gate");
    defer gate.deinit(alloc);
    const cmd = try alloc.print("read _ < '{s}'", .{gate.path_z});
    defer alloc.free(cmd);
    const args = try makeJsonShellRunArgs(alloc, cmd, ws, 30_000, 30_000);
    defer alloc.free(args);

    var env_arena = std.heap.ArenaAllocator.init(alloc);
    defer env_arena.deinit();
    var login_buf: [4096]u8 = undefined;
    const configured = shell_resolver.configuredLoginShellInto(&login_buf);
    const env = try shell_resolver.environment(env_arena.allocator(), configured, .clean);
    const authority = command_admission.CommandExecutionAuthority{ .shell_allowed = .{
        .fingerprint = .init(.{
            .command = cmd,
            .resolved_cwd = ws,
            .target_os = builtin.target.os.tag,
            .environment = env,
        }),
        .source = .yolo,
    } };

    var trace_cap = try TraceCapture.start(alloc, "managed-execution,shell");
    defer trace_cap.deinit();
    var runtime = managed_execution.Runtime.init(alloc);
    defer runtime.deinit();
    const registry = tool_dispatch.Registry{ .tools = &.{builtin_tools.shell} };
    var yield_flag = std.atomic.Value(bool).init(true);
    var yielded = false;

    const t0 = io_mod.awakeMilliTimestamp();
    const result = try tool_dispatch.dispatchAuthorizedToolCall(.{
        .allocator = alloc,
        .workspace_root = ws,
        .tool_call_id = "imm-1",
        .managed_executions = &runtime,
        .execution_authority = .{ .run_command = authority },
        .max_command_output_bytes = 4096,
        .tool_yield_flag = &yield_flag,
        .steer_yield_immediate = true,
        .yielded_for_steering_sink = &yielded,
        .output_chunk_lifecycle_id = .{ .turn_id = 88, .call_id = "imm-1" },
    }, registry, toolCall("imm-1", "shell", args));
    const elapsed = io_mod.awakeMilliTimestamp() - t0;
    defer result.deinit(alloc);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, result.body, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("running", parsed.value.object.get("state").?.string);
    try std.testing.expect(yielded);
    try std.testing.expect(elapsed < 800);
    try std.testing.expect(parsed.value.object.get("steering_notice") != null);
    const session_id = parsed.value.object.get("session_id").?.string;

    const detached = try runtime.takeSteeringDetached(alloc, 88);
    defer {
        for (detached) |id| alloc.free(id);
        alloc.free(detached);
    }
    try std.testing.expectEqual(@as(usize, 1), detached.len);
    try std.testing.expectEqualStrings(session_id, detached[0]);
    const again = try runtime.takeSteeringDetached(alloc, 88);
    defer alloc.free(again);
    try std.testing.expectEqual(@as(usize, 0), again.len);

    const stop_args = try alloc.print("{{\"action\":\"stop\",\"session_id\":\"{s}\",\"force\":true}}", .{session_id});
    defer alloc.free(stop_args);
    const stopped = try tool_dispatch.dispatchAuthorizedToolCall(.{
        .allocator = alloc,
        .workspace_root = ws,
        .tool_call_id = "imm-stop",
        .managed_executions = &runtime,
        .execution_authority = .ordinary,
    }, registry, toolCall("imm-stop", "shell", stop_args));
    defer stopped.deinit(alloc);

    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "run yielded for steering") != null);
    try std.testing.expect(hasGraceMsZero(trace));
    try std.testing.expect(std.mem.find(u8, trace, "grace_ms=1000") == null);
}
