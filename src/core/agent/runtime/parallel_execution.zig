const std = @import("std");
const fmt_rt = @import("../../shared/fmt_rt.zig");
const builtin = @import("builtin");
const testing_allocator = @import("../../shared/testing_allocator.zig");
const skill_contract = @import("../../skills/skill_contract.zig");
const types = @import("../../shared/types.zig");
const tool_dispatch = @import("../../tooling/tool_dispatch.zig");
const tool_projection = @import("../../tooling/tool_projection.zig");
const io_mod = @import("../../shared/io.zig");

const runtime_deps = @import("deps.zig");
const runtime_tool_contracts = @import("tool_contracts.zig");
const agent_stream_provider = @import("../stream_provider.zig");
const AgentTurnSettings = @import("../worker_runtime.zig").AgentTurnSettings;

const Allocator = std.mem.Allocator;
const json_decode = @import("../../shared/json_decode.zig");
const ChatMessage = types.ChatMessage;
const PermissionGrant = types.PermissionGrant;
const ToolCall = types.ToolCall;
const AgentRuntimeDeps = runtime_deps.AgentRuntimeDeps;
const ToolExecutionResult = runtime_tool_contracts.ToolExecutionResult;

pub fn isReadOnlyCall(registry: tool_dispatch.Registry, call: ToolCall) bool {
    if (call.provider_result != null) return false;

    const tool = registry.lookup(call.name) orelse return false;
    return switch (tool.executor_kind) {
        .glob_files => tool.activity_kind == .list,
        .read_file,
        .read_tool_result,
        .grep_files,
        .web_fetch,
        .web_search,
        => tool.activity_kind == .read,
        else => false,
    };
}

pub fn parallelReadOnlyPrefixLen(registry: tool_dispatch.Registry, calls: []const ToolCall) usize {
    var len: usize = 0;
    while (len < calls.len and isReadOnlyCall(registry, calls[len])) : (len += 1) {}
    return len;
}

fn isSubagentCall(registry: tool_dispatch.Registry, call: ToolCall) bool {
    if (call.provider_result != null) return false;
    const tool = registry.lookup(call.name) orelse return false;
    return tool.executor_kind == .subagent and tool.activity_kind == .subagent;
}

/// The subagent a subagent call goes to: `none` for a call that names none,
/// such as a wait, and `unknown` when its arguments can't be read.
const SubagentTarget = union(enum) { none, named: []const u8, many: []const []const u8, unknown };

fn subagentTarget(arena: Allocator, call: ToolCall) SubagentTarget {
    if (call.argument_integrity != .valid) return .unknown;
    const Arguments = struct {
        request: ?struct {
            agent: ?[]const u8 = null,
            agents: ?[]const []const u8 = null,
        } = null,
    };
    const parsed = json_decode.parseFromSliceLeaky(Arguments, arena, call.arguments_json, .{ .ignore_unknown_fields = true }) catch return .unknown;
    const request = parsed.request orelse return .unknown;
    if (request.agent != null and request.agents != null) return .unknown;
    if (request.agents) |agents| {
        if (agents.len == 0) return .unknown;
        for (agents) |name| {
            if (name.len == 0) return .unknown;
        }
        return .{ .many = agents };
    }
    // An empty name is no name. A status or a wait reads an empty `agent` as
    // none, and any other call with one is refused before it acts.
    const agent = request.agent orelse return .none;
    return if (agent.len == 0) .none else .{ .named = agent };
}

fn appendUniqueNames(
    arena: Allocator,
    seen: *std.ArrayList([]const u8),
    names: []const []const u8,
) bool {
    for (names) |name| {
        if (tool_projection.containsName(seen.items, name)) return false;
    }
    for (names) |name| {
        if (tool_projection.containsName(seen.items, name)) continue;
        seen.append(arena, name) catch return false;
    }
    return true;
}

/// Leading subagent calls that may run together. Calls to one subagent run
/// in the order written, so the group ends before a call to a subagent
/// already in it, and a call whose subagent can't be read runs alone
/// (`tests/tla/subagent/StopMessage.tla` StopRunsFirst). `alloc` holds the
/// names only while the group is formed.
fn parallelSubagentPrefixLen(alloc: Allocator, registry: tool_dispatch.Registry, calls: []const ToolCall) usize {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var named: std.ArrayList([]const u8) = .empty;
    var len: usize = 0;
    while (len < calls.len and isSubagentCall(registry, calls[len])) : (len += 1) {
        switch (subagentTarget(arena, calls[len])) {
            .none => {},
            .unknown => return if (len == 0) 1 else len,
            .named => |name| if (!appendUniqueNames(arena, &named, &.{name})) return if (len == 0) 1 else len,
            .many => |names| if (!appendUniqueNames(arena, &named, names)) return if (len == 0) 1 else len,
        }
    }
    return len;
}

/// Host tool calls that may run together, up to the first writer. A build
/// without threads runs them one at a time.
fn isConcurrentHostCall(registry: tool_dispatch.Registry, call: ToolCall) bool {
    if (builtin.single_threaded) return false;
    if (call.provider_result != null) return false;
    const tool = registry.lookup(call.name) orelse return false;
    return tool.executor_kind == .host and tool.host_concurrent;
}

/// Each running host call holds one of the host's pending requests, which
/// journal barriers and permission prompts share, so a group stays well
/// below that limit. Later calls form the next group.
const max_parallel_host_calls = 16;

fn parallelHostPrefixLen(registry: tool_dispatch.Registry, calls: []const ToolCall) usize {
    var len: usize = 0;
    while (len < calls.len and len < max_parallel_host_calls and isConcurrentHostCall(registry, calls[len])) : (len += 1) {}
    return len;
}

const GroupKind = enum { none, read_only, subagent, host };

pub const LeadingGroup = struct {
    kind: GroupKind = .none,
    len: usize = 0,
};

pub fn leadingParallelGroup(
    alloc: Allocator,
    registry: tool_dispatch.Registry,
    calls: []const ToolCall,
) LeadingGroup {
    const read_only_len = parallelReadOnlyPrefixLen(registry, calls);
    if (read_only_len > 0) return .{ .kind = .read_only, .len = read_only_len };
    const subagent_len = parallelSubagentPrefixLen(alloc, registry, calls);
    if (subagent_len > 0) return .{ .kind = .subagent, .len = subagent_len };
    const host_len = parallelHostPrefixLen(registry, calls);
    if (host_len > 0) return .{ .kind = .host, .len = host_len };
    return .{};
}

const ParallelToolResult = struct {
    call_id: []const u8,
    tool_name: []const u8,
    execution: ToolExecutionResult,
};

pub const ParallelToolAttempt = union(enum) {
    completed: ParallelToolResult,
    cancelled,
};

pub const ParallelRunResult = struct {
    attempts: []ParallelToolAttempt,
    first_cancelled_index: ?usize = null,

    pub fn deinit(self: *ParallelRunResult, alloc: Allocator) void {
        for (self.attempts) |attempt| freeParallelToolAttempt(alloc, attempt);
        alloc.free(self.attempts);
        self.* = undefined;
    }
};

pub const ParallelHookExecContext = struct {
    skill_locations: ?*const skill_contract.Locations = null,
    hooks: *const AgentRuntimeDeps,
    turn_id: u64,
    /// The trace step whose model reply asked for these calls; 0 when unknown.
    step_id: u64 = 0,
    credential: types.CredentialLease = .{ .direct = .{} },
    root_user_intent_context: []const u8,
    root_user_evidence_complete: bool = false,
    authorized_image_catalog: []const types.ImageAttachment = &.{},
    current_turn_messages: []const ChatMessage,
    peer_tainted: bool = false,
    session_grants: []const PermissionGrant,
    permission_mode: types.PermissionMode,
    advertised_dynamic_tool_names: []const []const u8,
    agent_settings: AgentTurnSettings,
    toolbox_behind: []const []const u8 = &.{},
    toolbox_mcp_servers: []const []const u8 = &.{},
    classification_complete: []const bool = &.{},
    presentation_group_id: ?types.ToolPresentationGroupId = null,
};

