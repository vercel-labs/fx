const std = @import("std");
const builtin = @import("builtin");

const builtin_context = @import("../../../../builtins/context.zig");
const builtin_tools = @import("../../../../builtins/tools.zig");
const edit_file_impl = @import("../../../../tools/filesystem/edit_file.zig");
const write_file_impl = @import("../../../../tools/filesystem/write_file.zig");
const managed_execution = @import("../../../execution/managed_execution.zig");
const lifecycle_hooks = @import("../../../hooks/hooks.zig");
const hooks_host = @import("../../../hooks_host/hooks_host.zig");
const approval_prompt = @import("../../../permissions/approval_prompt.zig");
const permission_auto_classifier = @import("../../../permissions/auto_classifier.zig");
const command_admission = @import("../../../permissions/command_admission.zig");
const permission_request = @import("../../../permissions/permission_request.zig");
const permissions = @import("../../../permissions/permissions.zig");
const session_runtime = @import("../../../session/session.zig");
const debug_trace = @import("../../../shared/debug_trace.zig");
const io_mod = @import("../../../shared/io.zig");
const profile_paths = @import("../../../shared/profile_paths.zig");
const types = @import("../../../shared/types.zig");
const shell_resolver = @import("../../../terminal/shell_resolver.zig");
const command_output_content = @import("../../../tooling/command_output_content.zig");
const file_mutation_contract = @import("../../../tooling/file_mutation_contract.zig");
const model_tool_schema = @import("../../../tooling/model_tool_schema.zig");
const tool_admission = @import("../../../tooling/tool_admission.zig");
const tool_dispatch = @import("../../../tooling/tool_dispatch.zig");
const tool_runtime = @import("../../../tooling/tool_runtime.zig");
const pathing = @import("../../../workspace/pathing.zig");
const worker_runtime = @import("../../worker_runtime.zig");
const runtime_agent = @import("../agent.zig");
const runtime_config = @import("../config.zig");
const runtime_deps = @import("../deps.zig");
const runtime_lifecycle = @import("../lifecycle.zig");
const observation = @import("../observation.zig");
const runtime_orchestrator = @import("../orchestrator.zig");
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

const expected_shell_parallel_sentence =
    "All calls in one step run in parallel; for order, chain with && or use a later step.";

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

const ObservedKind = enum { tool_start, tool_end, tool_result };

const ObservedRecord = struct {
    kind: ObservedKind,
    call_id: []u8,
    status: []u8,
};

const ObserverCapture = struct {
    alloc: Allocator,
    mutex: std.Io.Mutex = .init,
    records: std.ArrayList(ObservedRecord) = .empty,
    active: usize = 0,
    max_active: usize = 0,
    observer: observation.Observer = undefined,

    fn init(self: *ObserverCapture, alloc: Allocator) void {
        self.* = .{ .alloc = alloc };
        self.observer = .{ .sink = .{ .context = self, .emit_fn = emit } };
    }

    fn deinit(self: *ObserverCapture) void {
        for (self.records.items) |rec| {
            self.alloc.free(rec.call_id);
            self.alloc.free(rec.status);
        }
        self.records.deinit(self.alloc);
    }

    fn emit(raw: *anyopaque, _: usize, event: observation.Event) void {
        const self: *ObserverCapture = @ptrCast(@alignCast(raw));
        const info: ?struct { ObservedKind, []const u8, []const u8 } = switch (event) {
            .tool_start => |ev| .{ .tool_start, ev.call.id, "" },
            .tool_end => |ev| .{ .tool_end, ev.call.id, ev.status },
            .tool_result => |ev| .{ .tool_result, ev.call.id, @tagName(ev.status) },
            else => null,
        };
        const fields = info orelse return;
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (fields[0] == .tool_start) {
            self.active += 1;
            if (self.active > self.max_active) self.max_active = self.active;
        } else if (fields[0] == .tool_end and self.active > 0) {
            self.active -= 1;
        }
        const id = self.alloc.dupe(u8, fields[1]) catch return;
        errdefer self.alloc.free(id);
        const st = self.alloc.dupe(u8, fields[2]) catch return;
        self.records.append(self.alloc, .{ .kind = fields[0], .call_id = id, .status = st }) catch {
            self.alloc.free(st);
            self.alloc.free(id);
        };
    }

    fn count(self: *const ObserverCapture, kind: ObservedKind) usize {
        var n: usize = 0;
        for (self.records.items) |r| if (r.kind == kind) {
            n += 1;
        };
        return n;
    }

    fn countFor(self: *const ObserverCapture, kind: ObservedKind, id: []const u8) usize {
        var n: usize = 0;
        for (self.records.items) |r| if (r.kind == kind and std.mem.eql(u8, r.call_id, id)) {
            n += 1;
        };
        return n;
    }

    fn hasStatus(self: *const ObserverCapture, kind: ObservedKind, id: []const u8, status: []const u8) bool {
        for (self.records.items) |r| {
            if (r.kind == kind and std.mem.eql(u8, r.call_id, id) and std.mem.eql(u8, r.status, status)) return true;
        }
        return false;
    }

    fn expectResultOrder(self: *const ObserverCapture, expected_ids: []const []const u8) !void {
        var seen: usize = 0;
        for (self.records.items) |r| {
            if (r.kind != .tool_result) continue;
            try std.testing.expect(seen < expected_ids.len);
            try std.testing.expectEqualStrings(expected_ids[seen], r.call_id);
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
        _ = (@as(*CommitTracker, @ptrCast(@alignCast(raw)))).commits.fetchAdd(1, .seq_cst);
    }
    fn cancelFn(raw: *anyopaque, _: u64) void {
        _ = (@as(*CommitTracker, @ptrCast(@alignCast(raw)))).cancels.fetchAdd(1, .seq_cst);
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

fn waitForFile(path: []const u8, timeout_ms: i64) bool {
    const deadline = io_mod.awakeMilliTimestamp() + timeout_ms;
    while (io_mod.awakeMilliTimestamp() < deadline) {
        if (std.Io.Dir.cwd().statFile(io_mod.getIo(), path, .{})) |_| return true else |_| {}
        std.Thread.yield() catch std.atomic.spinLoopHint();
    }
    return if (std.Io.Dir.cwd().statFile(io_mod.getIo(), path, .{})) |_| true else |_| false;
}

fn isEntryRunning(runtime: *managed_execution.Runtime, id: []const u8) bool {
    return (runtime.stateFor(id) orelse return false) == .running;
}

fn countRunning(runtime: *managed_execution.Runtime, ids: []const []const u8) usize {
    var n: usize = 0;
    for (ids) |id| if (isEntryRunning(runtime, id)) {
        n += 1;
    };
    return n;
}

fn parseJsonString(arena: Allocator, raw: []const u8, key: []const u8) ?[]const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch return null;
    if (parsed != .object) return null;
    const val = parsed.object.get(key) orelse return null;
    return if (val == .string) val.string else null;
}

fn shellRunArgs(alloc: Allocator, cmd: []const u8, cwd: []const u8, yield_ms: u32, timeout_ms: u32) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try std.json.Stringify.value(.{
        .action = "run",
        .command = cmd,
        .cwd = cwd,
        .profile = "clean",
        .yield_time_ms = yield_ms,
        .timeout_ms = timeout_ms,
    }, .{}, &out.writer);
    return out.toOwnedSlice();
}

fn shellRunAuth(arena: Allocator, cmd: []const u8, cwd: []const u8) !command_admission.CommandExecutionAuthority {
    var login_buf: [4096]u8 = undefined;
    const env = try shell_resolver.environment(arena, shell_resolver.configuredLoginShellInto(&login_buf), .clean);
    return .{ .shell_allowed = .{
        .fingerprint = .init(.{
            .command = cmd,
            .resolved_cwd = try io_mod.realpathAlloc(arena, cwd),
            .target_os = builtin.target.os.tag,
            .environment = env,
        }),
        .source = .yolo,
    } };
}

fn hasGraceMsZero(trace: []const u8) bool {
    var start: usize = 0;
    while (std.mem.findPos(u8, trace, start, "grace_ms=0")) |pos| : (start = pos + 1) {
        const after = pos + "grace_ms=0".len;
        if (after == trace.len or !std.ascii.isDigit(trace[after])) return true;
    }
    return false;
}

fn discardChunk(_: *anyopaque, _: ?types.ToolLifecycleId, _: command_output_content.Stream, _: []const u8) anyerror!void {}

fn forwardPreparedPerm(
    raw_ctx: *anyopaque,
    arena: Allocator,
    call: ToolCall,
    _: *tool_admission.PreparedFileMutationCall,
    review_turn: permission_auto_classifier.ReviewTurnContext,
    mode: types.PermissionMode,
    grants: []const types.PermissionGrant,
    live: ?tool_contracts.LiveToolAuthority,
    adv: []const []const u8,
) anyerror!command_admission.PermissionOutcome {
    const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw_ctx));
    return self.deps().request_tool_permission(raw_ctx, arena, call, review_turn, mode, grants, live, null, adv, null);
}

fn validateWithTestRegistry(_: *anyopaque, arena: Allocator, call: ToolCall) anyerror!tool_contracts.ToolCallValidationTexts {
    var display: ?[]u8 = null;
    return switch (try tool_dispatch.validateRegisteredToolCall(
        .{ .allocator = arena, .scratch_allocator = arena, .workspace_root = ".", .display_output_sink = &display },
        .{ .tools = support.test_tools[0..] },
        call,
    )) {
        .not_registered => .{ .result = .not_registered },
        .valid => .{ .result = .{ .valid = .{} } },
        .failure => |reason| .{ .result = .{ .failure = reason }, .display_output = display },
    };
}

const LifecycleTap = struct {
    var orig_life: ?@FieldType(runtime_deps.AgentRuntimeDeps, "push_tool_lifecycle") = null;
    var orig_ev: ?@FieldType(runtime_deps.AgentRuntimeDeps, "push_event") = null;
    var ctx: ?*anyopaque = null;
    var on_life: ?*const fn (?*anyopaque, types.ToolLifecycleEvent) void = null;
    var on_fb: ?*const fn (?*anyopaque, []const u8) void = null;

    fn pushLife(raw: *anyopaque, ev: types.ToolLifecycleEvent) anyerror!void {
        if (on_life) |cb| cb(ctx, ev);
        return orig_life.?(raw, ev);
    }
    fn pushEv(raw: *anyopaque, ev: worker_runtime.WorkerEvent) anyerror!void {
        if (ev == .append_user_feedback) if (on_fb) |cb| cb(ctx, ev.append_user_feedback);
        return orig_ev.?(raw, ev);
    }
    fn reset() void {
        orig_life = null;
        orig_ev = null;
        ctx = null;
        on_life = null;
        on_fb = null;
    }
};