const ParallelExecuteFn = *const fn (*anyopaque, Allocator, ToolCall, usize) anyerror!ToolExecutionResult;
const ParallelFormatErrorFn = *const fn (*anyopaque, Allocator, []const u8, anyerror) anyerror![]const u8;
const ParallelAttemptObserverFn = *const fn (*anyopaque, Allocator, ToolCall, ParallelToolAttempt, usize) void;

pub const ParallelAttemptObserver = struct {
    ctx: *anyopaque,
    notify: ParallelAttemptObserverFn,
};

const ParallelRunOptions = struct {
    exec_ctx: *anyopaque,
    execute: ParallelExecuteFn,
    format_ctx: *anyopaque,
    format_error: ParallelFormatErrorFn,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    /// A one-thread host's pulse, which `runSequentialCalls` runs before each
    /// call: such a host learns of a cancel that came during a call only there.
    cooperative_pulse: ?agent_stream_provider.CooperativePulse = null,
    attempt_observer: ?ParallelAttemptObserver = null,
};

const ParallelCompletionState = struct {
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
};

const ParallelWorkerSlot = struct {
    arena_state: std.heap.ArenaAllocator,
    thread: ?std.Thread = null,
    result: ?ToolExecutionResult = null,
    err: ?anyerror = null,
    owner_cancelled_at_error: bool = false,
    completed: bool = false,
    observed: bool = false,
};

pub fn runSequentialCalls(
    alloc: Allocator,
    calls: []const ToolCall,
    options: ParallelRunOptions,
) anyerror!ParallelRunResult {
    const attempts = try alloc.alloc(ParallelToolAttempt, calls.len);
    var initialized: usize = 0;
    errdefer {
        for (attempts[0..initialized]) |attempt| freeParallelToolAttempt(alloc, attempt);
        alloc.free(attempts);
    }

    var first_cancelled_index: ?usize = null;
    for (calls, 0..) |call, index| {
        // Once a call is cancelled, every later one is too, with no pulse:
        // a pulse error then would fail a run that is already cancelled.
        const attempt: ParallelToolAttempt = if (first_cancelled_index != null or try turnCancelled(options)) cancelled: {
            if (first_cancelled_index == null) first_cancelled_index = index;
            break :cancelled .cancelled;
        } else completed: {
            // Freed only after the result below copies it.
            var failure_output: ?[]const u8 = null;
            defer if (failure_output) |output| alloc.free(output);
            const execution = options.execute(options.exec_ctx, alloc, call, index) catch |err| blk: {
                // A call the turn's cancel ended is cancelled, as in
                // `runParallelCalls`; a host's tool can end before its pulse
                // has read that cancel.
                if (err == error.Cancelled and try turnCancelled(options)) {
                    first_cancelled_index = index;
                    break :completed .cancelled;
                }
                const output = options.format_error(options.format_ctx, alloc, call.name, err) catch
                    try fmt_rt.allocPrint(alloc, "Tool execution failed: {s}", .{@errorName(err)});
                failure_output = output;
                break :blk ToolExecutionResult{
                    .status = .failure,
                    .model_output = output,
                };
            };
            break :completed .{
                .completed = try duplicateParallelToolResult(alloc, call, execution),
            };
        };
        attempts[index] = attempt;
        initialized += 1;
        observeParallelAttempt(options, alloc, call, attempt, index);
    }
    return .{ .attempts = attempts, .first_cancelled_index = first_cancelled_index };
}

pub fn runParallelCalls(
    alloc: Allocator,
    calls: []const ToolCall,
    options: ParallelRunOptions,
) Allocator.Error!ParallelRunResult {
    var completion_state = ParallelCompletionState{};
    const slots = try alloc.alloc(ParallelWorkerSlot, calls.len);
    defer alloc.free(slots);
    for (slots) |*slot| {
        slot.* = .{ .arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator) };
    }
    defer {
        for (slots) |*slot| {
            if (slot.thread) |thread| thread.join();
            slot.arena_state.deinit();
        }
    }

    const initialized = try alloc.alloc(bool, calls.len);
    defer alloc.free(initialized);
    @memset(initialized, false);
    const attempts = try alloc.alloc(ParallelToolAttempt, calls.len);
    errdefer {
        for (attempts, initialized) |attempt, is_initialized| {
            if (is_initialized) freeParallelToolAttempt(alloc, attempt);
        }
        alloc.free(attempts);
    }

    var started: usize = 0;
    for (calls, 0..) |call, index| {
        slots[index].thread = std.Thread.spawn(.{}, parallelWorkerMain, .{ &completion_state, &slots[index], options, call, index }) catch |err| {
            for (slots[0..started]) |*slot| {
                if (slot.thread) |thread| thread.join();
                slot.thread = null;
            }
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.OutOfMemory,
            };
        };
        started += 1;
    }

    var completed_count: usize = 0;
    var first_cancelled_index: ?usize = null;
    while (completed_count < started) : (completed_count += 1) {
        const index = waitForCompletedSlot(&completion_state, slots);
        const slot = &slots[index];
        if (slot.thread) |thread| {
            thread.join();
            slot.thread = null;
        }
        const attempt = try materializeParallelAttempt(alloc, calls[index], slot, options);
        attempts[index] = attempt;
        initialized[index] = true;
        if (attempt == .cancelled) {
            first_cancelled_index = if (first_cancelled_index) |current|
                @min(current, index)
            else
                index;
        }
        observeParallelAttempt(options, alloc, calls[index], attempt, index);
    }

    return .{
        .attempts = attempts,
        .first_cancelled_index = first_cancelled_index,
    };
}

fn parallelWorkerMain(
    completion_state: *ParallelCompletionState,
    slot: *ParallelWorkerSlot,
    options: ParallelRunOptions,
    call: ToolCall,
    index: usize,
) void {
    defer markParallelWorkerCompleted(completion_state, slot);
    if (cancelRequested(options.cancel_flag)) {
        slot.err = error.Cancelled;
        slot.owner_cancelled_at_error = true;
        return;
    }
    const worker_alloc = slot.arena_state.allocator();
    slot.result = options.execute(options.exec_ctx, worker_alloc, call, index) catch |err| {
        slot.err = err;
        slot.owner_cancelled_at_error =
            err == error.Cancelled and cancelRequested(options.cancel_flag);
        return;
    };
}

fn markParallelWorkerCompleted(state: *ParallelCompletionState, slot: *ParallelWorkerSlot) void {
    const io = io_mod.getIo();
    state.mutex.lockUncancelable(io);
    slot.completed = true;
    state.changed.broadcast(io);
    state.mutex.unlock(io);
}

fn waitForCompletedSlot(state: *ParallelCompletionState, slots: []ParallelWorkerSlot) usize {
    const io = io_mod.getIo();
    state.mutex.lockUncancelable(io);
    defer state.mutex.unlock(io);
    while (true) {
        for (slots, 0..) |*slot, index| {
            if (!slot.completed or slot.observed) continue;
            slot.observed = true;
            return index;
        }
        state.changed.waitUncancelable(io, &state.mutex);
    }
}

fn materializeParallelAttempt(
    alloc: Allocator,
    call: ToolCall,
    slot: *const ParallelWorkerSlot,
    options: ParallelRunOptions,
) !ParallelToolAttempt {
    if (slot.err) |err| {
        if (err == error.Cancelled and slot.owner_cancelled_at_error) return .cancelled;
    }

    var formatted_failure: ?[]const u8 = null;
    defer if (formatted_failure) |output| alloc.free(output);
    const execution: ToolExecutionResult = if (slot.err) |err| .{
        .status = .failure,
        .model_output = blk: {
            const output = options.format_error(options.format_ctx, alloc, call.name, err) catch |format_err| try fmt_rt.allocPrint(
                alloc,
                "Tool execution failed: {s}; additionally failed to format error: {s}",
                .{ @errorName(err), @errorName(format_err) },
            );
            formatted_failure = output;
            break :blk output;
        },
    } else slot.result.?;
    return .{ .completed = try duplicateParallelToolResult(alloc, call, execution) };
}

fn observeParallelAttempt(
    options: ParallelRunOptions,
    alloc: Allocator,
    call: ToolCall,
    attempt: ParallelToolAttempt,
    index: usize,
) void {
    const observer = options.attempt_observer orelse return;
    observer.notify(observer.ctx, alloc, call, attempt, index);
}

fn cancelRequested(cancel_flag: ?*std.atomic.Value(bool)) bool {
    return if (cancel_flag) |flag| flag.load(.seq_cst) else false;
}

/// Whether the turn was cancelled, read after the one-thread host's pulse.
fn turnCancelled(options: ParallelRunOptions) anyerror!bool {
    const flag = options.cancel_flag orelse return false;
    return agent_stream_provider.cancelledAfterPulse(flag, options.cooperative_pulse);
}

pub fn parallelHookExecute(ctx: *anyopaque, alloc: Allocator, call: ToolCall, index: usize) !ToolExecutionResult {
    const exec_ctx: *ParallelHookExecContext = @ptrCast(@alignCast(ctx));
    return exec_ctx.hooks.executeToolCall(.{
        .skill_locations = exec_ctx.skill_locations,
        .call_allocator = alloc,
        .result_allocator = alloc,
        .call = call,
        .authority = .ordinary,
        .credential = exec_ctx.credential,
        .permission_mode = exec_ctx.permission_mode,
        .root_user_intent_context = exec_ctx.root_user_intent_context,
        .root_user_evidence_complete = exec_ctx.root_user_evidence_complete,
        .authorized_image_catalog = exec_ctx.authorized_image_catalog,
        .current_turn_messages = exec_ctx.current_turn_messages,
        .peer_tainted = exec_ctx.peer_tainted,
        .session_grants = exec_ctx.session_grants,
        .advertised_dynamic_tool_names = exec_ctx.advertised_dynamic_tool_names,
        .agent_settings = exec_ctx.agent_settings,
        .toolbox_behind = exec_ctx.toolbox_behind,
        .toolbox_mcp_servers = exec_ctx.toolbox_mcp_servers,
        .classification_complete = index < exec_ctx.classification_complete.len and
            exec_ctx.classification_complete[index],
        .lifecycle_id = .{ .turn_id = exec_ctx.turn_id, .step_id = exec_ctx.step_id, .call_id = call.id },
        .presentation_group_id = exec_ctx.presentation_group_id,
        .trace_turn_id = exec_ctx.turn_id,
        .trace_step_id = exec_ctx.step_id,
    });
}

pub fn parallelHookFormatError(ctx: *anyopaque, alloc: Allocator, tool_name: []const u8, err: anyerror) ![]const u8 {
    const exec_ctx: *ParallelHookExecContext = @ptrCast(@alignCast(ctx));
    return exec_ctx.hooks.format_tool_execution_error(exec_ctx.hooks.ctx, alloc, tool_name, err);
}

fn duplicateParallelToolResult(alloc: Allocator, call: ToolCall, execution: ToolExecutionResult) Allocator.Error!ParallelToolResult {
    const call_id = try alloc.dupe(u8, call.id);
    errdefer alloc.free(call_id);
    const tool_name = try alloc.dupe(u8, call.name);
    errdefer alloc.free(tool_name);

    if (execution.diff_entry != null or
        execution.finish_turn or
        execution.selected_dynamic_tools.len != 0 or
        execution.retired_dynamic_tool_names.len != 0 or
        execution.tool_result_memory_prepared or
        execution.committed_file_handoff != null or
        execution.deferred_tool_completion != null)
    {
        return .{
            .call_id = call_id,
            .tool_name = tool_name,
            .execution = .{
                .status = .failure,
                .model_output = try alloc.dupe(u8, "Parallel tool returned an unsupported side-effect payload."),
            },
        };
    }
    var duplicated_execution: ToolExecutionResult = .{
        .model_content_kind = execution.model_content_kind,
        .status = execution.status,
        .model_output = try alloc.dupe(u8, execution.model_output),
        .web_search_completion = execution.web_search_completion,
        .web_fetch_completion = execution.web_fetch_completion,
        .inner_usage = execution.inner_usage,
    };
    errdefer freeOwnedToolExecutionResult(alloc, duplicated_execution);
    if (execution.status_detail) |detail| {
        duplicated_execution.status_detail = try alloc.dupe(u8, detail);
    }
    if (execution.system_notice) |notice| {
        duplicated_execution.system_notice = try alloc.dupe(u8, notice);
    }
    if (execution.interactive_notice) |notice| {
        duplicated_execution.interactive_notice = try types.dupeSemanticNotice(alloc, notice);
    }
    duplicated_execution.context_notices = try duplicateContextNotices(alloc, execution.context_notices);
    if (execution.command_result_json) |json| {
        duplicated_execution.command_result_json = try alloc.dupe(u8, json);
    }
    duplicated_execution.tool_result_memory = try duplicateToolResultMemory(
        alloc,
        execution.tool_result_memory,
    );
    if (execution.subagent_completion) |status| {
        duplicated_execution.subagent_completion = try duplicateSubagentStatus(alloc, status);
    }

    return .{
        .call_id = call_id,
        .tool_name = tool_name,
        .execution = duplicated_execution,
    };
}

fn duplicateToolResultMemory(
    alloc: Allocator,
    source: ?types.ToolResultMemory,
) Allocator.Error!?types.ToolResultMemory {
    const memory = source orelse return null;
    return try types.dupeToolResultMemory(alloc, memory);
}

fn duplicateSubagentStatus(
    alloc: Allocator,
    status: types.SubagentStatus,
) Allocator.Error!types.SubagentStatus {
    const model = try alloc.dupe(u8, status.model);
    errdefer alloc.free(model);
    const session_title = if (status.session_title) |title|
        try alloc.dupe(u8, title)
    else
        null;
    return .{
        .session_title = session_title,
        .model = model,
        .effort = status.effort,
        .input_tokens = status.input_tokens,
        .context_window = status.context_window,
    };
}

pub fn reportInnerToolUsage(hooks: *const AgentRuntimeDeps, tool_name: []const u8, execution: ToolExecutionResult) void {
    const usage = execution.inner_usage orelse return;
    const report = hooks.report_inner_tool_usage orelse return;
    report(hooks.ctx, tool_name, usage);
}

fn freeParallelToolAttempt(alloc: Allocator, attempt: ParallelToolAttempt) void {
    switch (attempt) {
        .completed => |result| freeParallelToolResult(alloc, result),
        .cancelled => {},
    }
}

fn freeParallelToolResult(alloc: Allocator, result: ParallelToolResult) void {
    alloc.free(result.call_id);
    alloc.free(result.tool_name);
    freeOwnedToolExecutionResult(alloc, result.execution);
}

fn freeOwnedToolExecutionResult(alloc: Allocator, result: ToolExecutionResult) void {
    alloc.free(result.model_output);
    if (result.status_detail) |value| alloc.free(value);
    if (result.system_notice) |value| alloc.free(value);
    if (result.interactive_notice) |notice| types.freeSemanticNotice(alloc, notice);
    freeContextNotices(alloc, result.context_notices);
    if (result.command_result_json) |value| alloc.free(value);
    if (result.tool_result_memory) |memory| types.freeToolResultMemory(alloc, memory);
    if (result.subagent_completion) |status| {
        alloc.free(status.model);
        if (status.session_title) |title| alloc.free(title);
    }
}

fn duplicateContextNotices(alloc: Allocator, notices: []const []const u8) Allocator.Error![]const []const u8 {
    if (notices.len == 0) return &.{};

    const duplicated = try alloc.alloc([]const u8, notices.len);
    var copied: usize = 0;
    errdefer {
        for (duplicated[0..copied]) |notice| alloc.free(notice);
        alloc.free(duplicated);
    }
    for (notices, 0..) |notice, i| {
        duplicated[i] = try alloc.dupe(u8, notice);
        copied += 1;
    }
    return duplicated;
}