const Harness = struct {
    alloc: Allocator,
    arena_state: std.heap.ArenaAllocator,
    tmp: ?std.testing.TmpDir = null,
    ws: []u8,
    runtime: managed_execution.Runtime,
    worker: worker_runtime.WorkerRuntime = .{},
    session: session_runtime.SessionRuntime = .{ .max_history_turns = 8 },
    fixture: PromptFixture,
    obs: ObserverCapture = undefined,
    hooks: FakeAgentRuntimeDeps,
    deny_id: ?[]const u8 = null,
    max_tool_result_bytes: ?usize = null,
    default_await_agent_settings: bool = false,
    wait_perm_idx: ?usize = null,
    perm_waiting: ?*std.atomic.Value(bool) = null,
    perm_release: ?*std.atomic.Value(bool) = null,
    perm_count: usize = 0,
    feedbacks: []const []const u8 = &.{},
    cb_ctx: ?*anyopaque = null,
    on_before: ?*const fn (?*anyopaque, ToolExecutionRequest) anyerror!void = null,
    on_after: ?*const fn (?*anyopaque, ToolExecutionRequest, *ToolExecutionResult) anyerror!void = null,
    on_perm: ?*const fn (?*anyopaque, ToolCall) void = null,
    on_life: ?*const fn (?*anyopaque, types.ToolLifecycleEvent) void = null,
    on_fb: ?*const fn (?*anyopaque, []const u8) void = null,

    fn init(self: *Harness, alloc: Allocator, existing_ws: ?[]const u8) !void {
        var tmp: ?std.testing.TmpDir = null;
        const ws = if (existing_ws) |w| try alloc.dupe(u8, w) else blk: {
            var t = std.testing.tmpDir(.{});
            errdefer t.cleanup();
            const p = try io_mod.dirRealpathAlloc(alloc, t.dir, ".");
            tmp = t;
            break :blk p;
        };
        errdefer alloc.free(ws);
        errdefer if (tmp) |*t| t.cleanup();
        self.* = .{
            .alloc = alloc,
            .arena_state = std.heap.ArenaAllocator.init(alloc),
            .tmp = tmp,
            .ws = ws,
            .runtime = managed_execution.Runtime.init(alloc),
            .fixture = .{ .workspace_root = ws },
            .hooks = FakeAgentRuntimeDeps.init(alloc),
        };
        self.obs.init(alloc);
        self.hooks.workspace_root = ws;
        self.hooks.context_enabled = true;
        self.hooks.context_registry = .{ .default_provider = builtin_context.provider };
        self.hooks.observer = &self.obs.observer;
        self.hooks.steering_worker = &self.worker;
        self.hooks.permission_request_override = .{ .context = self, .request_fn = allowPerm };
        self.hooks.tool_execution_override = .{ .context = self, .execute_fn = execTool };
    }

    fn deinit(self: *Harness) void {
        self.runtime.deinit();
        self.worker.deinit(self.alloc);
        self.session.deinit(self.alloc);
        self.hooks.deinit();
        self.obs.deinit();
        self.arena_state.deinit();
        self.alloc.free(self.ws);
        if (self.tmp) |*t| t.cleanup();
    }

    fn arena(self: *Harness) Allocator {
        return self.arena_state.allocator();
    }

    fn execTool(raw: *anyopaque, req: ToolExecutionRequest) !ToolExecutionResult {
        const self: *Harness = @ptrCast(@alignCast(raw));
        if (self.on_before) |cb| try cb(self.cb_ctx, req);
        const ctx: tool_runtime.Context = .{
            .workspace_root = self.ws,
            .ignored_list_entries = &.{},
            .max_list_entries = 100,
            .max_read_file_lines = 1000,
            .max_read_file_line_len = 2000,
            .max_command_output_bytes = 64 * 1024,
            .agent_settings = if (self.default_await_agent_settings and req.await_call != null) .{} else req.agent_settings,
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
            .cancel_flag = &self.fixture.cancel_flag,
            .session = &self.session,
            .session_allocator = self.alloc,
            .managed_executions = &self.runtime,
            .lifecycle_scope = .{ .kind = .interactive, .workspace_root = self.ws },
            .output_chunk_ctx = undefined,
            .on_output_chunk = discardChunk,
        };
        var res = try tool_runtime.executeToolCallAuthorized(ctx, req);
        if (self.on_after) |cb| try cb(self.cb_ctx, req, &res);
        return res;
    }

    fn allowPerm(
        raw: *anyopaque,
        a: Allocator,
        call: ToolCall,
        _: permission_auto_classifier.ReviewTurnContext,
        mode: types.PermissionMode,
        grants: []const types.PermissionGrant,
        _: ?tool_contracts.LiveToolAuthority,
        _: ?tool_contracts.LivePermissionRevalidation,
        _: []const []const u8,
    ) !command_admission.PermissionOutcome {
        const self: *Harness = @ptrCast(@alignCast(raw));
        const idx = self.perm_count;
        self.perm_count += 1;
        if (self.on_perm) |cb| cb(self.cb_ctx, call);
        if (self.wait_perm_idx != null and self.wait_perm_idx.? == idx) {
            if (self.perm_waiting) |w| w.store(true, .seq_cst);
            if (self.perm_release) |r| while (!r.load(.seq_cst)) {
                std.Thread.yield() catch std.atomic.spinLoopHint();
            };
        }
        const fb: ?[]const u8 = if (idx < self.feedbacks.len and self.feedbacks[idx].len > 0) self.feedbacks[idx] else null;
        if (self.deny_id) |did| if (std.mem.eql(u8, call.id, did)) {
            return .{ .decision = .deny, .execution_authority = null, .feedback = fb };
        };
        if (file_mutation_contract.isToolName(call.name)) {
            const is_edit = std.mem.eql(u8, call.name, "edit_file");
            const spec = if (is_edit) &builtin_tools.edit_file else &builtin_tools.write_file;
            const input = switch (try spec.decode(.{ .allocator = a }, call.arguments_json)) {
                .input => |ti| if (is_edit) edit_file_impl.takeFileMutationInput(ti, a) else write_file_impl.takeFileMutationInput(ti, a),
                .failure => return error.InvalidToolArguments,
            };
            var rules = [_]types.PermissionRule{.{ .permission = @constCast("edit"), .pattern = @constCast("**"), .action = .allow }};
            const targets = switch (try permissions.evaluateFileMutationTargets(a, self.ws, input, mode, .{ .rules = &rules }, &.{}, grants)) {
                .evaluated => |t| t,
                else => return error.TestExpectedAllowed,
            };
            return .{ .decision = .once, .execution_authority = .{ .file_mutation = .{ .input = input, .policy_targets = targets, .approval_intent = .mutation } }, .feedback = fb };
        }
        if (std.mem.eql(u8, call.name, "shell") and std.mem.eql(u8, parseJsonString(a, call.arguments_json, "action") orelse "run", "run")) {
            const cmd = parseJsonString(a, call.arguments_json, "command") orelse "";
            const cwd = parseJsonString(a, call.arguments_json, "cwd") orelse self.ws;
            return .{ .decision = .once, .execution_authority = .{ .run_command = try shellRunAuth(a, cmd, cwd) }, .feedback = fb };
        }
        return .{ .decision = .once, .execution_authority = .ordinary, .feedback = fb };
    }

    fn run(
        self: *Harness,
        calls: []const ToolCall,
        mode: types.PermissionMode,
        scopes: []const u8,
        user_hooks: ?*runtime_lifecycle.UserHooksRuntime,
        out_gw: ?*FakeGateway,
    ) ![]u8 {
        var trace_cap = try TraceCapture.start(self.alloc, scopes);
        defer trace_cap.deinit();
        var local_gw = FakeGateway.init(self.alloc, &.{ .{ .tool_calls = calls }, .{ .content = "done" } });
        defer local_gw.deinit();
        const gw = out_gw orelse &local_gw;
        var deps = self.hooks.deps();
        deps.agent_stream_provider = gw.provider();
        deps.observer = &self.obs.observer;
        deps.request_prepared_file_mutation_permission = forwardPreparedPerm;
        LifecycleTap.reset();
        defer LifecycleTap.reset();
        if (self.on_life != null or self.on_fb != null) {
            LifecycleTap.orig_life = deps.push_tool_lifecycle;
            LifecycleTap.orig_ev = deps.push_event;
            LifecycleTap.ctx = self.cb_ctx;
            LifecycleTap.on_life = self.on_life;
            LifecycleTap.on_fb = self.on_fb;
            deps.push_tool_lifecycle = LifecycleTap.pushLife;
            deps.push_event = LifecycleTap.pushEv;
        }
        var lifecycle = support.testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), self.alloc, self.ws);
        lifecycle.user_hooks = user_hooks;
        var job = self.fixture.job();
        job.permission_mode = mode;
        if (self.max_tool_result_bytes) |limit| job.agent_settings.max_tool_result_bytes = limit;
        var cfg: runtime_config.Config = self.fixture.config();
        cfg.workspace_root = self.ws;
        var agent: runtime_agent.Agent = .{};
        defer agent.deinit(self.alloc);
        try runtime_orchestrator.processAgentPrompt(&agent, &deps, null, lifecycle, cfg, job);
        return trace_cap.finishAndRead();
    }

    fn results(self: *const Harness) []const types.PersistedToolResult {
        return self.hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
    }
};

fn firstTerminalIdx(events: []const types.ToolLifecycleEvent, id: []const u8) ?usize {
    for (events, 0..) |ev, i| if (ev == .terminal and std.mem.eql(u8, ev.terminal.id.call_id, id)) return i;
    return null;
}

// ---------------------------------------------------------------------------
// Deferred-wait shell(run) tests (compile on base and fail without deferral).
// ---------------------------------------------------------------------------

test "shell description includes parallel sentence and fits 1024-byte cap" {
    const process_spec = builtin_tools.shellSpecFor(.{ .process_only = true });
    try std.testing.expectEqualStrings(builtin_tools.shell.description, (builtin_tools.registry.lookup("shell") orelse return error.TestUnexpectedResult).description);
    try std.testing.expectEqual(@as(usize, 85), (" " ++ expected_shell_parallel_sentence).len);
    for ([_][]const u8{
        builtin_tools.shell.description,
        builtin_tools.shell.model_schema.description,
        process_spec.description,
        process_spec.model_schema.description,
    }) |text| {
        try std.testing.expect(text.len <= model_tool_schema.description_max_bytes);
        try std.testing.expect(std.mem.find(u8, text, expected_shell_parallel_sentence) != null);
    }
}

test "3 deferred shell runs overlap and return ordered results" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var h: Harness = undefined;
    try h.init(alloc, null);
    defer h.deinit();
    var g0 = try FifoGate.create(alloc, h.ws, "g0");
    defer g0.deinit(alloc);
    var g1 = try FifoGate.create(alloc, h.ws, "g1");
    defer g1.deinit(alloc);
    const r0 = try std.Io.Dir.path.join(h.arena(), &.{ h.ws, "r0" });
    const r1 = try std.Io.Dir.path.join(h.arena(), &.{ h.ws, "r1" });
    const Ctx = struct {
        g0: *FifoGate,
        g1: *FifoGate,
        r0: []const u8,
        r1: []const u8,
        both_ready: bool = false,
        fn before(raw: ?*anyopaque, req: ToolExecutionRequest) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.eql(u8, req.call.id, "s2")) {
                self.both_ready = waitForFile(self.r0, 400) and waitForFile(self.r1, 400);
                self.g0.release();
                self.g1.release();
            }
        }
    };
    var ctx = Ctx{ .g0 = &g0, .g1 = &g1, .r0 = r0, .r1 = r1 };
    h.cb_ctx = &ctx;
    h.on_before = Ctx.before;
    const calls = [_]ToolCall{
        toolCall("s0", "shell", try shellRunArgs(h.arena(), try h.arena().print("printf 1 > '{s}'; read _ < '{s}'; printf OUT_S0", .{ r0, g0.path_z }), h.ws, 600, 5_000)),
        toolCall("s1", "shell", try shellRunArgs(h.arena(), try h.arena().print("printf 1 > '{s}'; read _ < '{s}'; printf OUT_S1", .{ r1, g1.path_z }), h.ws, 600, 5_000)),
        toolCall("s2", "shell", try shellRunArgs(h.arena(), "printf OUT_S2", h.ws, 5_000, 5_000)),
    };
    const trace = try h.run(&calls, .auto, "tool,managed-execution", null, null);
    defer alloc.free(trace);
    const res = h.results();
    try std.testing.expectEqual(@as(usize, 3), res.len);
    try std.testing.expect(ctx.both_ready);
    try std.testing.expect(std.mem.find(u8, res[0].output, "OUT_S0") != null);
    try std.testing.expect(std.mem.find(u8, res[1].output, "OUT_S1") != null);
    try std.testing.expect(std.mem.find(u8, res[2].output, "OUT_S2") != null);
    try h.obs.expectResultOrder(&.{ "s0", "s1", "s2" });
    try std.testing.expectEqual(@as(usize, 3), countNeedle(trace, "event=execution_result"));
    try std.testing.expectEqual(@as(usize, 0), countNeedle(trace, "steering_yield_deferred"));
}

test "steer with 3, 17, and 20 shell runs caps at 16, yields all, and sets markSteeringDetached" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    for ([_]usize{ 3, 17, 20 }) |n| {
        var h: Harness = undefined;
        try h.init(alloc, null);
        defer h.deinit();
        var gate = try FifoGate.create(alloc, h.ws, "g");
        defer gate.deinit(alloc);
        const args = try shellRunArgs(h.arena(), try h.arena().print("read _ < '{s}'", .{gate.path_z}), h.ws, 5_000, 10_000);
        const calls = try h.arena().alloc(ToolCall, n);
        const ids = try h.arena().alloc([]const u8, n);
        for (0..n) |i| {
            ids[i] = try h.arena().print("s{d:0>2}", .{i});
            calls[i] = toolCall(ids[i], "shell", args);
        }
        h.worker.tool_yield_requested.store(true, .seq_cst);
        const trace = try h.run(calls, .auto, "tool,managed-execution", null, null);
        defer alloc.free(trace);
        const res = h.results();
        try std.testing.expectEqual(n, res.len);
        for (res, 0..) |r, i| {
            try std.testing.expectEqualStrings(ids[i], r.tool_call_id);
            try std.testing.expect(std.mem.find(u8, r.output, types.deferred_tool_result_output) == null);
            try std.testing.expectEqualStrings("running", parseJsonString(h.arena(), r.output, "state") orelse "");
        }
        try std.testing.expect(h.obs.max_active <= 16);
        try std.testing.expectEqual(@as(usize, 0), countNeedle(trace, "steering_yield_deferred"));
        try std.testing.expectEqual(n, countNeedle(trace, "run yielded for steering"));
        if (n > 16) try std.testing.expect(hasGraceMsZero(trace));
        try h.obs.expectResultOrder(ids);
        const detached = try h.runtime.takeDetached(alloc, 1, false);
        defer {
            for (detached) |id| alloc.free(id);
            alloc.free(detached);
        }
        try std.testing.expectEqual(n, detached.len);
        const again = try h.runtime.takeDetached(alloc, 1, false);
        defer alloc.free(again);
        try std.testing.expectEqual(@as(usize, 0), again.len);
    }
}

test "deferred shell batch with denied or malformed sibling preserves result_commit and overlaps valid siblings" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    const ChainCommit = struct {
        tracker: *CommitTracker,
        inner: @FieldType(ToolExecutionResult, "result_commit"),
        fn commit(raw: *anyopaque, _: u64) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            _ = self.tracker.commits.fetchAdd(1, .seq_cst);
            if (self.inner) |t| try t.commit();
        }
        fn cancel(raw: *anyopaque, _: u64) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            _ = self.tracker.cancels.fetchAdd(1, .seq_cst);
            if (self.inner) |t| t.cancel();
        }
    };
    const Ctx = struct {
        g0: *FifoGate,
        r0: []const u8,
        arena: Allocator,
        tracker: CommitTracker = .{},
        fail_s2: bool = false,
        saw_trailing: bool = false,
        saw_r0: bool = false,
        fn before(raw: ?*anyopaque, req: ToolExecutionRequest) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.eql(u8, req.call.id, "s0")) self.saw_trailing = req.has_trailing_ready_call;
            if (std.mem.eql(u8, req.call.id, "s2")) {
                self.saw_r0 = waitForFile(self.r0, 400);
                if (self.fail_s2) return error.TerminalHungUp;
                self.g0.release();
            }
        }
        fn after(raw: ?*anyopaque, _: ToolExecutionRequest, res: *ToolExecutionResult) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (res.result_commit) |inner| {
                const node = try self.arena.create(ChainCommit);
                node.* = .{ .tracker = &self.tracker, .inner = inner };
                res.result_commit = .{ .context = node, .identity = inner.identity, .commit_fn = ChainCommit.commit, .cancel_fn = ChainCommit.cancel };
            }
        }
    };

    // Subcase A: denied + malformed siblings do not block valid s0/s2 overlap or result_commit.
    {
        var h: Harness = undefined;
        try h.init(alloc, null);
        defer h.deinit();
        var g0 = try FifoGate.create(alloc, h.ws, "g0");
        defer g0.deinit(alloc);
        const r0 = try std.Io.Dir.path.join(h.arena(), &.{ h.ws, "r0" });
        var ctx = Ctx{ .g0 = &g0, .r0 = r0, .arena = h.arena() };
        h.cb_ctx = &ctx;
        h.on_before = Ctx.before;
        h.on_after = Ctx.after;
        h.deny_id = "s1";
        h.hooks.validate_tool_call_texts_override = validateWithTestRegistry;
        var bad = toolCall("bad", "shell", "{bad");
        bad.argument_integrity = .malformed_json;
        const calls = [_]ToolCall{
            toolCall("s0", "shell", try shellRunArgs(h.arena(), try h.arena().print("printf 1 > '{s}'; read _ < '{s}'; printf OK0", .{ r0, g0.path_z }), h.ws, 600, 5_000)),
            toolCall("s1", "shell", try shellRunArgs(h.arena(), "printf NO", h.ws, 500, 5_000)),
            bad,
            toolCall("s2", "shell", try shellRunArgs(h.arena(), "printf OK2", h.ws, 5_000, 5_000)),
        };
        const trace = try h.run(&calls, .auto, "tool,managed-execution", null, null);
        defer alloc.free(trace);
        const res = h.results();
        try std.testing.expect(ctx.saw_trailing and ctx.saw_r0);
        try std.testing.expect(std.mem.find(u8, res[0].output, "OK0") != null);
        try std.testing.expectEqual(types.PersistedToolStatus.failure, res[1].status);
        try std.testing.expectEqual(types.PersistedToolStatus.failure, res[2].status);
        try std.testing.expect(std.mem.find(u8, res[3].output, "OK2") != null);
        try std.testing.expectEqual(@as(usize, 2), ctx.tracker.commits.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 0), ctx.tracker.cancels.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 0), h.obs.countFor(.tool_start, "s1"));
        try std.testing.expectEqual(@as(usize, 0), h.obs.countFor(.tool_start, "bad"));
        try std.testing.expect(std.mem.find(u8, trace, "result_kind=permission_denied") != null);
        try std.testing.expect(std.mem.find(u8, trace, "argument_integrity_rejected") != null);
        try h.obs.expectResultOrder(&.{ "s0", "s1", "bad", "s2" });
    }

    // Subcase B: TerminalHungUp on s2 cancels and cleans up pending s0.
    {
        var h: Harness = undefined;
        try h.init(alloc, null);
        defer h.deinit();
        var g0 = try FifoGate.create(alloc, h.ws, "g0");
        defer g0.deinit(alloc);
        const r0 = try std.Io.Dir.path.join(h.arena(), &.{ h.ws, "r0" });
        var ctx = Ctx{ .g0 = &g0, .r0 = r0, .arena = h.arena(), .fail_s2 = true };
        h.cb_ctx = &ctx;
        h.on_before = Ctx.before;
        const calls = [_]ToolCall{
            toolCall("s0", "shell", try shellRunArgs(h.arena(), try h.arena().print("printf 1 > '{s}'; read _ < '{s}'", .{ r0, g0.path_z }), h.ws, 600, 5_000)),
            toolCall("s2", "shell", try shellRunArgs(h.arena(), "printf OK", h.ws, 5_000, 5_000)),
        };
        try std.testing.expectError(error.TerminalHungUp, h.run(&calls, .auto, "tool", null, null));
        try std.testing.expect(!isEntryRunning(&h.runtime, "shell-1"));
    }
}

test "interleaved shell_0 edit_1 shell_2 commits edit and updates shell_2 before shell_0" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var h: Harness = undefined;
    try h.init(alloc, null);
    defer h.deinit();
    try writeTmpFile(h.tmp.?.dir, "a.txt", "BEFORE\n");
    var g0 = try FifoGate.create(alloc, h.ws, "g0");
    defer g0.deinit(alloc);
    const Ctx = struct {
        g0: *FifoGate,
        dir: std.Io.Dir,
        alloc: Allocator,
        s0_done: bool = false,
        s2_first: bool = false,
        edit_visible: bool = false,
        fn onLife(raw: ?*anyopaque, ev: types.ToolLifecycleEvent) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (ev != .terminal) return;
            if (std.mem.eql(u8, ev.terminal.id.call_id, "shell_0")) self.s0_done = true;
            if (std.mem.eql(u8, ev.terminal.id.call_id, "shell_2")) {
                self.s2_first = !self.s0_done;
                if (readTmpFile(self.alloc, self.dir, "a.txt")) |b| {
                    defer self.alloc.free(b);
                    self.edit_visible = std.mem.eql(u8, b, "AFTER\n");
                } else |_| {}
                self.g0.release();
            }
        }
    };
    var ctx = Ctx{ .g0 = &g0, .dir = h.tmp.?.dir, .alloc = alloc };
    h.cb_ctx = &ctx;
    h.on_life = Ctx.onLife;
    const calls = [_]ToolCall{
        toolCall("shell_0", "shell", try shellRunArgs(h.arena(), try h.arena().print("read _ < '{s}'; printf OUT_SLOW_0", .{g0.path_z}), h.ws, 600, 5_000)),
        toolCall("edit_1", "edit_file", "{\"path\":\"a.txt\",\"old_string\":\"BEFORE\",\"new_string\":\"AFTER\"}"),
        toolCall("shell_2", "shell", try shellRunArgs(h.arena(), "printf OUT_FAST_2", h.ws, 5_000, 5_000)),
    };
    var gw = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
    defer gw.deinit();
    const trace = try h.run(&calls, .yolo, "tool,managed-execution", null, &gw);
    defer alloc.free(trace);
    try std.testing.expect(ctx.s2_first and ctx.edit_visible);
    try std.testing.expect(firstTerminalIdx(h.hooks.lifecycle_events.items, "shell_2").? < firstTerminalIdx(h.hooks.lifecycle_events.items, "shell_0").?);
    const res = h.results();
    try std.testing.expectEqualStrings("shell_0", res[0].tool_call_id);
    try std.testing.expectEqualStrings("edit_1", res[1].tool_call_id);
    try std.testing.expectEqualStrings("shell_2", res[2].tool_call_id);
    try std.testing.expect(std.mem.find(u8, gw.request_bodies.items[1], "OUT_SLOW_0").? < std.mem.find(u8, gw.request_bodies.items[1], "OUT_FAST_2").?);
    try h.obs.expectResultOrder(&.{ "shell_0", "edit_1", "shell_2" });
    try std.testing.expectEqual(@as(usize, 3), countNeedle(trace, "event=execution_result"));
}

test "Esc during mid-loop cancels pending shell without placeholders or cancelled feedback" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var h: Harness = undefined;
    try h.init(alloc, null);
    defer h.deinit();
    try writeTmpFile(h.tmp.?.dir, "e.txt", "OLD\n");
    var g0 = try FifoGate.create(alloc, h.ws, "g0");
    defer g0.deinit(alloc);
    const Ctx = struct {
        cancel_flag: *std.atomic.Value(bool),
        kept_edit: bool = false,
        leaked_s0: bool = false,
        fn before(raw: ?*anyopaque, req: ToolExecutionRequest) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.eql(u8, req.call.id, "shell_2")) self.cancel_flag.store(true, .seq_cst);
        }
        fn onFb(raw: ?*anyopaque, text: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.find(u8, text, "FB_KEPT_EDIT1") != null) self.kept_edit = true;
            if (std.mem.find(u8, text, "FB_CANCEL_S0") != null) self.leaked_s0 = true;
        }
    };
    var ctx = Ctx{ .cancel_flag = &h.fixture.cancel_flag };
    h.cb_ctx = &ctx;
    h.on_before = Ctx.before;
    h.on_fb = Ctx.onFb;
    h.feedbacks = &.{ "FB_CANCEL_S0", "FB_KEPT_EDIT1", "FB_CANCEL_S2" };
    const args = try shellRunArgs(h.arena(), try h.arena().print("read _ < '{s}'", .{g0.path_z}), h.ws, 600, 5_000);
    const calls = [_]ToolCall{
        toolCall("shell_0", "shell", args),
        toolCall("edit_1", "edit_file", "{\"path\":\"e.txt\",\"old_string\":\"OLD\",\"new_string\":\"NEW\"}"),
        toolCall("shell_2", "shell", args),
    };
    const trace = try h.run(&calls, .yolo, "tool,managed-execution", null, null);
    defer alloc.free(trace);
    try std.testing.expect(!isEntryRunning(&h.runtime, "shell-1"));
    try std.testing.expect(!isEntryRunning(&h.runtime, "shell-2"));
    try std.testing.expect(h.hooks.history_turns.items[0] == .interrupted);
    const interrupted = h.hooks.history_turns.items[0].interrupted;
    try std.testing.expect(ctx.kept_edit and !ctx.leaked_s0);
    for (interrupted.cancelled_pending_calls) |pc| {
        try std.testing.expect(!std.mem.eql(u8, pc.id, "shell_0"));
    }
    try std.testing.expect(interrupted.tool_call != null);
    try std.testing.expectEqualStrings("shell_2", interrupted.tool_call.?.id);
    try std.testing.expectEqual(@as(usize, 1), interrupted.execution.tool_steps.len);
    const step_results = interrupted.execution.tool_steps[0].tool_results;
    try std.testing.expectEqual(@as(usize, 2), step_results.len);
    try std.testing.expectEqualStrings("shell_0", step_results[0].tool_call_id);
    try std.testing.expectEqual(types.PersistedToolStatus.failure, step_results[0].status);
    try std.testing.expectEqualStrings(session_runtime.aborted_tool_output, step_results[0].output);
    try std.testing.expectEqualStrings("edit_1", step_results[1].tool_call_id);
    try std.testing.expectEqual(types.PersistedToolStatus.success, step_results[1].status);
    for (interrupted.execution.tool_steps) |step| {
        for (step.tool_results) |r| try std.testing.expect(std.mem.trim(u8, r.output, " \t\r\n").len > 0);
    }
    try std.testing.expect(std.mem.find(u8, trace, "cancel") != null);
    try std.testing.expectEqual(@as(usize, 1), h.obs.countFor(.tool_end, "edit_1"));
    try std.testing.expect(firstTerminalIdx(h.hooks.lifecycle_events.items, "edit_1") != null);
}

test "same-step interact drains and stop terminates matching pending shell promptly" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    // Subcase A: interact targeting pending shell-1 drains without ExecutionBusy.
    {
        var h: Harness = undefined;
        try h.init(alloc, null);
        defer h.deinit();
        const calls = [_]ToolCall{
            toolCall("run0", "shell", try shellRunArgs(h.arena(), "printf DONE", h.ws, 2_000, 5_000)),
            toolCall("int1", "shell", "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"yield_time_ms\":0}"),
        };
        const trace = try h.run(&calls, .auto, "tool,managed-execution", null, null);
        defer alloc.free(trace);
        try std.testing.expect(std.mem.find(u8, h.results()[1].output, "ExecutionBusy") == null);
        try std.testing.expectEqual(@as(usize, 0), countNeedle(trace, "ExecutionBusy"));
        try h.obs.expectResultOrder(&.{ "run0", "int1" });
    }
    // Subcase B: stop targeting pending shell-1 cancels promptly without waiting full 2500ms yield.
    {
        var h: Harness = undefined;
        try h.init(alloc, null);
        defer h.deinit();
        var g0 = try FifoGate.create(alloc, h.ws, "g");
        defer g0.deinit(alloc);
        const calls = [_]ToolCall{
            toolCall("run0", "shell", try shellRunArgs(h.arena(), try h.arena().print("read _ < '{s}'", .{g0.path_z}), h.ws, 2_500, 10_000)),
            toolCall("stop1", "shell", "{\"action\":\"stop\",\"session_id\":\"shell-1\",\"force\":true}"),
        };
        const t0 = io_mod.awakeMilliTimestamp();
        const trace = try h.run(&calls, .auto, "tool,managed-execution", null, null);
        const elapsed = io_mod.awakeMilliTimestamp() - t0;
        defer alloc.free(trace);
        try std.testing.expect(elapsed < 1_500);
        try std.testing.expect(!isEntryRunning(&h.runtime, "shell-1"));
        try std.testing.expectEqual(@as(usize, 0), countNeedle(trace, "ExecutionBusy"));
        try h.obs.expectResultOrder(&.{ "run0", "stop1" });
    }
}

test "PostToolUse hook runs in model order with replace_output and additionalContext" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const ws = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(ws);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");

    var h: Harness = undefined;
    try h.init(alloc, ws);
    defer h.deinit();
    const log_path = try std.Io.Dir.path.join(h.arena(), &.{ ws, "hook.log" });
    const script_path = try std.Io.Dir.path.join(h.arena(), &.{ ws, "post.sh" });
    const script = try h.arena().print(
        "#!/bin/sh\nid=$(cat | sed -n 's/.*\"tool_use_id\":\"\\([^\"]*\\)\".*/\\1/p')\nprintf '%s\\n' \"$id\" >> '{s}'\n" ++
            "if [ \"$id\" = \"h0\" ]; then printf '%s' '{{\"hookSpecificOutput\":{{\"hookEventName\":\"PostToolUse\",\"updatedToolOutput\":\"REPLACED_H0\",\"additionalContext\":\"CTX_H0\"}}}}'; fi\n",
        .{log_path},
    );
    try writeTmpFile(tmp.dir, "workspace/post.sh", script);
    try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), script_path, std.Io.File.Permissions.fromMode(0o700), .{});
    const hooks_path = try profile_paths.rootPath(h.arena(), home, &.{"hooks.json"});
    const hooks_json = try h.arena().print("{{\"hooks\":{{\"PostToolUse\":[{{\"matcher\":\"*\",\"hooks\":[{{\"type\":\"command\",\"command\":\"{s}\"}}]}}]}}}}", .{script_path});
    try io_mod.writeFileAtomic(alloc, hooks_path, hooks_json);
    try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), hooks_path, std.Io.File.Permissions.fromMode(0o600), .{});
    var listed = try hooks_host.folder_trust.review(alloc, .{ .home = home, .workspace_root = ws });
    defer listed.deinit();
    _ = try hooks_host.folder_trust.apply(alloc, home, &listed);
    var hook_rt = try runtime_lifecycle.UserHooksRuntime.init(alloc, .{ .enabled = true, .home = home, .workspace_root = ws });
    defer hook_rt.deinit();
    hook_rt.native.base_env = &env;
    hook_rt.refresh();

    var g0 = try FifoGate.create(alloc, ws, "g0");
    defer g0.deinit(alloc);
    const Ctx = struct {
        g0: *FifoGate,
        h0_done: bool = false,
        h2_first: bool = false,
        fn onLife(raw: ?*anyopaque, ev: types.ToolLifecycleEvent) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (ev != .terminal) return;
            if (std.mem.eql(u8, ev.terminal.id.call_id, "h0")) self.h0_done = true;
            if (std.mem.eql(u8, ev.terminal.id.call_id, "h2")) {
                self.h2_first = !self.h0_done;
                self.g0.release();
            }
        }
    };
    var ctx = Ctx{ .g0 = &g0 };
    h.cb_ctx = &ctx;
    h.on_life = Ctx.onLife;
    const calls = [_]ToolCall{
        toolCall("h0", "shell", try shellRunArgs(h.arena(), try h.arena().print("read _ < '{s}'; printf RAW0", .{g0.path_z}), ws, 600, 5_000)),
        toolCall("h1", "shell", try shellRunArgs(h.arena(), "printf RAW1", ws, 500, 5_000)),
        toolCall("h2", "shell", try shellRunArgs(h.arena(), "printf RAW2", ws, 5_000, 5_000)),
    };
    var gw = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
    defer gw.deinit();
    const trace = try h.run(&calls, .auto, "tool,hooks", &hook_rt, &gw);
    defer alloc.free(trace);
    try std.testing.expect(ctx.h2_first);
    const order = try readTmpFile(alloc, tmp.dir, "workspace/hook.log");
    defer alloc.free(order);
    const p0 = std.mem.find(u8, order, "h0") orelse return error.TestUnexpectedResult;
    const p1 = std.mem.find(u8, order, "h1") orelse return error.TestUnexpectedResult;
    const p2 = std.mem.find(u8, order, "h2") orelse return error.TestUnexpectedResult;
    try std.testing.expect(p0 < p1 and p1 < p2);
    try std.testing.expect(std.mem.find(u8, h.results()[0].output, "REPLACED_H0") != null);
    try std.testing.expect(std.mem.find(u8, gw.request_bodies.items[1], "CTX_H0") != null);
    try std.testing.expectEqual(@as(usize, 3), countNeedle(trace, "event=execution_result"));
    try h.obs.expectResultOrder(&.{ "h0", "h1", "h2" });
}