fn freeContextNotices(alloc: Allocator, notices: []const []const u8) void {
    for (notices) |notice| alloc.free(notice);
    if (notices.len > 0) alloc.free(notices);
}

const ParallelTestPlan = struct {
    output: []const u8 = "",
    err: ?anyerror = null,
    entered: ?*std.Io.Event = null,
    gate: ?*std.Io.Event = null,
    second_gate: ?*std.Io.Event = null,
    signal_on_exit: ?*std.Io.Event = null,
    cancel: bool = false,
};

const ParallelTestFixture = struct {
    plans: []const ParallelTestPlan,
    cancel_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    in_flight: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    max_in_flight: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
};

fn runParallelCallsForTest(
    alloc: Allocator,
    calls: []const ToolCall,
    fixture: *ParallelTestFixture,
) Allocator.Error!ParallelRunResult {
    return runParallelCalls(alloc, calls, .{
        .exec_ctx = fixture,
        .execute = parallelTestExecute,
        .format_ctx = fixture,
        .format_error = parallelTestFormatError,
        .cancel_flag = &fixture.cancel_flag,
    });
}

fn parallelTestExecute(ctx: *anyopaque, alloc: Allocator, call: ToolCall, index: usize) !ToolExecutionResult {
    _ = call;
    const fixture: *ParallelTestFixture = @ptrCast(@alignCast(ctx));
    const plan = fixture.plans[index];
    defer if (plan.signal_on_exit) |event| event.set(io_mod.getIo());
    const in_flight = fixture.in_flight.fetchAdd(1, .seq_cst) + 1;
    updateMaxInFlight(&fixture.max_in_flight, in_flight);
    defer _ = fixture.in_flight.fetchSub(1, .seq_cst);

    if (plan.entered) |entered| entered.set(io_mod.getIo());
    for ([_]?*std.Io.Event{ plan.gate, plan.second_gate }) |maybe_gate| {
        if (maybe_gate) |gate| {
            try gate.waitTimeout(io_mod.getIo(), .{ .duration = .{
                .clock = .awake,
                .raw = .fromSeconds(5),
            } });
        }
    }
    if (plan.cancel) fixture.cancel_flag.store(true, .seq_cst);
    if (plan.err) |err| return err;
    return .{ .status = .success, .model_output = try alloc.dupe(u8, plan.output) };
}

fn updateMaxInFlight(max_in_flight: *std.atomic.Value(usize), candidate: usize) void {
    var current = max_in_flight.load(.seq_cst);
    while (candidate > current) {
        const result = max_in_flight.cmpxchgWeak(current, candidate, .seq_cst, .seq_cst);
        if (result == null) return;
        current = result.?;
    }
}

fn parallelTestFormatError(_: *anyopaque, alloc: Allocator, tool_name: []const u8, err: anyerror) ![]const u8 {
    return fmt_rt.allocPrint(alloc, "{s} failed with {s}", .{ tool_name, @errorName(err) });
}

fn toolCall(id: []const u8, name: []const u8, args: []const u8) ToolCall {
    return .{ .id = id, .name = name, .arguments_json = args };
}

const ParallelObserverCapture = struct {
    indices: [2]usize = undefined,
    count: usize = 0,
    fast_observed: std.Io.Event = .unset,

    fn notify(raw: *anyopaque, _: Allocator, _: ToolCall, _: ParallelToolAttempt, index: usize) void {
        const self: *ParallelObserverCapture = @ptrCast(@alignCast(raw));
        std.debug.assert(self.count < self.indices.len);
        self.indices[self.count] = index;
        self.count += 1;
        if (index == 1) self.fast_observed.set(io_mod.getIo());
    }
};

const ParallelObserverRun = struct {
    calls: []const ToolCall,
    fixture: *ParallelTestFixture,
    capture: *ParallelObserverCapture,
    result: ?ParallelRunResult = null,
    err: ?anyerror = null,

    fn run(self: *ParallelObserverRun) void {
        self.result = runParallelCalls(std.testing.allocator, self.calls, .{
            .exec_ctx = self.fixture,
            .execute = parallelTestExecute,
            .format_ctx = self.fixture,
            .format_error = parallelTestFormatError,
            .cancel_flag = &self.fixture.cancel_flag,
            .attempt_observer = .{ .ctx = self.capture, .notify = ParallelObserverCapture.notify },
        }) catch |err| {
            self.err = err;
            return;
        };
    }
};

test "parallel classifier uses active registry metadata" {
    const builtin_tools = @import("../../../builtins/tools.zig");
    const calls = [_]ToolCall{toolCall("read", "read_file", "{\"path\":\"README.md\"}")};
    const tools = [_]tool_dispatch.Tool{builtin_tools.read_file};
    const active_registry = tool_dispatch.Registry{ .tools = &tools };
    const empty_registry = tool_dispatch.Registry{};
    var mislabeled_read = builtin_tools.read_file;
    mislabeled_read.activity_kind = .write;
    const mislabeled_tools = [_]tool_dispatch.Tool{mislabeled_read};
    const mislabeled_registry = tool_dispatch.Registry{ .tools = &mislabeled_tools };

    try std.testing.expectEqual(@as(usize, 1), parallelReadOnlyPrefixLen(active_registry, &calls));
    try std.testing.expectEqual(@as(usize, 0), parallelReadOnlyPrefixLen(empty_registry, &calls));
    try std.testing.expectEqual(@as(usize, 0), parallelReadOnlyPrefixLen(mislabeled_registry, &calls));
}

test "parallel classifier keeps only a leading safe read-only group" {
    const builtin_tools = @import("../../../builtins/tools.zig");
    const tools = [_]tool_dispatch.Tool{
        builtin_tools.read_file,
        builtin_tools.grep_files,
        builtin_tools.write_file,
    };
    const registry = tool_dispatch.Registry{ .tools = &tools };
    const calls = [_]ToolCall{
        toolCall("read_1", "read_file", "{\"path\":\"src/main.zig\"}"),
        toolCall("grep_1", "grep_files", "{\"pattern\":\"processQueuedPrompt\"}"),
        toolCall("write_1", "write_file", "{\"path\":\"tmp.txt\",\"content\":\"x\"}"),
        toolCall("read_2", "read_file", "{\"path\":\"README.md\"}"),
    };

    try std.testing.expectEqual(@as(usize, 2), parallelReadOnlyPrefixLen(registry, &calls));
    try std.testing.expect(isReadOnlyCall(registry, calls[0]));
    try std.testing.expect(isReadOnlyCall(registry, calls[1]));
    try std.testing.expect(!isReadOnlyCall(registry, calls[2]));
}

test "host calls run together until a writer, which runs alone" {
    const host_tool_runtime = @import("../../tooling/host_tool_runtime.zig");
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\[{"name":"list","description":"List","inputSchema":{},"idempotent":true},
        \\ {"name":"read","description":"Read","inputSchema":{},"writes":false},
        \\ {"name":"write","description":"Write","inputSchema":{},"writes":true}]
    , .{});
    defer parsed.deinit();
    var host = try host_tool_runtime.Runtime.init(std.testing.allocator, parsed.value);
    defer host.deinit();
    const registry = host.toolSet().registry;
    const calls = [_]ToolCall{
        toolCall("call_1", "list", "{}"),
        toolCall("call_2", "read", "{}"),
        toolCall("call_3", "write", "{}"),
        toolCall("call_4", "read", "{}"),
    };

    const expected_first: LeadingGroup = if (builtin.single_threaded) .{} else .{ .kind = .host, .len = 2 };
    try std.testing.expectEqual(expected_first, leadingParallelGroup(std.testing.allocator, registry, &calls));
    // The writer is a fence: no group includes it, and the call after it
    // starts a new group.
    try std.testing.expectEqual(LeadingGroup{}, leadingParallelGroup(std.testing.allocator, registry, calls[2..]));
    const expected_last: LeadingGroup = if (builtin.single_threaded) .{} else .{ .kind = .host, .len = 1 };
    try std.testing.expectEqual(expected_last, leadingParallelGroup(std.testing.allocator, registry, calls[3..]));
}