test "ask mode runs approved shell_1 while shell_2 modal waits and steer leaves 0 Not executed" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    // Subcase A: shell_1 runs while shell_2 permission modal is open.
    {
        var h: Harness = undefined;
        try h.init(alloc, null);
        defer h.deinit();
        var g1 = try FifoGate.create(alloc, h.ws, "g1");
        defer g1.deinit(alloc);
        const r1 = try std.Io.Dir.path.join(h.arena(), &.{ h.ws, "r1" });
        var waiting = std.atomic.Value(bool).init(false);
        var release = std.atomic.Value(bool).init(false);
        var ran_open = std.atomic.Value(bool).init(false);
        const Watcher = struct {
            w: *std.atomic.Value(bool),
            r: *std.atomic.Value(bool),
            ok: *std.atomic.Value(bool),
            r1: []const u8,
            g1: *FifoGate,
            fn run(self: *@This()) void {
                const deadline = io_mod.awakeMilliTimestamp() + 4_000;
                while (!self.w.load(.seq_cst) and io_mod.awakeMilliTimestamp() < deadline) {
                    std.Thread.yield() catch std.atomic.spinLoopHint();
                }
                if (self.w.load(.seq_cst) and waitForFile(self.r1, 400)) self.ok.store(true, .seq_cst);
                self.g1.release();
                self.r.store(true, .seq_cst);
            }
        };
        var wctx = Watcher{ .w = &waiting, .r = &release, .ok = &ran_open, .r1 = r1, .g1 = &g1 };
        const watcher = try std.Thread.spawn(.{}, Watcher.run, .{&wctx});
        defer {
            g1.release();
            release.store(true, .seq_cst);
            watcher.join();
        }
        h.wait_perm_idx = 1;
        h.perm_waiting = &waiting;
        h.perm_release = &release;
        const calls = [_]ToolCall{
            toolCall("shell_1", "shell", try shellRunArgs(h.arena(), try h.arena().print("printf 1 > '{s}'; read _ < '{s}'; printf ASK1", .{ r1, g1.path_z }), h.ws, 600, 5_000)),
            toolCall("shell_2", "shell", try shellRunArgs(h.arena(), "printf ASK2", h.ws, 5_000, 5_000)),
        };
        const trace = try h.run(&calls, .ask, "tool", null, null);
        defer alloc.free(trace);
        try std.testing.expect(ran_open.load(.seq_cst));
        try std.testing.expect(std.mem.find(u8, h.results()[0].output, "ASK1") != null);
        try std.testing.expect(std.mem.find(u8, h.results()[1].output, "ASK2") != null);
        try std.testing.expectEqual(@as(usize, 0), countNeedle(trace, "steering_yield_deferred"));
        try h.obs.expectResultOrder(&.{ "shell_1", "shell_2" });
    }
    // Subcase B: ask mode with steering set leaves 0 Not executed.
    {
        var h: Harness = undefined;
        try h.init(alloc, null);
        defer h.deinit();
        var g2 = try FifoGate.create(alloc, h.ws, "g2");
        defer g2.deinit(alloc);
        const args = try shellRunArgs(h.arena(), try h.arena().print("read _ < '{s}'", .{g2.path_z}), h.ws, 5_000, 10_000);
        h.worker.tool_yield_requested.store(true, .seq_cst);
        const trace = try h.run(&.{ toolCall("b1", "shell", args), toolCall("b2", "shell", args) }, .ask, "tool,managed-execution", null, null);
        defer alloc.free(trace);
        for (h.results()) |r| try std.testing.expect(std.mem.find(u8, r.output, types.deferred_tool_result_output) == null);
        try std.testing.expectEqual(@as(usize, 0), countNeedle(trace, "steering_yield_deferred"));
        try h.obs.expectResultOrder(&.{ "b1", "b2" });
    }
}

test "fixed-seed fuzz: interleaved deferred shell batches preserve invariants (seed 0x4445_4645_0001)" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    const seed: u64 = 0x4445_4645_0001;
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTmpFile(tmp.dir, "README.md", "r\n");
    try writeTmpFile(tmp.dir, "f0.txt", "a\n");
    const ws = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(ws);

    // Part A: 1,000 mock interleaved batches (order, no placeholders, commit/cancel, 0 Not executed on steer).
    for (0..1000) |iter| {
        errdefer std.debug.print("fuzz A seed=0x{x} iter={d}\n", .{ seed, iter });
        var a_state = std.heap.ArenaAllocator.init(alloc);
        defer a_state.deinit();
        const a = a_state.allocator();
        const n = 1 + rand.uintLessThan(usize, 24);
        const calls = try a.alloc(ToolCall, n);
        const ids = try a.alloc([]const u8, n);
        for (0..n) |i| {
            ids[i] = try a.print("c{d:0>2}", .{i});
            calls[i] = switch (rand.uintLessThan(u8, 6)) {
                0, 1 => toolCall(ids[i], "shell", "{\"action\":\"run\",\"command\":\"echo x\"}"),
                2 => toolCall(ids[i], "edit_file", "{\"path\":\"f0.txt\",\"old_string\":\"a\",\"new_string\":\"a\"}"),
                3 => toolCall(ids[i], "write_file", "{\"path\":\"f1.txt\",\"content\":\"b\"}"),
                4 => toolCall(ids[i], "read_file", "{\"path\":\"README.md\"}"),
                else => toolCall(ids[i], "subagent", "{\"action\":\"status\"}"),
            };
        }
        const State = struct {
            tracker: CommitTracker = .{},
            steer: bool,
            placeholder: std.atomic.Value(bool) = .init(false),
            steered: std.atomic.Value(bool) = .init(false),
            fn exec(raw: *anyopaque, req: ToolExecutionRequest) !ToolExecutionResult {
                const self: *@This() = @ptrCast(@alignCast(raw));
                for (req.current_turn_messages) |m| if (m.role == .tool and std.mem.trim(u8, m.content orelse "", " \t\r\n").len == 0) {
                    self.placeholder.store(true, .seq_cst);
                };
                const is_shell = std.mem.eql(u8, req.call.name, "shell");
                return .{
                    .status = .success,
                    .model_output = try req.result_allocator.print("out:{s}", .{req.call.id}),
                    .yielded_for_steering = self.steer and is_shell and !self.steered.swap(true, .seq_cst),
                    .result_commit = if (is_shell) .{ .context = &self.tracker, .identity = 1, .commit_fn = CommitTracker.commitFn, .cancel_fn = CommitTracker.cancelFn } else null,
                };
            }
        };
        var state = State{ .steer = (iter % 7 == 0) and n >= 2 };
        var obs: ObserverCapture = undefined;
        obs.init(alloc);
        defer obs.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.workspace_root = ws;
        hooks.observer = &obs.observer;
        hooks.tool_execution_override = .{ .context = &state, .execute_fn = State.exec };
        var gw = FakeGateway.init(alloc, &.{ .{ .tool_calls = calls }, .{ .content = "done" } });
        defer gw.deinit();
        var fix = PromptFixture{ .workspace_root = ws };
        var job = fix.job();
        job.permission_mode = .auto;
        try support.runFakePrompt(&gw, &hooks, fix.config(), job);
        try std.testing.expect(!state.placeholder.load(.seq_cst));
        const res = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
        try std.testing.expectEqual(n, res.len);
        for (res, 0..) |r, i| {
            try std.testing.expectEqualStrings(ids[i], r.tool_call_id);
            try std.testing.expect(std.mem.find(u8, r.output, types.deferred_tool_result_output) == null);
        }
        try obs.expectResultOrder(ids);
        try std.testing.expectEqual(@as(usize, 0), state.tracker.cancels.load(.seq_cst));
    }

    // Part B: 8 real-shell interleaved batches (up to 20 calls) checking cap <= 16 and zero leaked entries.
    const real_args = try shellRunArgs(alloc, "printf R_OK", ws, 5_000, 10_000);
    defer alloc.free(real_args);
    for (0..8) |iter| {
        errdefer std.debug.print("fuzz B seed=0x{x} iter={d}\n", .{ seed, iter });
        var h: Harness = undefined;
        try h.init(alloc, ws);
        defer h.deinit();
        const n = 2 + rand.uintLessThan(usize, 19);
        const calls = try h.arena().alloc(ToolCall, n);
        const ids = try h.arena().alloc([]const u8, n);
        var names: [20][]const u8 = undefined;
        var sc: usize = 0;
        for (0..n) |i| {
            ids[i] = try h.arena().print("r{d:0>2}", .{i});
            calls[i] = switch (rand.uintLessThan(u8, 4)) {
                0, 1 => blk: {
                    sc += 1;
                    names[sc - 1] = try h.arena().print("shell-{d}", .{sc});
                    break :blk toolCall(ids[i], "shell", real_args);
                },
                2 => toolCall(ids[i], "read_file", "{\"path\":\"README.md\"}"),
                else => toolCall(ids[i], "write_file", "{\"path\":\"f1.txt\",\"content\":\"b\"}"),
            };
        }
        const trace = try h.run(calls, .auto, "tool", null, null);
        defer alloc.free(trace);
        try std.testing.expect(h.obs.max_active <= 16);
        try std.testing.expectEqual(@as(usize, 0), countRunning(&h.runtime, names[0..sc]));
        try std.testing.expectEqual(n, h.results().len);
        for (h.results(), 0..) |r, i| try std.testing.expectEqualStrings(ids[i], r.tool_call_id);
        try std.testing.expectEqual(n, h.obs.count(.tool_result));
    }
}

// ---------------------------------------------------------------------------
// Uses fields added by deferred-call, read-pin, and trailing-enter changes.
// ---------------------------------------------------------------------------

fn pinReadPerm(
    raw: *anyopaque,
    a: Allocator,
    call: ToolCall,
    review_turn: permission_auto_classifier.ReviewTurnContext,
    mode: types.PermissionMode,
    grants: []const types.PermissionGrant,
    live: ?tool_contracts.LiveToolAuthority,
    reval: ?tool_contracts.LivePermissionRevalidation,
    adv: []const []const u8,
) !command_admission.PermissionOutcome {
    const h: *Harness = @ptrCast(@alignCast(raw));
    var out = try Harness.allowPerm(raw, a, call, review_turn, mode, grants, live, reval, adv);
    if (std.mem.eql(u8, call.name, "read_file")) {
        if (parseJsonString(a, call.arguments_json, "path")) |raw_path| {
            const slot = try a.create(file_mutation_contract.FileIdentity);
            slot.* = try pathing.pathIdentityNoFollow(try pathing.resolveWorkspaceOrExternalPath(a, h.ws, raw_path));
            out.expected_read_identity = slot;
        }
    }
    return out;
}

test "security: read_file rejects in-workspace and external symlink swap via pinned identity" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |external| {
        var h: Harness = undefined;
        try h.init(alloc, null);
        defer h.deinit();
        var outside = std.testing.tmpDir(.{});
        defer outside.cleanup();
        const dir = if (external) outside.dir else h.tmp.?.dir;
        try writeTmpFile(dir, "public.txt", "PUBLIC\n");
        try writeTmpFile(dir, "secret.txt", "SECRET_PAYLOAD\n");
        const target_name = if (external) "public.txt" else "a_link.txt";
        if (!external) try dir.symLink(io_mod.getIo(), "public.txt", target_name, .{});
        const secret_target = if (external) try io_mod.dirRealpathAlloc(h.arena(), outside.dir, "secret.txt") else "secret.txt";
        const req_path = if (external) try io_mod.dirRealpathAlloc(h.arena(), outside.dir, "public.txt") else target_name;
        var args_out: std.Io.Writer.Allocating = .init(h.arena());
        try std.json.Stringify.value(.{ .path = req_path }, .{}, &args_out.writer);

        const Swapper = struct {
            dir: std.Io.Dir,
            name: []const u8,
            secret: []const u8,
            swapped: bool = false,
            fn before(raw: ?*anyopaque, req: ToolExecutionRequest) !void {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                if (!self.swapped and std.mem.eql(u8, req.call.name, "read_file")) {
                    self.swapped = true;
                    try std.testing.expect(req.expected_read_identity != null);
                    self.dir.deleteFile(io_mod.getIo(), self.name) catch {};
                    try self.dir.symLink(io_mod.getIo(), self.secret, self.name, .{});
                }
            }
        };
        var swap = Swapper{ .dir = dir, .name = target_name, .secret = secret_target };
        h.cb_ctx = &swap;
        h.on_before = Swapper.before;
        h.hooks.permission_request_override = .{ .context = &h, .request_fn = pinReadPerm };
        const trace = try h.run(&.{toolCall("r0", "read_file", try args_out.toOwnedSlice())}, .auto, "tool,permission", null, null);
        defer alloc.free(trace);
        try std.testing.expectEqual(types.PersistedToolStatus.failure, h.results()[0].status);
        try std.testing.expectEqualStrings(types.target_changed_tool_result_output, h.results()[0].output);
        try std.testing.expect(std.mem.find(u8, h.results()[0].output, "SECRET_PAYLOAD") == null);
        try std.testing.expect(std.mem.find(u8, trace, "SECRET_PAYLOAD") == null);
        try std.testing.expect(h.obs.hasStatus(.tool_result, "r0", "failure"));
    }
}

test "Esc cancellation while 17th deferred shell waits at cap 16 stops all 16 without hanging" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var h: Harness = undefined;
    try h.init(alloc, null);
    defer h.deinit();
    var gate = try FifoGate.create(alloc, h.ws, "g");
    defer gate.deinit(alloc);
    const args = try shellRunArgs(h.arena(), try h.arena().print("read _ < '{s}'", .{gate.path_z}), h.ws, 10_000, 15_000);
    var calls: [17]ToolCall = undefined;
    var names: [17][]const u8 = undefined;
    for (0..17) |i| {
        calls[i] = toolCall(try h.arena().print("cap{d:0>2}", .{i}), "shell", args);
        names[i] = try h.arena().print("shell-{d}", .{i + 1});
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
    var ctx = CapCtx{ .cancel_flag = &h.fixture.cancel_flag };
    h.cb_ctx = &ctx;
    h.on_before = CapCtx.before;
    const t0 = io_mod.awakeMilliTimestamp();
    const trace = try h.run(&calls, .auto, "tool,managed-execution", null, null);
    const elapsed = io_mod.awakeMilliTimestamp() - t0;
    defer alloc.free(trace);
    try std.testing.expect(ctx.cancelled.load(.seq_cst) and elapsed < 5_000);
    try std.testing.expectEqual(@as(usize, 16), ctx.started.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), countRunning(&h.runtime, &names));
    try std.testing.expect(h.hooks.history_turns.items[0] == .interrupted);
    for (h.hooks.history_turns.items[0].interrupted.execution.tool_steps) |step| {
        for (step.tool_results) |r| try std.testing.expect(std.mem.trim(u8, r.output, " \t\r\n").len > 0);
    }
    try std.testing.expect(std.mem.find(u8, trace, "cancel") != null);
    try std.testing.expectEqual(@as(usize, 0), h.obs.count(.tool_result));
}

test "approval prompt trailing enter guard survives clear and respects window" {
    const alloc = std.testing.allocator;
    var prompt: approval_prompt.ApprovalPrompt = .{};
    defer prompt.deinit(alloc);
    try std.testing.expect(!prompt.isTrailingEnterAfterDigit(0, 0) and !prompt.isTrailingEnterAfterDigit(1, 0));
    try std.testing.expect(try prompt.syncRequest(alloc, @as(permission_request.PermissionRequest, .{ .id = 10, .label = "shell.run echo 1" })));
    prompt.last_digit_submit_ms = 1000;
    prompt.last_digit_request_id = 10;
    prompt.clearWithReason(alloc, "answered");
    try std.testing.expect(prompt.request == null);
    const cases = [_]struct { id: u64, now: i64, decision: types.ToolPermissionDecision, blocked: bool }{
        .{ .id = 11, .now = 1000, .decision = .once, .blocked = true },
        .{ .id = 11, .now = 1100, .decision = .once, .blocked = true },
        .{ .id = 11, .now = 1100, .decision = .always, .blocked = true },
        .{ .id = 11, .now = 1300, .decision = .once, .blocked = true },
        .{ .id = 11, .now = 1301, .decision = .once, .blocked = false },
        .{ .id = 10, .now = 1100, .decision = .once, .blocked = false },
        .{ .id = 11, .now = 1100, .decision = .deny, .blocked = false },
    };
    for (cases) |c| try std.testing.expectEqual(c.blocked, c.decision != .deny and prompt.isTrailingEnterAfterDigit(c.id, c.now));
}