test "a host group holds at most max_parallel_host_calls calls" {
    const host_tool_runtime = @import("../../tooling/host_tool_runtime.zig");
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\[{"name":"read","description":"Read","inputSchema":{},"idempotent":true}]
    , .{});
    defer parsed.deinit();
    var host = try host_tool_runtime.Runtime.init(std.testing.allocator, parsed.value);
    defer host.deinit();
    const registry = host.toolSet().registry;
    var calls: [max_parallel_host_calls + 4]ToolCall = undefined;
    for (&calls) |*call| call.* = toolCall("call", "read", "{}");

    const expected: LeadingGroup = if (builtin.single_threaded) .{} else .{ .kind = .host, .len = max_parallel_host_calls };
    try std.testing.expectEqual(expected, leadingParallelGroup(std.testing.allocator, registry, &calls));
    const rest: LeadingGroup = if (builtin.single_threaded) .{} else .{ .kind = .host, .len = 4 };
    try std.testing.expectEqual(rest, leadingParallelGroup(std.testing.allocator, registry, calls[max_parallel_host_calls..]));
}

test "parallel classifier keeps one leading registered subagent group" {
    const builtin_tools = @import("../../../builtins/tools.zig");
    const tools = [_]tool_dispatch.Tool{
        builtin_tools.subagent,
        builtin_tools.read_file,
    };
    const registry = tool_dispatch.Registry{ .tools = &tools };
    const calls = [_]ToolCall{
        toolCall("child_1", "subagent", "{\"request\":{\"action\":\"run\",\"task\":\"first\"}}"),
        toolCall("child_2", "subagent", "{\"request\":{\"action\":\"run\",\"task\":\"second\"}}"),
        toolCall("read_1", "read_file", "{\"path\":\"README.md\"}"),
    };

    const group = leadingParallelGroup(std.testing.allocator, registry, &calls);
    try std.testing.expectEqual(GroupKind.subagent, group.kind);
    try std.testing.expectEqual(@as(usize, 2), group.len);
}

test "a status or wait with an empty agent names no subagent, as one without the key" {
    const builtin_tools = @import("../../../builtins/tools.zig");
    const tools = [_]tool_dispatch.Tool{ builtin_tools.subagent, builtin_tools.read_file };
    const registry = tool_dispatch.Registry{ .tools = &tools };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const status_empty = "{\"request\":{\"action\":\"status\",\"agent\":\"\"}}";
    const wait_empty = "{\"request\":{\"action\":\"wait\",\"agent\":\"\"}}";
    try std.testing.expect(subagentTarget(arena, toolCall("c", "subagent", status_empty)) == .none);
    try std.testing.expect(subagentTarget(arena, toolCall("c", "subagent", wait_empty)) == .none);
    try std.testing.expect(subagentTarget(arena, toolCall("c", "subagent", "{\"request\":{\"action\":\"status\"}}")) == .none);
    // A name is still a name.
    switch (subagentTarget(arena, toolCall("c", "subagent", "{\"request\":{\"action\":\"status\",\"agent\":\"tester\"}}"))) {
        .named => |name| try std.testing.expectEqualStrings("tester", name),
        else => return error.TestExpectedNamed,
    }
    // Two of them in one step run together, as two without the key do.
    const calls = [_]ToolCall{
        toolCall("c1", "subagent", status_empty),
        toolCall("c2", "subagent", wait_empty),
        toolCall("c3", "subagent", status_empty),
    };
    const group = leadingParallelGroup(std.testing.allocator, registry, &calls);
    try std.testing.expectEqual(GroupKind.subagent, group.kind);
    try std.testing.expectEqual(@as(usize, 3), group.len);
}

test "parallel classifier admits approval-bearing web fetch read groups" {
    const builtin_tools = @import("../../../builtins/tools.zig");
    const tools = [_]tool_dispatch.Tool{
        builtin_tools.web_fetch,
        builtin_tools.read_file,
    };
    const registry = tool_dispatch.Registry{ .tools = &tools };
    const calls = [_]ToolCall{
        toolCall("fetch_1", "web_fetch", "{\"url\":\"https://example.com\"}"),
        toolCall("read_1", "read_file", "{\"path\":\"README.md\"}"),
    };

    try std.testing.expectEqual(@as(usize, 2), parallelReadOnlyPrefixLen(registry, &calls));
}

test "parallel classifier rejects prompts approvals dynamic tools and mutations" {
    const builtin_tools = @import("../../../builtins/tools.zig");
    const tools = [_]tool_dispatch.Tool{
        builtin_tools.ask_user_question,
        builtin_tools.subagent,
        builtin_tools.install_skill,
        builtin_tools.shell,
        builtin_tools.read_file,
    };
    const registry = tool_dispatch.Registry{ .tools = &tools };
    const cases = [_]ToolCall{
        toolCall("ask_1", "ask_user_question", "{\"questions\":[]}"),
        toolCall("subagent_1", "subagent", "{\"command\":{\"inspect\":{\"id\":\"01J00000000000000000000000\",\"sections\":[\"status\"]}}}"),
        toolCall("skill_1", "install_skill", "{\"source\":\"repo\"}"),
        toolCall("browser_1", "browser_snapshot", "{}"),
        toolCall("command_1", "run_command", "{\"command\":\"git status --short\"}"),
        toolCall("unknown_1", "dynamic_mcp_tool", "{}"),
    };

    for (cases) |call| {
        try std.testing.expect(!isReadOnlyCall(registry, call));
    }

    var provider_call = toolCall("provider_1", "read_file", "{\"path\":\"README.md\"}");
    provider_call.provider_result = "provider result";
    try std.testing.expect(!isReadOnlyCall(registry, provider_call));
}

test "parallel read-only execution preserves order and failure fan-in" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        toolCall("first", "read_file", "{\"path\":\"a\"}"),
        toolCall("second", "grep_files", "{\"pattern\":\"b\"}"),
        toolCall("third", "glob_files", "{\"pattern\":\"c\"}"),
    };
    var first_entered: std.Io.Event = .unset;
    var release_second: std.Io.Event = .unset;
    var release_first: std.Io.Event = .unset;
    const plans = [_]ParallelTestPlan{
        .{ .output = "first output", .entered = &first_entered, .gate = &release_first },
        .{ .err = error.TestExpectedEqual, .gate = &release_second, .signal_on_exit = &release_first },
        .{ .output = "third output", .gate = &first_entered, .signal_on_exit = &release_second },
    };
    var fixture = ParallelTestFixture{ .plans = &plans };

    var run = try runParallelCallsForTest(alloc, &calls, &fixture);
    defer run.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 3), run.attempts.len);
    try std.testing.expectEqualStrings("first", run.attempts[0].completed.call_id);
    try std.testing.expectEqualStrings("first output", run.attempts[0].completed.execution.model_output);
    try std.testing.expectEqualStrings("second", run.attempts[1].completed.call_id);
    try std.testing.expectEqual(.failure, run.attempts[1].completed.execution.status);
    try std.testing.expect(std.mem.find(u8, run.attempts[1].completed.execution.model_output, "TestExpectedEqual") != null);
    try std.testing.expectEqualStrings("third", run.attempts[2].completed.call_id);
    try std.testing.expectEqualStrings("third output", run.attempts[2].completed.execution.model_output);
    try std.testing.expect(run.first_cancelled_index == null);
    try std.testing.expect(fixture.max_in_flight.load(.seq_cst) > 1);
}