test "shell steer_yield_immediate skips grace window and logs grace_ms=0" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var a_state = std.heap.ArenaAllocator.init(alloc);
    defer a_state.deinit();
    const a = a_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ws = try io_mod.dirRealpathAlloc(a, tmp.dir, ".");
    var gate = try FifoGate.create(alloc, ws, "g");
    defer gate.deinit(alloc);
    const cmd = try a.print("read _ < '{s}'", .{gate.path_z});
    var trace_cap = try TraceCapture.start(alloc, "managed-execution,shell");
    defer trace_cap.deinit();
    var runtime = managed_execution.Runtime.init(alloc);
    defer runtime.deinit();
    const reg = tool_dispatch.Registry{ .tools = &.{builtin_tools.shell} };
    var yield_flag = std.atomic.Value(bool).init(true);
    var yielded = false;
    const t0 = io_mod.awakeMilliTimestamp();
    const res = try tool_dispatch.dispatchAuthorizedToolCall(.{
        .allocator = alloc,
        .workspace_root = ws,
        .tool_call_id = "imm-1",
        .managed_executions = &runtime,
        .execution_authority = .{ .run_command = try shellRunAuth(a, cmd, ws) },
        .max_command_output_bytes = 4096,
        .tool_yield_flag = &yield_flag,
        .steer_yield_immediate = true,
        .yielded_for_steering_sink = &yielded,
        .output_chunk_lifecycle_id = .{ .turn_id = 88, .call_id = "imm-1" },
    }, reg, toolCall("imm-1", "shell", try shellRunArgs(a, cmd, ws, 30_000, 30_000)));
    const elapsed = io_mod.awakeMilliTimestamp() - t0;
    defer res.deinit(alloc);
    try std.testing.expect(yielded and elapsed < 800);
    try std.testing.expectEqualStrings("running", parseJsonString(a, res.body, "state") orelse "");
    try std.testing.expect(std.mem.find(u8, res.body, "steering_notice") != null);
    const sid = parseJsonString(a, res.body, "session_id") orelse return error.TestUnexpectedResult;
    const detached = try runtime.takeDetached(alloc, 88, false);
    defer {
        for (detached) |id| alloc.free(id);
        alloc.free(detached);
    }
    try std.testing.expectEqual(@as(usize, 1), detached.len);
    try std.testing.expectEqualStrings(sid, detached[0]);
    const stop_res = try tool_dispatch.dispatchAuthorizedToolCall(
        .{ .allocator = alloc, .workspace_root = ws, .tool_call_id = "imm-stop", .managed_executions = &runtime, .execution_authority = .ordinary },
        reg,
        toolCall("imm-stop", "shell", try a.print("{{\"action\":\"stop\",\"session_id\":\"{s}\",\"force\":true}}", .{sid})),
    );
    defer stop_res.deinit(alloc);
    const trace = try trace_cap.finishAndRead();
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "run yielded for steering") != null and hasGraceMsZero(trace));
    try std.testing.expect(std.mem.find(u8, trace, "grace_ms=1000") == null);
}

test "deferred shell interact overlaps sibling run, keeps same-session order, and handles stop and missing-file hint" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    // Subcase A: interact on gated background shell + missing read_file + sibling run releasing gate.
    {
        var h: Harness = undefined;
        try h.init(alloc, null);
        defer h.deinit();
        var g1 = try FifoGate.create(alloc, h.ws, "ig1");
        defer g1.deinit(alloc);
        const start_calls = [_]ToolCall{
            toolCall("s0", "shell", try shellRunArgs(h.arena(), try h.arena().print("read _ < '{s}'; printf RELEASED", .{g1.path_z}), h.ws, 0, 10_000)),
        };
        const step_calls = [_]ToolCall{
            toolCall("int1", "shell", "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"yield_time_ms\":30000}"),
            toolCall("read1", "read_file", "{\"path\":\"not-created-yet.txt\"}"),
            toolCall("rel1", "shell", try shellRunArgs(h.arena(), try h.arena().print("printf 'go\\n' > '{s}'", .{g1.path_z}), h.ws, 5_000, 10_000)),
        };
        var gw = FakeGateway.init(alloc, &.{ .{ .tool_calls = &start_calls }, .{ .tool_calls = &step_calls }, .{ .content = "done" } });
        defer gw.deinit();
        const t0 = io_mod.awakeMilliTimestamp();
        const trace = try h.run(&.{}, .auto, "tool,managed-execution", null, &gw);
        const elapsed = io_mod.awakeMilliTimestamp() - t0;
        defer alloc.free(trace);
        try std.testing.expect(elapsed < 3_000);
        const res = h.hooks.history_turns.items[0].assistant.execution.tool_steps[1].tool_results;
        try std.testing.expectEqual(@as(usize, 3), res.len);
        if (std.mem.find(u8, res[0].output, "RELEASED") == null) return error.TestMissingReleased;
        if (std.mem.find(u8, res[1].output, "not-created-yet") == null and std.mem.find(u8, res[1].output, "Path not found") == null and std.mem.find(u8, res[1].output, "not found") == null) return error.TestMissingReadFailure;
        try h.obs.expectResultOrder(&.{ "s0", "int1", "read1", "rel1" });
    }
    // Subcase B: two same-session interacts drain in order without ExecutionBusy.
    {
        var h: Harness = undefined;
        try h.init(alloc, null);
        defer h.deinit();
        const start_calls = [_]ToolCall{
            toolCall("s0", "shell", try shellRunArgs(h.arena(), "sleep 0.1; printf TWO_DONE", h.ws, 0, 10_000)),
        };
        const step_calls = [_]ToolCall{
            toolCall("int_a", "shell", "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"yield_time_ms\":30000}"),
            toolCall("int_b", "shell", "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"yield_time_ms\":30000}"),
        };
        var gw = FakeGateway.init(alloc, &.{ .{ .tool_calls = &start_calls }, .{ .tool_calls = &step_calls }, .{ .content = "done" } });
        defer gw.deinit();
        const trace = try h.run(&.{}, .auto, "tool,managed-execution", null, &gw);
        defer alloc.free(trace);
        try std.testing.expectEqual(@as(usize, 0), countNeedle(trace, "ExecutionBusy"));
        const res = h.hooks.history_turns.items[0].assistant.execution.tool_steps[1].tool_results;
        try std.testing.expect(std.mem.find(u8, res[0].output, "TWO_DONE") != null or std.mem.find(u8, h.results()[0].output, "TWO_DONE") != null);
        try h.obs.expectResultOrder(&.{ "s0", "int_a", "int_b" });
    }
    // Subcase C: same-step stop cancels deferred interact without deleting entry before stop returns stopped.
    {
        var h: Harness = undefined;
        try h.init(alloc, null);
        defer h.deinit();
        var g2 = try FifoGate.create(alloc, h.ws, "ig2");
        defer g2.deinit(alloc);
        const start_calls = [_]ToolCall{
            toolCall("s0", "shell", try shellRunArgs(h.arena(), try h.arena().print("read _ < '{s}'", .{g2.path_z}), h.ws, 0, 10_000)),
        };
        const step_calls = [_]ToolCall{
            toolCall("int1", "shell", "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"yield_time_ms\":30000}"),
            toolCall("stop1", "shell", "{\"action\":\"stop\",\"session_id\":\"shell-1\",\"force\":true}"),
        };
        var gw = FakeGateway.init(alloc, &.{ .{ .tool_calls = &start_calls }, .{ .tool_calls = &step_calls }, .{ .content = "done" } });
        defer gw.deinit();
        const t0 = io_mod.awakeMilliTimestamp();
        const trace = try h.run(&.{}, .auto, "tool,managed-execution", null, &gw);
        const elapsed = io_mod.awakeMilliTimestamp() - t0;
        defer alloc.free(trace);
        if (elapsed >= 3_000) return error.TestSubCSlow;
        const res = h.hooks.history_turns.items[0].assistant.execution.tool_steps[1].tool_results;
        if (std.mem.find(u8, res[1].output, "ExecutionNotFound") != null) return error.TestSubCNotFound;
        if (isEntryRunning(&h.runtime, "shell-1")) return error.TestSubCRunning;
        try h.obs.expectResultOrder(&.{ "s0", "int1", "stop1" });
    }
}

test "short-yield shell exiting before longer sibling returns completed output in both orders" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |short_first| {
        var h: Harness = undefined;
        try h.init(alloc, null);
        defer h.deinit();
        var g_short = try FifoGate.create(alloc, h.ws, "gs");
        defer g_short.deinit(alloc);
        var g_long = try FifoGate.create(alloc, h.ws, "gl");
        defer g_long.deinit(alloc);
        const Ctx = struct {
            g_short: *FifoGate,
            g_long: *FifoGate,
            saw_held_ceiling: bool = false,
            long_done: bool = false,
            short_before_long: bool = false,
            fn before(raw: ?*anyopaque, req: ToolExecutionRequest) !void {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                const aw = req.await_call orelse return;
                if (std.mem.eql(u8, req.call.id, "s_short") and aw.call.run.ceiling_reached) {
                    self.saw_held_ceiling = true;
                    self.g_short.release();
                }
            }
            fn onLife(raw: ?*anyopaque, ev: types.ToolLifecycleEvent) void {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                if (ev != .terminal) return;
                if (std.mem.eql(u8, ev.terminal.id.call_id, "s_long")) self.long_done = true;
                if (std.mem.eql(u8, ev.terminal.id.call_id, "s_short")) {
                    self.short_before_long = !self.long_done;
                    self.g_long.release();
                }
            }
        };
        var ctx: Ctx = .{ .g_short = &g_short, .g_long = &g_long };
        h.cb_ctx = &ctx;
        h.on_before = Ctx.before;
        h.on_life = Ctx.onLife;
        const short_call = toolCall("s_short", "shell", try shellRunArgs(h.arena(), try h.arena().print("read _ < '{s}'; printf SHORT_DONE", .{g_short.path_z}), h.ws, 1, 10_000));
        const long_call = toolCall("s_long", "shell", try shellRunArgs(h.arena(), try h.arena().print("read _ < '{s}'; printf LONG_DONE", .{g_long.path_z}), h.ws, 10_000, 10_000));
        const calls = if (short_first) [_]ToolCall{ short_call, long_call } else [_]ToolCall{ long_call, short_call };
        const trace = try h.run(&calls, .yolo, "tool,managed-execution", null, null);
        defer alloc.free(trace);
        try std.testing.expect(ctx.saw_held_ceiling and ctx.short_before_long);
        const res = h.results();
        try std.testing.expectEqual(@as(usize, 2), res.len);
        const si: usize = if (short_first) 0 else 1;
        const li: usize = 1 - si;
        try std.testing.expectEqualStrings("s_short", res[si].tool_call_id);
        try std.testing.expectEqualStrings("s_long", res[li].tool_call_id);
        try std.testing.expect(std.mem.find(u8, res[si].output, "SHORT_DONE") != null);
        try std.testing.expect(std.mem.find(u8, res[si].output, "\"state\":\"running\"") == null);
        try std.testing.expect(std.mem.find(u8, res[li].output, "LONG_DONE") != null);
        try std.testing.expectEqual(@as(usize, 1), h.obs.countFor(.tool_end, "s_short"));
        try std.testing.expectEqual(@as(usize, 1), h.obs.countFor(.tool_result, "s_short"));
    }
}

test "short-yield shell still running yields fresh running snapshot once sibling ends" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var h: Harness = undefined;
    try h.init(alloc, null);
    defer h.deinit();
    var g_mid = try FifoGate.create(alloc, h.ws, "gm");
    defer g_mid.deinit(alloc);
    var g_hold = try FifoGate.create(alloc, h.ws, "gh");
    defer g_hold.deinit(alloc);
    var g_long = try FifoGate.create(alloc, h.ws, "gl");
    defer g_long.deinit(alloc);
    const Ctx = struct {
        runtime: *managed_execution.Runtime,
        g_mid: *FifoGate,
        g_long: *FifoGate,
        short_id: ?[]const u8 = null,
        fn before(raw: ?*anyopaque, req: ToolExecutionRequest) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const aw = req.await_call orelse return;
            if (std.mem.eql(u8, req.call.id, "s_short") and aw.call.run.ceiling_reached and self.short_id == null) {
                self.short_id = aw.call.handle_id;
                self.g_mid.release();
            }
            if (self.short_id) |sid| {
                if ((self.runtime.pendingOutputBytesFor(sid) orelse 0) >= "LATE_LINE".len) {
                    self.g_long.release();
                }
            }
        }
    };
    var ctx: Ctx = .{ .runtime = &h.runtime, .g_mid = &g_mid, .g_long = &g_long };
    h.cb_ctx = &ctx;
    h.on_before = Ctx.before;
    const calls = [_]ToolCall{
        toolCall("s_long", "shell", try shellRunArgs(h.arena(), try h.arena().print("read _ < '{s}'; printf LONG_OK", .{g_long.path_z}), h.ws, 10_000, 10_000)),
        toolCall("s_short", "shell", try shellRunArgs(h.arena(), try h.arena().print("read _ < '{s}'; printf LATE_LINE; read _ < '{s}'", .{ g_mid.path_z, g_hold.path_z }), h.ws, 1, 10_000)),
    };
    const t0 = io_mod.awakeMilliTimestamp();
    const trace = try h.run(&calls, .yolo, "tool,managed-execution", null, null);
    g_hold.release();
    const elapsed = io_mod.awakeMilliTimestamp() - t0;
    defer alloc.free(trace);
    try std.testing.expect(elapsed < 5_000);
    const res = h.results();
    try std.testing.expectEqual(@as(usize, 2), res.len);
    try std.testing.expect(std.mem.find(u8, res[0].output, "LONG_OK") != null);
    try std.testing.expect(std.mem.find(u8, res[1].output, "\"state\":\"running\"") != null);
    try std.testing.expect(std.mem.find(u8, res[1].output, "LATE_LINE") != null);
}

test "cancel preserves finished unsettled sibling and removes all live entries" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var h: Harness = undefined;
    try h.init(alloc, null);
    defer h.deinit();
    var g_long = try FifoGate.create(alloc, h.ws, "gl");
    defer g_long.deinit(alloc);
    const Ctx = struct {
        cancel_flag: *std.atomic.Value(bool),
        kept_short: bool = false,
        leaked_long: bool = false,
        fn onLife(raw: ?*anyopaque, ev: types.ToolLifecycleEvent) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (ev == .terminal and std.mem.eql(u8, ev.terminal.id.call_id, "s_short")) {
                self.cancel_flag.store(true, .seq_cst);
            }
        }
        fn onFb(raw: ?*anyopaque, text: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.find(u8, text, "FB_KEEP_SHORT") != null) self.kept_short = true;
            if (std.mem.find(u8, text, "FB_CANCEL_LONG") != null) self.leaked_long = true;
        }
    };
    var ctx: Ctx = .{ .cancel_flag = &h.fixture.cancel_flag };
    h.cb_ctx = &ctx;
    h.on_life = Ctx.onLife;
    h.on_fb = Ctx.onFb;
    h.feedbacks = &.{ "FB_CANCEL_LONG", "FB_KEEP_SHORT" };
    const calls = [_]ToolCall{
        toolCall("s_long", "shell", try shellRunArgs(h.arena(), try h.arena().print("read _ < '{s}'", .{g_long.path_z}), h.ws, 10_000, 10_000)),
        toolCall("s_short", "shell", try shellRunArgs(h.arena(), "printf SHORT_OK", h.ws, 10_000, 10_000)),
    };
    const trace = try h.run(&calls, .yolo, "tool,managed-execution", null, null);
    defer alloc.free(trace);
    try std.testing.expect(h.hooks.history_turns.items[0] == .interrupted);
    const intr = h.hooks.history_turns.items[0].interrupted;
    try std.testing.expect(intr.tool_call == null);
    try std.testing.expectEqual(@as(usize, 0), intr.cancelled_pending_calls.len);
    try std.testing.expectEqual(@as(usize, 1), intr.completed_tool_names.len);
    try std.testing.expectEqualStrings("shell", intr.completed_tool_names[0]);
    try std.testing.expectEqual(@as(usize, 1), intr.execution.tool_steps.len);
    const step_results = intr.execution.tool_steps[0].tool_results;
    try std.testing.expectEqual(@as(usize, 2), step_results.len);
    try std.testing.expectEqualStrings("s_long", step_results[0].tool_call_id);
    try std.testing.expectEqual(types.PersistedToolStatus.failure, step_results[0].status);
    try std.testing.expectEqualStrings(session_runtime.aborted_tool_output, step_results[0].output);
    try std.testing.expectEqualStrings("s_short", step_results[1].tool_call_id);
    try std.testing.expectEqual(types.PersistedToolStatus.success, step_results[1].status);
    try std.testing.expect(std.mem.find(u8, step_results[1].output, "SHORT_OK") != null);
    try std.testing.expect(ctx.kept_short and !ctx.leaked_long);
    try std.testing.expect(h.runtime.stateFor("shell-1") == null);
    try std.testing.expect(h.runtime.stateFor("shell-2") == null);
    try std.testing.expectEqual(@as(usize, 1), h.obs.countFor(.tool_result, "s_short"));
}

test "deferred shell await honors custom max_tool_result_bytes below default cap" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var h: Harness = undefined;
    try h.init(alloc, null);
    defer h.deinit();
    const limit: usize = 1024;
    h.max_tool_result_bytes = limit;
    h.default_await_agent_settings = true;
    const Ctx = struct {
        saw_await_limit: bool = false,
        raw_big_len: usize = 0,
        fn before(raw: ?*anyopaque, req: ToolExecutionRequest) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (req.await_call != null and req.agent_settings.max_tool_result_bytes == limit) {
                self.saw_await_limit = true;
            }
        }
        fn after(raw: ?*anyopaque, req: ToolExecutionRequest, res: *ToolExecutionResult) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (req.await_call != null and res.pending_call == null and std.mem.eql(u8, req.call.id, "big")) {
                self.raw_big_len = res.model_output.len;
            }
        }
    };
    var ctx: Ctx = .{};
    h.cb_ctx = &ctx;
    h.on_before = Ctx.before;
    h.on_after = Ctx.after;
    const calls = [_]ToolCall{
        toolCall("big", "shell", try shellRunArgs(h.arena(), "head -c 4096 /dev/zero | tr '\\0' A", h.ws, 10_000, 10_000)),
        toolCall("small", "shell", try shellRunArgs(h.arena(), "printf ok", h.ws, 10_000, 10_000)),
    };
    const trace = try h.run(&calls, .yolo, "tool", null, null);
    defer alloc.free(trace);
    try std.testing.expect(ctx.saw_await_limit);
    try std.testing.expect(ctx.raw_big_len > 0 and ctx.raw_big_len <= limit);
    try std.testing.expect(h.results()[0].output.len <= limit);
}

test "Esc with buffered finished middle shell keeps ordered outcomes, commits result, and avoids duplicate prose" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    const ChainCommit = struct {
        tracker: *CommitTracker,
        inner: @FieldType(ToolExecutionResult, "result_commit"),
        fn commit(raw: *anyopaque, _: u64) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            _ = self.tracker.commits.fetchAdd(1, .seq_cst);
            if (self.inner) |t| try t.commit();
        }
        fn cancel(raw: *anyopaque, _: u64) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            _ = self.tracker.cancels.fetchAdd(1, .seq_cst);
            if (self.inner) |t| t.cancel();
        }
    };
    const Ctx = struct {
        cancel_flag: *std.atomic.Value(bool),
        arena: Allocator,
        tracker: CommitTracker = .{},
        wrapped_commit: bool = false,
        fn after(raw: ?*anyopaque, req: ToolExecutionRequest, res: *ToolExecutionResult) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const aw = req.await_call orelse return;
            if ((aw.action != .poll and aw.action != .poll_hold) or res.pending_call != null or !std.mem.eql(u8, req.call.id, "call_b")) return;
            if (res.result_commit) |inner| {
                const node = try self.arena.create(ChainCommit);
                node.* = .{ .tracker = &self.tracker, .inner = inner };
                res.result_commit = .{ .context = node, .identity = inner.identity, .commit_fn = ChainCommit.commit, .cancel_fn = ChainCommit.cancel };
                self.wrapped_commit = true;
            }
        }
        fn onLife(raw: ?*anyopaque, ev: types.ToolLifecycleEvent) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (ev == .terminal and std.mem.eql(u8, ev.terminal.id.call_id, "call_b")) {
                self.cancel_flag.store(true, .seq_cst);
            }
        }
    };
    var h: Harness = undefined;
    try h.init(alloc, null);
    defer h.deinit();
    var ga = try FifoGate.create(alloc, h.ws, "ga");
    defer ga.deinit(alloc);
    var gc = try FifoGate.create(alloc, h.ws, "gc");
    defer gc.deinit(alloc);
    var ctx = Ctx{ .cancel_flag = &h.fixture.cancel_flag, .arena = h.arena() };
    h.cb_ctx = &ctx;
    h.on_after = Ctx.after;
    h.on_life = Ctx.onLife;
    const calls = [_]ToolCall{
        toolCall("call_a", "shell", try shellRunArgs(h.arena(), try h.arena().print("read _ < '{s}'", .{ga.path_z}), h.ws, 10_000, 15_000)),
        toolCall("call_b", "shell", try shellRunArgs(h.arena(), "printf DONE_B", h.ws, 10_000, 15_000)),
        toolCall("call_c", "shell", try shellRunArgs(h.arena(), try h.arena().print("read _ < '{s}'", .{gc.path_z}), h.ws, 10_000, 15_000)),
    };
    var gw = FakeGateway.init(alloc, &.{.{ .content = "Running tools.", .tool_calls = &calls }});
    defer gw.deinit();
    const trace = try h.run(&.{}, .yolo, "tool,managed-execution", null, &gw);
    defer alloc.free(trace);
    try std.testing.expect(!isEntryRunning(&h.runtime, "shell-1"));
    try std.testing.expect(!isEntryRunning(&h.runtime, "shell-2"));
    try std.testing.expect(!isEntryRunning(&h.runtime, "shell-3"));
    try std.testing.expect(ctx.wrapped_commit);
    try std.testing.expectEqual(@as(usize, 1), ctx.tracker.commits.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), ctx.tracker.cancels.load(.seq_cst));
    try std.testing.expect(h.hooks.history_turns.items[0] == .interrupted);
    const interrupted = h.hooks.history_turns.items[0].interrupted;
    try std.testing.expect(interrupted.tool_call == null);
    try std.testing.expectEqual(@as(usize, 0), interrupted.cancelled_pending_calls.len);
    try std.testing.expect(interrupted.assistant == null);
    try std.testing.expectEqual(@as(usize, 1), interrupted.execution.tool_steps.len);
    const step = interrupted.execution.tool_steps[0];
    try std.testing.expectEqualStrings("Running tools.", step.assistant.?);
    try std.testing.expectEqual(@as(usize, 3), step.tool_results.len);
    try std.testing.expectEqualStrings("call_a", step.tool_results[0].tool_call_id);
    try std.testing.expectEqual(types.PersistedToolStatus.failure, step.tool_results[0].status);
    try std.testing.expectEqualStrings(session_runtime.aborted_tool_output, step.tool_results[0].output);
    try std.testing.expectEqualStrings("call_b", step.tool_results[1].tool_call_id);
    try std.testing.expectEqual(types.PersistedToolStatus.success, step.tool_results[1].status);
    try std.testing.expect(std.mem.find(u8, step.tool_results[1].output, "DONE_B") != null);
    try std.testing.expectEqualStrings("call_c", step.tool_results[2].tool_call_id);
    try std.testing.expectEqual(types.PersistedToolStatus.failure, step.tool_results[2].status);
    try std.testing.expectEqualStrings(session_runtime.aborted_tool_output, step.tool_results[2].output);
    try h.obs.expectResultOrder(&.{"call_b"});
}

test "Esc at serial cancel site polls exited-unpolled sibling and keeps trailing unstarted call pending" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    const Ctx = struct {
        cancel_flag: *std.atomic.Value(bool),
        runtime: *managed_execution.Runtime,
        done_b: []const u8,
        polled_b: usize = 0,
        fn before(raw: ?*anyopaque, req: ToolExecutionRequest) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (req.await_call) |aw| {
                if (aw.action == .poll and std.mem.eql(u8, req.call.id, "call_b")) self.polled_b += 1;
                return;
            }
            if (!std.mem.eql(u8, req.call.id, "call_d")) return;
            try std.testing.expect(waitForFile(self.done_b, 5_000));
            const dl = io_mod.awakeMilliTimestamp() + 5_000;
            while (io_mod.awakeMilliTimestamp() < dl and isEntryRunning(self.runtime, "shell-2")) {
                std.Thread.yield() catch std.atomic.spinLoopHint();
            }
            try std.testing.expect(!isEntryRunning(self.runtime, "shell-2"));
            self.cancel_flag.store(true, .seq_cst);
            return error.Cancelled;
        }
    };
    var h: Harness = undefined;
    try h.init(alloc, null);
    defer h.deinit();
    try writeTmpFile(h.tmp.?.dir, "e.txt", "OLD\n");
    var ga = try FifoGate.create(alloc, h.ws, "ga");
    defer ga.deinit(alloc);
    var gc = try FifoGate.create(alloc, h.ws, "gc");
    defer gc.deinit(alloc);
    const done_b = try std.Io.Dir.path.join(h.arena(), &.{ h.ws, "done_b" });
    var ctx = Ctx{ .cancel_flag = &h.fixture.cancel_flag, .runtime = &h.runtime, .done_b = done_b };
    h.cb_ctx = &ctx;
    h.on_before = Ctx.before;
    const calls = [_]ToolCall{
        toolCall("call_a", "shell", try shellRunArgs(h.arena(), try h.arena().print("read _ < '{s}'", .{ga.path_z}), h.ws, 10_000, 15_000)),
        toolCall("call_b", "shell", try shellRunArgs(h.arena(), try h.arena().print("printf DONE_B; : > '{s}'", .{done_b}), h.ws, 10_000, 15_000)),
        toolCall("call_c", "shell", try shellRunArgs(h.arena(), try h.arena().print("read _ < '{s}'", .{gc.path_z}), h.ws, 10_000, 15_000)),
        toolCall("call_d", "edit_file", "{\"path\":\"e.txt\",\"old_string\":\"OLD\",\"new_string\":\"NEW\"}"),
        toolCall("call_e", "read_file", "{\"path\":\"e.txt\"}"),
    };
    var gw = FakeGateway.init(alloc, &.{.{ .content = "Running tools.", .tool_calls = &calls }});
    defer gw.deinit();
    const trace = try h.run(&.{}, .yolo, "tool,managed-execution", null, &gw);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), ctx.polled_b);
    try std.testing.expect(!isEntryRunning(&h.runtime, "shell-1"));
    try std.testing.expect(!isEntryRunning(&h.runtime, "shell-2"));
    try std.testing.expect(!isEntryRunning(&h.runtime, "shell-3"));
    const interrupted = h.hooks.history_turns.items[0].interrupted;
    try std.testing.expect(interrupted.assistant == null);
    try std.testing.expectEqualStrings("call_d", interrupted.tool_call.?.id);
    try std.testing.expectEqual(@as(usize, 1), interrupted.cancelled_pending_calls.len);
    try std.testing.expectEqualStrings("call_e", interrupted.cancelled_pending_calls[0].id);
    try std.testing.expectEqual(@as(usize, 1), interrupted.execution.tool_steps.len);
    const res = interrupted.execution.tool_steps[0].tool_results;
    try std.testing.expectEqual(@as(usize, 3), res.len);
    try std.testing.expectEqualStrings("call_a", res[0].tool_call_id);
    try std.testing.expectEqualStrings(session_runtime.aborted_tool_output, res[0].output);
    try std.testing.expectEqual(types.PersistedToolStatus.failure, res[0].status);
    try std.testing.expectEqualStrings("call_b", res[1].tool_call_id);
    try std.testing.expectEqual(types.PersistedToolStatus.success, res[1].status);
    try std.testing.expect(std.mem.find(u8, res[1].output, "DONE_B") != null);
    try std.testing.expectEqualStrings("call_c", res[2].tool_call_id);
    try std.testing.expectEqualStrings(session_runtime.aborted_tool_output, res[2].output);
    try std.testing.expectEqual(types.PersistedToolStatus.failure, res[2].status);
}

test "same-step stop conflict on already-finished buffered shell preserves its finished result" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    const Ctx = struct {
        g0: *FifoGate,
        runtime: *managed_execution.Runtime,
        done1: []const u8,
        done2: []const u8,
        waited: bool = false,
        fn before(raw: ?*anyopaque, req: ToolExecutionRequest) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (req.await_call) |aw| {
                if (!self.waited and aw.action == .poll and std.mem.eql(u8, req.call.id, "s1")) {
                    self.waited = true;
                    try std.testing.expect(waitForFile(self.done1, 5_000));
                    try std.testing.expect(waitForFile(self.done2, 5_000));
                    const dl = io_mod.awakeMilliTimestamp() + 5_000;
                    while (io_mod.awakeMilliTimestamp() < dl and (isEntryRunning(self.runtime, "shell-2") or isEntryRunning(self.runtime, "shell-3"))) {
                        std.Thread.yield() catch std.atomic.spinLoopHint();
                    }
                    try std.testing.expect(!isEntryRunning(self.runtime, "shell-2") and !isEntryRunning(self.runtime, "shell-3"));
                }
                return;
            }
            if (std.mem.eql(u8, req.call.id, "stop1")) self.g0.release();
        }
    };
    var h: Harness = undefined;
    try h.init(alloc, null);
    defer h.deinit();
    var g0 = try FifoGate.create(alloc, h.ws, "g0");
    defer g0.deinit(alloc);
    const done1 = try std.Io.Dir.path.join(h.arena(), &.{ h.ws, "done1" });
    const done2 = try std.Io.Dir.path.join(h.arena(), &.{ h.ws, "done2" });
    var ctx = Ctx{ .g0 = &g0, .runtime = &h.runtime, .done1 = done1, .done2 = done2 };
    h.cb_ctx = &ctx;
    h.on_before = Ctx.before;
    const calls = [_]ToolCall{
        toolCall("s0", "shell", try shellRunArgs(h.arena(), try h.arena().print("read _ < '{s}'; printf DONE_1", .{g0.path_z}), h.ws, 10_000, 15_000)),
        toolCall("s1", "shell", try shellRunArgs(h.arena(), try h.arena().print("printf DONE_2; : > '{s}'", .{done1}), h.ws, 10_000, 15_000)),
        toolCall("s2", "shell", try shellRunArgs(h.arena(), try h.arena().print("printf DONE_3; : > '{s}'", .{done2}), h.ws, 10_000, 15_000)),
        toolCall("int2", "shell", "{\"action\":\"interact\",\"session_id\":\"shell-3\",\"yield_time_ms\":0}"),
        toolCall("stop1", "shell", "{\"action\":\"stop\",\"session_id\":\"shell-2\",\"force\":true}"),
    };
    const trace = try h.run(&calls, .yolo, "tool,managed-execution", null, null);
    defer alloc.free(trace);
    const res = h.results();
    try std.testing.expectEqualStrings("s1", res[1].tool_call_id);
    try std.testing.expectEqual(types.PersistedToolStatus.success, res[1].status);
    try std.testing.expect(std.mem.find(u8, res[1].output, "DONE_2") != null);
    try std.testing.expect(std.mem.find(u8, res[1].output, "command cancelled") == null);
}