test "parallel completion observer runs before slower siblings finish while results stay ordered" {
    const alloc = std.testing.allocator;
    var release_slow: std.Io.Event = .unset;
    const calls = [_]ToolCall{
        toolCall("slow", "read_file", "{\"path\":\"slow\"}"),
        toolCall("fast", "grep_files", "{\"pattern\":\"fast\"}"),
    };
    const plans = [_]ParallelTestPlan{
        .{ .output = "slow output", .gate = &release_slow },
        .{ .output = "fast output" },
    };
    var fixture = ParallelTestFixture{ .plans = &plans };
    var capture = ParallelObserverCapture{};
    var run = ParallelObserverRun{
        .calls = &calls,
        .fixture = &fixture,
        .capture = &capture,
    };
    var thread = try std.Thread.spawn(.{}, ParallelObserverRun.run, .{&run});
    var joined = false;
    defer if (!joined) {
        release_slow.set(io_mod.getIo());
        thread.join();
    };

    try capture.fast_observed.waitTimeout(io_mod.getIo(), .{ .duration = .{
        .clock = .awake,
        .raw = .fromSeconds(5),
    } });
    try std.testing.expectEqual(@as(usize, 1), capture.count);
    try std.testing.expectEqual(@as(usize, 1), capture.indices[0]);

    release_slow.set(io_mod.getIo());
    thread.join();
    joined = true;
    if (run.err) |err| return err;
    var result = run.result.?;
    defer result.deinit(alloc);

    try std.testing.expectEqualSlices(usize, &.{ 1, 0 }, capture.indices[0..capture.count]);
    try std.testing.expectEqualStrings("slow", result.attempts[0].completed.call_id);
    try std.testing.expectEqualStrings("fast", result.attempts[1].completed.call_id);
}

test "parallel read-only execution preserves exact cancelled identity and completed peers" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        toolCall("first", "read_file", "{\"path\":\"a\"}"),
        toolCall("second", "grep_files", "{\"pattern\":\"b\"}"),
        toolCall("third", "glob_files", "{\"pattern\":\"c\"}"),
    };
    var first_entered: std.Io.Event = .unset;
    var third_entered: std.Io.Event = .unset;
    var second_done: std.Io.Event = .unset;
    var first_done: std.Io.Event = .unset;
    const plans = [_]ParallelTestPlan{
        .{ .output = "first output", .entered = &first_entered, .gate = &second_done, .signal_on_exit = &first_done },
        .{ .err = error.Cancelled, .gate = &first_entered, .second_gate = &third_entered, .signal_on_exit = &second_done, .cancel = true },
        .{ .output = "third output", .entered = &third_entered, .gate = &first_done },
    };
    var fixture = ParallelTestFixture{ .plans = &plans };

    var run = try runParallelCallsForTest(alloc, &calls, &fixture);
    defer run.deinit(alloc);

    try std.testing.expect(fixture.cancel_flag.load(.seq_cst));
    try std.testing.expectEqual(@as(?usize, 1), run.first_cancelled_index);
    try std.testing.expectEqualStrings("first", run.attempts[0].completed.call_id);
    try std.testing.expect(run.attempts[1] == .cancelled);
    try std.testing.expectEqualStrings("third", run.attempts[2].completed.call_id);
    try std.testing.expectEqual(@as(usize, 0), fixture.in_flight.load(.seq_cst));
}

test "parallel workers start no execution when owner cancellation is already set" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        toolCall("first", "read_file", "{\"path\":\"a\"}"),
        toolCall("second", "grep_files", "{\"pattern\":\"b\"}"),
    };
    const plans = [_]ParallelTestPlan{
        .{ .output = "must not execute" },
        .{ .output = "must not execute" },
    };
    var fixture = ParallelTestFixture{ .plans = &plans };
    fixture.cancel_flag.store(true, .seq_cst);

    var run = try runParallelCallsForTest(alloc, &calls, &fixture);
    defer run.deinit(alloc);

    try std.testing.expectEqual(@as(?usize, 0), run.first_cancelled_index);
    try std.testing.expect(run.attempts[0] == .cancelled);
    try std.testing.expect(run.attempts[1] == .cancelled);
    try std.testing.expectEqual(@as(usize, 0), fixture.max_in_flight.load(.seq_cst));
}

test "parallel read-only execution does not relabel earlier ordinary cancellation" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        toolCall("first", "read_file", "{\"path\":\"a\"}"),
        toolCall("second", "grep_files", "{\"pattern\":\"b\"}"),
        toolCall("third", "glob_files", "{\"pattern\":\"c\"}"),
    };
    var first_observed: std.Io.Event = .unset;
    var third_entered: std.Io.Event = .unset;
    const plans = [_]ParallelTestPlan{
        .{ .err = error.Cancelled },
        .{ .output = "second output", .gate = &first_observed, .second_gate = &third_entered, .cancel = true },
        .{ .output = "third output", .entered = &third_entered, .gate = &first_observed },
    };
    var fixture = ParallelTestFixture{ .plans = &plans };
    const Observer = struct {
        fn notify(raw: *anyopaque, _: Allocator, _: ToolCall, _: ParallelToolAttempt, index: usize) void {
            if (index == 0) {
                const event: *std.Io.Event = @ptrCast(@alignCast(raw));
                event.set(io_mod.getIo());
            }
        }
    };

    var run = try runParallelCalls(alloc, &calls, .{
        .exec_ctx = &fixture,
        .execute = parallelTestExecute,
        .format_ctx = &fixture,
        .format_error = parallelTestFormatError,
        .cancel_flag = &fixture.cancel_flag,
        .attempt_observer = .{ .ctx = &first_observed, .notify = Observer.notify },
    });
    defer run.deinit(alloc);

    try std.testing.expect(fixture.cancel_flag.load(.seq_cst));
    try std.testing.expect(run.first_cancelled_index == null);
    try std.testing.expectEqual(.failure, run.attempts[0].completed.execution.status);
    try std.testing.expect(std.mem.find(
        u8,
        run.attempts[0].completed.execution.model_output,
        "Cancelled",
    ) != null);
    try std.testing.expectEqualStrings(
        "second output",
        run.attempts[1].completed.execution.model_output,
    );
    try std.testing.expectEqualStrings(
        "third output",
        run.attempts[2].completed.execution.model_output,
    );
}

test "parallel read-only execution reports no active call when cancellation follows completed attempts" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        toolCall("first", "read_file", "{\"path\":\"a\"}"),
        toolCall("second", "grep_files", "{\"pattern\":\"b\"}"),
    };
    var second_entered: std.Io.Event = .unset;
    var first_done: std.Io.Event = .unset;
    const plans = [_]ParallelTestPlan{
        .{ .output = "first output", .gate = &second_entered, .signal_on_exit = &first_done, .cancel = true },
        .{ .output = "second output", .entered = &second_entered, .gate = &first_done },
    };
    var fixture = ParallelTestFixture{ .plans = &plans };

    var run = try runParallelCallsForTest(alloc, &calls, &fixture);
    defer run.deinit(alloc);

    try std.testing.expect(fixture.cancel_flag.load(.seq_cst));
    try std.testing.expect(run.first_cancelled_index == null);
    try std.testing.expect(run.attempts[0] == .completed);
    try std.testing.expect(run.attempts[1] == .completed);
}

/// Sets the cancel flag in the first pulse after a call ran, as a one-thread
/// host's pulse does once it reads a cancel that came during that call.
const CancelAfterCallPulse = struct {
    fixture: *ParallelTestFixture,
    runs: usize = 0,

    fn run(raw: *anyopaque) anyerror!void {
        const self: *CancelAfterCallPulse = @ptrCast(@alignCast(raw));
        self.runs += 1;
        if (self.fixture.max_in_flight.load(.seq_cst) > 0) self.fixture.cancel_flag.store(true, .seq_cst);
    }
};

test "a sequential run pulses before each call, and a cancel the pulse learns of starts no next call" {
    // The turn's arena, as the orchestrator passes: it also holds each call's
    // own result after the run copies it.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const calls = [_]ToolCall{
        toolCall("first", "read_file", "{\"path\":\"a\"}"),
        toolCall("second", "grep_files", "{\"pattern\":\"b\"}"),
    };
    const plans = [_]ParallelTestPlan{
        .{ .output = "first output" },
        .{ .output = "must not execute" },
    };
    var fixture = ParallelTestFixture{ .plans = &plans };
    var pulse: CancelAfterCallPulse = .{ .fixture = &fixture };

    const run = try runSequentialCalls(alloc, &calls, .{
        .exec_ctx = &fixture,
        .execute = parallelTestExecute,
        .format_ctx = &fixture,
        .format_error = parallelTestFormatError,
        .cancel_flag = &fixture.cancel_flag,
        .cooperative_pulse = .{ .ctx = &pulse, .run = CancelAfterCallPulse.run },
    });

    try std.testing.expectEqual(@as(usize, 2), pulse.runs);
    try std.testing.expectEqualStrings("first output", run.attempts[0].completed.execution.model_output);
    try std.testing.expect(run.attempts[1] == .cancelled);
    try std.testing.expectEqual(@as(?usize, 1), run.first_cancelled_index);
}