test "concurrent deferred shell invalidates stale read_file and retires stamp before same-step edit" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    // Subcase A: in-place overwrite and atomic rename while read_file completes before shell.
    for ([_]bool{ false, true }) |rename| {
        var h: Harness = undefined;
        try h.init(alloc, null);
        defer h.deinit();
        try writeTmpFile(h.tmp.?.dir, "target.txt", "OLD_CONTENT\n");
        var g0 = try FifoGate.create(alloc, h.ws, "g0");
        defer g0.deinit(alloc);
        const ReleaseOnCall = struct {
            g: *FifoGate,
            target_id: []const u8,
            fn onLife(raw: ?*anyopaque, ev: types.ToolLifecycleEvent) void {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                if (ev == .terminal and std.mem.eql(u8, ev.terminal.id.call_id, self.target_id)) self.g.release();
            }
        };
        var ctx = ReleaseOnCall{ .g = &g0, .target_id = "read_1" };
        h.cb_ctx = &ctx;
        h.on_life = ReleaseOnCall.onLife;
        const target = try std.Io.Dir.path.join(h.arena(), &.{ h.ws, "target.txt" });
        const tmp_path = try std.Io.Dir.path.join(h.arena(), &.{ h.ws, "tmp.txt" });
        const cmd = if (rename)
            try h.arena().print("read _ < '{s}'; printf 'NEW_RENAME_LONGER\\n' > '{s}' && mv '{s}' '{s}'", .{ g0.path_z, tmp_path, tmp_path, target })
        else
            try h.arena().print("read _ < '{s}'; printf 'NEW_INPLACE_LONGER\\n' > '{s}'", .{ g0.path_z, target });
        const calls = [_]ToolCall{
            toolCall("shell_0", "shell", try shellRunArgs(h.arena(), cmd, h.ws, 5_000, 5_000)),
            toolCall("read_1", "read_file", "{\"path\":\"target.txt\"}"),
        };
        var gw = FakeGateway.init(alloc, &.{ .{ .tool_calls = &calls }, .{ .content = "done" } });
        defer gw.deinit();
        const trace = try h.run(&calls, .auto, "tool,managed-execution", null, &gw);
        defer alloc.free(trace);
        const res = h.results();
        try std.testing.expectEqual(@as(usize, 2), res.len);
        try std.testing.expectEqual(types.PersistedToolStatus.failure, res[1].status);
        try std.testing.expectEqualStrings(types.stale_concurrent_read_tool_result_output, res[1].output);
        try std.testing.expect(h.obs.hasStatus(.tool_result, "read_1", "failure"));
        try std.testing.expect(std.mem.find(u8, trace, "event=stale_concurrent_read") != null);
        try std.testing.expect(std.mem.find(u8, trace, if (rename) "reason=identity" else "reason=size") != null);
        try std.testing.expect(std.mem.find(u8, gw.request_bodies.items[1], types.stale_concurrent_read_tool_result_output) != null);
        try std.testing.expect(std.mem.find(u8, gw.request_bodies.items[1], "OLD_CONTENT") == null);
        const disk = try readTmpFile(alloc, h.tmp.?.dir, "target.txt");
        defer alloc.free(disk);
        try std.testing.expectEqualStrings(if (rename) "NEW_RENAME_LONGER\n" else "NEW_INPLACE_LONGER\n", disk);
    }
    // Subcase B: unrelated shell leaves read_file intact.
    {
        var h: Harness = undefined;
        try h.init(alloc, null);
        defer h.deinit();
        try writeTmpFile(h.tmp.?.dir, "keep.txt", "KEEP_ME\n");
        var g0 = try FifoGate.create(alloc, h.ws, "g0");
        defer g0.deinit(alloc);
        const Ctx = struct {
            g: *FifoGate,
            fn onLife(raw: ?*anyopaque, ev: types.ToolLifecycleEvent) void {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                if (ev == .terminal and std.mem.eql(u8, ev.terminal.id.call_id, "read_1")) self.g.release();
            }
        };
        var ctx = Ctx{ .g = &g0 };
        h.cb_ctx = &ctx;
        h.on_life = Ctx.onLife;
        const other = try std.Io.Dir.path.join(h.arena(), &.{ h.ws, "other.txt" });
        const calls = [_]ToolCall{
            toolCall("shell_0", "shell", try shellRunArgs(h.arena(), try h.arena().print("read _ < '{s}'; printf 'OTHER\\n' > '{s}'", .{ g0.path_z, other }), h.ws, 5_000, 5_000)),
            toolCall("read_1", "read_file", "{\"path\":\"keep.txt\"}"),
        };
        const trace = try h.run(&calls, .auto, "tool,managed-execution", null, null);
        defer alloc.free(trace);
        try std.testing.expectEqual(types.PersistedToolStatus.success, h.results()[1].status);
        try std.testing.expect(std.mem.find(u8, h.results()[1].output, "KEEP_ME") != null);
        try std.testing.expect(h.obs.hasStatus(.tool_result, "read_1", "success"));
        try std.testing.expectEqual(@as(?usize, null), std.mem.find(u8, trace, "event=stale_concurrent_read"));
    }
    // Subcase C: same-step edit_file on the same path retires the stamp before committing.
    {
        var h: Harness = undefined;
        try h.init(alloc, null);
        defer h.deinit();
        try writeTmpFile(h.tmp.?.dir, "a.txt", "BEFORE\n");
        var g0 = try FifoGate.create(alloc, h.ws, "g0");
        defer g0.deinit(alloc);
        const Ctx = struct {
            g: *FifoGate,
            fn onLife(raw: ?*anyopaque, ev: types.ToolLifecycleEvent) void {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                if (ev == .terminal and std.mem.eql(u8, ev.terminal.id.call_id, "edit_2")) self.g.release();
            }
        };
        var ctx = Ctx{ .g = &g0 };
        h.cb_ctx = &ctx;
        h.on_life = Ctx.onLife;
        const calls = [_]ToolCall{
            toolCall("shell_0", "shell", try shellRunArgs(h.arena(), try h.arena().print("read _ < '{s}'; printf OK", .{g0.path_z}), h.ws, 5_000, 5_000)),
            toolCall("read_1", "read_file", "{\"path\":\"a.txt\"}"),
            toolCall("edit_2", "edit_file", "{\"path\":\"a.txt\",\"old_string\":\"BEFORE\",\"new_string\":\"AFTER\"}"),
        };
        const trace = try h.run(&calls, .yolo, "tool,managed-execution", null, null);
        defer alloc.free(trace);
        try std.testing.expectEqual(types.PersistedToolStatus.success, h.results()[1].status);
        try std.testing.expect(std.mem.find(u8, h.results()[1].output, "BEFORE") != null);
        try std.testing.expectEqual(types.PersistedToolStatus.success, h.results()[2].status);
        try std.testing.expectEqual(@as(?usize, null), std.mem.find(u8, trace, "event=stale_concurrent_read"));
    }
    // Subcase D: cancellation still checks stamps after joining the cancelled shell.
    {
        var h: Harness = undefined;
        try h.init(alloc, null);
        defer h.deinit();
        try writeTmpFile(h.tmp.?.dir, "target.txt", "OLD_CONTENT\n");
        var g0 = try FifoGate.create(alloc, h.ws, "g0");
        defer g0.deinit(alloc);
        var g1 = try FifoGate.create(alloc, h.ws, "g1");
        defer g1.deinit(alloc);
        const done = try std.Io.Dir.path.join(h.arena(), &.{ h.ws, "done" });
        const target = try std.Io.Dir.path.join(h.arena(), &.{ h.ws, "target.txt" });
        const Ctx = struct {
            g0: *FifoGate,
            done: []const u8,
            cancel_flag: *std.atomic.Value(bool),
            fn before(raw: ?*anyopaque, req: ToolExecutionRequest) !void {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                if (req.await_call == null and std.mem.eql(u8, req.call.id, "shell_2")) {
                    self.g0.release();
                    if (!waitForFile(self.done, 2_000)) return error.TestUnexpectedResult;
                    self.cancel_flag.store(true, .seq_cst);
                }
            }
        };
        var ctx = Ctx{ .g0 = &g0, .done = done, .cancel_flag = &h.fixture.cancel_flag };
        h.cb_ctx = &ctx;
        h.on_before = Ctx.before;
        const cmd0 = try h.arena().print("read _ < '{s}'; printf 'NEW_CANCEL_LONGER\\n' > '{s}'; printf 1 > '{s}'; read _ < '{s}'", .{ g0.path_z, target, done, g1.path_z });
        const calls = [_]ToolCall{
            toolCall("shell_0", "shell", try shellRunArgs(h.arena(), cmd0, h.ws, 5_000, 5_000)),
            toolCall("read_1", "read_file", "{\"path\":\"target.txt\"}"),
            toolCall("shell_2", "shell", try shellRunArgs(h.arena(), "printf NEVER", h.ws, 5_000, 5_000)),
        };
        const trace = try h.run(&calls, .auto, "tool,managed-execution", null, null);
        defer alloc.free(trace);
        try std.testing.expect(h.hooks.history_turns.items[0] == .interrupted);
        var saw_stale = false;
        for (h.hooks.history_turns.items[0].interrupted.execution.tool_steps) |step| {
            for (step.tool_results) |r| {
                if (std.mem.eql(u8, r.tool_call_id, "read_1")) {
                    try std.testing.expectEqual(types.PersistedToolStatus.failure, r.status);
                    try std.testing.expectEqualStrings(types.stale_concurrent_read_tool_result_output, r.output);
                    saw_stale = true;
                }
            }
        }
        try std.testing.expect(saw_stale);
        try std.testing.expect(std.mem.find(u8, trace, "event=stale_concurrent_read") != null);
    }
}

test "remainingStepWaitMs handles rollback, saturation, and signed extremes" {
    const f = runtime_orchestrator.remainingStepWaitMs;
    const cap = tool_dispatch.max_wait_ceiling_ms;
    try std.testing.expectEqual(cap, f(cap, 1_000, 1_000));
    try std.testing.expectEqual(cap, f(cap, 1_000, 500));
    try std.testing.expectEqual(cap - 250, f(cap, 1_000, 1_250));
    try std.testing.expectEqual(@as(u32, 0), f(cap, 1_000, 1_000 + cap));
    try std.testing.expectEqual(@as(u32, 0), f(cap, 1_000, 1_000 + cap + 999));
    try std.testing.expectEqual(@as(u32, 0), f(0, 10, 10));
    try std.testing.expectEqual(@as(u32, 0), f(0, 10, 20));
    try std.testing.expectEqual(@as(u32, 0), f(cap, std.math.minInt(i64), std.math.maxInt(i64)));
    try std.testing.expectEqual(cap, f(cap, std.math.maxInt(i64), std.math.minInt(i64)));
    try std.testing.expectEqual(@as(u32, 0), f(std.math.maxInt(u32), std.math.minInt(i64), std.math.maxInt(i64)));
    try std.testing.expectEqual(std.math.maxInt(u32) - 7, f(std.math.maxInt(u32), -3, 4));
}

test "shell max_wait_ms zero returns immediate snapshots for captured run and interact" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var a_state = std.heap.ArenaAllocator.init(alloc);
    defer a_state.deinit();
    const a = a_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ws = try io_mod.dirRealpathAlloc(a, tmp.dir, ".");
    var gate = try FifoGate.create(alloc, ws, "budget-g");
    defer gate.deinit(alloc);
    const cmd = try a.print("read _ < '{s}'", .{gate.path_z});
    var runtime = managed_execution.Runtime.init(alloc);
    defer runtime.deinit();
    const reg = tool_dispatch.Registry{ .tools = &.{builtin_tools.shell} };
    var yield_flag = std.atomic.Value(bool).init(true);
    const t0 = io_mod.awakeMilliTimestamp();
    const run_res = try tool_dispatch.dispatchAuthorizedToolCall(.{
        .allocator = alloc,
        .workspace_root = ws,
        .tool_call_id = "b-run",
        .managed_executions = &runtime,
        .execution_authority = .{ .run_command = try shellRunAuth(a, cmd, ws) },
        .max_command_output_bytes = 4096,
        .tool_yield_flag = &yield_flag,
        .max_wait_ms = 0,
    }, reg, toolCall("b-run", "shell", try shellRunArgs(a, cmd, ws, 30_000, 30_000)));
    defer run_res.deinit(alloc);
    try std.testing.expect(io_mod.awakeMilliTimestamp() - t0 < 2_000);
    try std.testing.expectEqualStrings("running", parseJsonString(a, run_res.body, "state") orelse "");
    try std.testing.expect(std.mem.find(u8, run_res.body, "steering_notice") == null);
    const sid = parseJsonString(a, run_res.body, "session_id") orelse return error.TestUnexpectedResult;

    const interact_args = try a.print("{{\"action\":\"interact\",\"session_id\":\"{s}\",\"yield_time_ms\":30000}}", .{sid});
    const t1 = io_mod.awakeMilliTimestamp();
    const int_res = try tool_dispatch.dispatchAuthorizedToolCall(.{
        .allocator = alloc,
        .workspace_root = ws,
        .tool_call_id = "b-int-0",
        .managed_executions = &runtime,
        .execution_authority = .ordinary,
        .max_wait_ms = 0,
    }, reg, toolCall("b-int-0", "shell", interact_args));
    defer int_res.deinit(alloc);
    try std.testing.expect(io_mod.awakeMilliTimestamp() - t1 < 2_000);
    try std.testing.expectEqualStrings("running", parseJsonString(a, int_res.body, "state") orelse "");

    const t2 = io_mod.awakeMilliTimestamp();
    const int_small = try tool_dispatch.dispatchAuthorizedToolCall(.{
        .allocator = alloc,
        .workspace_root = ws,
        .tool_call_id = "b-int-50",
        .managed_executions = &runtime,
        .execution_authority = .ordinary,
        .max_wait_ms = 50,
    }, reg, toolCall("b-int-50", "shell", interact_args));
    defer int_small.deinit(alloc);
    try std.testing.expect(io_mod.awakeMilliTimestamp() - t2 < 2_000);
    try std.testing.expectEqualStrings("running", parseJsonString(a, int_small.body, "state") orelse "");

    const stop_res = try tool_dispatch.dispatchAuthorizedToolCall(.{
        .allocator = alloc,
        .workspace_root = ws,
        .tool_call_id = "b-stop",
        .managed_executions = &runtime,
        .execution_authority = .ordinary,
    }, reg, toolCall("b-stop", "shell", try a.print("{{\"action\":\"stop\",\"session_id\":\"{s}\",\"force\":true}}", .{sid})));
    defer stop_res.deinit(alloc);
}

test "orchestrator debits step wait budget for command waits, skips non-commands, and resets each step" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    const Probe = struct {
        s0: ?u32 = null,
        int_a: ?u32 = null,
        int_b: ?u32 = null,
        cmd1: ?u32 = null,
        write1: ?u32 = null,
        cmd2: ?u32 = null,

        fn spinMs(ms: i64) void {
            const start = io_mod.awakeMilliTimestamp();
            while (io_mod.awakeMilliTimestamp() - start < ms) {
                std.Thread.yield() catch std.atomic.spinLoopHint();
            }
        }

        fn before(raw: ?*anyopaque, req: ToolExecutionRequest) !void {
            if (req.await_call != null) return;
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.eql(u8, req.call.id, "s0")) self.s0 = req.max_wait_ms;
            if (std.mem.eql(u8, req.call.id, "int_a")) self.int_a = req.max_wait_ms;
            if (std.mem.eql(u8, req.call.id, "int_b")) self.int_b = req.max_wait_ms;
            if (std.mem.eql(u8, req.call.id, "cmd1")) {
                self.cmd1 = req.max_wait_ms;
                spinMs(25);
            }
            if (std.mem.eql(u8, req.call.id, "write1")) {
                self.write1 = req.max_wait_ms;
                spinMs(40);
            }
            if (std.mem.eql(u8, req.call.id, "cmd2")) self.cmd2 = req.max_wait_ms;
        }
    };
    var h: Harness = undefined;
    try h.init(alloc, null);
    defer h.deinit();
    var probe = Probe{};
    h.cb_ctx = &probe;
    h.on_before = Probe.before;
    const step1 = [_]ToolCall{
        toolCall("s0", "shell", try shellRunArgs(h.arena(), "sleep 0.12; printf DONE", h.ws, 0, 10_000)),
    };
    const step2 = [_]ToolCall{
        toolCall("int_a", "shell", "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"yield_time_ms\":30000}"),
        toolCall("int_b", "shell", "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"yield_time_ms\":30000}"),
    };
    const step3 = [_]ToolCall{
        toolCall("cmd1", "shell", try shellRunArgs(h.arena(), "true", h.ws, 0, 10_000)),
        toolCall("write1", "write_file", "{\"path\":\"f1.txt\",\"content\":\"b\"}"),
        toolCall("cmd2", "shell", try shellRunArgs(h.arena(), "true", h.ws, 0, 10_000)),
    };
    var gw = FakeGateway.init(alloc, &.{
        .{ .tool_calls = &step1 },
        .{ .tool_calls = &step2 },
        .{ .tool_calls = &step3 },
        .{ .content = "done" },
    });
    defer gw.deinit();
    const trace = try h.run(&.{}, .auto, "tool,managed-execution", null, &gw);
    defer alloc.free(trace);
    const cap = tool_dispatch.max_wait_ceiling_ms;
    try std.testing.expectEqual(@as(?u32, cap), probe.s0);
    try std.testing.expectEqual(@as(?u32, cap), probe.int_a);
    try std.testing.expect(probe.int_b.? <= cap - 50);
    try std.testing.expectEqual(@as(?u32, cap), probe.cmd1);
    try std.testing.expect(probe.write1.? <= cap - 25);
    try std.testing.expectEqual(probe.write1, probe.cmd2);
}

test "initialStepWaitBudgetMs parses FX_TEST_STEP_WAIT_BUDGET_MS and clamps positive values" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    const cap = tool_dispatch.max_wait_ceiling_ms;
    const prev_env = io_mod.environMap();
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    io_mod.setEnvironMap(&env);
    defer if (prev_env) |m| io_mod.setEnvironMap(m) else io_mod.resetEnvironForTest();

    try std.testing.expectEqual(cap, runtime_orchestrator.initialStepWaitBudgetMs());
    const cases = [_]struct { raw: []const u8, want: u32 }{
        .{ .raw = "", .want = cap },
        .{ .raw = "abc", .want = cap },
        .{ .raw = "-1", .want = cap },
        .{ .raw = "0", .want = cap },
        .{ .raw = "99999999999", .want = cap },
        .{ .raw = "1", .want = 1 },
        .{ .raw = "450", .want = 450 },
        .{ .raw = "120000", .want = cap },
        .{ .raw = "999999", .want = cap },
    };
    for (cases) |c| {
        try env.put("FX_TEST_STEP_WAIT_BUDGET_MS", c.raw);
        try std.testing.expectEqual(c.want, runtime_orchestrator.initialStepWaitBudgetMs());
    }
}

test "mail yield debits only elapsed step wait budget, finished command stays completed at zero budget, and approval waits are excluded" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    const budget: u32 = 60_000;
    const prev_env = io_mod.environMap();
    var env = try io_mod.cloneEnvironMap(alloc);
    defer env.deinit();
    try env.put("FX_TEST_STEER_YIELD_GRACE_MS", "100");
    try env.put("FX_TEST_STEP_WAIT_BUDGET_MS", "60000");
    io_mod.setEnvironMap(&env);
    defer if (prev_env) |m| io_mod.setEnvironMap(m) else io_mod.resetEnvironForTest();

    const Probe = struct {
        worker: *worker_runtime.WorkerRuntime,
        int1_max: ?u32 = null,
        int2_max: ?u32 = null,
        int2_steer_imm: ?bool = null,
        cmd_b_max: ?u32 = null,
        perm_waited: bool = false,

        fn spinMs(ms: i64) void {
            const start = io_mod.awakeMilliTimestamp();
            while (io_mod.awakeMilliTimestamp() - start < ms) {
                std.Thread.yield() catch std.atomic.spinLoopHint();
            }
        }

        fn before(raw: ?*anyopaque, req: ToolExecutionRequest) !void {
            if (req.await_call != null) return;
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.eql(u8, req.call.id, "int1")) {
                self.int1_max = req.max_wait_ms;
                self.worker.mail_yield_since_ms.store(1, .seq_cst);
            } else if (std.mem.eql(u8, req.call.id, "int2")) {
                self.int2_max = req.max_wait_ms;
                self.int2_steer_imm = req.steer_yield_immediate;
            } else if (std.mem.eql(u8, req.call.id, "cmd_b")) {
                self.cmd_b_max = req.max_wait_ms;
            }
        }

        fn perm(raw: ?*anyopaque, call: ToolCall) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.eql(u8, call.id, "cmd_b")) {
                self.worker.mail_yield_since_ms.store(0, .seq_cst);
                spinMs(60);
                self.perm_waited = true;
            }
        }
    };

    var h: Harness = undefined;
    try h.init(alloc, null);
    defer h.deinit();
    var gate = try FifoGate.create(alloc, h.ws, "mail-budget-g");
    defer gate.deinit(alloc);
    var probe = Probe{ .worker = &h.worker };
    h.cb_ctx = &probe;
    h.on_before = Probe.before;
    h.on_perm = Probe.perm;

    const step1 = [_]ToolCall{
        toolCall("s0", "shell", try shellRunArgs(h.arena(), try h.arena().print("read _ < '{s}'; printf FIN_OUT", .{gate.path_z}), h.ws, 0, 30_000)),
    };
    const step2 = [_]ToolCall{
        toolCall("int1", "shell", "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"yield_time_ms\":60000}"),
        toolCall("int2", "shell", "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"yield_time_ms\":60000}"),
    };
    const step3 = [_]ToolCall{
        toolCall("cmd_b", "shell", try shellRunArgs(h.arena(), "true", h.ws, 0, 10_000)),
    };
    var gw = FakeGateway.init(alloc, &.{
        .{ .tool_calls = &step1 },
        .{ .tool_calls = &step2 },
        .{ .tool_calls = &step3 },
        .{ .content = "done" },
    });
    defer gw.deinit();

    const trace = try h.run(&.{}, .ask, "tool,managed-execution", null, &gw);
    defer alloc.free(trace);

    try std.testing.expectEqual(@as(?u32, budget), probe.int1_max);
    try std.testing.expect(probe.int2_max.? <= budget - 50);
    try std.testing.expect(probe.int2_max.? > budget - 20_000);
    try std.testing.expectEqual(@as(?bool, true), probe.int2_steer_imm);
    try std.testing.expectEqual(@as(usize, 0), countNeedle(trace, "ExecutionBusy"));
    try std.testing.expect(std.mem.find(u8, trace, "wait yielded for steering") != null);
    try std.testing.expect(hasGraceMsZero(trace));
    const step2_res = h.hooks.history_turns.items[0].assistant.execution.tool_steps[1].tool_results;
    try std.testing.expectEqual(@as(usize, 2), step2_res.len);
    for (step2_res) |r| {
        try std.testing.expectEqualStrings("running", parseJsonString(h.arena(), r.output, "state") orelse "");
    }
    try std.testing.expect(probe.perm_waited);
    try std.testing.expectEqual(@as(?u32, budget), probe.cmd_b_max);

    // Once the command exits, clamping interact yield_time_ms to 0 must still report completed.
    gate.release();
    const deadline = io_mod.awakeMilliTimestamp() + 5_000;
    while (io_mod.awakeMilliTimestamp() < deadline) {
        if (h.runtime.stateFor("shell-1")) |st| {
            if (st == .completed) break;
        }
        std.Thread.yield() catch std.atomic.spinLoopHint();
    }
    try std.testing.expect((h.runtime.stateFor("shell-1") orelse return error.TestUnexpectedResult) == .completed);

    const reg = tool_dispatch.Registry{ .tools = &.{builtin_tools.shell} };
    var mail_since: managed_execution.AtomicI64 = .init(1);
    const done_res = try tool_dispatch.dispatchAuthorizedToolCall(.{
        .allocator = alloc,
        .workspace_root = h.ws,
        .tool_call_id = "done-int-0",
        .managed_executions = &h.runtime,
        .execution_authority = .ordinary,
        .mail_yield_since_ms = &mail_since,
        .steer_yield_immediate = true,
        .max_wait_ms = 0,
    }, reg, toolCall("done-int-0", "shell", "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"yield_time_ms\":30000}"));
    defer done_res.deinit(alloc);
    try std.testing.expectEqualStrings("completed", parseJsonString(h.arena(), done_res.body, "state") orelse "");
    try std.testing.expect(std.mem.find(u8, done_res.body, "FIN_OUT") != null);
    try std.testing.expect(std.mem.find(u8, done_res.body, "steering_notice") == null);
}

test "step_wait_budget saved seeds fit buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").step_wait_budget, 256);
}

test "step_wait_budget preserves monotonicity, rollback safety, overflow safety, and yield clamping" {
    const Runner = struct {
        const shell_impl = @import("../../../../tools/shell/shell.zig");

        fn readU32(bytes: []const u8, pos: *usize) u32 {
            var raw: [4]u8 = .{ 0, 0, 0, 0 };
            for (&raw) |*b| {
                if (pos.* >= bytes.len) break;
                b.* = bytes[pos.*];
                pos.* += 1;
            }
            return std.mem.readInt(u32, &raw, .little);
        }

        fn readI64(bytes: []const u8, pos: *usize) i64 {
            var raw: [8]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0 };
            for (&raw) |*b| {
                if (pos.* >= bytes.len) break;
                b.* = bytes[pos.*];
                pos.* += 1;
            }
            return std.mem.readInt(i64, &raw, .little);
        }

        fn edgeI64(tag: u8, fallback: i64) i64 {
            return switch (tag & 7) {
                0 => std.math.minInt(i64),
                1 => std.math.minInt(i64) + 1,
                2 => -1,
                3 => 0,
                4 => 1,
                5 => std.math.maxInt(i64) - 1,
                6 => std.math.maxInt(i64),
                else => fallback,
            };
        }

        fn fuzz(_: void, smith: *std.testing.Smith) !void {
            var buf: [256]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            var pos: usize = 0;
            var chain_budget: u32 = tool_dispatch.max_wait_ceiling_ms;
            var chain_zero = false;
            while (pos < bytes.len) {
                const tag = bytes[pos];
                pos += 1;
                const budget: u32 = switch (tag & 3) {
                    0 => 0,
                    1 => tool_dispatch.max_wait_ceiling_ms,
                    2 => std.math.maxInt(u32),
                    else => readU32(bytes, &pos),
                };
                const start_raw = readI64(bytes, &pos);
                const now1_raw = readI64(bytes, &pos);
                const now2_raw = readI64(bytes, &pos);
                const start = if ((tag & 4) != 0) edgeI64(tag >> 3, start_raw) else start_raw;
                const now1 = if ((tag & 8) != 0) edgeI64(tag >> 5, now1_raw) else now1_raw;
                const now2 = if ((tag & 16) != 0) edgeI64(tag >> 2, now2_raw) else now2_raw;

                const r1 = runtime_orchestrator.remainingStepWaitMs(budget, start, now1);
                const r2 = runtime_orchestrator.remainingStepWaitMs(budget, start, now2);
                const delta: i128 = @as(i128, now1) - @as(i128, start);
                const expected: u32 = if (delta <= 0) budget else if (delta >= @as(i128, budget)) 0 else budget - @as(u32, @intCast(delta));
                try std.testing.expectEqual(expected, r1);
                try std.testing.expect(r1 <= budget and r2 <= budget);
                if (now1 <= start) try std.testing.expectEqual(budget, r1);
                if (now1 <= now2) try std.testing.expect(r2 <= r1);
                try std.testing.expectEqual(@as(u32, 0), runtime_orchestrator.remainingStepWaitMs(budget, std.math.minInt(i64), std.math.maxInt(i64)));
                try std.testing.expectEqual(budget, runtime_orchestrator.remainingStepWaitMs(budget, std.math.maxInt(i64), std.math.minInt(i64)));

                const next_chain = runtime_orchestrator.remainingStepWaitMs(chain_budget, start, now1);
                try std.testing.expect(next_chain <= chain_budget);
                if (chain_zero) try std.testing.expectEqual(@as(u32, 0), next_chain);
                chain_budget = next_chain;
                chain_zero = chain_zero or chain_budget == 0;

                const req = readU32(bytes, &pos);
                const limits = [_]?u32{ null, 0, 1, 2_500, tool_dispatch.max_wait_ceiling_ms, r1, std.math.maxInt(u32) };
                for (limits) |limit| {
                    const clamped = shell_impl.clampYield(req, limit);
                    const want = if (limit) |cap| @min(req, cap) else req;
                    try std.testing.expectEqual(want, clamped);
                    try std.testing.expectEqual(clamped, shell_impl.clampYield(clamped, limit));
                }
            }
        }
    };
    try std.testing.fuzz({}, Runner.fuzz, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            &.{ 0, 1, 2, 3, 4 },
            &.{ 0x1d, 0, 0, 0, 0, 0, 0, 0, 0 },
            &.{ 0xfe, 0x01, 0x02, 0x03, 0x04, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f, 0, 0, 0, 0, 0, 0, 0, 0x80 },
        }) ++ @import("fuzz_corpus").step_wait_budget.*),
    });
}