/// Sets the cancel flag in the first pulse after a call ran, and fails every
/// pulse after the cancel, as a host whose pulse breaks once it was cancelled.
const FailingAfterCancelPulse = struct {
    fixture: *ParallelTestFixture,
    runs: usize = 0,

    fn run(raw: *anyopaque) anyerror!void {
        const self: *FailingAfterCancelPulse = @ptrCast(@alignCast(raw));
        self.runs += 1;
        if (self.fixture.cancel_flag.load(.seq_cst)) return error.TestPulseAfterCancel;
        if (self.fixture.max_in_flight.load(.seq_cst) > 0) self.fixture.cancel_flag.store(true, .seq_cst);
    }
};

test "a sequential run pulses no more after a call is cancelled, so a later pulse error cannot fail it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const calls = [_]ToolCall{
        toolCall("first", "read_file", "{\"path\":\"a\"}"),
        toolCall("second", "grep_files", "{\"pattern\":\"b\"}"),
        toolCall("third", "glob_files", "{\"pattern\":\"c\"}"),
    };
    const plans = [_]ParallelTestPlan{
        .{ .output = "first output" },
        .{ .output = "must not execute" },
        .{ .output = "must not execute" },
    };
    var fixture = ParallelTestFixture{ .plans = &plans };
    var pulse: FailingAfterCancelPulse = .{ .fixture = &fixture };

    const run = try runSequentialCalls(alloc, &calls, .{
        .exec_ctx = &fixture,
        .execute = parallelTestExecute,
        .format_ctx = &fixture,
        .format_error = parallelTestFormatError,
        .cancel_flag = &fixture.cancel_flag,
        .cooperative_pulse = .{ .ctx = &pulse, .run = FailingAfterCancelPulse.run },
    });

    // One pulse before the first call and one that learns of the cancel.
    try std.testing.expectEqual(@as(usize, 2), pulse.runs);
    try std.testing.expectEqualStrings("first output", run.attempts[0].completed.execution.model_output);
    try std.testing.expect(run.attempts[1] == .cancelled);
    try std.testing.expect(run.attempts[2] == .cancelled);
    try std.testing.expectEqual(@as(?usize, 1), run.first_cancelled_index);
}

test "a sequential call the turn's cancel ended is cancelled, and an ordinary error.Cancelled stays a failure" {
    for ([_]bool{ true, false }) |turn_cancelled| {
        errdefer std.debug.print("failed case: turn_cancelled={}\n", .{turn_cancelled});
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const alloc = arena_state.allocator();
        const calls = [_]ToolCall{
            toolCall("first", "read_file", "{\"path\":\"a\"}"),
            toolCall("second", "grep_files", "{\"pattern\":\"b\"}"),
        };
        // The host ends the first call with error.Cancelled; only the pulse
        // after it reads the turn's cancel, when there is one.
        const plans = [_]ParallelTestPlan{
            .{ .err = error.Cancelled },
            .{ .output = "second output" },
        };
        var fixture = ParallelTestFixture{ .plans = &plans };
        var pulse: CancelAfterCallPulse = .{ .fixture = &fixture };

        const run = try runSequentialCalls(alloc, &calls, .{
            .exec_ctx = &fixture,
            .execute = parallelTestExecute,
            .format_ctx = &fixture,
            .format_error = parallelTestFormatError,
            .cancel_flag = &fixture.cancel_flag,
            .cooperative_pulse = if (turn_cancelled) .{ .ctx = &pulse, .run = CancelAfterCallPulse.run } else null,
        });

        if (turn_cancelled) {
            // One pulse before the first call and one after its error.
            try std.testing.expectEqual(@as(usize, 2), pulse.runs);
            try std.testing.expect(run.attempts[0] == .cancelled);
            try std.testing.expect(run.attempts[1] == .cancelled);
            try std.testing.expectEqual(@as(?usize, 0), run.first_cancelled_index);
        } else {
            try std.testing.expectEqual(.failure, run.attempts[0].completed.execution.status);
            // The error text lives until the result copies it.
            try std.testing.expectEqualStrings("read_file failed with Cancelled", run.attempts[0].completed.execution.model_output);
            try std.testing.expectEqualStrings("second output", run.attempts[1].completed.execution.model_output);
            try std.testing.expect(run.first_cancelled_index == null);
        }
    }
}

fn checkParallelRunAllocationFailures(alloc: Allocator) !void {
    const calls = [_]ToolCall{
        toolCall("first", "read_file", "{\"path\":\"a\"}"),
        toolCall("second", "grep_files", "{\"pattern\":\"b\"}"),
    };
    const plans = [_]ParallelTestPlan{
        .{ .output = "first output" },
        .{ .output = "second output" },
    };
    var fixture = ParallelTestFixture{ .plans = &plans };
    var run = try runParallelCallsForTest(alloc, &calls, &fixture);
    defer run.deinit(alloc);
}

test "parallel run cleans up every allocation failure" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkParallelRunAllocationFailures,
        .{},
    );
}

fn checkParallelResultDuplicationAllocationFailures(alloc: Allocator) !void {
    const call = toolCall(
        "call_read",
        "read_file",
        "{\"path\":\"notes.txt\"}",
    );
    const execution: ToolExecutionResult = .{
        .model_content_kind = .complete_skill,
        .model_output = "contents",
        .status_detail = "detail",
        .system_notice = "notice",
        .interactive_notice = .{
            .topic = "background",
            .tone = .information,
            .body = "Command #7 started. Log: /tmp/run.log",
        },
        .context_notices = &.{ "first context notice", "second context notice" },
        .command_result_json = "{}",
        .subagent_completion = .{
            .session_title = "Reviewer",
            .model = "openai/gpt-5.5",
            .effort = types.ReasoningEffort.literal("high"),
            .input_tokens = 12_000,
            .context_window = 100_000,
        },
        .tool_result_memory = .{
            .tool_images = &.{.{ .data = @constCast("cG5n"), .mime_type = @constCast("image/png") }},
            .tool_image_handle = "image-result-handle",
            .output_handle = "result-handle",
            .preview = "preview",
            .output_bytes = 8,
            .stored_output_bytes = 8,
            .model_view_covers_full_file = true,
        },
    };
    const duplicated = try duplicateParallelToolResult(
        alloc,
        call,
        execution,
    );
    defer freeParallelToolResult(alloc, duplicated);
    try std.testing.expectEqual(execution.model_content_kind, duplicated.execution.model_content_kind);
    const memory = duplicated.execution.tool_result_memory.?;
    try std.testing.expectEqualStrings("image-result-handle", memory.tool_image_handle.?);
    try std.testing.expectEqual(@as(usize, 1), memory.tool_images.len);
    try std.testing.expectEqualStrings("cG5n", memory.tool_images[0].data);
    try std.testing.expectEqualStrings("image/png", memory.tool_images[0].mime_type);
    try std.testing.expectEqualStrings("notice", duplicated.execution.system_notice.?);
    const interactive_notice = duplicated.execution.interactive_notice.?;
    try std.testing.expectEqualStrings("background", interactive_notice.topic);
    try std.testing.expectEqual(types.NoticeTone.information, interactive_notice.tone);
    try std.testing.expectEqualStrings("Command #7 started. Log: /tmp/run.log", interactive_notice.body);
    try std.testing.expectEqual(@as(usize, 2), duplicated.execution.context_notices.len);
    try std.testing.expectEqualStrings("first context notice", duplicated.execution.context_notices[0]);
    try std.testing.expectEqualStrings("second context notice", duplicated.execution.context_notices[1]);
    const subagent = duplicated.execution.subagent_completion.?;
    try std.testing.expectEqualStrings("Reviewer", subagent.session_title.?);
    try std.testing.expectEqualStrings("openai/gpt-5.5", subagent.model);
    try std.testing.expectEqual(types.ReasoningEffort.literal("high"), subagent.effort);
    try std.testing.expectEqual(@as(u64, 12_000), subagent.input_tokens);
    try std.testing.expectEqual(@as(?u32, 100_000), subagent.context_window);
}

test "parallel result duplication cleans up every allocation failure" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkParallelResultDuplicationAllocationFailures,
        .{},
    );
}

test "fuzzed subagent calls never run two calls to one subagent at once" {
    try std.testing.fuzz({}, fuzzSubagentGroups, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x00",
            "\x01\x00",
            "\x00\x04\x00",
            "\x02\x02\x00\x04\x08\x0c\x00",
            "\x03\x00\x07\x04\x0b\x0f",
            // Two waits that name an empty agent run together, as two that name none.
            "\x06\x06",
            // Batch close with duplicate names: input 0x1b selects batch close,
            // and 0x0a selects ["a2", "a2"] to hit the duplicate skip.
            "\x1b\x0a",
        }) ++ @import("fuzz_corpus").subagent_parallel_groups.*),
    });
}

test "every saved input of the subagent_parallel_groups fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").subagent_parallel_groups, subagent_parallel_groups_buffer_bytes);
}

/// The most bytes of an input that `fuzzSubagentGroups` reads. A saved input past it
/// reads as empty.
const subagent_parallel_groups_buffer_bytes = 64;

/// Each byte is one call of a step. Its low two bits pick a message (0) or a
/// stop (1) to agent `a0`..`a3` named by the next two bits, a wait (2) that
/// names no agent, or an empty one when the third bit is set, or (3) one of:
/// arguments that aren't JSON, a message to `a1` spelled with
/// a JSON escape, a message to the parent, or a read_file call. The leading
/// subagent group must stop before a call to an agent already in it, and a
/// call whose agent can't be read runs alone, so calls to one subagent run
/// in the order written (`tests/tla/subagent/StopMessage.tla` StopRunsFirst).
fn fuzzSubagentGroups(_: void, smith: *std.testing.Smith) anyerror!void {
    const builtin_tools = @import("../../../builtins/tools.zig");
    const tools = [_]tool_dispatch.Tool{ builtin_tools.subagent, builtin_tools.read_file };
    const registry = tool_dispatch.Registry{ .tools = &tools };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var calls: std.ArrayList(ToolCall) = .empty;
    const Target = union(enum) { none, named: []const u8, many: []const []const u8, unknown, other };
    var targets: std.ArrayList(Target) = .empty;
    var bytes: [subagent_parallel_groups_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&bytes));
    const input = bytes[0..len];
    for (input, 0..) |byte, index| {
        const agent = try arena.print("a{d}", .{(byte >> 2) & 3});
        const id = try arena.print("call_{d}", .{index});
        const call: ToolCall, const target: Target = switch (byte & 3) {
            0 => .{ toolCall(id, "subagent", try arena.print("{{\"request\":{{\"action\":\"message\",\"agent\":\"{s}\",\"message\":\"m\"}}}}", .{agent})), .{ .named = agent } },
            1 => .{ toolCall(id, "subagent", try arena.print("{{\"request\":{{\"action\":\"stop\",\"agent\":\"{s}\"}}}}", .{agent})), .{ .named = agent } },
            2 => .{ toolCall(id, "subagent", if (byte & 4 == 0) "{\"request\":{\"action\":\"wait\"}}" else "{\"request\":{\"action\":\"wait\",\"agent\":\"\"}}"), .none },
            else => switch ((byte >> 2) & 3) {
                0 => .{ toolCall(id, "subagent", "{\"request\":"), .unknown },
                1 => .{ toolCall(id, "subagent", "{\"request\":{\"action\":\"message\",\"agent\":\"a\\u0031\",\"message\":\"m\"}}"), .{ .named = "a1" } },
                2 => if (byte & 16 == 0)
                    .{ toolCall(id, "subagent", "{\"request\":{\"action\":\"message\",\"agent\":\"parent\",\"message\":\"m\"}}"), .{ .named = "parent" } }
                else blk: {
                    // Use the next input byte (or index-mixed bits) so all a0..a3
                    // pairs and duplicates like input &.{ 0x1b, 0x0a } -> ["a2", "a2"]
                    // are reachable without overlapping the case-selection bits.
                    const name_bits = if (index + 1 < input.len) input[index + 1] else byte +% @as(u8, @truncate(index *% 5));
                    const first = try arena.print("a{d}", .{name_bits & 3});
                    const second = try arena.print("a{d}", .{(name_bits >> 2) & 3});
                    const pair = try arena.dupe([]const u8, &.{ first, second });
                    break :blk .{
                        toolCall(id, "subagent", try arena.print("{{\"request\":{{\"action\":\"close\",\"agents\":[\"{s}\",\"{s}\"]}}}}", .{ first, second })),
                        .{ .many = pair },
                    };
                },
                else => .{ toolCall(id, "read_file", "{\"path\":\"README.md\"}"), .other },
            },
        };
        try calls.append(arena, call);
        try targets.append(arena, target);
    }
    if (calls.items.len == 0 or targets.items[0] == .other) return;
    var expected: usize = 0;
    var named: std.ArrayList([]const u8) = .empty;
    group: for (targets.items, 0..) |target, index| {
        switch (target) {
            .other => break,
            .none => {},
            .unknown => {
                if (index == 0) expected = 1;
                break;
            },
            .named => |name| {
                for (named.items) |seen| if (std.mem.eql(u8, seen, name)) break :group;
                try named.append(arena, name);
            },
            .many => |names| {
                for (names) |name| {
                    for (named.items) |seen| if (std.mem.eql(u8, seen, name)) break :group;
                }
                for (names) |name| {
                    var dup = false;
                    for (named.items) |seen| {
                        if (std.mem.eql(u8, seen, name)) {
                            dup = true;
                            break;
                        }
                    }
                    if (!dup) try named.append(arena, name);
                }
            },
        }
        expected = index + 1;
    }
    const group = leadingParallelGroup(std.testing.allocator, registry, calls.items);
    try std.testing.expectEqual(GroupKind.subagent, group.kind);
    try std.testing.expectEqual(expected, group.len);
}

test "a batch close prevents parallel execution with any call naming one of its agents" {
    const builtin_tools = @import("../../../builtins/tools.zig");
    const tools = [_]tool_dispatch.Tool{ builtin_tools.subagent, builtin_tools.read_file };
    const registry = tool_dispatch.Registry{ .tools = &tools };

    const close_ab = toolCall("c1", "subagent", "{\"request\":{\"action\":\"close\",\"agents\":[\"alpha\",\"beta\"]}}");
    const msg_beta = toolCall("c2", "subagent", "{\"request\":{\"action\":\"message\",\"agent\":\"beta\",\"message\":\"hi\"}}");
    const msg_gamma = toolCall("c3", "subagent", "{\"request\":{\"action\":\"message\",\"agent\":\"gamma\",\"message\":\"hi\"}}");

    const overlap_after = [_]ToolCall{ close_ab, msg_beta };
    const g1 = leadingParallelGroup(std.testing.allocator, registry, &overlap_after);
    try std.testing.expectEqual(GroupKind.subagent, g1.kind);
    try std.testing.expectEqual(@as(usize, 1), g1.len);

    const overlap_before = [_]ToolCall{ msg_beta, close_ab };
    const g2 = leadingParallelGroup(std.testing.allocator, registry, &overlap_before);
    try std.testing.expectEqual(GroupKind.subagent, g2.kind);
    try std.testing.expectEqual(@as(usize, 1), g2.len);

    const disjoint = [_]ToolCall{ close_ab, msg_gamma };
    const g3 = leadingParallelGroup(std.testing.allocator, registry, &disjoint);
    try std.testing.expectEqual(GroupKind.subagent, g3.kind);
    try std.testing.expectEqual(@as(usize, 2), g3.len);
}
