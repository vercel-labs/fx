const std = @import("std");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const builtin = @import("builtin");
const host_target = @import("../../core/hosts/target.zig");
const experiment_build = @import("../../core/config/experiment_build.zig");
const has_runner = experiment_build.included and !host_target.is_wasm;
pub const has_run_in_background = experiment_build.native and !host_target.is_wasm;
const fx_version = @import("../../version.zig").version;
const command_admission = @import("../../core/permissions/command_admission.zig");
const command_contract = @import("../../core/execution/command_contract.zig");
const command_environment = @import("../../core/execution/command_environment.zig");
const config_runtime = @import("../../core/config/config_runtime.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const managed_execution = @import("../../core/execution/managed_execution.zig");
const managed_contract = @import("../../core/execution/managed_execution_contract.zig");
const quiet_notice = @import("../../core/execution/quiet_notice.zig");
const mcp_call_bridge = @import("../../core/tool_bridge/tool_bridge.zig").bridge;
const child_env = @import("../../core/child_env/child_env.zig");
const experiments = @import("../../core/config/experiments.zig");
const io_mod = @import("../../core/shared/io.zig");
const json_decode = @import("../../core/shared/json_decode.zig");
const testing_event = @import("../../core/shared/testing_event.zig");
const testing_threads = @import("../../core/shared/testing_threads.zig");
const testing_pid = @import("../../core/shared/testing_pid.zig");
const self_exe = @import("../../core/shared/self_exe.zig");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const pathing = @import("../../core/workspace/pathing.zig");
const terminal_identity = @import("../../core/terminal/identity.zig");
const terminal_action_executor = @import("../../core/terminal/action_executor.zig");
const terminal_managed_observer = @import("../../core/terminal/managed_observer.zig");
const terminal_operation = @import("../../core/terminal/operation.zig");
const terminal_store = @import("../../core/terminal/store.zig");
const shell_resolver = @import("../../core/terminal/shell_resolver.zig");
const shell_snapshot = @import("../../core/terminal/shell_snapshot.zig");
const sort_utils = @import("../../core/shared/sort_utils.zig");
const terminal_contracts = @import("../../core/terminal/contracts.zig");
const tool_admission = @import("../../core/tooling/tool_admission.zig");
const tool_args = @import("../../core/tooling/tool_args.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const tool_repair = @import("../../core/tool_repair/tool_repair.zig");
const tool_mcp_runtime = @import("../../core/tooling/tool_mcp_runtime.zig");
const tool_result_limits = @import("../../core/tooling/tool_result_limits.zig");
const tool_result_errors = @import("../../core/tooling/tool_result_errors.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const model_context_encoding = @import("../../core/shared/model_context_encoding.zig");
const result_commit = @import("../../core/tooling/result_commit.zig");
const session_child_store = @import("../../core/session/session_child_store.zig");
const types = @import("../../core/shared/types.zig");
const workspace_access = @import("../../core/workspace/workspace_access.zig");
const sandbox_runner = @import("../../core/runner/runner.zig");

const Allocator = std.mem.Allocator;

pub const Action = enum {
    run,
    interact,
    stop,
};

const ShellKind = enum { executable };

const ShellInput = struct {
    kind: ShellKind,
    path: []const u8,
    clean_start: bool = false,
};

const Input = struct {
    action: Action,
    command: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    profile: ?command_environment.Profile = null,
    shell: ?ShellInput = null,
    tty: bool = false,
    yield_time_ms: u32 = managed_contract.default_yield_time_ms,
    timeout_ms: ?u64 = null,
    reload: bool = false,
    run_in_background: if (has_run_in_background) bool else void = if (has_run_in_background) false else {},
    session_id: ?[]const u8 = null,
    chars: ?[]const u8 = null,
    force: bool = false,
};

const public_field_names = blk: {
    var names: []const []const u8 = &.{};
    for (@typeInfo(Input).@"struct".field_names, @typeInfo(Input).@"struct".field_types) |name, T| names = if (T != void) names ++ &[_][]const u8{name} else names;
    break :blk names[0..names.len].*;
};

const ActionFieldContract = struct {
    allowed: []const []const u8,
    required: []const []const u8,
    conflicts: []const tool_result_errors.TerminalActionFieldConflict = &.{},
};

const run_fields = [_][]const u8{ "action", "command", "cwd", "profile", "shell", "tty", "yield_time_ms", "timeout_ms", "reload" } ++ if (has_run_in_background) [_][]const u8{"run_in_background"} else [_][]const u8{};
const run_fields_with_runner = run_fields ++ [_][]const u8{runner_key};

fn runFields(runner_field: bool) []const []const u8 {
    return if (has_runner and runner_field) &run_fields_with_runner else &run_fields;
}

pub fn actionFieldContract(action: Action) ActionFieldContract {
    return actionFieldContractFor(action, false);
}

/// The contract of `action`. `runner_field` is true exactly when the surface
/// holds a sandbox policy. Then `run` also takes `runner`, and no other action does.
pub fn actionFieldContractFor(action: Action, runner_field: bool) ActionFieldContract {
    return switch (action) {
        .run => .{
            .allowed = runFields(runner_field),
            .required = &.{ "action", "command" },
            .conflicts = &.{.{ "profile", "shell" }},
        },
        .interact => .{
            .allowed = &.{ "action", "session_id", "chars", "yield_time_ms" },
            .required = &.{ "action", "session_id" },
        },
        .stop => .{
            .allowed = &.{ "action", "session_id", "force" },
            .required = &.{ "action", "session_id" },
        },
    };
}

/// Names the action of a call that omits `action` when exactly one action
/// takes every field it sends and gets every field it requires. Fields that
/// decode treats as absent, null or the text "null", are ignored. When no
/// action fits, a second pass also ignores known fields set to an empty
/// value that the action does not take, which decode drops for that action;
/// a call that fits today keeps its action. A bare session_id fits both
/// interact and stop, so it names neither. The orchestrator adds the result
/// before the call is stored or admitted, so permission admission and decode
/// read the same arguments
/// (`tests/tla/shell_command/ShellContract.tla` AdmissionConsistency).
pub noinline fn pendingConflict(alloc: Allocator, arguments_json: []const u8) ?tool_dispatch.PendingConflict {
    const Obj = struct { action: ?[]const u8 = null, session_id: ?[]const u8 = null };
    const root = json_decode.parseFromSliceLeaky(struct { action: ?[]const u8 = null, session_id: ?[]const u8 = null, request: ?Obj = null }, alloc, arguments_json, .{ .ignore_unknown_fields = true }) catch return null;
    const obj: Obj = root.request orelse .{ .action = root.action, .session_id = root.session_id };
    const action = obj.action orelse return null;
    const is_stop = std.mem.eql(u8, action, "stop");
    if (!is_stop and !std.mem.eql(u8, action, "interact")) return null;
    const sid = obj.session_id orelse return null;
    return if (sid.len > 0) .{ .handle_id = sid, .immediate_stop = is_stop } else null;
}

noinline fn completePreparedRun(ctx: *const tool_dispatch.DispatchContext, request_arena: Allocator, runtime: *managed_execution.Runtime, execution_id: []const u8, yield_time_ms: u32, reason_line: ?[]const u8, prepared: *managed_execution.PreparedSnapshot) !tool_dispatch.ToolResult {
    _ = .{ request_arena, execution_id };
    noteTimeoutYield(ctx.*, runtime, prepared.snapshot, yield_time_ms);
    return finishPreparedWith(withoutSteeringYield(ctx.*, yield_time_ms), runtime, prepared, .run, reason_line);
}

noinline fn stashPendingCall(ctx: *const tool_dispatch.DispatchContext, runtime: *managed_execution.Runtime, run: *managed_execution.PendingRun, reason_line: ?[]const u8, bridge: ?*anyopaque) Allocator.Error!void {
    const owned_id = try ctx.allocator.dupe(u8, run.execution_id);
    const owned_reason = if (reason_line) |line| try ctx.allocator.dupe(u8, line) else null;
    run.execution_id = owned_id;
    const slot = try ctx.allocator.create(tool_dispatch.PendingCall);
    slot.* = .{ .handle_id = owned_id, .change_seq = runtime.waitAnyChanged(0, 0), .run = run.*, .reason_line = owned_reason, .bridge_registration = bridge };
    ctx.pending_call_sink.?.* = slot;
}

pub noinline fn awaitDeferred(ctx: *const tool_dispatch.DispatchContext, await_call: *const tool_dispatch.AwaitCall) !tool_dispatch.ToolResult {
    const runtime = ctx.managed_executions orelse return unavailable(ctx.*);
    const pending = await_call.call;
    pending.run.steer_yield_immediate = pending.run.steer_yield_immediate or ctx.steer_yield_immediate;
    if (await_call.action == .wait) {
        pending.change_seq = runtime.waitAnyChanged(await_call.since_seq, await_call.timeout_ms);
        if (ctx.pending_call_sink) |sink| sink.* = pending;
        return .{ .success = &.{} };
    }
    var unfollow = true;
    defer if (comptime mcp_call_bridge.supported) if (unfollow) if (pending.bridge_registration) |p| {
        pending.bridge_registration = null;
        mcp_call_bridge.unfollow(@ptrCast(@alignCast(p)));
    };
    const is_wait = pending.run.waiter_id != 0;
    if (await_call.action == .cancel) {
        if (is_wait) runtime.cancelPendingWait(pending.run.execution_id, pending.run.waiter_id) else runtime.cancelUnpublished(pending.run.execution_id);
        return .{ .failure = ctx.allocator.dupe(u8, "command cancelled\n") catch &.{} }; // Empty body on OOM after cancelling.
    }
    const seq_before = runtime.waitAnyChanged(0, 0);
    const polled = runtime.pollPendingRun(ctx.allocator, &pending.run, ctx.cancel_flag, ctx.tool_yield_flag, ctx.mail_yield_since_ms) catch |err| {
        if (is_wait) return runtimeFailure(ctx.*, err);
        return err;
    };
    if (polled == .still_running) {
        unfollow = false;
        pending.change_seq = seq_before;
        if (ctx.pending_call_sink) |sink| sink.* = pending;
        return .{ .success = &.{} };
    }
    if (polled == .cancelled) return error.Cancelled;
    var prepared = polled.ready;
    defer prepared.deinit(ctx.allocator);
    if (is_wait) return finishPrepared(withoutSteeringYield(ctx.*, pending.run.yield_time_ms), runtime, &prepared, .command);
    return completePreparedRun(ctx, ctx.allocator, runtime, pending.run.execution_id, pending.run.yield_time_ms, pending.reason_line, &prepared);
}

pub fn inferAction(object: std.json.ObjectMap) ?[]const u8 {
    if (object.get("action") != null) return null;
    return switch (fittingAction(object, .counted)) {
        .one => |action| @tagName(action),
        .several => null,
        .none => switch (fittingAction(object, .ignored_outside_action)) {
            .one => |action| @tagName(action),
            .several, .none => null,
        },
    };
}

const Fit = union(enum) { none, one: Action, several };

/// Whether an empty field the action does not take stops the action from
/// fitting (`counted`) or is skipped as decode would drop it.
const EmptyFields = enum { counted, ignored_outside_action };

fn fittingAction(object: std.json.ObjectMap, empty_fields: EmptyFields) Fit {
    var found: ?Action = null;
    for (std.enums.values(Action)) |action| {
        if (!fieldsFitAction(object, actionFieldContract(action), empty_fields)) continue;
        if (found != null) return .several;
        found = action;
    }
    return if (found) |action| .{ .one = action } else .none;
}

/// Whether a call's fields fit `contract`. The runner key is skipped, as if it
/// were absent, so the action a call fits is the same with the runner field on
/// or off. Decode still checks the key through the contract.
fn fieldsFitAction(object: std.json.ObjectMap, contract: ActionFieldContract, empty_fields: EmptyFields) bool {
    var fields = object.iterator();
    while (fields.next()) |entry| {
        if (std.mem.eql(u8, entry.key_ptr.*, runner_key)) continue;
        if (comptime has_run_in_background) if (std.mem.eql(u8, entry.key_ptr.*, "run_in_background") and entry.value_ptr.* == .bool) continue;
        if (isAbsentValue(entry.value_ptr.*)) continue;
        if (containsFieldName(contract.allowed, entry.key_ptr.*)) continue;
        if (empty_fields == .ignored_outside_action and isDroppableOutsideAction(entry.key_ptr.*, entry.value_ptr.*)) continue;
        return false;
    }
    for (contract.required) |name| {
        if (std.mem.eql(u8, name, "action")) continue;
        const value = object.get(name) orelse return false;
        if (isAbsentValue(value)) return false;
    }
    return true;
}

fn isAbsentValue(value: std.json.Value) bool {
    return value == .null or
        (value == .string and tool_args.isNullPlaceholderText(value.string));
}

/// A known shell field with an empty value (`tool_args.isEmptyArgumentValue`)
/// means the same as leaving it out for an action that does not take it.
/// Unknown names still reach the field check, since they can carry intent
/// that dropping would lose.
fn isDroppableOutsideAction(name: []const u8, value: std.json.Value) bool {
    if (comptime has_run_in_background) if (std.mem.eql(u8, name, "run_in_background") and value == .bool) return true;
    return containsFieldName(public_field_names[1..], name) and tool_args.isEmptyArgumentValue(value);
}

/// A run without a terminal uses the login shell and `profile`, which is
/// also what permission admission checks, and `shell` applies only with
/// tty=true. Some models send a `shell` that names the login shell anyway,
/// often beside `profile`; that `shell` changes nothing, so it is dropped
/// rather than rejected or reported as a conflict. It stays when it names
/// another shell, or when its clean_start asks for a clean start that
/// `profile` does not, since running then would not do what was asked.
fn elideLoginShellOnPlainRun(object: *std.json.ObjectMap, action: Action, login_shell: ?[]const u8) void {
    if (action != .run) return;
    const login = login_shell orelse return;
    if (object.get("tty")) |tty| if (tty != .bool or tty.bool) return;
    const profile: ?[]const u8 = if (object.get("profile")) |value| switch (value) {
        .string => |text| text,
        else => return,
    } else null;
    const shell = object.get("shell") orelse return;
    if (shell != .object) return;
    const kind = shell.object.get("kind") orelse return;
    const path = shell.object.get("path") orelse return;
    if (kind != .string or !std.mem.eql(u8, kind.string, "executable")) return;
    if (path != .string or !std.mem.eql(u8, path.string, login)) return;
    for (shell.object.keys()) |member| {
        if (!std.mem.eql(u8, member, "kind") and !std.mem.eql(u8, member, "path") and !std.mem.eql(u8, member, "clean_start")) return;
    }
    if (shell.object.get("clean_start")) |clean_start| {
        if (clean_start != .bool) return;
        if (clean_start.bool and !std.mem.eql(u8, profile orelse "user", "clean")) return;
    }
    debug_trace.logf(
        "shell",
        "run without tty ignored shell field: it names the login shell path=\"{f}\"",
        .{std.zig.fmtString(login)},
    );
    _ = object.orderedRemove("shell");
}

/// Drops the empty fields `isDroppableOutsideAction` describes for `action`.
fn elideEmptyFieldsOutsideAction(object: *std.json.ObjectMap, action: Action) void {
    const allowed = actionFieldContract(action).allowed;
    for (public_field_names[1..]) |field_name| {
        if (containsFieldName(allowed, field_name)) continue;
        const value = object.get(field_name) orelse continue;
        if (isDroppableOutsideAction(field_name, value)) _ = object.orderedRemove(field_name);
    }
}

fn containsFieldName(names: []const []const u8, name: []const u8) bool {
    for (names) |candidate| {
        if (std.mem.eql(u8, candidate, name)) return true;
    }
    return false;
}

test "inferAction names the one action a call's fields fit" {
    const cases = [_]struct { args: []const u8, action: ?[]const u8 }{
        .{ .args = "{\"command\":\"git status\"}", .action = "run" },
        .{ .args = "{\"command\":\"make\",\"cwd\":\"src\",\"yield_time_ms\":30000,\"timeout_ms\":600000}", .action = "run" },
        .{ .args = "{\"command\":\"python3\",\"tty\":true,\"session_id\":null,\"chars\":\"null\"}", .action = "run" },
        .{ .args = "{\"session_id\":\"shell-1\",\"chars\":\"y\\n\"}", .action = "interact" },
        .{ .args = "{\"session_id\":\"shell-1\",\"yield_time_ms\":5000}", .action = "interact" },
        .{ .args = "{\"session_id\":\"shell-1\",\"force\":true}", .action = "stop" },
        // Empty fields that only another action takes ask for nothing.
        .{ .args = "{\"command\":\"ls\",\"chars\":\"\",\"session_id\":\"\",\"force\":false,\"reload\":false}", .action = "run" },
        // A call that fits under the strict pass keeps that action.
        .{ .args = "{\"session_id\":\"shell-1\",\"chars\":\"\"}", .action = "interact" },
        .{ .args = "{\"session_id\":\"shell-1\",\"force\":false}", .action = "stop" },
        // Ignoring an empty command still leaves session_id fitting two actions.
        .{ .args = "{\"session_id\":\"shell-1\",\"command\":\"\"}", .action = null },
        // Unknown names and set values are never dropped.
        .{ .args = "{\"command\":\"ls\",\"note\":\"\"}", .action = null },
        .{ .args = "{\"command\":\"ls\",\"chars\":\"y\"}", .action = null },
        // A bare session_id could observe or stop the session.
        .{ .args = "{\"session_id\":\"shell-1\"}", .action = null },
        // A command beside a session could start one or write to one.
        .{ .args = "{\"command\":\"ls\",\"session_id\":\"shell-1\"}", .action = null },
        .{ .args = "{\"command\":\"ls\",\"force\":true}", .action = null },
        .{ .args = "{\"command\":\"ls\",\"note\":\"why\"}", .action = null },
        .{ .args = "{\"command\":null}", .action = null },
        .{ .args = "{}", .action = null },
        .{ .args = "{\"action\":\"run\",\"command\":\"ls\"}", .action = null },
        .{ .args = "{\"action\":null,\"command\":\"ls\"}", .action = null },
    };
    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, case.args, .{});
        defer parsed.deinit();
        const inferred = inferAction(parsed.value.object);
        if (case.action) |expected| {
            try std.testing.expectEqualStrings(expected, inferred orelse return error.TestExpectedEqual);
        } else if (inferred) |unexpected| {
            std.debug.print("{s} inferred {s}\n", .{ case.args, unexpected });
            return error.TestUnexpectedResult;
        }
    }
}

const OwnedInput = struct {
    arena_state: std.heap.ArenaAllocator.State,
    value: Input,
    /// The `runner` of a run, when the runner field is on.
    runner: ?sandbox_runner.Request = null,

    fn deinit(self: *OwnedInput, alloc: Allocator) void {
        self.arena_state.promote(alloc).deinit();
        self.* = undefined;
    }
};

/// Decodes one shell call's arguments. How each argument shape is decoded,
/// admitted, and shown in history is modeled in
/// `tests/tla/shell_command/ShellContract.tla`.
pub fn decode(
    ctx: tool_dispatch.DispatchContext,
    args_json: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    if (try runnerValueProblem(ctx, args_json)) |reason| return .{ .failure = reason };
    if (try decode_input(ctx, args_json)) |input| return .{ .input = input };
    return .{ .failure = try requestCorrectionFor(
        ctx.allocator,
        ctx.scratch_allocator,
        args_json,
        ctx.session_child_capability != null,
        runnerFieldOn(ctx),
    ) };
}

/// The field that asks for a sandbox placement. Decode reads it through the run
/// contract, and inference skips it, so the key is named here once.
const runner_key = "runner";

const runner_value_message = "runner must be \"local\" or \"remote\"";

/// Whether the runner field is on for this surface. WASM never loads a sandbox policy (A4), so the field
/// is never offered there.
fn runnerFieldOn(ctx: tool_dispatch.DispatchContext) bool {
    if (comptime !has_runner) return false;
    return ctx.sandbox_policy != null;
}

fn isRunnerWord(value: std.json.Value) bool {
    return value == .string and (std.mem.eql(u8, value.string, "local") or std.mem.eql(u8, value.string, "remote"));
}

/// E1: with the runner field on, a `run` whose `runner` is neither `local` nor
/// `remote` is refused before anything else is read. Other actions are left to
/// the field check, which refuses `runner` on them.
fn runnerValueProblem(ctx: tool_dispatch.DispatchContext, args_json: []const u8) tool_dispatch.DispatchError!?[]u8 {
    if (comptime !has_runner) return null;
    if (ctx.sandbox_policy == null) return null;
    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer mem_utils.deinit_arena_ref(&arena_state);
    const arena = arena_state.allocator();
    const raw = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (raw != .object) return null;
    const action = raw.object.get("action") orelse return null;
    if (action != .string or !std.mem.eql(u8, action.string, "run")) return null;
    const value = raw.object.get(runner_key) orelse return null;
    if (value == .null) return null;
    if (isRunnerWord(value)) return null;
    return try ctx.allocator.dupe(u8, runner_value_message);
}

fn decode_input(
    ctx: tool_dispatch.DispatchContext,
    args_json: []const u8,
) tool_dispatch.DispatchError!?tool_dispatch.ToolInput {
    return decodeInputFor(ctx.allocator, args_json, runnerFieldOn(ctx));
}

/// Shell's rules for validate-then-repair at intake (`src/core/tool_repair/`).
pub const input_rules: tool_repair.ToolRules = .{
    .accepts_fn = acceptsModelInput,
    .problems_fn = actionFieldProblems,
    .repair_fn = repairCommandInAction,
};

/// Whether decode accepts the call. The runner field counts as taken, so a
/// session without one refuses it at decode with its own text, as before.
fn acceptsModelInput(_: ?*const anyopaque, scratch: Allocator, args_json: []const u8) Allocator.Error!bool {
    const decoded = decodeInputFor(scratch, args_json, true) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    } orelse return false;
    decoded.deinit(scratch);
    return true;
}

/// The fields that the call's action does not take, read after the same
/// elisions decode makes, so a field decode already drops is no problem.
fn actionFieldProblems(
    _: ?*const anyopaque,
    arena: Allocator,
    object: std.json.ObjectMap,
    problems: *std.ArrayList(tool_repair.Problem),
) Allocator.Error!void {
    const raw_action = object.get("action") orelse return;
    if (raw_action != .string) return;
    const action = std.meta.stringToEnum(Action, raw_action.string) orelse return;
    var view = try object.clone(arena);
    elideKnownNullFields(&view);
    elideEmptyFieldsOutsideAction(&view, action);
    var scratch: ActionFieldCorrectionScratch = .{};
    defer scratch.deinit(arena);
    const correction = try actionFieldCorrection(arena, action, view, &scratch, true) orelse return;
    for (correction.invalid_fields) |name| try problems.append(arena, .{ .field = name, .expected = null });
}

/// A run whose command line was written as its action, such as
/// `{"action":"cd src && make"}`, as DeepSeek V4.1 Flash sends. Only text
/// that cannot be an action name, leaked markup, or a known-action prefix
/// moves (`tests/tla/shell_command/ShellContract.tla` Exactness).
fn repairCommandInAction(_: ?*const anyopaque, arena: Allocator, object: *std.json.ObjectMap) Allocator.Error!?[]const u8 {
    const action = object.get("action") orelse return null;
    if (classifyAction(action) != .command_line) return null;
    for ([_][]const u8{ "command", "session_id", "chars", "force" }) |name| {
        const value = object.get(name) orelse continue;
        if (tool_repair.isAbsentPlaceholder(value) or tool_args.isEmptyArgumentValue(value)) continue;
        return null;
    }
    _ = object.orderedRemove("command");
    try object.put(arena, "command", action);
    try object.put(arena, "action", .{ .string = "run" });
    return "action";
}

const action_preview_max_bytes: usize = 32;

const leaked_action_markup_tokens = [_][]const u8{
    "<arg_key>",            "</arg_key>",        "<arg_value>",   "</arg_value>",
    "\u{ff5c}DSML\u{ff5c}", "<|DSML|",           "<parameter",    "</parameter>",
    "</invoke>",            "</function_calls>", "<tool_call>",   "</tool_call>",
    "<minimax:tool_call>",  "<|im_end|>",        "<|endoftext|>",
};

const ActionClassification = union(enum) {
    valid: Action,
    non_string: []const u8,
    empty,
    too_long,
    nul_byte,
    leaked_markup: []const u8,
    known_prefix: Action,
    bare_word,
    command_line,
};

fn classifyAction(value: std.json.Value) ActionClassification {
    const text = switch (value) {
        .string => |s| s,
        .null => return .{ .non_string = "null" },
        .bool => return .{ .non_string = "boolean" },
        .integer, .float, .number_string => return .{ .non_string = "number" },
        .array => return .{ .non_string = "array" },
        .object => return .{ .non_string = "object" },
    };
    if (std.meta.stringToEnum(Action, text)) |action| return .{ .valid = action };
    const trimmed = std.mem.trim(u8, text, &std.ascii.whitespace);
    if (trimmed.len == 0) return .empty;
    if (trimmed.len > terminal_contracts.max_command_bytes) return .too_long;
    if (std.mem.findScalar(u8, trimmed, 0) != null) return .nul_byte;
    for (leaked_action_markup_tokens) |token| {
        if (std.mem.find(u8, trimmed, token) != null) return .{ .leaked_markup = token };
    }
    for (std.enums.values(Action)) |action| {
        const name = @tagName(action);
        if (!std.ascii.startsWithIgnoreCase(trimmed, name) or trimmed.len <= name.len) continue;
        const rest = trimmed[name.len..];
        if (rest[0] == '<' or rest[0] == '>' or rest[0] == '"') return .{ .known_prefix = action };
        const after_ws = std.mem.trimStart(u8, rest, &std.ascii.whitespace);
        if (after_ws.len < rest.len and std.mem.startsWith(u8, after_ws, "\">")) return .{ .known_prefix = action };
    }
    for (trimmed) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return .command_line;
    }
    return .bare_word;
}

fn invalidActionProblem(arena: Allocator, value: std.json.Value, classification: ActionClassification) Allocator.Error![]const u8 {
    return switch (classification) {
        .valid => unreachable, // Caller extracts `.valid` before formatting a rejection.
        .non_string => |kind| try arena.print("action must be a string (run, interact, or stop), not {s}.", .{kind}),
        .empty => "action must not be empty; use run, interact, or stop, and put the shell command in command.",
        .too_long => try arena.print("action exceeds {d} bytes; use run, interact, or stop, and put the shell command in command.", .{terminal_contracts.max_command_bytes}),
        .nul_byte, .leaked_markup, .known_prefix, .bare_word, .command_line => blk: {
            var preview_buf: [action_preview_max_bytes]u8 = undefined;
            const preview = if (value == .string) preview: {
                const trimmed = std.mem.trim(u8, value.string, &std.ascii.whitespace);
                const masked = try text_utils.maskToolSecrets(arena, trimmed);
                break :preview text_utils.writeTerminalSafePrefix(&preview_buf, masked);
            } else "";
            break :blk switch (classification) {
                .nul_byte => try arena.print("action \"{s}\" contains a NUL byte; use run, interact, or stop, and put the shell command in command.", .{preview}),
                .leaked_markup => |token| try arena.print("action \"{s}\" contains leaked tool-call markup ({s}); put the shell command in command.", .{ preview, token }),
                .known_prefix => |prefix| try arena.print("action \"{s}\" starts with {s} followed by unexpected punctuation; use {s} and put the shell command in command.", .{ preview, @tagName(prefix), @tagName(prefix) }),
                .bare_word, .command_line => try arena.print("action \"{s}\" is not run, interact, or stop; put the shell command in command.", .{preview}),
                else => unreachable,
            };
        },
    };
}

fn decodeInputFor(
    alloc: Allocator,
    args_json: []const u8,
    runner_field: bool,
) tool_dispatch.DispatchError!?tool_dispatch.ToolInput {
    const ctx: tool_dispatch.DispatchContext = .{ .allocator = alloc };
    var arena_state = std.heap.ArenaAllocator.init(ctx.allocator);
    defer mem_utils.deinit_arena_ref(&arena_state);
    const arena = arena_state.allocator();
    var raw = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        args_json,
        .{ .allocate = .alloc_always },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (raw != .object) return null;
    const raw_action = raw.object.get("action") orelse return null;
    if (raw_action != .string) return null;
    const action = std.meta.stringToEnum(Action, raw_action.string) orelse
        return null;
    elideKnownNullFields(&raw.object);
    elideEmptyFieldsOutsideAction(&raw.object, action);
    var login_shell_buffer: [4096]u8 = undefined;
    elideLoginShellOnPlainRun(&raw.object, action, shell_resolver.configuredLoginShellInto(&login_shell_buffer));

    var correction_scratch: ActionFieldCorrectionScratch = .{};
    defer correction_scratch.deinit(ctx.allocator);
    if (try actionFieldCorrection(
        ctx.allocator,
        action,
        raw.object,
        &correction_scratch,
        runner_field,
    ) != null) return null;
    const runner = takeRunner(&raw.object, action, runner_field);
    normalizeCompositeArgument(arena, &raw, "shell") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    var input = parseStrictValue(Input, raw) catch return null;
    input.yield_time_ms = if (raw.object.get("yield_time_ms") == null)
        defaultYieldTime(action)
    else
        boundedYieldTime(action, input.yield_time_ms);
    if (argument_problem(input) != null) return null;
    const owned = try ctx.allocator.create(OwnedInput);
    owned.* = .{
        .arena_state = arena_state.state,
        .value = input,
        .runner = runner,
    };
    arena_state.state = .init;
    return .{
        .ptr = owned,
        .deinit_fn = inputDeinit,
    };
}

/// Decodes `value` into `T` using strict JSON types: strings only from JSON
/// strings, enums only from advertised tag names, booleans only from JSON
/// booleans, and integers only from JSON integer tokens. Rejects unknown or
/// missing required struct fields. Borrows string slices from `value`.
fn parseStrictValue(comptime T: type, value: std.json.Value) error{InvalidValue}!T {
    return switch (@typeInfo(T)) {
        .bool => if (value == .bool) value.bool else error.InvalidValue,
        .int => switch (value) {
            .integer => |n| std.math.cast(T, n) orelse error.InvalidValue,
            .number_string => |s| blk: {
                if (s.len == 0) return error.InvalidValue;
                for (s) |c| if (!std.ascii.isDigit(c)) return error.InvalidValue;
                break :blk std.math.cast(T, std.fmt.parseUnsigned(u64, s, 10) catch return error.InvalidValue) orelse error.InvalidValue;
            },
            else => error.InvalidValue,
        },
        .optional => |info| if (value == .null) null else try parseStrictValue(info.child, value),
        .@"enum" => switch (value) {
            .string => |s| std.meta.stringToEnum(T, s) orelse error.InvalidValue,
            else => error.InvalidValue,
        },
        .pointer => |info| blk: {
            comptime std.debug.assert(info.size == .slice and info.child == u8);
            break :blk if (value == .string) value.string else error.InvalidValue;
        },
        .@"struct" => |info| blk: {
            if (value != .object) return error.InvalidValue;
            var out: T = undefined;
            var seen: usize = 0;
            inline for (info.field_names, info.field_types, info.field_attrs) |name, FieldType, attrs| {
                if (comptime FieldType == void) @field(out, name) = {} else if (value.object.get(name)) |field_value| {
                    @field(out, name) = try parseStrictValue(FieldType, field_value);
                    seen += 1;
                } else if (attrs.defaultValue(FieldType)) |default| {
                    @field(out, name) = default;
                } else {
                    return error.InvalidValue;
                }
            }
            if (seen != value.object.count()) return error.InvalidValue;
            break :blk out;
        },
        else => comptime unreachable,
    };
}

/// Removes `runner` from a run's arguments, which `Input` does not read, and
/// returns its request. Without the runner field, the field check has already
/// refused `runner`, so nothing is removed.
fn takeRunner(object: *std.json.ObjectMap, action: Action, runner_field: bool) ?sandbox_runner.Request {
    if (comptime !has_runner) return null;
    if (!runner_field or action != .run) return null;
    const value = object.get(runner_key) orelse return null;
    _ = object.orderedRemove(runner_key);
    if (value != .string) return null;
    if (std.mem.eql(u8, value.string, "local")) return .local;
    if (std.mem.eql(u8, value.string, "remote")) return .remote;
    return null;
}

fn defaultYieldTime(action: Action) u32 {
    return switch (action) {
        .run => managed_contract.default_yield_time_ms,
        .interact => managed_contract.default_wait_ceiling_ms,
        .stop => 0,
    };
}

/// A wait longer than the action allows is shortened to its limit rather
/// than refused: the call still runs, and a command that is still going
/// returns its session_id for the next interact.
fn boundedYieldTime(action: Action, requested_ms: u32) u32 {
    return switch (action) {
        .run => @min(requested_ms, managed_contract.max_wait_ceiling_ms),
        .interact => @min(requested_ms, managed_contract.max_wait_ceiling_ms),
        .stop => requested_ms,
    };
}

pub fn clampYield(ms: u32, limit: ?u32) u32 {
    return if (limit) |cap| @min(ms, cap) else ms;
}

fn effective_interact_yield_time(
    backend: managed_contract.Backend,
    has_input: bool,
    requested_ms: u32,
) u32 {
    if (!has_input) {
        const floor_ms: u32 = switch (backend) {
            .captured => managed_contract.min_captured_interact_yield_time_ms,
            .tty => managed_contract.default_wait_ceiling_ms,
        };
        return @min(
            @max(requested_ms, floor_ms),
            managed_contract.max_wait_ceiling_ms,
        );
    }
    return @min(requested_ms, managed_contract.max_yield_time_ms);
}

/// The caller owns the returned correction, allocated in `alloc`. The parse
/// and the suggested retry are built in `scratch_alloc` and freed on return.
fn requestCorrectionFor(
    alloc: Allocator,
    scratch_alloc: Allocator,
    args_json: []const u8,
    supports_tty: bool,
    runner_field: bool,
) Allocator.Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(scratch_alloc);
    defer mem_utils.deinit_arena_ref(&arena_state);
    const arena = arena_state.allocator();
    if (args_json.len > 16 * 1024) {
        return correction_json(alloc, &.{"Arguments are too large to suggest a repair; submit the intended action with only its required fields."}, null);
    }
    const raw = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return correction_json(alloc, &.{"Shell arguments must be a JSON object."}, null),
    };
    if (raw != .object or raw.object.count() > 32) {
        return correction_json(alloc, &.{"Shell arguments must be one bounded object."}, null);
    }

    var problems: std.ArrayList([]const u8) = .empty;
    var repairable = true;
    var object = raw.object;
    // Outside a required vision step the orchestrator unwraps an exact
    // {"request":{...}} before decode, so a wrapper here usually has extra
    // top-level fields or a string body. Either way, suggest the flat call.
    if (raw.object.get("request")) |wrapper| {
        try problems.append(arena, "Put the action fields at the top level; shell takes no request wrapper.");
        var request = wrapper;
        // A wrapper written as JSON text is read like intake reads it, with
        // the same depth limit.
        tool_args.normalizeCompositeObjectValue(arena, &request) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return correction_json(alloc, problems.items, null),
        };
        if (request != .object or request.object.count() > 32) {
            return correction_json(alloc, problems.items, null);
        }
        object = request.object;
        var outer = raw.object.iterator();
        while (outer.next()) |entry| {
            const name = entry.key_ptr.*;
            if (std.mem.eql(u8, name, "request")) continue;
            if (object.contains(name)) {
                repairable = false;
            } else {
                try object.put(arena, name, entry.value_ptr.*);
            }
        }
    }
    elideKnownNullFields(&object);
    const action_value = object.get("action");
    const action: Action = if (action_value) |value| blk: {
        const classification = classifyAction(value);
        switch (classification) {
            .valid => |action| break :blk action,
            else => {
                try problems.append(arena, try invalidActionProblem(arena, value, classification));
                return correction_json(alloc, problems.items, null);
            },
        }
    } else blk: {
        try problems.append(arena, "action is required.");
        const command = object.get("command") orelse return correction_json(alloc, problems.items, null);
        if (command != .string or object.contains("session_id") or object.contains("chars") or object.contains("force")) {
            return correction_json(alloc, problems.items, null);
        }
        try object.put(arena, "action", .{ .string = "run" });
        break :blk .run;
    };
    elideEmptyFieldsOutsideAction(&object, action);
    var login_shell_buffer: [4096]u8 = undefined;
    elideLoginShellOnPlainRun(&object, action, shell_resolver.configuredLoginShellInto(&login_shell_buffer));

    var scratch: ActionFieldCorrectionScratch = .{};
    if (try actionFieldCorrection(arena, action, object, &scratch, runner_field)) |correction| {
        for (correction.invalid_fields) |name| {
            try problems.append(arena, try arena.print(
                "{s} is not accepted for {s}.",
                .{ text_utils.utf8PrefixByBytes(name, 64), @tagName(action) },
            ));
            // A non-null unknown field can express intent that cannot be reconstructed.
            if (object.get(name).? != .null) repairable = false;
            _ = object.orderedRemove(name);
        }
        for (correction.missing_fields) |name| {
            try problems.append(arena, try arena.print("{s} is required for {s}.", .{ name, @tagName(action) }));
            repairable = false;
        }
        for (correction.conflicts) |conflict| {
            try problems.append(arena, try arena.print("Choose either {s} or {s}.", .{ conflict[0], conflict[1] }));
            repairable = false;
        }
    }

    var canonical: std.json.ObjectMap = .empty;
    const input_info = @typeInfo(Input).@"struct";
    inline for (input_info.field_names, input_info.field_types) |field_name, field_type| {
        if (comptime field_type == void) continue;
        if (object.get(field_name)) |original| {
            var value = original;
            const T = if (@typeInfo(field_type) == .optional) @typeInfo(field_type).optional.child else field_type;
            const expected = comptime switch (@typeInfo(T)) {
                .int => "an integer",
                .bool => "a boolean",
                .pointer => "a string",
                .@"enum" => "an advertised value",
                else => "an object matching its schema",
            };
            var type_reported = false;
            if (comptime @typeInfo(T) == .int) {
                if (value == .string) {
                    try problems.append(arena, field_name ++ " must be an integer.");
                    type_reported = true;
                    if (std.fmt.parseInt(T, value.string, 10)) |number| {
                        value = if (std.math.cast(i64, number)) |integer|
                            .{ .integer = integer }
                        else
                            .{ .number_string = try arena.print("{d}", .{number}) };
                    } else |_| {
                        repairable = false;
                    }
                }
            }
            if (parseStrictValue(field_type, value)) |_| {
                if (comptime T == ShellInput) {
                    var shell: std.json.ObjectMap = .empty;
                    inline for (@typeInfo(ShellInput).@"struct".field_names) |member_name| {
                        if (value.object.get(member_name)) |supplied| {
                            try shell.put(arena, member_name, supplied);
                        }
                    }
                    value = .{ .object = shell };
                }
            } else |_| {
                if (!type_reported) try problems.append(arena, field_name ++ " must be " ++ expected ++ ".");
                repairable = false;
            }
            try canonical.put(arena, field_name, value);
        }
    }
    var candidate = parseStrictValue(Input, .{ .object = canonical }) catch
        return correction_json(alloc, problems.items, null);
    candidate.yield_time_ms = boundedYieldTime(candidate.action, candidate.yield_time_ms);
    if (argument_problem(candidate)) |problem| {
        // The field check may have named the same missing field already.
        if (!containsFieldName(problems.items, problem)) try problems.append(arena, problem);
        repairable = false;
    }
    if (!supports_tty and (canonical.contains("tty") or canonical.contains("shell") or canonical.contains("chars"))) {
        try problems.append(arena, "Interactive Shell fields require a saved session.");
        repairable = false;
    }
    if (problems.items.len == 0) {
        try problems.append(arena, "Submit one Shell action.");
    }
    // A suggested retry keeps a valid runner, so the retry is placed the same
    // way. An invalid one is refused with the E1 text instead.
    if (has_runner and runner_field and action == .run) {
        if (object.get(runner_key)) |value| {
            if (isRunnerWord(value)) {
                try canonical.put(arena, runner_key, value);
            } else {
                try problems.append(arena, runner_value_message);
                repairable = false;
            }
        }
    }
    return correction_json(alloc, problems.items, if (repairable) canonical else null);
}

fn correction_json(
    alloc: Allocator,
    problems: []const []const u8,
    candidate: ?std.json.ObjectMap,
) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    std.json.Stringify.value(.{ .@"error" = .{
        .code = "invalid_shell_request",
        .executed = false,
        .problems = problems,
        .instruction = if (candidate != null) @as(?[]const u8, "Call shell once using retry_with exactly.") else null,
        .retry_with = if (candidate) |object| @as(?std.json.Value, .{ .object = object }) else null,
    } }, .{ .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

fn argument_problem(input: Input) ?[]const u8 {
    switch (input.action) {
        .run => {
            const command = input.command orelse return "command is required for run.";
            if (command.len == 0 or command.len > terminal_contracts.max_command_bytes) return "command must contain 1-65536 bytes.";
            inline for (.{ .{ command, "command" }, .{ input.cwd orelse "", "cwd" }, .{ if (input.shell) |s| s.path else "", "shell.path" } }) |f|
                if (std.mem.findScalar(u8, f[0], 0) != null) return f[1] ++ " must not contain a NUL byte.";
            if (input.timeout_ms == 0) return "timeout_ms must be at least 1; choose the intended deadline.";
            if (input.profile != null and input.shell != null) return "Choose either profile or shell.";
            if (!input.tty and input.shell != null) return "shell applies only with tty=true; remove shell for an ordinary command, or set tty=true for an interactive terminal.";
        },
        .interact => {
            if (input.chars) |chars| {
                if (chars.len > terminal_contracts.max_write_bytes) return "chars exceed 65536 bytes.";
            }
        },
        .stop => {},
    }
    return null;
}

fn normalizeCompositeArgument(
    alloc: Allocator,
    root: *std.json.Value,
    field_name: []const u8,
) !void {
    const value = root.object.getPtr(field_name) orelse return;
    try tool_args.normalizeCompositeObjectValue(alloc, value);
}

fn inputDeinit(ptr: *anyopaque, alloc: Allocator) void {
    const input: *OwnedInput = @ptrCast(@alignCast(ptr));
    input.deinit(alloc);
    alloc.destroy(input);
}

fn elideKnownNullFields(object: *std.json.ObjectMap) void {
    comptime std.debug.assert(std.mem.eql(u8, public_field_names[0], "action"));
    for (public_field_names[1..]) |field_name| {
        const value = object.get(field_name) orelse continue;
        if (value == .null or
            (value == .string and tool_args.isNullPlaceholderText(value.string)))
        {
            _ = object.orderedRemove(field_name);
        }
    }
}

const ActionFieldCorrectionScratch = struct {
    invalid_fields: std.ArrayList([]const u8) = .empty,
    missing_fields: [public_field_names.len][]const u8 = undefined,
    conflicts: [public_field_names.len]tool_result_errors.TerminalActionFieldConflict = undefined,

    fn deinit(self: *ActionFieldCorrectionScratch, alloc: Allocator) void {
        self.invalid_fields.deinit(alloc);
        self.* = undefined;
    }
};

fn actionFieldCorrection(
    alloc: Allocator,
    action: Action,
    object: std.json.ObjectMap,
    scratch: *ActionFieldCorrectionScratch,
    runner_field: bool,
) Allocator.Error!?tool_result_errors.TerminalActionFieldCorrection {
    const field_contract = actionFieldContractFor(action, runner_field);
    try scratch.invalid_fields.ensureTotalCapacity(alloc, object.count());
    var fields = object.iterator();
    while (fields.next()) |entry| {
        var allowed = false;
        for (field_contract.allowed) |name| {
            if (std.mem.eql(u8, entry.key_ptr.*, name)) {
                allowed = true;
                break;
            }
        }
        if (!allowed) scratch.invalid_fields.appendAssumeCapacity(entry.key_ptr.*);
    }
    sort_utils.sort(
        []const u8,
        scratch.invalid_fields.items,
        {},
        struct {
            fn lessThan(_: void, left: []const u8, right: []const u8) bool {
                return std.mem.order(u8, left, right) == .lt;
            }
        }.lessThan,
    );
    var missing_count: usize = 0;
    for (field_contract.required) |name| {
        if (object.get(name) != null) continue;
        scratch.missing_fields[missing_count] = name;
        missing_count += 1;
    }
    var conflict_count: usize = 0;
    for (field_contract.conflicts) |conflict| {
        if (object.get(conflict[0]) == null or object.get(conflict[1]) == null) continue;
        scratch.conflicts[conflict_count] = conflict;
        conflict_count += 1;
    }
    if (scratch.invalid_fields.items.len == 0 and
        missing_count == 0 and
        conflict_count == 0)
    {
        return null;
    }
    return .{
        .invalid_fields = scratch.invalid_fields.items,
        .missing_fields = scratch.missing_fields[0..missing_count],
        .conflicts = scratch.conflicts[0..conflict_count],
    };
}

pub fn validate(
    ctx: tool_dispatch.DispatchContext,
    erased: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!?[]u8 {
    const input = erased.as(OwnedInput).value;
    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer mem_utils.deinit_arena_ref(&arena_state);
    const arena = arena_state.allocator();
    const refusal = switch (input.action) {
        .run => try validateRun(ctx, arena, input),
        .interact => try validateInteract(ctx, input),
        .stop => null,
    };
    if (refusal) |text| tool_admission.traceRefusal("validate", text);
    return refusal;
}

fn validateInteract(
    ctx: tool_dispatch.DispatchContext,
    input: Input,
) tool_dispatch.DispatchError!?[]u8 {
    if (argument_problem(input)) |problem| return try ctx.allocator.dupe(u8, problem);
    return null;
}

fn validateRun(
    ctx: tool_dispatch.DispatchContext,
    arena: Allocator,
    input: Input,
) tool_dispatch.DispatchError!?[]u8 {
    if (argument_problem(input)) |problem| return try ctx.allocator.dupe(u8, problem);
    _ = resolveCwd(arena, ctx, input.cwd, false) catch |err| {
        return try ctx.allocator.print(
            "shell run cwd is invalid: {s}",
            .{@errorName(err)},
        );
    };
    if (!input.tty) {
        _ = commandEnvironment(arena, ctx, input.profile) catch |err| {
            return try ctx.allocator.print(
                "shell run profile is invalid: {s}",
                .{@errorName(err)},
            );
        };
    }
    return null;
}

pub fn call(
    ctx: tool_dispatch.DispatchContext,
    erased: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const owned = erased.as(OwnedInput);
    const input = owned.value;
    return switch (input.action) {
        .run => blk: {
            const run_input = runInputFor(ctx, input);
            if ((if (comptime has_run_in_background) !input.run_in_background else true) and !input.tty and input.yield_time_ms > 0 and input.yield_time_ms < managed_contract.min_captured_run_yield_time_ms) {
                debug_trace.logf("shell", "shell run yield floored requested_ms={d} effective_ms={d} trailing={}", .{ input.yield_time_ms, run_input.yield_time_ms, ctx.has_trailing_ready_call });
            }
            if (comptime has_run_in_background) debug_trace.eventf("shell", "run_dispatch", .{}, "v=1 tty={} bg={} requested_ms={d} effective_ms={d} deferred={} call_id={s}", .{
                input.tty,
                input.run_in_background,
                input.yield_time_ms,
                run_input.yield_time_ms,
                !run_input.tty and ctx.defer_wait and run_input.yield_time_ms > 0 and ctx.pending_call_sink != null,
                ctx.tool_call_id[0..@min(ctx.tool_call_id.len, 64)],
            });
            break :blk callRun(ctx, run_input, owned.runner);
        },
        .interact => callInteract(ctx, input),
        .stop => callStop(ctx, input),
    };
}

fn callRun(
    ctx: tool_dispatch.DispatchContext,
    input: Input,
    runner: ?sandbox_runner.Request,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    if (input.tty) {
        return callTtyRun(ctx, input, runner);
    }
    const runtime = ctx.managed_executions orelse return unavailable(ctx);
    const execution_authority = ctx.execution_authority orelse return unavailable(ctx);
    const authority = switch (execution_authority) {
        .run_command => |value| value,
        else => return unavailable(ctx),
    };
    const command = input.command orelse return unavailable(ctx);
    // Admission never lets a remembered grant authorize a reload, so the
    // command runs under the startup files its approval was given for.
    if (input.reload) shell_snapshot.processOwner().markDirty(.agent_reload);
    var request_arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer mem_utils.deinit_arena_ref(&request_arena_state);
    const request_arena = request_arena_state.allocator();
    const cwd = resolveCwd(request_arena, ctx, input.cwd, true) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .failure = try ctx.allocator.print(
            "shell run cwd is invalid: {s}",
            .{@errorName(err)},
        ) };
    };
    const environment = commandEnvironment(
        request_arena,
        ctx,
        input.profile,
    ) catch |err| {
        return .{ .failure = try ctx.allocator.print(
            "shell run profile is invalid: {s}",
            .{@errorName(err)},
        ) };
    };
    // The run keeps the placement that admission approved. A placement the
    // policy now gives differently refuses the run before anything starts. A
    // built-in remote run sets up remote first (R4 to R5).
    const approved_run = switch (try placeRunStart(
        ctx,
        request_arena,
        managed_execution.admittedFingerprint(authority),
        .{
            .command = command,
            .resolved_cwd = cwd,
            .target_os = builtin.target.os.tag,
            .environment = environment,
        },
        runner,
    )) {
        .placed => |placed| placed,
        .refused => |result| return result,
    };
    const placed_ctx = approved_run.ctx;
    // A run never places away from this machine on WASM (A4), so it has no reason line there.
    const reason_line = if (comptime !has_runner) null else try sandbox_runner.reasonLine(request_arena, approved_run.reason, @tagName(placed_ctx.placement));
    const timeout_ms = if (input.timeout_ms) |value|
        std.math.cast(usize, value) orelse return unavailable(ctx)
    else
        ctx.command_timeout_ms;
    var execution_id_buffer: [64]u8 = undefined;
    const execution_id = runtime.generatedId(&execution_id_buffer) catch |err|
        return runtimeFailure(ctx, err);
    const bridge_registration = if (bridgeServes(placed_ctx.placement)) registerWithBridge(ctx) else null;
    var bridge_handed_off = false;
    defer if (comptime mcp_call_bridge.supported) if (!bridge_handed_off) if (bridge_registration) |registration| mcp_call_bridge.unfollow(registration);
    const start_input: managed_execution.StartCapturedInput = .{
        .execution_id = execution_id,
        .command = command,
        .cwd = cwd,
        .environment = environment,
        .authority = authority,
        .sandbox = placed_ctx.sandbox,
        .identity = ctx.program_identity,
        .extra_environment = if (bridge_registration) |registration| registration.environment(bridgeTell()) else &.{},
        .end_notice = if (comptime mcp_call_bridge.supported) (if (bridge_registration) |registration| bridgeEndNotice(registration) else null) else null,
        .max_output_bytes = ctx.max_command_output_bytes,
        .monitor_output = ctx.monitor_output,
        .timeout_ms = timeout_ms,
        .command_artifact_dir = ctx.command_artifact_dir,
        .replay_capability = ctx.session_child_capability,
        .output_chunk_lifecycle_id = ctx.output_chunk_lifecycle_id,
        .output_chunk_ctx = ctx.output_chunk_ctx,
        .on_output_chunk = ctx.on_output_chunk,
        .yield_time_ms = input.yield_time_ms,
        .cancel_flag = ctx.cancel_flag,
        .tool_yield_flag = ctx.tool_yield_flag,
        .mail_yield_since_ms = ctx.mail_yield_since_ms,
        .steer_yield_immediate = ctx.steer_yield_immediate,
    };
    const start_res: anyerror!managed_execution.PreparedSnapshot = if (ctx.defer_wait and input.yield_time_ms > 0 and ctx.pending_call_sink != null) blk: {
        const deferred = runtime.startCapturedDeferred(ctx.allocator, &start_input) catch |err| break :blk err;
        if (deferred != .pending) break :blk deferred.existing;
        var run = deferred.pending;
        errdefer runtime.cancelUnpublished(run.execution_id);
        const bridge: ?*anyopaque = if (comptime mcp_call_bridge.supported) (if (bridge_registration) |reg| @ptrCast(reg) else null) else null;
        try stashPendingCall(&ctx, runtime, &run, reason_line, bridge);
        bridge_handed_off = true;
        return .{ .success = &.{} };
    } else runtime.startCaptured(ctx.allocator, start_input);
    var prepared = start_res catch |err| {
        if (err == error.Cancelled and ctx.cancel_flag != null and ctx.cancel_flag.?.load(.seq_cst)) return error.Cancelled;
        return runtimeFailure(ctx, err);
    };
    defer prepared.deinit(ctx.allocator);
    return completePreparedRun(&ctx, request_arena, runtime, execution_id, input.yield_time_ms, reason_line, &prepared);
}

/// Whether fx's own timeout ended the command (the snapshot's error is `TimeoutExpired`).
fn timedOutByHost(snapshot: managed_execution.Snapshot) bool {
    const name = snapshot.error_name orelse return false;
    return std.mem.eql(u8, name, "TimeoutExpired");
}

/// The host's line for a placed command's own end: N7 for its timeout, N6 for a force stop.
fn hostNoteLine(alloc: Allocator, note: managed_execution.HostNote) Allocator.Error![]u8 {
    return switch (note) {
        .timed_out => |ms| sandbox_runner.timeoutLine(alloc, ms),
        .force_stopped => sandbox_runner.forceStopLine(alloc),
    };
}

/// Tells the bridge when a command that can use `fx mcp call` ends, so its
/// token ends with it rather than with the shell call that started it.
fn bridgeEndNotice(registration: *const mcp_call_bridge.Registration) managed_execution.EndNotice {
    return .{ .id = mcp_call_bridge.commandId(registration), .notify = mcp_call_bridge.commandEnded };
}

/// Whether a command placed at `placement` can reach the bridge. Its socket
/// is a path on this machine, so only a local command is registered. A remote
/// or isolated one gets no access, and loses any it would inherit
/// (`child_env.bridge_names`). A tty run is always local.
fn bridgeServes(placement: command_environment.Placement) bool {
    return placement == .local;
}

test "only a command that runs on this machine reaches the fx mcp call bridge" {
    try std.testing.expect(bridgeServes(.local));
    try std.testing.expect(!bridgeServes(.isolated));
    try std.testing.expect(!bridgeServes(.remote));
}

/// Registers the command this `run` is about to start, captured or in a
/// terminal: while it runs, it can reach the session's MCP tools with
/// `fx mcp call`, as this agent at the moment of each call
/// (`src/core/tool_bridge/bridge.zig`), whether or not a shell call follows it,
/// and `fx session info` tells it the chat and agent it runs for. While
/// this call or a later `interact` follows it, their rows show here. Null
/// where the bridge does not exist, for an agent with none, or when the
/// bridge refuses; the command then runs without it. The caller must
/// `unfollow` the registration when it returns.
fn registerWithBridge(ctx: tool_dispatch.DispatchContext) ?*mcp_call_bridge.Registration {
    if (comptime !mcp_call_bridge.supported) return null;
    const agent = ctx.mcp_call_agent orelse return null;
    return mcp_call_bridge.registerForBuild(experiment_build.included, agent, ctx.mcp_call_row, ctx.mcp_call_root_user_intent_context, .{
        .chat = ctx.program_identity.session_id,
        .agent = ctx.program_identity.agent,
        .workspace_root = if (ctx.workspace_root.len > 0) ctx.workspace_root else null,
        .fx_version = fx_version,
        .mcp_tools = ctx.mcp_call_capability != null,
    }) catch |err| {
        debug_trace.logf("mcp-call", "shell call not registered with the bridge err={t}", .{err});
        return null;
    };
}

/// The names a registered command's access goes under: `FX_SOCKET` and
/// `FX_TOKEN` too while the `child_cooperation` experiment is on, as the
/// command's other names of where it runs (`child_env.givenBridgeNames`).
fn bridgeTell() child_env.Tell {
    return .{ .identity = experiments.on(.child_cooperation) };
}

/// The bridge's variables for a terminal's shell (`StartRequest.environment`),
/// written into `buffer`. Valid while `registration` is.
fn terminalBridgeVariables(
    registration: *const mcp_call_bridge.Registration,
    buffer: *[child_env.bridge_variable_names.len]terminal_contracts.EnvironmentVariable,
) []const terminal_contracts.EnvironmentVariable {
    const variables = registration.environment(bridgeTell());
    for (variables, buffer[0..variables.len]) |variable, *target| target.* = .{ .name = variable.name, .value = variable.value };
    return buffer[0..variables.len];
}

fn terminalEndNotice(registration: *const mcp_call_bridge.Registration) terminal_contracts.EndNotice {
    return .{ .id = mcp_call_bridge.commandId(registration), .notify = mcp_call_bridge.commandEnded };
}

/// Ends the `fx mcp call` access of terminal `session_id`'s command at once, as
/// a stop of it asks, also when the stop cannot signal the terminal, such as
/// when its shell is already gone. Only a caller that holds the terminal's
/// authority revokes it.
fn revokeTerminalBridgeAccess(ctx: tool_dispatch.DispatchContext, session_id: []const u8) void {
    var claim = reloadTerminalAuthority(ctx, session_id) catch |err| {
        // The stop's own terminal call reports the refusal; nothing is revoked.
        debug_trace.logf("mcp-call", "a terminal stop revokes no bridge access: no authority session={s} err={t}", .{ session_id, err });
        return;
    };
    claim.deinit();
    if (ctx.terminal_client) |client| client.sendEndNoticeNow(session_id);
}

/// Makes this shell call follow the command `id` names, when it has one, so
/// the rows of the command's `fx mcp call` requests show in its group while
/// it waits. The caller must `unfollow` what this returns.
fn followCommand(ctx: tool_dispatch.DispatchContext, id: ?u64) ?*mcp_call_bridge.Registration {
    if (comptime !mcp_call_bridge.supported) return null;
    const agent = ctx.mcp_call_agent orelse return null;
    return mcp_call_bridge.follow(id orelse return null, agent.id, ctx.mcp_call_row);
}

const steering_notice = "New steering arrived, so this call returned while the command keeps running. " ++
    "Read the steering first. The session stays yours: use interact with this session_id to follow it, or stop to end it.";

fn steerYieldRequested(ctx: tool_dispatch.DispatchContext) bool {
    const grace_ms = if (ctx.steer_yield_immediate) 0 else managed_execution.steerYieldGraceMs();
    const now_ms = io_mod.awakeMilliTimestamp();
    return managed_execution.steerYieldDue(ctx.tool_yield_flag, ctx.mail_yield_since_ms, now_ms -| grace_ms, now_ms, grace_ms);
}

/// Records a non-monitor `run` started in this turn that returned running after
/// waiting on a nonzero `yield_time_ms` (without steering asking it to yield),
/// so a cancel of a subagent turn can stop it alongside steering-detached runs.
fn noteTimeoutYield(
    ctx: tool_dispatch.DispatchContext,
    runtime: *managed_execution.Runtime,
    snapshot: managed_execution.Snapshot,
    yield_time_ms: u32,
) void {
    if (yield_time_ms == 0 or snapshot.state != .running) return;
    if (ctx.monitor_output != null or steerYieldRequested(ctx)) return;
    if (ctx.output_chunk_lifecycle_id) |lifecycle_id| {
        runtime.markTimeoutYielded(snapshot.execution_id, lifecycle_id.turn_id);
    }
}

/// A call that asked to return at once (`yield_time_ms` 0) never waited, so
/// steering did not move its command to the background: its result gets no
/// steering notice, and a cancel of the turn leaves the command running.
fn withoutSteeringYield(ctx: tool_dispatch.DispatchContext, yield_time_ms: u32) tool_dispatch.DispatchContext {
    var result = ctx;
    if (yield_time_ms == 0) result.tool_yield_flag = null;
    if (yield_time_ms == 0) result.mail_yield_since_ms = null;
    return result;
}

/// The wait a `run` gets on this host. ACP steering does not end a running
/// command's wait (it never raises `tool_yield_flag`), so on `fx acp` a
/// run keeps the 30 s cap that bounds how long a steer waits behind it.
/// The terminal ends the wait when the user steers, and `fx ask` has no
/// steering, so both keep the longer wait.
fn runYieldTimeFor(role: terminal_contracts.TransportRole, requested_ms: u32) u32 {
    return switch (role) {
        .acp => @min(requested_ms, managed_contract.max_yield_time_ms),
        .interactive, .headless => requested_ms,
    };
}

/// Applies the solo captured non-TTY `run` yield floor (`yield_time_ms > 0`)
/// and transport ceiling. Leaves `yield_time_ms == 0`, TTY runs, and calls
/// followed by another ready call in the same batch at their requested wait.
fn runInputFor(ctx: tool_dispatch.DispatchContext, input: Input) Input {
    var result = input;
    const requested_ms = if (!input.tty and input.yield_time_ms > 0 and !ctx.has_trailing_ready_call)
        @max(input.yield_time_ms, managed_contract.min_captured_run_yield_time_ms)
    else
        input.yield_time_ms;
    result.yield_time_ms = clampYield(runYieldTimeFor(ctx.terminal_transport_role, requested_ms), ctx.max_wait_ms);
    if (if (comptime has_run_in_background) input.run_in_background else false) result.yield_time_ms = 0;
    return result;
}

/// Stops detached commands from `turn_id` asynchronously without shutting down
/// `managed_executions`, the way the `stop` action does: gracefully first, then
/// by force if the command still runs. When `include_timeout_yielded` is true
/// (used for subagent turns), nonzero-`yield_time_ms` commands started in
/// `turn_id` that timed out into the background are stopped in the same job
/// alongside steering-detached commands. Commands the model left in the
/// background itself and those of other turns keep running. `ctx` must not
/// carry the cancelled turn's cancel flag, or the stop itself would be
/// cancelled.
///
/// The stops run in the background, as tasks of the command runtime's
/// background group (`managed_execution.Runtime.startBackground`), so the
/// call returns at once and the agent takes its next prompt while they run.
/// The last task to finish writes the "stops done" trace line. Shutdown of
/// the runtime awaits the tasks, so an agent or instance close still stops
/// every command. Process exit also cancels them, since it closes every
/// terminal next, and each stop it cuts short is logged as dropped. When a
/// close already began, or no thread can take a task, the stops run on the
/// caller, up to `max_parallel_detached_stops` at once, before it returns.
///
/// Up to `max_parallel_detached_stops` stops run at once, so the 2 s waits
/// of stubborn tty commands overlap. Their graceful closes do not: the
/// terminal client runs every write, resize, signal and close in one
/// admission order, so each tty command that ignores SIGTERM still adds its
/// 800 ms close, and each further group of `max_parallel_detached_stops`
/// adds another 2 s wait. A stop the busy terminal client refuses runs
/// again (`max_busy_terminal_attempts`), which can add up to about 3.1 s
/// for each command; process exit ends those waits at once.
pub fn stopDetachedForTurn(
    ctx: tool_dispatch.DispatchContext,
    turn_id: u64,
    include_timeout_yielded: bool,
) Allocator.Error!void {
    const runtime = ctx.managed_executions orelse return;
    const job = try DetachedStopJob.create(ctx, runtime, turn_id, include_timeout_yielded);
    if (job.ids.len == 0) {
        job.finish();
        return;
    }
    const tasks = @min(job.ids.len, max_parallel_detached_stops);
    job.tasks.store(tasks, .release);
    var started: usize = 0;
    const refused = while (started < tasks) : (started += 1) {
        runtime.startBackground(DetachedStopJob.run, .{job}) catch |err| break err;
    } else return;
    // The tasks that started take every command left in the queue; the
    // ones that did not start never run, so they give up their share.
    debug_trace.logf(
        "shell",
        "steering-detached command stops started turn_id={d} tasks={d} of={d} err={t}",
        .{ turn_id, started, tasks, refused },
    );
    if (started > 0) {
        if (job.tasks.fetchSub(tasks - started, .acq_rel) == tasks - started) job.finish();
        return;
    }
    // No task started. Only process exit, which closes the terminals
    // itself, drops the commands.
    if (runtime.backgroundCancelled()) {
        job.tasks.store(1, .release);
        job.dropAll();
        return;
    }
    // After an agent or instance close began, or when no thread can take a
    // task, the stops still run, on the caller: the close does not end the
    // commands. Up to `max_parallel_detached_stops` run at once, as tasks of
    // a group this call awaits, so the close takes no longer than the stops
    // of one group. The last task frees the job.
    const io = io_mod.getIo();
    var group: std.Io.Group = .init;
    for (0..tasks) |_| group.async(io, DetachedStopJob.run, .{job});
    group.await(io) catch |err| debug_trace.logf(
        "shell",
        "steering-detached command stops awaited on the caller turn_id={d} err={t}",
        .{ turn_id, err },
    );
}

/// Each running stop holds one terminal client request at a time. The
/// client runs at most 32 requests at once for all agents and refuses the
/// rest, so one cancel uses at most this many and leaves room for the others.
const max_parallel_detached_stops = 8;

/// The commands of one `stopDetachedForTurn` and what their stops need
/// after the call that took them returns. The call's context borrows the
/// turn's state, so the job keeps its own copies: of the strings, and of
/// the session's side-file capability. The command runtime and the terminal
/// client outlive it, since the runtime's shutdown awaits its tasks before
/// either is torn down. Its tasks take the commands one by one, in list
/// order, and the last task to finish frees it.
const DetachedStopJob = struct {
    alloc: Allocator,
    runtime: *managed_execution.Runtime,
    /// The context of each stop, with `allocator` replaced per stop.
    ctx: tool_dispatch.DispatchContext,
    capability: ?session_child_store.SessionChildCapability,
    ids: [][]u8,
    turn_id: u64,
    next: std.atomic.Value(usize) = .init(0),
    /// Tasks that still run.
    tasks: std.atomic.Value(usize) = .init(0),

    fn create(
        source: tool_dispatch.DispatchContext,
        runtime: *managed_execution.Runtime,
        turn_id: u64,
        include_timeout_yielded: bool,
    ) Allocator.Error!*DetachedStopJob {
        // Thread-safe, unlike the caller's allocator, which may be an arena
        // that only its own thread may use.
        const alloc = source.lifecycle_allocator;
        const job = try alloc.create(DetachedStopJob);
        errdefer alloc.destroy(job);
        job.* = .{
            .alloc = alloc,
            .runtime = runtime,
            .ctx = .{
                .allocator = alloc,
                .lifecycle_allocator = alloc,
                .scratch_allocator = source.scratch_allocator,
                .managed_executions = runtime,
                .ephemeral_command_replay = runtime.replayStore(),
                .terminal_client = source.terminal_client,
                .terminal_transport_role = source.terminal_transport_role,
                .max_command_output_bytes = source.max_command_output_bytes,
                .max_tool_result_bytes = source.max_tool_result_bytes,
                // Process exit sets it, which ends the stops' terminal
                // requests.
                .cancel_flag = runtime.backgroundCancelFlag(),
            },
            .capability = null,
            .ids = &.{},
            .turn_id = turn_id,
        };
        errdefer job.freeCopies();
        job.ctx.workspace_root = try alloc.dupe(u8, source.workspace_root);
        if (source.terminal_owner_session_id) |id| job.ctx.terminal_owner_session_id = try alloc.dupe(u8, id);
        if (source.session_child_capability) |capability| {
            job.capability = capability.duplicate(alloc) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // Without it, a tty stop is refused and logged.
                else => blk: {
                    debug_trace.logf(
                        "shell",
                        "steering-detached command stops lost the session capability turn_id={d} err={t}",
                        .{ turn_id, err },
                    );
                    break :blk null;
                },
            };
            if (job.capability) |*owned| job.ctx.session_child_capability = owned;
        }
        job.ids = try runtime.takeDetached(alloc, turn_id, include_timeout_yielded);
        return job;
    }

    fn freeCopies(self: *DetachedStopJob) void {
        for (self.ids) |id| self.alloc.free(id);
        self.alloc.free(self.ids);
        if (self.capability) |*capability| capability.deinit();
        if (self.ctx.terminal_owner_session_id) |id| self.alloc.free(@constCast(id));
        self.alloc.free(@constCast(self.ctx.workspace_root));
    }

    /// Writes the done trace line and frees the job.
    fn finish(self: *DetachedStopJob) void {
        debug_trace.logf(
            "shell",
            "steering-detached command stops done turn_id={d} count={d}",
            .{ self.turn_id, self.ids.len },
        );
        self.freeCopies();
        self.alloc.destroy(self);
    }

    /// Stops the next commands until none is left, then leaves the job,
    /// which the last task frees. Each stop gets its own arena. After
    /// process exit begins, each command left is logged as dropped: exit
    /// closes its terminal itself.
    fn run(self: *DetachedStopJob) void {
        while (true) {
            const index = self.next.fetchAdd(1, .monotonic);
            if (index >= self.ids.len) break;
            const session_id = self.ids[index];
            if (self.runtime.backgroundCancelled()) {
                logDroppedStop(session_id, self.turn_id, "runtime_stopping");
                continue;
            }
            var arena = std.heap.ArenaAllocator.init(self.alloc);
            defer arena.deinit();
            var ctx = self.ctx;
            ctx.allocator = arena.allocator();
            stopOneSteeringDetached(ctx, session_id, self.turn_id) catch |err| {
                logDroppedStop(session_id, self.turn_id, @errorName(err));
            };
        }
        if (self.tasks.fetchSub(1, .acq_rel) == 1) self.finish();
    }

    /// Logs every command as dropped and frees the job, for a process exit
    /// that began before any task started.
    fn dropAll(self: *DetachedStopJob) void {
        for (self.ids) |session_id| logDroppedStop(session_id, self.turn_id, "runtime_stopping");
        self.finish();
    }
};

/// The trace line for a steered command that fx leaves running: its forced
/// stop gave up, or process exit cut its stop short or came before it ran.
/// The cancel's own failure in `finalization.zig` is the only other writer
/// of `dropped=background_command_stop`.
fn logDroppedStop(session_id: []const u8, turn_id: u64, reason: []const u8) void {
    debug_trace.logf(
        "shell",
        "steering-detached command stop failed session_id={s} turn_id={d} err={s} dropped=background_command_stop",
        .{ session_id, turn_id, reason },
    );
}

/// Stops `session_id`, a command steering moved to the background in turn
/// `turn_id`: gracefully, then by force if it still runs.
fn stopOneSteeringDetached(
    ctx: tool_dispatch.DispatchContext,
    session_id: []const u8,
    turn_id: u64,
) Allocator.Error!void {
    debug_trace.logf(
        "shell",
        "stopping steering-detached command session_id={s} turn_id={d} reason=turn_cancelled",
        .{ session_id, turn_id },
    );
    var cause: DetachedStopCause = .{};
    switch (try stopDetachedOnce(ctx, session_id, false, &cause)) {
        .ended => return,
        .not_ended => debug_trace.logf(
            "shell",
            "graceful stop did not end steering-detached command session_id={s} turn_id={d} failure={s} next=force",
            .{ session_id, turn_id, cause.text() },
        ),
        .refused => debug_trace.logf(
            "shell",
            "graceful stop of steering-detached command never ran session_id={s} turn_id={d} reason={s} next=force",
            .{ session_id, turn_id, cause.text() },
        ),
    }
    cause = .{};
    // Process exit cancels the stop's terminal requests and its retry
    // waits, and then closes the terminal itself.
    switch (try stopDetachedOnce(ctx, session_id, true, &cause)) {
        .ended => {},
        .not_ended => if (exitBegan(ctx)) logDroppedStop(session_id, turn_id, "runtime_stopping") else debug_trace.logf(
            "shell",
            "steering-detached command stop failed session_id={s} turn_id={d} failure={s}",
            .{ session_id, turn_id, cause.text() },
        ),
        // The busy client kept refusing the forced stop, or exit cut it short.
        .refused => logDroppedStop(session_id, turn_id, cause.text()),
    }
}

/// What one `stopDetachedOnce` did: the command ended, the stop ran and
/// left it running or failed, or the busy terminal client refused every run.
const DetachedStopOutcome = enum { ended, not_ended, refused };

/// Why a stop did not end its command: the failure code or error name, or
/// `none` when the stop gave no reason.
const DetachedStopCause = struct {
    buffer: [64]u8 = undefined,
    len: usize = 0,

    fn set(self: *DetachedStopCause, reason: []const u8) void {
        self.len = @min(reason.len, self.buffer.len);
        @memcpy(self.buffer[0..self.len], reason[0..self.len]);
    }

    fn text(self: *const DetachedStopCause) []const u8 {
        return if (self.len == 0) "none" else self.buffer[0..self.len];
    }
};

/// How many times a terminal request at a turn's end, such as a
/// steering-detached stop or a lease release, runs while the terminal
/// client refuses it as busy, and the first wait between two runs, which
/// doubles each time: 50, 100, 200, 400 and 800 ms, about 1.5 s for one
/// request. A command whose graceful and forced stops are both refused
/// every time takes about 3.1 s.
const max_busy_terminal_attempts = 6;
const busy_terminal_first_backoff_ms = 50;

/// Whether process exit began for the command runtime of `ctx`. Exit
/// closes every terminal itself, so work for one is dropped then.
fn exitBegan(ctx: tool_dispatch.DispatchContext) bool {
    const runtime = ctx.managed_executions orelse return false;
    return runtime.backgroundCancelled();
}

/// How often a retry wait checks whether process exit began.
const busy_wait_exit_check_ms = 10;

/// The wait before run `attempt` + 1 of a request the busy client refused
/// on run `attempt`, or null when that was the last run.
fn busyRetryDelayMs(attempt: usize) ?u64 {
    if (attempt >= max_busy_terminal_attempts) return null;
    return @as(u64, busy_terminal_first_backoff_ms) << @intCast(attempt - 1);
}

/// Test builds: the retry-wait sleeps that began after process exit had
/// begun. A wait checks for exit before each sleep, so at most one begins
/// after it: the one whose check came just before exit began.
var test_busy_sleeps_after_exit = std.atomic.Value(usize).init(0);

/// Test builds: one-shot signal fired after `retryWhileBusy` logs a busy
/// refusal and before `waitBusyBackoff` runs. When `hold` is true, the retry
/// waits on `test_busy_proceed` until the test frees the terminal client.
var test_busy_refusal_armed = std.atomic.Value(bool).init(false);
var test_busy_refusal_hold = std.atomic.Value(bool).init(false);
var test_busy_refused: std.Io.Event = .unset;
var test_busy_proceed: std.Io.Event = .unset;

fn notifyBusyRefusalForTest() void {
    if (!test_busy_refusal_armed.swap(false, .acq_rel)) return;
    const io = io_mod.getIo();
    const hold = test_busy_refusal_hold.load(.acquire);
    test_busy_refused.set(io);
    if (hold) _ = testing_event.setInTime(&test_busy_proceed);
}

/// Waits `delay_ms` before a refused request runs again. Returns false, at
/// once, when process exit begins before or during the wait, so exit never
/// waits out a retry.
fn waitBusyBackoff(ctx: tool_dispatch.DispatchContext, delay_ms: u64) bool {
    const deadline_ms = io_mod.milliTimestamp() + @as(i64, @intCast(delay_ms));
    while (true) {
        if (exitBegan(ctx)) return false;
        const left_ms = deadline_ms - io_mod.milliTimestamp();
        if (left_ms <= 0) return true;
        if (builtin.is_test and exitBegan(ctx)) _ = test_busy_sleeps_after_exit.fetchAdd(1, .monotonic);
        io_mod.sleep(@as(u64, @intCast(@min(left_ms, busy_wait_exit_check_ms))) * std.time.ns_per_ms);
    }
}

/// Why `retryWhileBusy` stopped running a request.
const BusyGiveUp = enum { terminal_busy, runtime_stopping };

/// How a request that `retryWhileBusy` runs shows in its trace lines.
const BusyRequest = struct {
    /// What the request does, such as "terminal lease release".
    what: []const u8,
    session_id: []const u8,
    /// Shown as `force=` for a stop.
    force: ?bool = null,
    /// The `dropped=` tag of the give-up line, when giving up drops the work.
    dropped: ?[]const u8 = null,

    fn forceText(self: BusyRequest) []const u8 {
        const force = self.force orelse return "";
        return if (force) " force=true" else " force=false";
    }

    fn droppedText(self: BusyRequest, buffer: *[64]u8) []const u8 {
        const tag = self.dropped orelse return "";
        return std.mem.print(buffer, " dropped={s}", .{tag}) catch "";
    }
};

/// Runs `runner.attempt()` until it returns a result, and again after each
/// busy refusal (null) with the waits of `busyRetryDelayMs`. Returns the
/// result, or why it gave up: the client stayed busy for every run, or
/// process exit began during a wait. Writes the refused and give-up trace
/// lines; `runner` writes its own.
fn retryWhileBusy(
    comptime Result: type,
    ctx: tool_dispatch.DispatchContext,
    request: BusyRequest,
    runner: anytype,
) !union(enum) { done: Result, gave_up: BusyGiveUp } {
    var attempt: usize = 1;
    while (true) : (attempt += 1) {
        if (try runner.attempt()) |result| return .{ .done = result };
        const give_up: BusyGiveUp = give_up: {
            const delay_ms = busyRetryDelayMs(attempt) orelse break :give_up .terminal_busy;
            debug_trace.logf(
                "shell",
                "{s} refused session_id={s}{s} attempt={d} reason=terminal_busy retry_in_ms={d}",
                .{ request.what, request.session_id, request.forceText(), attempt, delay_ms },
            );
            if (comptime builtin.is_test) notifyBusyRefusalForTest();
            if (waitBusyBackoff(ctx, delay_ms)) continue;
            break :give_up .runtime_stopping;
        };
        var dropped_buffer: [64]u8 = undefined;
        debug_trace.logf(
            "shell",
            "{s} gave up session_id={s}{s} attempts={d} reason={s}{s}",
            .{ request.what, request.session_id, request.forceText(), attempt, @tagName(give_up), request.droppedText(&dropped_buffer) },
        );
        return .{ .gave_up = give_up };
    }
}

/// Runs the `stop` action on `session_id` and reports what it did. The
/// terminal client runs at most 32 requests for all agents and refuses the
/// rest with a retryable failure; such a stop runs again after a short
/// wait, up to `max_busy_terminal_attempts` times, so a busy client does
/// not leave the command running after the cancel. When the command does
/// not end, `cause` says why.
fn stopDetachedOnce(
    ctx: tool_dispatch.DispatchContext,
    session_id: []const u8,
    force: bool,
    cause: *DetachedStopCause,
) Allocator.Error!DetachedStopOutcome {
    var runner: DetachedStopRun = .{ .ctx = ctx, .session_id = session_id, .force = force, .cause = cause };
    const request: BusyRequest = .{ .what = "steering-detached command stop", .session_id = session_id, .force = force };
    return switch (try retryWhileBusy(DetachedStopOutcome, ctx, request, &runner)) {
        .done => |outcome| outcome,
        .gave_up => |give_up| refused: {
            cause.set(@tagName(give_up));
            break :refused .refused;
        },
    };
}

/// One run of a steered command's `stop` for `stopDetachedOnce`.
const DetachedStopRun = struct {
    ctx: tool_dispatch.DispatchContext,
    session_id: []const u8,
    force: bool,
    cause: *DetachedStopCause,

    /// What the stop did, or null when the busy client refused it.
    fn attempt(self: *DetachedStopRun) Allocator.Error!?DetachedStopOutcome {
        const force_name = if (self.force) "true" else "false";
        const result = callStop(self.ctx, .{
            .action = .stop,
            .session_id = self.session_id,
            .force = self.force,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                debug_trace.logf(
                    "shell",
                    "steering-detached command stop errored session_id={s} force={s} err={t}",
                    .{ self.session_id, force_name, err },
                );
                self.cause.set(@errorName(err));
                return .not_ended;
            },
        };
        defer result.deinit(self.ctx.allocator);
        if (result == .success) {
            debug_trace.logf(
                "shell",
                "stopped steering-detached command session_id={s} force={s} ended=true",
                .{ self.session_id, force_name },
            );
            return .ended;
        }
        var code_buffer: [64]u8 = undefined;
        const failure = try stopFailure(self.ctx.allocator, result, &code_buffer);
        if (failure.busy) return null;
        debug_trace.logf(
            "shell",
            "stopped steering-detached command session_id={s} force={s} ended=false failure={s}",
            .{ self.session_id, force_name, failure.code },
        );
        self.cause.set(failure.code);
        return .not_ended;
    }
};

/// What a failed stop says about itself: its error code, or "none", and
/// whether the terminal client refused it because it was busy, which is the
/// only failure a stop runs again for. A cloned terminal failure
/// (`{"failure":{...}}`) is busy when `StructuredError.isBusyRefusal` says
/// so. A shell failure (`{"error":{...}}`) is busy when it is the
/// retryable `TerminalCapacityExceeded`, which the tty observer gives only
/// for such a refusal.
const StopFailure = struct { busy: bool, code: []const u8 };

/// `code_buffer` holds the returned code.
fn stopFailure(alloc: Allocator, result: tool_dispatch.ToolResult, code_buffer: *[64]u8) Allocator.Error!StopFailure {
    const none: StopFailure = .{ .busy = false, .code = "none" };
    const body = switch (result) {
        .failure => |body| body,
        .success, .rich => return none,
    };
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return none,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return none;
    for ([_][]const u8{ "failure", "error" }) |key| {
        const inner = parsed.value.object.get(key) orelse continue;
        if (inner != .object) continue;
        const code_value = inner.object.get("code") orelse continue;
        if (code_value != .string or code_value.string.len > code_buffer.len) continue;
        const code = code_buffer[0..code_value.string.len];
        @memcpy(code, code_value.string);
        const retryable = if (inner.object.get("retryable")) |value| value == .bool and value.bool else false;
        const busy = if (std.mem.eql(u8, key, "failure")) busy: {
            const terminal_code = std.meta.stringToEnum(terminal_contracts.StructuredErrorCode, code) orelse break :busy false;
            const action_value = inner.object.get("action") orelse break :busy false;
            if (action_value != .string) break :busy false;
            const action = std.meta.stringToEnum(terminal_contracts.Action, action_value.string) orelse break :busy false;
            const failure: terminal_contracts.StructuredError = .{ .action = action, .code = terminal_code, .retryable = retryable };
            break :busy failure.isBusyRefusal();
        } else retryable and std.mem.eql(u8, code, @errorName(error.TerminalCapacityExceeded));
        return .{ .busy = busy, .code = code };
    }
    return none;
}

fn callInteract(
    ctx: tool_dispatch.DispatchContext,
    input: Input,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const runtime = ctx.managed_executions orelse return unavailable(ctx);
    const session_id = input.session_id orelse return unavailable(ctx);
    if (try refuseMonitor(ctx, session_id)) |refusal| return refusal;
    switch (ensureOwnedTtyIndexed(ctx, runtime, session_id) catch |err|
        return runtimeFailure(ctx, err)) {
        .indexed => {},
        .ended_with_owner => return terminalEndedWithOwner(ctx, session_id),
    }
    const chars = input.chars orelse "";
    if (runtime.isTombstone(session_id)) {
        if (chars.len != 0) return runtimeFailure(ctx, error.ExecutionTerminal);
        if (runtime.retainedTerminalSnapshot(ctx.allocator, session_id) catch |err|
            return runtimeFailure(ctx, err)) |retained|
        {
            var prepared = retained;
            defer prepared.deinit(ctx.allocator);
            return finishPrepared(ctx, runtime, &prepared, .command);
        }
    }
    const backend = runtime.backendFor(session_id);
    if (backend == .tty) {
        return callTtyInteract(ctx, input, clampYield(effective_interact_yield_time(.tty, chars.len != 0, input.yield_time_ms), ctx.max_wait_ms));
    }
    if (chars.len != 0) return runtimeFailure(ctx, error.InvalidBackend);
    const yield_time_ms = clampYield(effective_interact_yield_time(.captured, false, input.yield_time_ms), ctx.max_wait_ms);
    if (backend == .captured and yield_time_ms > input.yield_time_ms) {
        debug_trace.logf(
            "shell",
            "shell interact yield floored requested_ms={d} effective_ms={d}",
            .{ input.yield_time_ms, yield_time_ms },
        );
    }
    // While this call waits, the rows of the command's `fx mcp call` requests
    // show in its group. They run whether or not it follows the command.
    var follower_handed_off = false;
    const follower = followCommand(ctx, runtime.endNoticeId(session_id));
    defer if (comptime mcp_call_bridge.supported) if (!follower_handed_off) if (follower) |registration| mcp_call_bridge.unfollow(registration);
    if (ctx.defer_wait and yield_time_ms > 0 and ctx.pending_call_sink != null) {
        var run = runtime.beginWaitDeferred(session_id, yield_time_ms, ctx.steer_yield_immediate) catch |err| return runtimeFailure(ctx, err);
        errdefer runtime.cancelPendingWait(session_id, run.waiter_id);
        const bridge: ?*anyopaque = if (comptime mcp_call_bridge.supported) (if (follower) |reg| @ptrCast(reg) else null) else null;
        try stashPendingCall(&ctx, runtime, &run, null, bridge);
        follower_handed_off = true;
        return .{ .success = &.{} };
    }
    var prepared = runtime.waitOrYield(
        ctx.allocator,
        session_id,
        yield_time_ms,
        ctx.cancel_flag,
        ctx.tool_yield_flag,
        ctx.mail_yield_since_ms,
        ctx.steer_yield_immediate,
    ) catch |err| return runtimeFailure(ctx, err);
    defer prepared.deinit(ctx.allocator);
    return finishPrepared(withoutSteeringYield(ctx, yield_time_ms), runtime, &prepared, .command);
}

/// A monitor's command is the monitor tool's: a read or a stop here would take
/// its output or its end from the events that carry them.
fn refuseMonitor(ctx: tool_dispatch.DispatchContext, session_id: []const u8) Allocator.Error!?tool_dispatch.ToolResult {
    if (comptime !experiment_build.included) return null;
    const registry = ctx.monitors orelse return null;
    const monitor_id = (try registry.monitorIdForExecution(ctx.allocator, session_id)) orelse return null;
    defer ctx.allocator.free(monitor_id);
    return .{ .failure = try ctx.allocator.print(
        "{f} is a monitor ({s}). Its output arrives as messages, and everything it printed is in the file each message names. Use the monitor tool with action=stop and id={s} to end it.",
        .{ text_utils.terminalSafe(session_id), monitor_id, monitor_id },
    ) };
}

fn callStop(
    ctx: tool_dispatch.DispatchContext,
    input: Input,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const runtime = ctx.managed_executions orelse return unavailable(ctx);
    const session_id = input.session_id orelse return unavailable(ctx);
    if (try refuseMonitor(ctx, session_id)) |refusal| return refusal;
    switch (ensureOwnedTtyIndexed(ctx, runtime, session_id) catch |err|
        return runtimeFailure(ctx, err)) {
        .indexed => {},
        .ended_with_owner => return terminalEndedWithOwner(ctx, session_id),
    }
    if (runtime.isTombstone(session_id)) {
        if (runtime.retainedTerminalSnapshot(ctx.allocator, session_id) catch |err|
            return runtimeFailure(ctx, err)) |retained|
        {
            var prepared = retained;
            defer prepared.deinit(ctx.allocator);
            return finishPrepared(ctx, runtime, &prepared, .stop);
        }
    }
    if (runtime.backendFor(session_id) == .tty) {
        if (runtime.stateFor(session_id)) |state| {
            if (state != .running) {
                return finishTerminalTtyStop(ctx, runtime, session_id, state);
            }
        }
        refreshTtyExecution(ctx, runtime, session_id, "") catch |err|
            return runtimeFailure(ctx, err);
        if (runtime.stateFor(session_id)) |state| {
            if (state != .running) {
                return finishTerminalTtyStop(ctx, runtime, session_id, state);
            }
        }
        return callTtyStop(ctx, input);
    }
    var prepared = runtime.stop(
        ctx.allocator,
        session_id,
        input.force,
    ) catch |err| return runtimeFailure(ctx, err);
    defer prepared.deinit(ctx.allocator);
    return finishPrepared(ctx, runtime, &prepared, .stop);
}

const ParsedTerminalExecution = struct {
    result: terminal_contracts.OwnedResult,
    partial_write: terminal_action_executor.PartialWrite = .{},

    fn deinit(self: *ParsedTerminalExecution, alloc: Allocator) void {
        self.result.deinit(alloc);
        self.* = undefined;
    }
};

/// The refusal for a placement the policy gave a run that failed to place.
fn placementFailure(
    ctx: tool_dispatch.DispatchContext,
    err: tool_admission.PlaceError,
    refusal: sandbox_runner.Refusal,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    if (comptime !has_runner) return unavailable(ctx);
    const sandbox = ctx.sandbox_policy orelse return unavailable(ctx);
    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer mem_utils.deinit_arena_ref(&arena_state);
    const texts = try tool_admission.placeErrorText(arena_state.allocator(), sandbox, err, refusal, false);
    tool_admission.traceRefusal("placement", texts.model);
    if (texts.display) |plain| {
        tool_dispatch.recordFailureDisplayOutput(ctx, try ctx.allocator.dupe(u8, plain));
    }
    return .{ .failure = try ctx.allocator.dupe(u8, texts.model) };
}

/// Where a shell run starts. `placed` is the only way to start one: a refusal
/// starts nothing.
const RunStart = union(enum) {
    placed: tool_admission.ApprovedPlacement,
    refused: tool_dispatch.ToolResult,
};

/// Decides where a shell run starts. A built-in remote run first sets up remote
/// (R4 to R5, U1 to U11). Then the placement that admission approved is checked
/// against the policy now. A remote run with no launch never starts (spec R1).
fn placeRunStart(
    ctx: tool_dispatch.DispatchContext,
    arena: std.mem.Allocator,
    fingerprint: command_admission.AdmissionFingerprint,
    command_ctx: command_admission.CommandContext,
    runner: ?sandbox_runner.Request,
) tool_dispatch.DispatchError!RunStart {
    if (try remoteSetupRefusal(ctx, arena, command_ctx.command, runner)) |text| {
        return .{ .refused = .{ .failure = try ctx.allocator.dupe(u8, text) } };
    }
    var refusal: sandbox_runner.Refusal = .{};
    const approved = tool_admission.placementAsApprovedWithReason(
        ctx.sandbox_policy,
        arena,
        ctx.workspace_root,
        fingerprint,
        command_ctx,
        true,
        runner,
        &refusal,
    ) catch |err| return .{ .refused = try placementFailure(ctx, err, refusal) };
    const placed = approved orelse {
        tool_admission.traceRefusal("placement_changed", tool_admission.placement_changed_refusal);
        return .{ .refused = .{ .failure = try ctx.allocator.dupe(u8, tool_admission.placement_changed_refusal) } };
    };
    if (tool_admission.launchlessRemote(placed.ctx)) {
        return .{ .refused = try placementFailure(ctx, error.SandboxRunnerNotPrepared, refusal) };
    }
    return .{ .placed = placed };
}

const SetupIntentLoad = union(enum) {
    ok: sandbox_runner.SetupIntent,
    refused: model_context_encoding.ModelAndDisplay,
};

fn loadSetupIntent(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    fx_home: []const u8,
    workspace_root: []const u8,
) std.mem.Allocator.Error!SetupIntentLoad {
    const canonical_root = io_mod.realpathAlloc(arena, workspace_root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => workspace_root,
    };
    const settings_path = try std.Io.Dir.path.join(arena, &.{ fx_home, "settings.json" });
    var settings = config_runtime.loadProfileSettingsFromFxHome(gpa, fx_home, canonical_root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .refused = try sandbox_runner.settingsErrorText(arena, settings_path, err) },
    };
    defer settings.deinit(gpa);
    return .{ .ok = .{
        .team = if (settings.sandbox_team) |team| try arena.dupe(u8, team) else null,
        .project = if (settings.sandbox_project) |project| try arena.dupe(u8, project) else null,
    } };
}

/// Runs remote setup for a built-in remote run (R4 to R5, U1 to U11). Returns
/// the refusal text, or null when the run may go on. A canceled setup gives
/// error.Cancelled. The session, turn and responder come from the tool context,
/// and a sub-agent call has no session key and no setup (U2).
fn remoteSetupRefusal(
    ctx: tool_dispatch.DispatchContext,
    arena: std.mem.Allocator,
    command: []const u8,
    runner: ?sandbox_runner.Request,
) tool_dispatch.DispatchError!?[]const u8 {
    if (comptime !has_runner) return null;
    const policy = ctx.sandbox_policy orelse return null;
    if (!policy.needsVercelDestination(ctx.workspace_root, command, runner)) return null;
    const intent = switch (try loadSetupIntent(ctx.allocator, arena, policy.fx_home, ctx.workspace_root)) {
        .ok => |found| found,
        .refused => |texts| return try recordSetupRefusal(ctx, texts),
    };
    var no_cancel = std.atomic.Value(bool).init(false);
    const setup_call = sandbox_runner.remoteCall(
        arena,
        ctx.workspace_root,
        intent,
        ctx.remote_setup.allowed,
        ctx.remote_setup.session_key,
        ctx.remote_setup.turn_id,
        ctx.mcp_input_responder,
        ctx.cancel_flag orelse &no_cancel,
    );
    const refusal = switch (try policy.ensureRemote(setup_call)) {
        .ready => return null,
        .canceled => return error.Cancelled,
        .hung_up => return error.TerminalHungUp,
        .refused => |texts| texts,
    };
    return try recordSetupRefusal(ctx, refusal);
}

/// Traces a remote setup refusal and records its display text for the person.
/// Returns the model text, which the run's failure carries.
fn recordSetupRefusal(
    ctx: tool_dispatch.DispatchContext,
    texts: model_context_encoding.ModelAndDisplay,
) tool_dispatch.DispatchError![]const u8 {
    tool_admission.traceRefusal("remote_setup", texts.model);
    if (texts.display) |plain| {
        tool_dispatch.recordFailureDisplayOutput(ctx, try ctx.allocator.dupe(u8, plain));
    }
    return texts.model;
}

/// Refuses a tty run that the sandbox rules place in a sandbox, and every run
/// while the sandbox config is invalid, before anything starts.
fn sandboxRefusal(
    ctx: tool_dispatch.DispatchContext,
    command: []const u8,
) tool_dispatch.DispatchError!?tool_dispatch.ToolResult {
    if (comptime !has_runner) return null;
    const sandbox = ctx.sandbox_policy orelse return null;
    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer mem_utils.deinit_arena_ref(&arena_state);
    const refusal = (try tool_admission.shellRunRefusalTexts(
        arena_state.allocator(),
        sandbox,
        ctx.workspace_root,
        command,
        .{ .tty = true },
        true,
    )) orelse return null;
    tool_admission.traceRefusal("sandbox", refusal.display orelse refusal.model);
    if (refusal.display) |plain| {
        tool_dispatch.recordFailureDisplayOutput(ctx, try ctx.allocator.dupe(u8, plain));
    }
    return .{ .failure = try ctx.allocator.dupe(u8, refusal.model) };
}

fn callTtyRun(
    ctx: tool_dispatch.DispatchContext,
    input: Input,
    runner: ?sandbox_runner.Request,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    if (input.command) |command| {
        if (try sandboxRefusal(ctx, command)) |refusal| return refusal;
    }
    const runtime = ctx.managed_executions orelse return unavailable(ctx);
    if (ctx.session_child_capability == null) return unavailable(ctx);
    const durable_session_id = ctx.terminal_owner_session_id orelse return unavailable(ctx);
    const command = input.command orelse return unavailable(ctx);
    const cwd = resolveCwd(ctx.allocator, ctx, input.cwd, true) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return runtimeFailure(ctx, err);
    };
    defer ctx.allocator.free(@constCast(cwd));
    var shell_arena_state = std.heap.ArenaAllocator.init(ctx.allocator);
    defer mem_utils.deinit_arena_ref(&shell_arena_state);
    // Admission refused every non-local tty run before this point, so the
    // placement that gives the reason is local.
    var refusal: sandbox_runner.Refusal = .{};
    const placed = tool_admission.placeShellCommand(
        ctx.sandbox_policy,
        shell_arena_state.allocator(),
        ctx.workspace_root,
        command,
        true,
        runner,
        &refusal,
    ) catch |err| return placementFailure(ctx, err, refusal);
    const reason_line = if (comptime has_runner) try sandbox_runner.reasonLine(shell_arena_state.allocator(), placed.reason, @tagName(placed.placement)) else null;
    var login_shell_buffer: [4096]u8 = undefined;
    const configured = shell_resolver.configuredLoginShellInto(&login_shell_buffer);
    const shell = ttyShell(shell_arena_state.allocator(), input, configured) catch |err|
        return runtimeFailure(ctx, err);
    const environment = shell_resolver.environmentForShellSpec(
        shell_arena_state.allocator(),
        configured,
        shell,
    ) catch |err| return runtimeFailure(ctx, err);
    const tty_source = requireTtyShellAuthority(ctx, .{
        .command = command,
        .resolved_cwd = cwd,
        .target_os = builtin.target.os.tag,
        .environment = environment,
        .execution_mode = .tty,
    }) catch |err| return runtimeFailure(ctx, err);
    runtime.reserveTtyCapacity() catch |err| return runtimeFailure(ctx, err);
    var capacity_reserved = true;
    defer if (capacity_reserved) runtime.releaseTtyCapacity();
    var profile_user_buffer: [64]u8 = undefined;
    const profile_user = terminal_identity.profileUser(&profile_user_buffer) orelse
        return unavailable(ctx);
    var persistence = terminal_operation.prepareStartPersistence(ctx.allocator, .{
        .profile_user = profile_user,
        .durable_session_id = durable_session_id,
        .workspace_root = ctx.workspace_root,
        .cwd = cwd,
        .transport_role = ctx.terminal_transport_role,
        .backend = .native,
        .actor = .agent,
        .controls = .full(),
        .lifetime = .session,
    }) catch |err| return runtimeFailure(ctx, err);
    defer persistence.deinit();
    // With a steering yield flag, the start returns once the command runs
    // and a separate wait, which steering can end, waits for its exit.
    // Cancelling the start itself would end the command.
    const split_wait = ctx.tool_yield_flag != null and input.yield_time_ms != 0;
    // The terminal's command reaches the bridge as a captured one does; the
    // terminal, not this call, tells the bridge when it ends.
    const bridge_registration = registerWithBridge(ctx);
    defer if (comptime mcp_call_bridge.supported) if (bridge_registration) |registration| mcp_call_bridge.unfollow(registration);
    var end_notice_attached = false;
    defer if (comptime mcp_call_bridge.supported) if (bridge_registration) |registration| if (!end_notice_attached) mcp_call_bridge.commandEnded(mcp_call_bridge.commandId(registration));
    var tty_variables: [child_env.bridge_variable_names.len + 2]terminal_contracts.EnvironmentVariable = undefined;
    var tty_len: usize = if (bridge_registration) |registration| terminalBridgeVariables(registration, tty_variables[0..child_env.bridge_variable_names.len]).len else 0;
    if (tty_source == .auto_classifier and placed.placement == .local) {
        const merged = try child_env.mergeAutoGitConfigParameters(shell_arena_state.allocator(), io_mod.getenv(child_env.git_config_parameters_name));
        tty_variables[tty_len] = .{ .name = child_env.git_pager_name, .value = "cat" };
        tty_variables[tty_len + 1] = .{ .name = child_env.git_config_parameters_name, .value = merged orelse child_env.auto_git_config_parameters };
        tty_len += 2;
    }
    const request = terminal_contracts.ActionRequest{ .start = .{
        .cwd = cwd,
        .command = command,
        .shell = shell,
        .backend = .native,
        .return_when = if (input.yield_time_ms == 0 or split_wait) .started else .exit,
        .wait_ceiling_ms = @max(@as(u64, 1), input.yield_time_ms),
        .timeout_ms = input.timeout_ms,
        .persistence = persistence.view(),
        .identity = ctx.program_identity,
        .environment = tty_variables[0..tty_len],
        .retain_in_flight = true,
    } };
    var executed = executeTerminal(ctx, request) catch |err|
        return runtimeFailure(ctx, err);
    defer executed.deinit(ctx.allocator);
    const started = switch (executed.result.view()) {
        .failure => return cloneTerminalFailure(ctx, executed.result.view()),
        .success => |success| switch (success) {
            .start => |value| value,
            else => return runtimeFailure(ctx, error.InvalidTerminalResult),
        },
    };
    if (comptime mcp_call_bridge.supported) if (bridge_registration) |registration| if (ctx.terminal_client) |client| {
        end_notice_attached = client.attachEndNotice(started.session.session_id, terminalEndNotice(registration));
    };
    // The terminal stays hidden from the other calls of this process until
    // this call has indexed it, or has closed it on a failure, so a sync
    // cannot index it first and have `registerTty` append its output again.
    var start_marked = true;
    defer if (start_marked) endTtyStartMark(ctx, started.session.session_id);
    var session_owned = true;
    defer if (session_owned) closeTtyBestEffort(ctx, started.session.session_id);
    if (builtin.is_test) if (test_after_start) |hook| hook(started.session.session_id);
    var initial_state = terminal_managed_observer.snapshotState(started.session, started.outcome);
    if (split_wait and initial_state == .running) {
        switch (try waitTtyExitOrYield(ctx, started.session.session_id, input.yield_time_ms)) {
            .state => |state| initial_state = state,
            .failure => |failure| return failure,
        }
    }
    var observed = terminal_managed_observer.observe(
        ttyObserverContext(ctx, runtime) orelse return unavailable(ctx),
        started.session.session_id,
        initial_state,
        null,
    ) catch |err| return runtimeFailure(ctx, err);
    defer observed.deinit(ctx.allocator);
    finalizeCompletedTty(ctx, started.session.session_id, observed.state) catch |err|
        return runtimeFailure(ctx, err);
    var prepared = runtime.registerTty(ctx.allocator, .{
        .execution_id = started.session.session_id,
        .command = command,
        .cwd = cwd,
        .state = observed.state,
        .output = observed.output,
        .replay_output = observed.replay_output,
        .next_cursor = observed.next_cursor,
        .output_incomplete = observed.output_incomplete,
        .output_truncated = observed.output_truncated,
        .error_name = if (observed.timed_out) "TimeoutExpired" else null,
        .max_output_bytes = ctx.max_command_output_bytes,
        .published_running = observed.state == .running,
        .capacity_reserved = true,
        .replay_capability = ctx.session_child_capability,
    }) catch |err| return runtimeFailure(ctx, err);
    capacity_reserved = false;
    session_owned = false;
    endTtyStartMark(ctx, started.session.session_id);
    start_marked = false;
    defer prepared.deinit(ctx.allocator);
    noteTimeoutYield(ctx, runtime, prepared.snapshot, input.yield_time_ms);
    return finishPreparedWith(withoutSteeringYield(ctx, input.yield_time_ms), runtime, &prepared, .run, reason_line);
}

fn callTtyInteract(
    ctx: tool_dispatch.DispatchContext,
    input: Input,
    yield_time_ms: u32,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const runtime = ctx.managed_executions orelse return unavailable(ctx);
    const session_id = input.session_id orelse return unavailable(ctx);
    if (runtime.isTombstone(session_id)) {
        return runtimeFailure(ctx, error.ExecutionTerminal);
    }
    // While this call waits, the rows of the terminal command's `fx mcp call`
    // requests show in its group, as a captured command's do.
    const follower = followCommand(ctx, if (ctx.terminal_client) |client| client.endNoticeId(session_id) else null);
    defer if (comptime mcp_call_bridge.supported) if (follower) |registration| mcp_call_bridge.unfollow(registration);
    var state: managed_execution.SnapshotState = .running;
    var accepted_bytes: ?u32 = null;
    const chars = input.chars orelse "";
    if (chars.len != 0) {
        if (runtime.backendFor(session_id) != .tty) {
            return runtimeFailure(ctx, error.InvalidBackend);
        }
        var ready = executeAuthorizedTerminal(ctx, session_id, .{ .wait = .{
            .session_id = session_id,
            .return_when = .started,
            .safety_ceiling_ms = 20_000,
            .authority = null,
        } }) catch |err| return runtimeFailure(ctx, err);
        defer ready.deinit(ctx.allocator);
        const ready_result = switch (ready.result.view()) {
            .failure => return cloneTerminalFailure(ctx, ready.result.view()),
            .success => |success| switch (success) {
                .wait => |value| value,
                else => return runtimeFailure(ctx, error.InvalidTerminalResult),
            },
        };
        if (ready_result.session.lifecycle != .running) {
            return runtimeFailure(ctx, error.TerminalNotReady);
        }

        var acquired = executeAuthorizedTerminal(ctx, session_id, .{ .write = .{
            .session_id = session_id,
            .lease = .acquire,
            .authority = null,
        } }) catch |err| return runtimeFailure(ctx, err);
        defer acquired.deinit(ctx.allocator);
        switch (acquired.result.view()) {
            .failure => return cloneTerminalFailure(ctx, acquired.result.view()),
            .success => |success| switch (success) {
                .write => {},
                else => return runtimeFailure(ctx, error.InvalidTerminalResult),
            },
        }
        var release_needed = true;
        defer if (release_needed) releaseTtyLease(ctx, session_id);

        var used = executeAuthorizedTerminal(ctx, session_id, .{ .write = .{
            .session_id = session_id,
            .payload = .{ .text = chars },
            .lease = .use,
            .authority = null,
        } }) catch |err| return runtimeFailure(ctx, err);
        defer used.deinit(ctx.allocator);
        accepted_bytes = switch (used.result.view()) {
            .failure => if ((comptime @hasField(terminal_action_executor.PartialWrite, "total")) and used.partial_write.total > 0) {
                var buf: [160]u8 = undefined;
                const msg = std.mem.print(&buf, "PTY input buffer full; wrote {d} of {d} bytes. Send the remaining bytes.", .{ used.partial_write.written, used.partial_write.total }) catch unreachable;
                return .{ .failure = try std.json.Stringify.valueAlloc(ctx.allocator, .{ .@"error" = .{ .tool = "shell", .code = "Cancelled", .session_id = session_id, .message = msg, .retryable = true } }, .{}) };
            } else return cloneTerminalFailure(ctx, used.result.view()),
            .success => |success| switch (success) {
                .write => |value| value.accepted_bytes,
                else => return runtimeFailure(ctx, error.InvalidTerminalResult),
            },
        };

        var released = executeAuthorizedTerminal(ctx, session_id, .{ .write = .{
            .session_id = session_id,
            .lease = .release,
            .authority = null,
        } }) catch |err| return runtimeFailure(ctx, err);
        defer released.deinit(ctx.allocator);
        const facts = switch (released.result.view()) {
            .failure => return cloneTerminalFailure(ctx, released.result.view()),
            .success => |success| switch (success) {
                .write => |value| value.session,
                else => return runtimeFailure(ctx, error.InvalidTerminalResult),
            },
        };
        release_needed = false;
        state = terminal_managed_observer.snapshotState(facts, null);
    }
    const waiter_id = runtime.reserveExternalWait(session_id) catch |err|
        return runtimeFailure(ctx, err);
    defer runtime.releaseExternalWait(session_id, waiter_id);
    if (state == .running and yield_time_ms != 0) {
        switch (try waitTtyExitOrYield(ctx, session_id, yield_time_ms)) {
            .state => |waited_state| state = waited_state,
            .failure => |failure| return failure,
        }
    }
    if (accepted_bytes != null and yield_time_ms == 0) {
        io_mod.sleep(100 * std.time.ns_per_ms);
    }
    var observed = terminal_managed_observer.observe(
        ttyObserverContext(ctx, runtime) orelse return unavailable(ctx),
        session_id,
        state,
        runtime.ttyCursorFor(session_id),
    ) catch |err|
        return runtimeFailure(ctx, err);
    defer observed.deinit(ctx.allocator);
    if (runtime.externalWaitPreempted(session_id, waiter_id)) {
        return runtimeFailure(ctx, error.WaitPreempted);
    }
    finalizeCompletedTty(ctx, session_id, observed.state) catch |err|
        return runtimeFailure(ctx, err);
    var prepared = runtime.updateTty(ctx.allocator, .{
        .execution_id = session_id,
        .command = "",
        .state = observed.state,
        .output = observed.output,
        .replay_output = observed.replay_output,
        .next_cursor = observed.next_cursor,
        .output_incomplete = observed.output_incomplete,
        .output_truncated = observed.output_truncated,
        .error_name = if (observed.timed_out) "TimeoutExpired" else null,
        .max_output_bytes = ctx.max_command_output_bytes,
        .published_running = true,
    }) catch |err| return runtimeFailure(ctx, err);
    defer prepared.deinit(ctx.allocator);
    const finish_ctx = withoutSteeringYield(ctx, yield_time_ms);
    return if (accepted_bytes) |count|
        finishPreparedWithAccepted(finish_ctx, runtime, &prepared, count)
    else
        finishPrepared(finish_ctx, runtime, &prepared, .command);
}

fn callTtyStop(
    ctx: tool_dispatch.DispatchContext,
    input: Input,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const runtime = ctx.managed_executions orelse return unavailable(ctx);
    const session_id = input.session_id orelse return unavailable(ctx);
    runtime.preemptWait(session_id);
    revokeTerminalBridgeAccess(ctx, session_id);
    var signaled = executeAuthorizedTerminal(ctx, session_id, .{ .signal = .{
        .session_id = session_id,
        .signal = if (input.force) .kill else .terminate,
        .authority = null,
    } }) catch |err| return runtimeFailure(ctx, err);
    defer signaled.deinit(ctx.allocator);
    switch (signaled.result.view()) {
        .failure => return cloneTerminalFailure(ctx, signaled.result.view()),
        .success => |success| switch (success) {
            .signal => {},
            else => return runtimeFailure(ctx, error.InvalidTerminalResult),
        },
    }

    var stopped_status: ?command_contract.CommandStatus = null;
    var waited = executeAuthorizedTerminal(ctx, session_id, .{ .wait = .{
        .session_id = session_id,
        .return_when = .exit,
        .safety_ceiling_ms = 2_000,
        .authority = null,
    } }) catch |err| return runtimeFailure(ctx, err);
    defer waited.deinit(ctx.allocator);
    const wait_result = switch (waited.result.view()) {
        .failure => return cloneTerminalFailure(ctx, waited.result.view()),
        .success => |success| switch (success) {
            .wait => |value| value,
            else => return runtimeFailure(ctx, error.InvalidTerminalResult),
        },
    };
    stopped_status = statusFromOutcome(wait_result.outcome);
    var observed = terminal_managed_observer.observe(
        ttyObserverContext(ctx, runtime) orelse return unavailable(ctx),
        session_id,
        terminal_managed_observer.snapshotState(wait_result.session, wait_result.outcome),
        runtime.ttyCursorFor(session_id),
    ) catch |err| return runtimeFailure(ctx, err);
    defer observed.deinit(ctx.allocator);

    var closed = executeAuthorizedTerminal(ctx, session_id, .{ .close = .{
        .session_id = session_id,
        .policy = if (input.force) .force else .graceful,
        .authority = null,
    } }) catch |err| return runtimeFailure(ctx, err);
    defer closed.deinit(ctx.allocator);
    switch (closed.result.view()) {
        .failure => return cloneTerminalFailure(ctx, closed.result.view()),
        .success => |success| switch (success) {
            .close => {},
            else => return runtimeFailure(ctx, error.InvalidTerminalResult),
        },
    }
    var prepared = runtime.updateTty(ctx.allocator, .{
        .execution_id = session_id,
        .command = "",
        .state = .{ .stopped = stopped_status },
        .output = observed.output,
        .replay_output = observed.replay_output,
        .next_cursor = observed.next_cursor,
        .output_incomplete = observed.output_incomplete,
        .output_truncated = observed.output_truncated,
        .error_name = if (observed.timed_out) "TimeoutExpired" else null,
        .max_output_bytes = ctx.max_command_output_bytes,
        .published_running = true,
    }) catch |err| return runtimeFailure(ctx, err);
    defer prepared.deinit(ctx.allocator);
    return finishPrepared(ctx, runtime, &prepared, .stop);
}

fn ttyShell(
    alloc: Allocator,
    input: Input,
    configured_login_shell: ?[]const u8,
) !terminal_contracts.ShellSpec {
    if (input.shell) |shell| return .{ .executable = .{
        .path = shell.path,
        .clean_start = shell.clean_start,
    } };
    return shell_resolver.profileShell(
        alloc,
        configured_login_shell,
        input.profile orelse .user,
    );
}

fn requireTtyShellAuthority(
    ctx: tool_dispatch.DispatchContext,
    command_ctx: command_admission.CommandContext,
) !command_admission.ShellAuthorizationSource {
    const execution_authority = ctx.execution_authority orelse
        return error.CommandAuthorityContextMismatch;
    const command_authority = switch (execution_authority) {
        .run_command => |value| value,
        .ordinary, .file_mutation, .vision_paths => return error.CommandAuthorityContextMismatch,
    };
    const shell_allowed = switch (command_authority) {
        .shell_allowed => |value| value,
        .direct_only => return error.CommandAdmissionChanged,
    };
    if (!shell_allowed.fingerprint.matches(command_ctx)) {
        return error.CommandAuthorityContextMismatch;
    }
    return shell_allowed.source;
}

/// Test builds only: a test sets it to hold a tty `run` call after its start
/// returned and before the call indexes the terminal.
var test_after_start: if (builtin.is_test) ?*const fn (session_id: []const u8) void else void = if (builtin.is_test) null else {};

fn endTtyStartMark(ctx: tool_dispatch.DispatchContext, session_id: []const u8) void {
    const client = ctx.terminal_client orelse return;
    client.endStart(session_id);
}

fn executeTerminal(
    ctx: tool_dispatch.DispatchContext,
    request: terminal_contracts.ActionRequest,
) !ParsedTerminalExecution {
    var partial_write: terminal_action_executor.PartialWrite = .{};
    return .{ .result = try terminal_action_executor.execute(.{
        .alloc = ctx.allocator,
        .lifecycle_allocator = ctx.lifecycle_allocator,
        .runtime = ctx.terminal_client orelse return error.TerminalUnavailable,
        .cancel_flag = ctx.cancel_flag,
        .partial_write = if (comptime @hasField(terminal_action_executor.PartialWrite, "total")) &partial_write else {},
    }, request), .partial_write = partial_write };
}

fn executeAuthorizedTerminal(
    ctx: tool_dispatch.DispatchContext,
    session_id: []const u8,
    request: terminal_contracts.ActionRequest,
) !ParsedTerminalExecution {
    var authority = try reloadTerminalAuthority(ctx, session_id);
    defer authority.deinit();
    const authorized: terminal_contracts.ActionRequest = switch (request) {
        .read => |value| .{ .read = blk: {
            var owned = value;
            owned.authority = authority.view();
            break :blk owned;
        } },
        .write => |value| .{ .write = blk: {
            var owned = value;
            owned.authority = authority.view();
            break :blk owned;
        } },
        .wait => |value| .{ .wait = blk: {
            var owned = value;
            owned.authority = authority.view();
            break :blk owned;
        } },
        .signal => |value| .{ .signal = blk: {
            var owned = value;
            owned.authority = authority.view();
            break :blk owned;
        } },
        .close => |value| .{ .close = blk: {
            var owned = value;
            owned.authority = authority.view();
            break :blk owned;
        } },
        .screen => |value| .{ .screen = blk: {
            var owned = value;
            owned.authority = authority.view();
            break :blk owned;
        } },
        .start, .inspect, .list => return error.InvalidTerminalRequest,
    };
    return executeTerminal(ctx, authorized);
}

const TtyWaitOutcome = union(enum) {
    state: managed_execution.SnapshotState,
    failure: tool_dispatch.ToolResult,
};

/// Waits up to `ceiling_ms` for tty session `session_id` to exit. Steering
/// (`ctx.tool_yield_flag`) ends the wait early with the session still
/// running; only the wait is cancelled, never the session.
fn waitTtyExitOrYield(
    ctx: tool_dispatch.DispatchContext,
    session_id: []const u8,
    ceiling_ms: u32,
) tool_dispatch.DispatchError!TtyWaitOutcome {
    var authority = reloadTerminalAuthority(ctx, session_id) catch |err|
        return .{ .failure = try runtimeFailure(ctx, err) };
    defer authority.deinit();
    var yielded = false;
    var waited: ParsedTerminalExecution = .{ .result = terminal_action_executor.execute(.{
        .alloc = ctx.allocator,
        .lifecycle_allocator = ctx.lifecycle_allocator,
        .runtime = ctx.terminal_client orelse return .{ .failure = try unavailable(ctx) },
        .cancel_flag = ctx.cancel_flag,
        .yield_flag = ctx.tool_yield_flag,
        .mail_yield_since_ms = ctx.mail_yield_since_ms,
        .yield_grace_ms = if (ctx.steer_yield_immediate) 0 else managed_execution.steerYieldGraceMs(),
        .yielded = &yielded,
    }, .{ .wait = .{
        .session_id = session_id,
        .return_when = .exit,
        .safety_ceiling_ms = ceiling_ms,
        .authority = authority.view(),
    } }) catch |err| return .{ .failure = try runtimeFailure(ctx, err) } };
    defer waited.deinit(ctx.allocator);
    switch (waited.result.view()) {
        .failure => |failure| {
            const user_cancelled = if (ctx.cancel_flag) |flag| flag.load(.seq_cst) else false;
            if (failure.code == .cancelled and !user_cancelled and yielded) {
                debug_trace.logf("shell", "tty wait yielded for steering session={s} grace_ms={d}", .{ session_id, if (ctx.steer_yield_immediate) @as(i64, 0) else managed_execution.steerYieldGraceMs() });
                return .{ .state = .running };
            }
            return .{ .failure = try cloneTerminalFailure(ctx, waited.result.view()) };
        },
        .success => |success| switch (success) {
            .wait => |value| return .{ .state = terminal_managed_observer.snapshotState(value.session, value.outcome) },
            else => return .{ .failure = try runtimeFailure(ctx, error.InvalidTerminalResult) },
        },
    }
}

fn reloadTerminalAuthority(
    ctx: tool_dispatch.DispatchContext,
    session_id: []const u8,
) !terminal_operation.OwnedAuthorityClaim {
    const owner = ctx.session_child_capability orelse return error.TerminalAuthorityUnavailable;
    const durable_session_id = ctx.terminal_owner_session_id orelse
        return error.TerminalAuthorityUnavailable;
    var profile_user_buffer: [64]u8 = undefined;
    const profile_user = terminal_identity.profileUser(&profile_user_buffer) orelse
        return error.TerminalAuthorityUnavailable;
    return terminal_store.reloadOwnerAuthorityClaim(ctx.allocator, owner, .{
        .terminal_session_id = session_id,
        .profile_user = profile_user,
        .durable_session_id = durable_session_id,
        .workspace_root = ctx.workspace_root,
        .transport_role = ctx.terminal_transport_role,
        .actor = .agent,
    });
}

fn cloneTerminalFailure(
    ctx: tool_dispatch.DispatchContext,
    result: terminal_contracts.Result,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const failure = switch (result) {
        .success => return runtimeFailure(ctx, error.InvalidTerminalResult),
        .failure => |value| value,
    };
    var out: std.Io.Writer.Allocating = .init(ctx.allocator);
    errdefer out.deinit();
    out.writer.writeAll("{\"failure\":") catch return error.OutOfMemory;
    text_utils.writeJsonCompact(failure, &out.writer) catch return error.OutOfMemory;
    out.writer.writeByte('}') catch return error.OutOfMemory;
    return .{ .failure = try out.toOwnedSlice() };
}

fn statusFromOutcome(
    outcome: terminal_contracts.ReturnOutcome,
) ?command_contract.CommandStatus {
    return switch (outcome) {
        .exited => |code| .{ .exit_code = code },
        .signal => |signal| .{ .signal = signal },
        .started, .condition_met, .safety_ceiling, .cancelled => null,
    };
}

fn releaseTtyLease(
    ctx: tool_dispatch.DispatchContext,
    session_id: []const u8,
) void {
    var released = executeAuthorizedTerminal(ctx, session_id, .{ .write = .{
        .session_id = session_id,
        .lease = .release,
        .authority = null,
    } }) catch |err| {
        debug_trace.logf(
            "shell",
            "TTY write lease release failed session_id={s} err={t}",
            .{ session_id, err },
        );
        return;
    };
    released.deinit(ctx.allocator);
}

/// Releases the agent's write lease on `session_id` at a turn's end. A
/// release the busy terminal client refuses runs again after a short wait,
/// up to `max_busy_terminal_attempts` times, as a steered stop does.
pub fn releaseAgentWriteLease(
    ctx: tool_dispatch.DispatchContext,
    session_id: []const u8,
) !void {
    var runner: LeaseReleaseRun = .{ .ctx = ctx, .session_id = session_id };
    const request: BusyRequest = .{ .what = "terminal lease release", .session_id = session_id, .dropped = "agent_write_lease_release" };
    switch (try retryWhileBusy(void, ctx, request, &runner)) {
        .done => {},
        .gave_up => return error.TerminalLeaseCleanupFailed,
    }
}

/// One run of `releaseAgentWriteLease`.
const LeaseReleaseRun = struct {
    ctx: tool_dispatch.DispatchContext,
    session_id: []const u8,

    /// Done, or null when the busy client refused the release.
    fn attempt(self: *LeaseReleaseRun) !?void {
        var released = try executeAuthorizedTerminal(self.ctx, self.session_id, .{ .write = .{
            .session_id = self.session_id,
            .lease = .release,
            .authority = null,
        } });
        defer released.deinit(self.ctx.allocator);
        switch (released.result.view()) {
            .success => |success| switch (success) {
                .write => return {},
                else => return error.InvalidTerminalLeaseCleanupResult,
            },
            .failure => |failure| switch (failure.code) {
                .session_not_found, .lease_conflict => return {},
                // Only a busy refusal goes away when the release runs again.
                else => return if (failure.isBusyRefusal()) null else error.TerminalLeaseCleanupFailed,
            },
        }
    }
};

fn finalizeCompletedTty(
    ctx: tool_dispatch.DispatchContext,
    session_id: []const u8,
    state: managed_execution.SnapshotState,
) !void {
    switch (state) {
        .completed => {},
        .running, .stopped, .lost => return,
    }
    var closed = try executeAuthorizedTerminal(ctx, session_id, .{ .close = .{
        .session_id = session_id,
        .policy = .graceful,
        .authority = null,
    } });
    defer closed.deinit(ctx.allocator);
    switch (closed.result.view()) {
        .failure => return error.TerminalCloseFailed,
        .success => |success| switch (success) {
            .close => {},
            else => return error.InvalidTerminalResult,
        },
    }
}

fn closeTtyBestEffort(
    ctx: tool_dispatch.DispatchContext,
    session_id: []const u8,
) void {
    // The close ignores `cancel_flag`. A user cancel is when this cleanup
    // matters most, and with the flag set the executor would cancel the
    // close too and leave the command running.
    var close_ctx = ctx;
    close_ctx.cancel_flag = null;
    var runner: UnpublishedCloseRun = .{ .ctx = close_ctx, .session_id = session_id };
    const request: BusyRequest = .{ .what = "unpublished TTY cleanup", .session_id = session_id, .dropped = "unpublished_tty_close" };
    // Each run logs its own failure, and the give-up line names the drop.
    _ = retryWhileBusy(void, ctx, request, &runner) catch |err| switch (err) {};
}

/// One run of `closeTtyBestEffort`. It never fails: it logs a failed close
/// itself.
const UnpublishedCloseRun = struct {
    ctx: tool_dispatch.DispatchContext,
    session_id: []const u8,

    /// Done, or null when the busy client refused the close.
    fn attempt(self: *UnpublishedCloseRun) error{}!?void {
        var closed = executeAuthorizedTerminal(self.ctx, self.session_id, .{ .close = .{
            .session_id = self.session_id,
            .policy = .force,
            .authority = null,
        } }) catch |err| {
            debug_trace.logf(
                "shell",
                "unpublished TTY cleanup failed session_id={s} err={t} dropped=unpublished_tty_close",
                .{ self.session_id, err },
            );
            return {};
        };
        defer closed.deinit(self.ctx.allocator);
        const failure = switch (closed.result.view()) {
            .success => return {},
            .failure => |failure| failure,
        };
        // The terminal is already gone, so nothing is left to close.
        if (failure.code == .session_not_found) return {};
        if (failure.isBusyRefusal()) return null;
        debug_trace.logf(
            "shell",
            "unpublished TTY cleanup failed session_id={s} code={s} dropped=unpublished_tty_close",
            .{ self.session_id, @tagName(failure.code) },
        );
        return {};
    }
};

fn finishPreparedWithAccepted(
    ctx: tool_dispatch.DispatchContext,
    runtime: *managed_execution.Runtime,
    prepared: *managed_execution.PreparedSnapshot,
    accepted_bytes: u32,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const steering = prepared.snapshot.state == .running and steerYieldRequested(ctx);
    const formatted = formatSnapshotWithLimitTracked(
        ctx.allocator,
        prepared.snapshot,
        .{ .accepted_bytes = accepted_bytes, .steering = steering },
        ctx.max_tool_result_bytes,
    ) catch |err| {
        runtime.cancelDelivery(
            prepared.snapshot.execution_id,
            prepared.reservation_id,
        ) catch {};
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return runtimeFailure(ctx, err);
    };
    debug_trace.eventf("shell", "shell_result_format_v1", .{}, "format=plain state={s} bytes={d} inexact={}", .{ snapshotStateName(prepared.snapshot.state), formatted.body.len, formatted.inexact });
    const body = formatted.body;
    errdefer ctx.allocator.free(body);
    publishSnapshotMetadata(ctx, prepared.snapshot, formatted.truncated) catch |err| {
        runtime.cancelDelivery(
            prepared.snapshot.execution_id,
            prepared.reservation_id,
        ) catch {};
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return runtimeFailure(ctx, err);
    };
    if ((prepared.snapshot.state == .running or prepared.snapshot.output_file == null) and formatted.inexact) {
        runtime.markOutputTruncated(prepared.snapshot.execution_id);
    }
    handoffPreparedDelivery(ctx, runtime, prepared.reservation_id) catch
        return runtimeFailure(ctx, error.ResultCommitFailed);
    if (steering) tool_dispatch.reportYieldedForSteering(ctx);
    return .{ .success = body };
}

fn ensureOwnedTtyIndexed(
    ctx: tool_dispatch.DispatchContext,
    runtime: *managed_execution.Runtime,
    session_id: []const u8,
) !terminal_managed_observer.SyncOutcome {
    if (runtime.stateFor(session_id) != null) return .indexed;
    const observer = ttyObserverContext(ctx, runtime) orelse return .indexed;
    return terminal_managed_observer.syncOwned(observer, session_id);
}

/// Terminals end with the fx process that starts them and are never
/// reattached, so the agent is told to start a new one.
fn terminalEndedWithOwner(
    ctx: tool_dispatch.DispatchContext,
    session_id: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    var out: std.Io.Writer.Allocating = .init(ctx.allocator);
    errdefer out.deinit();
    std.json.Stringify.value(.{ .@"error" = .{
        .tool = "shell",
        .code = tool_result_errors.terminal_ended_error_code,
        .session_id = session_id,
        .message = "This terminal ended when the fx process that started it exited. It cannot be resumed. Start a new terminal with shell action run and tty true.",
        .retryable = false,
    } }, .{}, &out.writer) catch return error.OutOfMemory;
    return .{ .failure = try out.toOwnedSlice() };
}

fn refreshTtyExecution(
    ctx: tool_dispatch.DispatchContext,
    runtime: *managed_execution.Runtime,
    session_id: []const u8,
    command: []const u8,
) !void {
    return terminal_managed_observer.refresh(
        ttyObserverContext(ctx, runtime) orelse
            return error.TerminalAuthorityUnavailable,
        session_id,
        command,
    );
}

fn ttyObserverContext(
    ctx: tool_dispatch.DispatchContext,
    runtime: *managed_execution.Runtime,
) ?terminal_managed_observer.Context {
    return .{
        .alloc = ctx.allocator,
        .lifecycle_allocator = ctx.lifecycle_allocator,
        .terminal_client = ctx.terminal_client orelse return null,
        .managed_runtime = runtime,
        .owner = ctx.session_child_capability orelse return null,
        .durable_session_id = ctx.terminal_owner_session_id orelse return null,
        .workspace_root = ctx.workspace_root,
        .transport_role = ctx.terminal_transport_role,
        .max_output_bytes = ctx.max_command_output_bytes,
        .cancel_flag = ctx.cancel_flag,
    };
}

fn finishTerminalTtyStop(
    ctx: tool_dispatch.DispatchContext,
    runtime: *managed_execution.Runtime,
    session_id: []const u8,
    state: managed_execution.SnapshotState,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    finalizeCompletedTty(ctx, session_id, state) catch |err|
        return runtimeFailure(ctx, err);
    var prepared = runtime.updateTty(ctx.allocator, .{
        .execution_id = session_id,
        .command = "",
        .state = state,
        .max_output_bytes = ctx.max_command_output_bytes,
        .published_running = true,
    }) catch |err| return runtimeFailure(ctx, err);
    defer prepared.deinit(ctx.allocator);
    return finishPrepared(ctx, runtime, &prepared, .stop);
}

/// Whether the terminal behind the turn's MCP questions has hung up. The flag is set on the bridge's task
/// by the question that found the terminal gone, so an acquire load is the only read the turn needs.
fn mcpTerminalHungUp(ctx: tool_dispatch.DispatchContext) bool {
    const responder = ctx.mcp_input_responder orelse return false;
    const hung_up = responder.hung_up orelse return false;
    return hung_up.load(.acquire);
}

const FinishAction = enum { run, command, stop };
const SnapshotExtras = struct { accepted_bytes: ?u32 = null, steering: bool = false, notices: []const ?[]const u8 = &.{} };
fn finishPrepared(ctx: tool_dispatch.DispatchContext, runtime: *managed_execution.Runtime, prepared: *managed_execution.PreparedSnapshot, action: FinishAction) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    return finishPreparedWith(ctx, runtime, prepared, action, null);
}
fn finishPreparedWith(ctx: tool_dispatch.DispatchContext, runtime: *managed_execution.Runtime, prepared: *managed_execution.PreparedSnapshot, action: FinishAction, reason_line: ?[]const u8) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    var delivered = false;
    // A failed release on error has no caller left to report it to.
    defer if (!delivered) @call(.never_inline, managed_execution.Runtime.cancelDelivery, .{ runtime, prepared.snapshot.execution_id, prepared.reservation_id }) catch {};
    if (mcpTerminalHungUp(ctx)) {
        debug_trace.logf("shell", "command result dropped: the terminal hung up during an MCP question", .{});
        return error.TerminalHungUp;
    }
    const steering = action != .stop and prepared.snapshot.state == .running and steerYieldRequested(ctx);
    const process_notice = if (action == .run) try shell_snapshot.processOwner().takeResultNotice(ctx.allocator) else null;
    defer if (process_notice) |t| ctx.allocator.free(t);
    const host_line = if (comptime !has_runner) null else if (runtime.takeHostNoteAtEnd(prepared.snapshot.execution_id, prepared.snapshot.state)) |n| try hostNoteLine(ctx.allocator, n) else null;
    defer if (host_line) |t| ctx.allocator.free(t);
    const formatted = formatSnapshotWithLimitTracked(
        ctx.allocator,
        prepared.snapshot,
        .{ .steering = steering, .notices = &.{ process_notice, if (action == .run) reason_line else null, host_line } },
        ctx.max_tool_result_bytes,
    ) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .failure = try ctx.allocator.dupe(u8, "shell result is unavailable") };
    };
    debug_trace.eventf("shell", "shell_result_format_v1", .{}, "format=plain state={s} bytes={d} inexact={}", .{ snapshotStateName(prepared.snapshot.state), formatted.body.len, formatted.inexact });
    const body = formatted.body;
    errdefer ctx.allocator.free(body);
    if (steering and action == .run) if (ctx.output_chunk_lifecycle_id) |lifecycle_id| runtime.markSteeringDetached(prepared.snapshot.execution_id, lifecycle_id.turn_id);
    publishSnapshotMetadata(ctx, prepared.snapshot, formatted.truncated) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return runtimeFailure(ctx, err);
    };
    if ((prepared.snapshot.state == .running or prepared.snapshot.output_file == null) and formatted.inexact) {
        runtime.markOutputTruncated(prepared.snapshot.execution_id);
    }
    delivered = true;
    handoffPreparedDelivery(ctx, runtime, prepared.reservation_id) catch {
        return .{ .failure = try ctx.allocator.dupe(u8, "shell result commit failed") };
    };
    if (steering) tool_dispatch.reportYieldedForSteering(ctx);
    const failed = switch (action) {
        .run, .command => snapshotFailed(prepared.snapshot),
        .stop => stop_result_failed(prepared.snapshot.state),
    };
    return if (failed)
        .{ .failure = body }
    else
        .{ .success = body };
}

fn publishSnapshotMetadata(
    ctx: tool_dispatch.DispatchContext,
    snapshot: managed_execution.Snapshot,
    truncated: bool,
) !void {
    if (ctx.command_result_json_sink == null and
        ctx.tool_result_memory_sink == null) return;
    const status: ?command_contract.CommandStatus = switch (snapshot.state) {
        .completed => |value| value,
        .stopped => |value| value,
        .lost => .indeterminate,
        .running => return publishQuietCrossing(ctx, snapshot),
    };
    const projection: command_contract.StatusProjection = if (status) |value|
        command_contract.projectStatus(value)
    else
        .{
            .exit_code = null,
            .signal = null,
            .termination_indeterminate = false,
        };
    const timed_out = timedOutByHost(snapshot);
    var memory = types.ToolResultMemory{
        .output_bytes = snapshot.stdout_bytes +| snapshot.stderr_bytes,
        .stored_output_bytes = snapshot.stdout_bytes +| snapshot.stderr_bytes,
        .truncated = truncated,
    };
    if (ctx.tool_result_memory_sink != null) {
        if (snapshot.output_file) |handle| {
            memory.command_output_replay = .{ .available = .{
                .handle = try ctx.allocator.dupe(u8, handle),
                .framed_bytes = snapshot.output_framed_bytes,
            } };
        }
    }
    errdefer if (memory.command_output_replay) |replay| switch (replay) {
        .available => |descriptor| ctx.allocator.free(@constCast(descriptor.handle)),
        .unavailable => {},
    };
    const completed = switch (snapshot.state) {
        .completed => true,
        .running, .stopped, .lost => false,
    };
    if (timed_out) {
        memory.command_process_presentation = .timed_out;
    } else if (completed) {
        if (projection.signal) |signal| {
            memory.command_process_presentation = .{ .signal = signal };
        } else if (projection.exit_code) |exit_code| {
            if (exit_code != 0) {
                memory.command_process_presentation = .{ .exit_code = exit_code };
            }
        }
    }
    if (ctx.command_result_json_sink != null) {
        const command_result = command_contract.CommandResult{
            .command = snapshot.command,
            .cwd = snapshot.cwd,
            .exit_code = projection.exit_code,
            .signal = projection.signal,
            .timed_out = timed_out,
            .termination_indeterminate = projection.termination_indeterminate,
            .output_incomplete = snapshot.output_incomplete,
            .duration_ms = snapshot.duration_ms,
            .stdout_bytes = snapshot.stdout_bytes,
            .stderr_bytes = snapshot.stderr_bytes,
            .truncated = truncated,
            .output_file = snapshot.output_file,
        };
        const command_result_json = try command_result.toJson(ctx.allocator);
        tool_dispatch.reportCommandResultJson(ctx, command_result_json);
    }
    if (ctx.tool_result_memory_sink != null) {
        tool_dispatch.reportToolResultMemory(ctx, memory);
    }
}

/// A running result carries metadata only when its wait ended past the quiet
/// limit after seeing the command under it: the command and its quiet time, for
/// the note fx relays to a subagent's parent (`noteChildQuiet` in
/// `src/core/subagent/tool_host.zig`).
fn publishQuietCrossing(
    ctx: tool_dispatch.DispatchContext,
    snapshot: managed_execution.Snapshot,
) !void {
    if (!snapshot.quiet_crossed or ctx.tool_result_memory_sink == null) return;
    const command = try ctx.allocator.dupe(u8, snapshot.command);
    debug_trace.eventf("shell", "quiet_crossing", .{}, "session={s} quiet_ms={d} cpu={} writes={}", .{ snapshot.execution_id, snapshot.quiet_ms orelse 0, snapshot.quiet_activity.cpu, snapshot.quiet_activity.writes });
    tool_dispatch.reportToolResultMemory(ctx, .{ .quiet_crossing = .{
        .command = command,
        .quiet_ms = snapshot.quiet_ms orelse 0,
        .activity = snapshot.quiet_activity,
    } });
}

fn handoffPreparedDelivery(
    ctx: tool_dispatch.DispatchContext,
    runtime: *managed_execution.Runtime,
    reservation_id: u64,
) !void {
    if (ctx.result_commit_sink == null) {
        return runtime.commitReservation(reservation_id);
    }
    tool_dispatch.reportResultCommit(ctx, result_commit.Token{
        .context = runtime,
        .identity = reservation_id,
        .commit_fn = commitManagedDelivery,
        .cancel_fn = cancelManagedDelivery,
    });
}

fn commitManagedDelivery(raw: *anyopaque, reservation_id: u64) !void {
    const runtime: *managed_execution.Runtime = @ptrCast(@alignCast(raw));
    return runtime.commitReservation(reservation_id);
}

fn cancelManagedDelivery(raw: *anyopaque, reservation_id: u64) void {
    const runtime: *managed_execution.Runtime = @ptrCast(@alignCast(raw));
    runtime.cancelReservation(reservation_id) catch |err| {
        debug_trace.logf(
            "shell",
            "managed delivery cancellation failed reservation={d} err={t}",
            .{ reservation_id, err },
        );
    };
}

const FormattedSnapshot = struct {
    body: []u8,
    inexact: bool,
    truncated: bool,
};

const ModelSafeSnapshot = struct {
    body: []u8,
    escaped: bool,
};

fn formatSnapshotWithLimitTracked(
    alloc: Allocator,
    snapshot: managed_execution.Snapshot,
    extras: SnapshotExtras,
    max_bytes: usize,
) !FormattedSnapshot {
    const inline_max_bytes = tool_result_limits.effectiveInlineCap(max_bytes, .shell);
    if (try formatModelSafeSnapshotRaw(
        alloc,
        snapshot,
        extras,
        snapshot.output_delta,
        snapshot.output_truncated,
        inline_max_bytes,
    )) |full| {
        if (full.body.len <= inline_max_bytes) {
            return .{
                .body = full.body,
                .inexact = full.escaped or snapshot.output_truncated or snapshot.output_incomplete,
                .truncated = snapshot.output_truncated,
            };
        }
        alloc.free(full.body);
    }

    const has_handle = snapshot.output_file != null;
    const preview_max_bytes = if (has_handle)
        tool_result_limits.effectiveInlineCap(max_bytes, .unsized_external)
    else
        inline_max_bytes;
    var minimum: usize = 0;
    var maximum: usize = preview_max_bytes;
    var best: ?[]u8 = null;
    errdefer if (best) |value| alloc.free(value);
    while (minimum <= maximum) {
        const content_budget = minimum + (maximum - minimum) / 2;
        var marker_buf: [truncation_marker_max_bytes]u8 = undefined;
        var marker_len = formatTruncationMarker(&marker_buf, 0, has_handle).len;
        var split: HeadTailSplit = undefined;
        var marker: []const u8 = &.{};
        for (0..3) |_| {
            split = splitOutputForBudget(snapshot, content_budget -| marker_len);
            marker = formatTruncationMarker(&marker_buf, split.omitted_bytes, has_handle);
            if (marker.len == marker_len) break;
            marker_len = marker.len;
        }
        if (split.omitted_bytes == 0 and snapshot.output_gap == null) {
            if (content_budget == 0) break;
            maximum = content_budget - 1;
            continue;
        }
        const candidate = (try formatModelSafeSplitSnapshotRaw(
            alloc,
            snapshot,
            extras,
            split.head,
            marker,
            split.tail,
            preview_max_bytes,
        )) orelse {
            if (content_budget == 0) break;
            maximum = content_budget - 1;
            continue;
        };
        if (candidate.body.len <= preview_max_bytes) {
            if (best) |value| alloc.free(value);
            best = candidate.body;
            minimum = content_budget + 1;
        } else {
            alloc.free(candidate.body);
            if (content_budget == 0) break;
            maximum = content_budget - 1;
        }
    }
    if (best) |value| return .{ .body = value, .inexact = true, .truncated = true };
    const truncated = snapshot.output_truncated or snapshot.output_delta.len > 0;
    return .{
        .body = try formatSnapshotRaw(
            alloc,
            snapshot,
            extras,
            "",
            truncated,
            false,
        ),
        .inexact = truncated or snapshot.output_incomplete,
        .truncated = truncated,
    };
}

const truncation_marker_max_bytes = 96;

const HeadTailSplit = struct {
    head: []const u8,
    tail: []const u8,
    omitted_bytes: u64,
};

fn formatTruncationMarker(buf: *[truncation_marker_max_bytes]u8, omitted_bytes: u64, has_handle: bool) []const u8 {
    const with_handle = " bytes omitted; use read_tool_result with handle for exact output ...\n";
    const without_handle = " bytes omitted ...\n";
    comptime std.debug.assert(truncation_marker_max_bytes >= "\n... ".len + 20 + with_handle.len);
    const suffix = if (has_handle) with_handle else without_handle;
    return std.mem.print(buf, "\n... {d}{s}", .{ omitted_bytes, suffix }) catch "";
}

fn splitOutputForBudget(snapshot: managed_execution.Snapshot, retained_bytes: usize) HeadTailSplit {
    const delta = snapshot.output_delta;
    if (snapshot.output_gap) |gap| {
        const gap_head_len = @min(gap.head_len, delta.len);
        const gap_tail_start = @min(@max(gap.tail_start, gap_head_len), delta.len);
        const raw_head = delta[0..gap_head_len];
        const raw_tail = delta[gap_tail_start..];
        const head_bytes = (retained_bytes +| 1) / 2;
        const tail_bytes = retained_bytes -| head_bytes;
        const head_end = text_utils.utf8BackwardBoundary(raw_head, @min(head_bytes, raw_head.len));
        const tail_drop = text_utils.utf8ForwardBoundary(raw_tail, raw_tail.len -| tail_bytes);
        const tail_start = gap_tail_start + tail_drop;
        return .{
            .head = raw_head[0..head_end],
            .tail = delta[tail_start..],
            .omitted_bytes = @as(u64, gap_head_len - head_end) +| gap.omitted_bytes +| @as(u64, tail_start - gap_tail_start),
        };
    }
    if (retained_bytes >= delta.len) {
        return .{ .head = delta, .tail = &.{}, .omitted_bytes = 0 };
    }
    const head_bytes = (retained_bytes +| 1) / 2;
    const tail_bytes = retained_bytes - head_bytes;
    const head_end = text_utils.utf8BackwardBoundary(delta, head_bytes);
    const tail_start = text_utils.utf8ForwardBoundary(delta, delta.len - tail_bytes);
    return .{
        .head = delta[0..head_end],
        .tail = delta[tail_start..],
        .omitted_bytes = @as(u64, tail_start -| head_end),
    };
}

fn formatModelSafeSplitSnapshotRaw(
    alloc: Allocator,
    snapshot: managed_execution.Snapshot,
    extras: SnapshotExtras,
    head: []const u8,
    marker: []const u8,
    tail: []const u8,
    max_encoded_bytes: usize,
) !?ModelSafeSnapshot {
    if (marker.len > max_encoded_bytes) return null;
    const needs_escape = !text_utils.isModelSafeText(head) or !text_utils.isModelSafeText(tail);
    var combined: std.ArrayList(u8) = .empty;
    defer combined.deinit(alloc);
    if (!needs_escape) {
        const head_and_marker = std.math.add(usize, head.len, marker.len) catch return null;
        const total = std.math.add(usize, head_and_marker, tail.len) catch return null;
        if (total > max_encoded_bytes) return null;
        try combined.ensureTotalCapacity(alloc, total);
        combined.appendSliceAssumeCapacity(head);
        combined.appendSliceAssumeCapacity(marker);
        combined.appendSliceAssumeCapacity(tail);
        return .{
            .body = try formatSnapshotRaw(alloc, snapshot, extras, combined.items, true, false),
            .escaped = false,
        };
    }
    const slice_budget = max_encoded_bytes - marker.len;
    var encoded_head = try text_utils.encodeTerminalSafePreservingWhitespace(alloc, head, slice_budget);
    defer encoded_head.deinit(alloc);
    if (encoded_head.truncated) return null;
    const tail_budget = slice_budget -| encoded_head.bytes.len;
    var encoded_tail = try text_utils.encodeTerminalSafePreservingWhitespace(alloc, tail, tail_budget);
    defer encoded_tail.deinit(alloc);
    if (encoded_tail.truncated) return null;
    try combined.ensureTotalCapacity(alloc, encoded_head.bytes.len + marker.len + encoded_tail.bytes.len);
    combined.appendSliceAssumeCapacity(encoded_head.bytes);
    combined.appendSliceAssumeCapacity(marker);
    combined.appendSliceAssumeCapacity(encoded_tail.bytes);
    return .{
        .body = try formatSnapshotRaw(alloc, snapshot, extras, combined.items, true, true),
        .escaped = true,
    };
}

fn formatModelSafeSnapshotRaw(
    alloc: Allocator,
    snapshot: managed_execution.Snapshot,
    extras: SnapshotExtras,
    output_delta: []const u8,
    output_truncated: bool,
    max_encoded_bytes: usize,
) !?ModelSafeSnapshot {
    if (text_utils.isModelSafeText(output_delta)) {
        return .{
            .body = try formatSnapshotRaw(
                alloc,
                snapshot,
                extras,
                output_delta,
                output_truncated,
                false,
            ),
            .escaped = false,
        };
    }
    var encoded = try text_utils.encodeTerminalSafePreservingWhitespace(
        alloc,
        output_delta,
        max_encoded_bytes,
    );
    defer encoded.deinit(alloc);
    if (encoded.truncated) return null;
    return .{
        .body = try formatSnapshotRaw(
            alloc,
            snapshot,
            extras,
            encoded.bytes,
            output_truncated,
            true,
        ),
        .escaped = true,
    };
}

// zsh parses a whole command before it runs any of it. bash, sh, and dash
// parse and run a command one line at a time, so other lines may have run.
const zsh_parse_retry_guidance = "The shell could not parse this command (unmatched quote or syntax error), so nothing executed. Rewrite the command with corrected quoting or escaping and submit the full corrected command instead of rerunning the same text.";
const line_shell_parse_retry_guidance = "The shell could not parse this command (unmatched quote or syntax error). This shell runs a command line by line, so other lines may already have run. Check the output, then submit a corrected command instead of rerunning the same text, without repeating side effects that already happened.";
const usage_error_retry_guidance = "The command exited with a usage error (missing or invalid arguments). Rebuild the command with the required arguments explicitly set, then submit the corrected command instead of rerunning it unchanged.";

// `whole_output` is true when `output` holds everything the command printed:
// no earlier observation delivered part of it and none was cut off.
fn failureRetryGuidance(exit_code: ?i64, output: []const u8, whole_output: bool) ?[]const u8 {
    const code = exit_code orelse return null;
    if (code == 0) return null;
    if (shellParseRetryGuidance(output, whole_output)) |guidance| return guidance;
    if (hasUsageBannerOutput(output)) return usage_error_retry_guidance;
    return null;
}

const ShellFamily = enum { zsh, line_by_line };

fn shellParseRetryGuidance(output: []const u8, whole_output: bool) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        const family = shellErrorFamily(trimmed) orelse continue;
        // zsh's `[` and `test` builtins report a bad expression at run time as
        // `parse error: condition expected`, and the command keeps running.
        // zsh prints the same text for a `[[` test missing an operand, which
        // fails to parse, so that error gets no guidance either.
        if (text_utils.containsIgnoreCase(trimmed, "condition expected")) continue;
        // bash 5.2 reports an unclosed quote with only this line; older
        // versions follow it with `syntax error: unexpected end of file`.
        if (!(text_utils.containsIgnoreCase(trimmed, "unmatched") or
            text_utils.containsIgnoreCase(trimmed, "unexpected EOF while looking for matching") or
            text_utils.containsIgnoreCase(trimmed, "syntax error") or
            text_utils.containsIgnoreCase(trimmed, "parse error") or
            text_utils.containsIgnoreCase(trimmed, "unterminated quoted string"))) continue;
        switch (family) {
            // zsh checks a whole command before running any of it, so a parse
            // error in the command itself is its only output. Any other output
            // means something ran, such as part of the command, a startup file,
            // or an exit hook, and the error may have come from an `eval` there.
            // Output delivered by an earlier observation counts too. Give no
            // guidance then rather than claim that nothing executed.
            .zsh => if (whole_output and std.mem.eql(u8, std.mem.trim(u8, output, " \t\r\n"), trimmed)) return zsh_parse_retry_guidance,
            .line_by_line => return line_shell_parse_retry_guidance,
        }
    }
    return null;
}

// Shell error prefixes may carry an absolute argv[0] path (fx spawns the
// resolved login shell as /bin/bash, /bin/zsh, ...), so match the basename
// of the token before the first colon rather than a raw line prefix.
// Snapshot and terminal runs pass the command to `eval`, so zsh names the
// source `(eval)`, as it does for an `eval` inside the command. Under the
// snapshot, bash names the script it sources from `/dev/fd/0`
// (`snapshotScript` in shell_resolver.zig), followed by `eval:`. Anchoring
// bash to that path keeps the `eval` errors of a script the command runs out.
// bash 3.2 evaluates the snapshot script instead of sourcing it
// (`snapshotInvocation`), so it names the shell, which the basename match
// covers.
fn shellErrorFamily(line: []const u8) ?ShellFamily {
    const colon = std.mem.findScalar(u8, line, ':') orelse return null;
    const token = line[0..colon];
    if (token.len == 0 or std.mem.findScalar(u8, token, ' ') != null) return null;
    if (std.mem.eql(u8, token, "(eval)")) return .zsh;
    if (std.mem.eql(u8, token, "/dev/fd/0") and std.mem.startsWith(u8, line[colon + 1 ..], " eval:")) return .line_by_line;
    const base = if (std.mem.findLast(u8, token, "/")) |slash| token[slash + 1 ..] else token;
    if (std.mem.eql(u8, base, "zsh")) return .zsh;
    const line_shells = [_][]const u8{ "bash", "sh", "dash" };
    for (line_shells) |name| {
        if (std.mem.eql(u8, base, name)) return .line_by_line;
    }
    return null;
}

fn hasUsageBannerOutput(output: []const u8) bool {
    var lines = std.mem.splitScalar(u8, output, '\n');
    var scanned: usize = 0;
    while (lines.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (scanned >= 4) return false;
        scanned += 1;
        if (std.ascii.startsWithIgnoreCase(trimmed, "usage:")) return true;
    }
    return false;
}

/// The shell result the model reads, which every later request of the
/// session sends again. It holds only the fields that say something: one that
/// is null or false is left out, so a command that printed nothing reads
/// `state=completed exit_code=0 duration_ms=12`.
/// `backend` and `persistence` come with the `session_id` of a session the
/// model can still use, and otherwise only when they are not the default
/// `captured` and `process`, such as a command that ran on a terminal.
/// `output_terminal_safe` marks output whose unsafe bytes were written as
/// escapes (`escaped`). `full_output_handle` comes only when `output_delta`
/// is not the exact output: cut off, incomplete, or escaped, or when an
/// earlier running snapshot was not exact. A running
/// captured command also says how long it has run (`running_ms`) and printed
/// nothing (`quiet_ms`), and once that quiet time reaches the limit,
/// `quiet_notice` asks the model to check it
/// (`src/core/execution/quiet_notice.zig`).
fn formatSnapshotRaw(
    alloc: Allocator,
    snapshot: managed_execution.Snapshot,
    extras: SnapshotExtras,
    output_delta: []const u8,
    output_truncated: bool,
    escaped: bool,
) ![]u8 {
    const status = switch (snapshot.state) {
        .completed => |value| value,
        .stopped => |value| value,
        .lost => .indeterminate,
        .running => null,
    };
    const projection: command_contract.StatusProjection = if (status) |value|
        command_contract.projectStatus(value)
    else
        .{
            .exit_code = null,
            .signal = null,
            .termination_indeterminate = false,
        };
    const retry_guidance: ?[]const u8 = if (snapshot.output_incomplete)
        "Command output is incomplete. Inspect external state and available output before retrying; do not blindly rerun a command that may have changed state."
    else switch (snapshot.state) {
        .lost => "Execution status is indeterminate. Inspect external state before retrying; do not blindly rerun a command that may have changed state.",
        .completed => failureRetryGuidance(
            projection.exit_code,
            snapshot.output_delta,
            snapshot.stdout_bytes +| snapshot.stderr_bytes == snapshot.output_delta.len,
        ),
        .running, .stopped => null,
    };
    var notice_buffer: [quiet_notice_max_bytes]u8 = undefined;
    const notice: ?[]const u8 = if (snapshot.quiet_notice)
        quietNoticeText(&notice_buffer, snapshot.quiet_ms orelse 0, snapshot.quiet_activity)
    else
        null;
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinit_writer_allocating(&out);
    const retained = snapshot.retained;
    const output_exact = !(output_truncated or snapshot.output_incomplete or escaped or snapshot.prior_output_truncated);
    const w, const sr = .{ &out.writer, text_utils.shell_result };
    for ([_][]const u8{ "state=", " session_id=", " backend=", " persistence=" }, [_]?[]const u8{ snapshotStateName(snapshot.state), if (retained and sr.isToken(snapshot.execution_id)) snapshot.execution_id else null, if (retained or snapshot.backend != .captured) (if (snapshot.backend == .tty) "tty" else "captured") else null, if (retained or snapshot.persistence != .process) (if (snapshot.persistence == .session) "session" else "process") else null }) |k, mv| if (mv) |v| try writeKv(w, k, v);
    inline for (.{ .{ " exit_code=", projection.exit_code }, .{ " signal=", projection.signal }, .{ " indeterminate", projection.termination_indeterminate }, .{ " duration_ms=", snapshot.duration_ms }, .{ " running_ms=", snapshot.running_ms }, .{ " quiet_ms=", snapshot.quiet_ms }, .{ " accepted_bytes=", extras.accepted_bytes }, .{ " truncated", output_truncated }, .{ " incomplete", snapshot.output_incomplete }, .{ " escaped", escaped } }) |p| if (@TypeOf(p[1]) == bool) if (p[1]) try @call(.never_inline, std.Io.Writer.writeAll, .{ w, p[0] }) else {} else if (p[1]) |n| try writeInt(w, p[0], @abs(n), n < 0);
    for ([_][]const u8{ " handle=", " error=" }, [_]?[]const u8{ if (!output_exact) snapshot.output_file else null, snapshot.error_name }) |k, ms| if (ms) |s| if (sr.isToken(s)) try writeKv(w, k, s);
    for ([_][2]?[]const u8{ .{ "\nquiet_notice: ", notice }, .{ "\nretry_guidance: ", retry_guidance }, .{ "\nsteering_notice: ", if (extras.steering) steering_notice else null } }) |p| if (p[1]) |s| try sr.writeLine(w, p[0].?, s);
    for (extras.notices) |maybe| if (maybe) |s| try sr.writeLine(w, "\nnotice: ", s);
    if (output_delta.len > 0) try writeKv(w, "\noutput:\n", output_delta);
    return try out.toOwnedSlice();
}

noinline fn writeKv(w: *std.Io.Writer, key: []const u8, val: []const u8) std.Io.Writer.Error!void {
    try @call(.never_inline, std.Io.Writer.writeAll, .{ w, key });
    if (val.len > 0) return @call(.never_inline, std.Io.Writer.writeAll, .{ w, val });
}

noinline fn writeInt(w: *std.Io.Writer, key: []const u8, val: u64, neg: bool) std.Io.Writer.Error!void {
    try writeKv(w, key, if (neg) "-" else "");
    return w.printInt(val, 10, .lower, .{});
}

const quiet_notice_max_bytes = 192;

comptime {
    // The longest notice, for the largest quiet time, fits the buffer.
    std.debug.assert(quiet_notice_max_bytes >= "No output for 18446744073709551615 min. ".len + quiet_notice_check.len);
    std.debug.assert(quiet_notice_max_bytes >= "No output for 18446744073709551615 min, still active (using CPU and writing files).".len);
}

/// The check a running command's result asks for once it has printed nothing
/// for the quiet limit. fx never stops the command: when CPU or write activity
/// grew, it says the command is still active; otherwise it warns that it may
/// have hung or be a server or watcher at rest.
fn quietNoticeText(
    buffer: *[quiet_notice_max_bytes]u8,
    quiet_ms: u64,
    activity: quiet_notice.Activity,
) []const u8 {
    const minutes = quiet_ms / std.time.ms_per_min;
    const text = if (quiet_notice.activityDetail(activity)) |detail|
        if (minutes > 0)
            std.mem.print(buffer, "No output for {d} min, {s}.", .{ minutes, detail })
        else
            std.mem.print(buffer, "No output for {d} s, {s}.", .{ quiet_ms / std.time.ms_per_s, detail })
    else if (minutes > 0)
        std.mem.print(buffer, "No output for {d} min. " ++ quiet_notice_check, .{minutes})
    else
        std.mem.print(buffer, "No output for {d} s. " ++ quiet_notice_check, .{quiet_ms / std.time.ms_per_s});
    // The buffer fits every notice (see the comptime check above); the check
    // alone stands in if it ever does not.
    return text catch quiet_notice_check;
}

const quiet_notice_check = "Check whether this command is still working or has hung; a server or watcher can stay quiet while it works.";

fn snapshotStateName(state: managed_execution.SnapshotState) []const u8 {
    return switch (state) {
        .running => "running",
        .completed => "completed",
        .stopped => "stopped",
        .lost => "lost",
    };
}

fn snapshotFailed(snapshot: managed_execution.Snapshot) bool {
    if (snapshot.output_incomplete) return true;
    return switch (snapshot.state) {
        .running => false,
        .completed => |status| switch (status) {
            .exit_code => |code| code != 0,
            .signal, .indeterminate => true,
            .finished => false,
        },
        .stopped, .lost => true,
    };
}

fn stop_result_failed(state: managed_execution.SnapshotState) bool {
    return switch (state) {
        .lost => true,
        .stopped => |status| if (status) |value| switch (value) {
            .indeterminate => true,
            .exit_code, .signal, .finished => false,
        } else false,
        .running, .completed => false,
    };
}

test "shell stop fails closed only for lost or indeterminate outcomes" {
    try std.testing.expect(stop_result_failed(.lost));
    try std.testing.expect(stop_result_failed(.{ .stopped = .indeterminate }));
    try std.testing.expect(!stop_result_failed(.{ .stopped = .{ .signal = 9 } }));
    try std.testing.expect(!stop_result_failed(.{ .completed = .{ .exit_code = 0 } }));
}

fn runtimeFailure(
    ctx: tool_dispatch.DispatchContext,
    err: anyerror,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    // A busy terminal client refuses a request without running it, so the
    // same request can run again later.
    const retryable = err == error.TerminalCapacityExceeded;
    return .{ .failure = try ctx.allocator.print(
        "{{\"error\":{{\"tool\":\"shell\",\"code\":\"{s}\",\"retryable\":{s}}}}}",
        .{ @errorName(err), if (retryable) "true" else "false" },
    ) };
}

fn unavailable(
    ctx: tool_dispatch.DispatchContext,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    return .{ .failure = try ctx.allocator.dupe(
        u8,
        "{\"error\":{\"tool\":\"shell\",\"code\":\"unavailable\",\"retryable\":false}}",
    ) };
}

fn resolveCwd(
    arena: Allocator,
    ctx: tool_dispatch.DispatchContext,
    requested: ?[]const u8,
    check_primary: bool,
) ![]const u8 {
    const primary = workspace_access.AccessScope.primaryDirectoryOf(ctx.access_scope, ctx.workspace_root);
    const is_primary = requested == null or std.mem.eql(u8, requested.?, ".");
    const resolved = if (is_primary)
        try arena.dupe(u8, primary)
    else
        try pathing.resolveWorkspaceOrExternalPath(arena, primary, requested.?);
    errdefer arena.free(resolved);
    if (check_primary or !is_primary) try ensureEnterableDirectory(resolved);
    return resolved;
}

/// Confirms `path` is a directory a child process can enter (`chdir` needs
/// search permission, not read permission, while Linux `openDir` uses `O_PATH`).
fn ensureEnterableDirectory(path: []const u8) !void {
    if (comptime host_target.is_wasm) return;
    if (!std.Io.Dir.path.isAbsolute(path)) return;
    const io = io_mod.getIo();
    const stat = try io_mod.statFileWithIo(io, std.Io.Dir.cwd(), path, .{});
    if (stat.kind != .directory) return error.NotDir;
    try std.Io.Dir.accessAbsolute(io, path, .{ .execute = true });
}

fn commandEnvironment(
    alloc: Allocator,
    ctx: tool_dispatch.DispatchContext,
    profile: ?command_environment.Profile,
) !command_environment.Environment {
    if (ctx.captured_command_host == .workspace_clean) {
        if (profile != null) return error.InvalidWorkspaceInput;
        return .workspace_clean;
    }
    var login_shell_buffer: [4096]u8 = undefined;
    const configured = shell_resolver.configuredLoginShellInto(&login_shell_buffer);
    return shell_resolver.environment(alloc, configured, profile);
}

pub fn isCapturedCommand(erased: tool_dispatch.ToolInput) bool {
    const input = erased.as(OwnedInput).value;
    return input.action == .run and !input.tty;
}

pub fn isProcessLocal(erased: tool_dispatch.ToolInput) bool {
    const input = erased.as(OwnedInput).value;
    return switch (input.action) {
        .run => !input.tty,
        .interact => input.chars == null or input.chars.?.len == 0,
        .stop => true,
    };
}

pub fn readsOnly(erased: tool_dispatch.ToolInput) bool {
    const input = erased.as(OwnedInput).value;
    return switch (input.action) {
        .interact => input.chars == null or input.chars.?.len == 0,
        .run, .stop => false,
    };
}

pub fn presentation(args: std.json.ObjectMap) ?tool_dispatch.CallPresentation {
    const action = std.meta.stringToEnum(
        Action,
        tool_args.optionalStringArg(args, "action") orelse return null,
    ) orelse return null;
    return switch (action) {
        .run => .{
            .activity_kind = .command,
            .action_label = "Running",
            .completed_action_label = "Ran",
            .label_arg_kind = .command,
            .label_arg_default = "command",
        },
        .interact => if (tool_args.shellInteractChars(args) != null)
            sessionPresentation("Sending input to", "Sent input to")
        else
            sessionPresentation("Waiting for", "Observed"),
        .stop => sessionPresentation("Stopping", "Stopped"),
    };
}

fn sessionPresentation(
    action_label: []const u8,
    completed_action_label: []const u8,
) tool_dispatch.CallPresentation {
    return .{
        .activity_kind = .command,
        .action_label = action_label,
        .completed_action_label = completed_action_label,
        .label_arg_kind = .session_id,
        .label_arg_default = "shell execution",
    };
}

test "shell action fields are closed and command authority covers every run" {
    const expected_run: []const []const u8 = if (has_run_in_background)
        &.{ "action", "command", "cwd", "profile", "shell", "tty", "yield_time_ms", "timeout_ms", "reload", "run_in_background" }
    else
        &.{ "action", "command", "cwd", "profile", "shell", "tty", "yield_time_ms", "timeout_ms", "reload" };
    try std.testing.expectEqualSlices(
        []const u8,
        expected_run,
        actionFieldContract(.run).allowed,
    );
    try std.testing.expectEqualSlices(
        []const u8,
        &.{ "action", "session_id", "chars", "yield_time_ms" },
        actionFieldContract(.interact).allowed,
    );
    try std.testing.expectEqualSlices(
        []const u8,
        &.{ "action", "session_id", "force" },
        actionFieldContract(.stop).allowed,
    );
}

fn decodeFailureText(alloc: Allocator, ctx: tool_dispatch.DispatchContext, args: []const u8) ![]u8 {
    const decoded = try decode(ctx, args);
    return switch (decoded) {
        .failure => |reason| reason,
        .input => |input| {
            input.deinit(alloc);
            return error.TestUnexpectedResult;
        },
    };
}

const remote_test_token = "fx-shell-token";
const remote_rule_config = "{\"rules\":[{\"command\":\"zig build*\",\"runner\":\"remote\"}]}";
const remote_ready_config = "{\"rules\":[{\"command\":\"zig build*\",\"runner\":\"remote\"}],\"remote\":{\"backend\":\"vercel\",\"team_id\":\"team_1\",\"team_slug\":\"acme\",\"project_id\":\"prj_1\",\"project_name\":\"fx-sandbox\",\"user_id\":\"usr_1\",\"confirmed_at\":\"2026-11-21T10:00:00Z\"}}";
const remote_e5_text = sandbox_runner.login_missing_text;
const remote_e6_text = sandbox_runner.login_expired_text;
const remote_e7_text = sandbox_runner.no_channel_text;
const remote_e8_text = sandbox_runner.declined_text;
const remote_e10_text = sandbox_runner.sub_agent_text;

var remote_prompt_context: u8 = 0;

/// A responder that must not be asked. A test that asks it fails.
fn unexpectedRemotePrompt(
    context: *anyopaque,
    alloc: std.mem.Allocator,
    origin: tool_mcp_runtime.InputOrigin,
    required: tool_mcp_runtime.InputRequired,
) anyerror![]const u8 {
    _ = context;
    _ = alloc;
    _ = origin;
    _ = required;
    return error.UnexpectedRemotePrompt;
}

const form_responder: tool_mcp_runtime.InputResponder = .{
    .context = &remote_prompt_context,
    .capabilities = .{ .form = true },
    .callback = unexpectedRemotePrompt,
};

/// A sandbox policy whose fx home holds `config` when it is not null. The PATH
/// is fixed, and the login token is a test value, so the result does not
/// depend on the developer's machine. The caller calls `policy.destroy()`.
fn loadRemoteSetupPolicy(alloc: std.mem.Allocator, dir: std.Io.Dir, config: ?[]const u8) !*sandbox_runner.Policy {
    try dir.createDirPath(io_mod.getIo(), "fxhome/sandbox");
    if (config) |text| try dir.writeFile(io_mod.getIo(), .{ .sub_path = "fxhome/sandbox/config.json", .data = text });
    const fx_home = try io_mod.dirRealpathAlloc(alloc, dir, "fxhome");
    defer alloc.free(fx_home);
    const policy = try sandbox_runner.load(alloc, fx_home, "/Users/example", "/usr/bin:/bin");
    policy.remote_host.env = .{ .vercel_token = remote_test_token, .home = "/Users/example" };
    return policy;
}

/// Caches `usr_1` and default team `team_1` for the test token, so the login needs no request.
fn primeRemoteLoginUser(policy: *sandbox_runner.Policy) !void {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(remote_test_token, &digest, .{});
    try policy.remote_host.slot.storeCheckedUser(digest, "usr_1", "team_1");
}

test "a default DispatchContext gives E10 for a remote run that needs setup" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const policy = try loadRemoteSetupPolicy(std.testing.allocator, tmp.dir, remote_rule_config);
    defer policy.destroy();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = std.testing.allocator,
        .sandbox_policy = policy,
        .workspace_root = "/Users/example/work",
    };
    const text = (try remoteSetupRefusal(ctx, arena_state.allocator(), "zig build test", .remote)) orelse return error.TestExpectedRefusal;
    try std.testing.expectEqualStrings(remote_e10_text, text);
}

test "a sub-agent call gets E10 even with a session key, and its mark is left alone" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const policy = try loadRemoteSetupPolicy(std.testing.allocator, tmp.dir, remote_rule_config);
    defer policy.destroy();
    try policy.remote.recordMark("session-a", 5, .declined);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = std.testing.allocator,
        .sandbox_policy = policy,
        .workspace_root = "/Users/example/work",
        .mcp_input_responder = form_responder,
        .remote_setup = .{ .allowed = false, .session_key = "session-a", .turn_id = 5 },
    };
    const text = (try remoteSetupRefusal(ctx, arena_state.allocator(), "zig build test", .remote)) orelse return error.TestExpectedRefusal;
    try std.testing.expectEqualStrings(remote_e10_text, text);
    try std.testing.expect(policy.remote.markFor("session-a", 5) == .declined);
}

test "a run with no prompt channel gets E7 and asks nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const policy = try loadRemoteSetupPolicy(std.testing.allocator, tmp.dir, remote_rule_config);
    defer policy.destroy();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = std.testing.allocator,
        .sandbox_policy = policy,
        .workspace_root = "/Users/example/work",
        .remote_setup = .{ .allowed = true, .session_key = "session-a", .turn_id = 5 },
    };
    const text = (try remoteSetupRefusal(ctx, arena_state.allocator(), "zig build test", .remote)) orelse return error.TestExpectedRefusal;
    try std.testing.expectEqualStrings(remote_e7_text, text);
}

test "a declined mark refuses E8 in its turn, and asks nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const policy = try loadRemoteSetupPolicy(std.testing.allocator, tmp.dir, remote_rule_config);
    defer policy.destroy();
    try policy.remote.recordMark("session-a", 5, .declined);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = std.testing.allocator,
        .sandbox_policy = policy,
        .workspace_root = "/Users/example/work",
        .mcp_input_responder = form_responder,
        .remote_setup = .{ .allowed = true, .session_key = "session-a", .turn_id = 5 },
    };
    const text = (try remoteSetupRefusal(ctx, arena_state.allocator(), "zig build test", .remote)) orelse return error.TestExpectedRefusal;
    try std.testing.expectEqualStrings(remote_e8_text, text);
}

test "a missing login gives E5 with no request" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const policy = try loadRemoteSetupPolicy(std.testing.allocator, tmp.dir, remote_rule_config);
    defer policy.destroy();
    policy.remote_host.env = .{ .home = "/Users/example/no-login" };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = std.testing.allocator,
        .sandbox_policy = policy,
        .workspace_root = "/Users/example/work",
        .mcp_input_responder = form_responder,
        .remote_setup = .{ .allowed = true, .session_key = "session-a", .turn_id = 5 },
    };
    const text = (try remoteSetupRefusal(ctx, arena_state.allocator(), "zig build test", .remote)) orelse return error.TestExpectedRefusal;
    try std.testing.expectEqualStrings(remote_e5_text, text);
}

test "an expired login gives E6 with no request" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const alloc = std.testing.allocator;
    const policy = try loadRemoteSetupPolicy(alloc, tmp.dir, remote_rule_config);
    defer policy.destroy();
    try tmp.dir.createDirPath(io_mod.getIo(), ".local/share/com.vercel.cli");
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = ".local/share/com.vercel.cli/auth.json",
        .data = "{\"token\":\"fx-expired-token\",\"expiresAt\":1700000000}",
    });
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    policy.remote_host.env = .{ .home = home };
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = alloc,
        .sandbox_policy = policy,
        .workspace_root = "/Users/example/work",
        .mcp_input_responder = form_responder,
        .remote_setup = .{ .allowed = true, .session_key = "session-a", .turn_id = 5 },
    };
    const text = (try remoteSetupRefusal(ctx, arena_state.allocator(), "zig build test", .remote)) orelse return error.TestExpectedRefusal;
    try std.testing.expectEqualStrings(remote_e6_text, text);
}

test "a canceled remote setup starts nothing and ends the run canceled" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const policy = try loadRemoteSetupPolicy(std.testing.allocator, tmp.dir, remote_rule_config);
    defer policy.destroy();
    try primeRemoteLoginUser(policy);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var cancel = std.atomic.Value(bool).init(true);
    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = std.testing.allocator,
        .sandbox_policy = policy,
        .workspace_root = "/Users/example/work",
        .cancel_flag = &cancel,
        .mcp_input_responder = form_responder,
        .remote_setup = .{ .allowed = true, .session_key = "session-a", .turn_id = 5 },
    };
    try std.testing.expectError(error.Cancelled, remoteSetupRefusal(ctx, arena_state.allocator(), "zig build test", .remote));
}

test "a ready remote setup lets the run go on, and the run is placed with its launch" {
    try self_exe.requireInstalledForTest();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const policy = try loadRemoteSetupPolicy(std.testing.allocator, tmp.dir, remote_ready_config);
    defer policy.destroy();
    try primeRemoteLoginUser(policy);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The workspace must exist: a built-in run keys its state folder by the canonical path (spec L5).
    try tmp.dir.createDirPath(io_mod.getIo(), "work");
    const workspace = try io_mod.dirRealpathAlloc(arena, tmp.dir, "work");
    const key = try sandbox_runner.repoKey(arena, "usr_1", workspace);
    try sandbox_runner.writeConsentForTest(arena, policy.fx_home, key, "team_1", "prj_1", 1_800_000_000);
    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = std.testing.allocator,
        .sandbox_policy = policy,
        .workspace_root = workspace,
        .mcp_input_responder = form_responder,
        .remote_setup = .{ .allowed = true, .session_key = "session-a", .turn_id = 5 },
    };
    try std.testing.expectEqual(@as(?[]const u8, null), try remoteSetupRefusal(ctx, arena, "zig build test", .remote));
    var refusal: sandbox_runner.Refusal = .{};
    const placed = try tool_admission.placeShellCommand(policy, arena, workspace, "zig build test", true, .remote, &refusal);
    try std.testing.expectEqual(command_environment.Placement.remote, placed.placement);
    try std.testing.expect(placed.launch != null);
}

test "a built-in remote run with no config is admitted, and a refused setup starts nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const alloc = std.testing.allocator;
    const policy = try loadRemoteSetupPolicy(alloc, tmp.dir, null);
    defer policy.destroy();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Admission checks the cwd inside the workspace, so the workspace must exist.
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");

    // Admission admits the run as a remote run, so it reaches the setup.
    try std.testing.expect(
        (try tool_admission.shellRunRefusalTexts(arena, policy, root, "zig build test", .{ .runner = .remote }, true)) == null,
    );
    const command_ctx: command_admission.CommandContext = .{
        .command = "zig build test",
        .resolved_cwd = root,
        .target_os = builtin.target.os.tag,
        .placement = .remote,
    };
    // The default context is a sub-agent's: its setup is refused, and nothing starts.
    const ctx: tool_dispatch.DispatchContext = .{ .allocator = arena, .sandbox_policy = policy, .workspace_root = root };
    const start = try placeRunStart(ctx, arena, command_admission.AdmissionFingerprint.init(command_ctx), command_ctx, .remote);
    switch (start) {
        .placed => return error.TestUnexpectedPlacement,
        .refused => |result| try std.testing.expectEqualStrings(remote_e10_text, result.failure),
    }
}

test "a shell placement refusal gives the plain provider reason as display text" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const policy = try loadRemoteSetupPolicy(std.testing.allocator, tmp.dir, remote_ready_config);
    defer policy.destroy();
    try primeRemoteLoginUser(policy);
    policy.provider.state = .unavailable;
    policy.provider.reason = "fx-test \"reason";
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io_mod.getIo(), "work");
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, "work");
    const key = try sandbox_runner.repoKey(arena, "usr_1", root);
    try sandbox_runner.writeConsentForTest(arena, policy.fx_home, key, "team_1", "prj_1", 1_800_000_000);
    const command_ctx: command_admission.CommandContext = .{
        .command = "zig build test",
        .resolved_cwd = root,
        .target_os = builtin.target.os.tag,
        .placement = .remote,
    };
    var display: ?[]u8 = null;
    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = arena,
        .sandbox_policy = policy,
        .workspace_root = root,
        .mcp_input_responder = form_responder,
        .remote_setup = .{ .allowed = true, .session_key = "session-a", .turn_id = 5 },
        .display_output_sink = &display,
    };
    const start = try placeRunStart(ctx, arena, command_admission.AdmissionFingerprint.init(command_ctx), command_ctx, .remote);
    switch (start) {
        .placed => return error.TestUnexpectedPlacement,
        .refused => |result| try std.testing.expect(std.mem.find(u8, result.failure, "the sandbox provider cannot be used: fx-test &quot;reason") != null),
    }
    const plain = display orelse return error.TestExpectedDisplay;
    try std.testing.expectEqualStrings(tool_admission.refusal_prefix ++ "the sandbox provider cannot be used: fx-test \"reason", plain);
}

test "a settings read refusal fills the display sink with the plain settings path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home_name = "bad\x1b[31m\x07\n\"home";
    try tmp.dir.createDirPath(io_mod.getIo(), home_name ++ "/sandbox");
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = home_name ++ "/sandbox/config.json", .data = remote_rule_config });
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = home_name ++ "/settings.json", .data = "not json" });
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx_home = try io_mod.dirRealpathAlloc(arena, tmp.dir, home_name);
    const policy = try sandbox_runner.load(std.testing.allocator, fx_home, "/Users/example", "/usr/bin:/bin");
    defer policy.destroy();
    policy.remote_host.env = .{ .vercel_token = remote_test_token, .home = "/Users/example" };
    try primeRemoteLoginUser(policy);
    var display: ?[]u8 = null;
    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = arena,
        .sandbox_policy = policy,
        .workspace_root = "/Users/example/work",
        .mcp_input_responder = form_responder,
        .remote_setup = .{ .allowed = true, .session_key = "session-a", .turn_id = 5 },
        .display_output_sink = &display,
    };
    const text = (try remoteSetupRefusal(ctx, arena, "zig build test", .remote)) orelse return error.TestExpectedRefusal;
    try std.testing.expect(std.mem.find(u8, text, "could not read settings ") != null);
    try std.testing.expect(std.mem.find(u8, text, "bad\\x1b[31m\\x07\\x0a&quot;home/settings.json") != null);
    try std.testing.expect(std.mem.findScalar(u8, text, 0x1b) == null);
    const plain = display orelse return error.TestExpectedDisplay;
    try std.testing.expect(std.mem.find(u8, plain, "could not read settings ") != null);
    try std.testing.expect(std.mem.find(u8, plain, "bad\\x1b[31m\\x07\\x0a\"home/settings.json") != null);
    try std.testing.expect(std.mem.findScalar(u8, plain, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, plain, 0x07) == null);
    try std.testing.expect(std.mem.findScalar(u8, plain, '\n') == null);
}

test "an ensureRemote refusal fills the display sink with the plain workspace folder" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const policy = try loadRemoteSetupPolicy(std.testing.allocator, tmp.dir, remote_rule_config);
    defer policy.destroy();
    try primeRemoteLoginUser(policy);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io_mod.getIo(), "work");
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, "work");
    const missing_root = try arena.print("{s}/bad\x1b[31m\x07\n\"ws", .{root});
    var display: ?[]u8 = null;
    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = arena,
        .sandbox_policy = policy,
        .workspace_root = missing_root,
        .mcp_input_responder = form_responder,
        .remote_setup = .{ .allowed = true, .session_key = "session-a", .turn_id = 5 },
        .display_output_sink = &display,
    };
    const text = (try remoteSetupRefusal(ctx, arena, "zig build test", .remote)) orelse return error.TestExpectedRefusal;
    try std.testing.expect(std.mem.find(u8, text, "the workspace folder ") != null);
    try std.testing.expect(std.mem.find(u8, text, "bad\\x1b[31m\\x07\\x0a&quot;ws could not be resolved") != null);
    try std.testing.expect(std.mem.findScalar(u8, text, 0x1b) == null);
    const plain = display orelse return error.TestExpectedDisplay;
    try std.testing.expect(std.mem.find(u8, plain, "bad\\x1b[31m\\x07\\x0a\"ws could not be resolved") != null);
    try std.testing.expect(std.mem.findScalar(u8, plain, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, plain, 0x07) == null);
    try std.testing.expect(std.mem.findScalar(u8, plain, '\n') == null);
}

test "a run whose provider failed to prepare is refused, and starts nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const policy = try loadRemoteSetupPolicy(std.testing.allocator, tmp.dir, remote_ready_config);
    defer policy.destroy();
    try primeRemoteLoginUser(policy);
    policy.provider.state = .unavailable;
    policy.provider.reason = "fx-test-reason";
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io_mod.getIo(), "work");
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, "work");
    const key = try sandbox_runner.repoKey(arena, "usr_1", root);
    try sandbox_runner.writeConsentForTest(arena, policy.fx_home, key, "team_1", "prj_1", 1_800_000_000);
    const command_ctx: command_admission.CommandContext = .{
        .command = "zig build test",
        .resolved_cwd = root,
        .target_os = builtin.target.os.tag,
        .placement = .remote,
    };
    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = arena,
        .sandbox_policy = policy,
        .workspace_root = root,
        .mcp_input_responder = form_responder,
        .remote_setup = .{ .allowed = true, .session_key = "session-a", .turn_id = 5 },
    };
    const start = try placeRunStart(ctx, arena, command_admission.AdmissionFingerprint.init(command_ctx), command_ctx, .remote);
    switch (start) {
        .placed => return error.TestUnexpectedPlacement,
        .refused => |result| {
            try std.testing.expect(std.mem.startsWith(u8, result.failure, tool_admission.refusal_prefix ++ "the sandbox provider cannot be used: "));
            try std.testing.expect(std.mem.find(u8, result.failure, "fx-test-reason") != null);
        },
    }
}

test "placeRunStart refuses an unconsented repo without channel and allows isolated once consented" {
    try self_exe.requireInstalledForTest();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const isolated_ready_config = "{\"rules\":[{\"command\":\"zig build*\",\"runner\":\"isolated\"}],\"remote\":{\"backend\":\"vercel\",\"team_id\":\"team_1\",\"team_slug\":\"acme\",\"project_id\":\"prj_1\",\"project_name\":\"fx-sandbox\",\"user_id\":\"usr_1\",\"confirmed_at\":\"2026-11-21T10:00:00Z\"}}";
    const policy = try loadRemoteSetupPolicy(std.testing.allocator, tmp.dir, isolated_ready_config);
    defer policy.destroy();
    try primeRemoteLoginUser(policy);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io_mod.getIo(), "work");
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, "work");
    const command_ctx: command_admission.CommandContext = .{
        .command = "zig build test",
        .resolved_cwd = root,
        .target_os = builtin.target.os.tag,
        .placement = .isolated,
    };
    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = arena,
        .sandbox_policy = policy,
        .workspace_root = root,
        .remote_setup = .{ .allowed = true, .session_key = "session-a", .turn_id = 5 },
    };
    const unconsented = try placeRunStart(ctx, arena, command_admission.AdmissionFingerprint.init(command_ctx), command_ctx, null);
    switch (unconsented) {
        .placed => return error.TestUnexpectedPlacement,
        .refused => |result| try std.testing.expectEqualStrings(remote_e7_text, result.failure),
    }

    const key = try sandbox_runner.repoKey(arena, "usr_1", root);
    try sandbox_runner.writeConsentForTest(arena, policy.fx_home, key, "team_1", "prj_1", 1_800_000_000);
    const consented = try placeRunStart(ctx, arena, command_admission.AdmissionFingerprint.init(command_ctx), command_ctx, null);
    switch (consented) {
        .refused => return error.TestUnexpectedPlacement,
        .placed => |approved| {
            try std.testing.expectEqual(command_environment.Placement.isolated, approved.ctx.placement);
            try std.testing.expect(approved.ctx.sandbox != null);
        },
    }
}

test "remoteSetupRefusal reads live sandbox_team and sandbox_project settings and refuses unreadable settings" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const policy = try loadRemoteSetupPolicy(std.testing.allocator, tmp.dir, remote_ready_config);
    defer policy.destroy();
    try primeRemoteLoginUser(policy);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io_mod.getIo(), "work");
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, "work");
    const key = try sandbox_runner.repoKey(arena, "usr_1", root);
    try sandbox_runner.writeConsentForTest(arena, policy.fx_home, key, "team_1", "prj_1", 1_800_000_000);
    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = std.testing.allocator,
        .sandbox_policy = policy,
        .workspace_root = root,
        .remote_setup = .{ .allowed = true, .session_key = "session-a", .turn_id = 5 },
    };

    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "fxhome/settings.json",
        .data = "{\"sandbox_team\":\"acme\",\"sandbox_project\":\"fx-sandbox\"}",
    });
    try std.testing.expectEqual(@as(?[]const u8, null), try remoteSetupRefusal(ctx, arena, "zig build test", .remote));

    // Updating settings.json without reloading Policy takes effect on the next call.
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "fxhome/settings.json",
        .data = "{\"sandbox_team\":\"other-team\",\"sandbox_project\":\"fx-sandbox\"}",
    });
    const changed = (try remoteSetupRefusal(ctx, arena, "zig build test", .remote)) orelse return error.TestExpectedRefusal;
    try std.testing.expectEqualStrings(remote_e7_text, changed);

    // A malformed settings file refuses with a clear settings error.
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "fxhome/settings.json",
        .data = "{not valid json",
    });
    const broken = (try remoteSetupRefusal(ctx, arena, "zig build test", .remote)) orelse return error.TestExpectedRefusal;
    try std.testing.expect(std.mem.find(u8, broken, "could not read settings") != null);
}

test "remoteSetupRefusal ignores malformed workspace .fx.json" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const policy = try loadRemoteSetupPolicy(std.testing.allocator, tmp.dir, remote_ready_config);
    defer policy.destroy();
    try primeRemoteLoginUser(policy);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io_mod.getIo(), "work");
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "work/.fx.json",
        .data = "{not valid json}",
    });
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "fxhome/settings.json",
        .data = "{\"sandbox_team\":\"acme\",\"sandbox_project\":\"fx-sandbox\"}",
    });
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, "work");
    const key = try sandbox_runner.repoKey(arena, "usr_1", root);
    try sandbox_runner.writeConsentForTest(arena, policy.fx_home, key, "team_1", "prj_1", 1_800_000_000);
    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = std.testing.allocator,
        .sandbox_policy = policy,
        .workspace_root = root,
        .remote_setup = .{ .allowed = true, .session_key = "session-a", .turn_id = 5 },
    };

    try std.testing.expectEqual(@as(?[]const u8, null), try remoteSetupRefusal(ctx, arena, "zig build test", .remote));
}

test "runner with the runner field off gets the unknown field result that foo gets" {
    const alloc = std.testing.allocator;
    const off: tool_dispatch.DispatchContext = .{ .allocator = alloc };
    const foo = try decodeFailureText(alloc, off, "{\"action\":\"run\",\"command\":\"true\",\"foo\":\"remote\"}");
    defer alloc.free(foo);
    const runner = try decodeFailureText(alloc, off, "{\"action\":\"run\",\"command\":\"true\",\"runner\":\"remote\"}");
    defer alloc.free(runner);
    const renamed = try std.mem.replaceOwned(u8, alloc, foo, "foo", "runner");
    defer alloc.free(renamed);
    try std.testing.expectEqualStrings(renamed, runner);
    try std.testing.expect(std.mem.find(u8, runner, "runner is not accepted for run.") != null);
}

test "runner with the runner field on is accepted for run as local or remote" {
    const alloc = std.testing.allocator;
    // decode reads only whether a policy is present, so an unused value is enough.
    var policy: sandbox_runner.Policy = undefined;
    const on: tool_dispatch.DispatchContext = .{ .allocator = alloc, .sandbox_policy = &policy };
    const cases = [_]struct { word: []const u8, want: sandbox_runner.Request }{
        .{ .word = "local", .want = .local },
        .{ .word = "remote", .want = .remote },
    };
    for (cases) |case| {
        const args = try alloc.print("{{\"action\":\"run\",\"command\":\"true\",\"runner\":\"{s}\"}}", .{case.word});
        defer alloc.free(args);
        const decoded = try decode(on, args);
        switch (decoded) {
            .input => |input| {
                defer input.deinit(alloc);
                try std.testing.expectEqual(case.want, input.as(OwnedInput).runner.?);
            },
            .failure => |reason| {
                defer alloc.free(reason);
                return error.TestUnexpectedResult;
            },
        }
    }
}

test "runner with a value other than local or remote is refused before anything runs" {
    const alloc = std.testing.allocator;
    var policy: sandbox_runner.Policy = undefined;
    const on: tool_dispatch.DispatchContext = .{ .allocator = alloc, .sandbox_policy = &policy };
    for ([_][]const u8{
        "{\"action\":\"run\",\"command\":\"true\",\"runner\":\"gpu\"}",
        "{\"action\":\"run\",\"command\":\"true\",\"runner\":3}",
    }) |args| {
        const reason = try decodeFailureText(alloc, on, args);
        defer alloc.free(reason);
        try std.testing.expectEqualStrings("runner must be \"local\" or \"remote\"", reason);
    }
}

test "runner on interact or stop gets the existing correction for a field the action does not take" {
    const alloc = std.testing.allocator;
    var policy: sandbox_runner.Policy = undefined;
    const on: tool_dispatch.DispatchContext = .{ .allocator = alloc, .sandbox_policy = &policy };
    const interact = try decodeFailureText(alloc, on, "{\"action\":\"interact\",\"session_id\":\"s1\",\"runner\":\"remote\"}");
    defer alloc.free(interact);
    try std.testing.expect(std.mem.find(u8, interact, "runner is not accepted for interact.") != null);
    const stop = try decodeFailureText(alloc, on, "{\"action\":\"stop\",\"session_id\":\"s1\",\"runner\":\"remote\"}");
    defer alloc.free(stop);
    try std.testing.expect(std.mem.find(u8, stop, "runner is not accepted for stop.") != null);
}

test "a runner key does not change which action a call's fields fit" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { args: []const u8, action: ?[]const u8 }{
        .{ .args = "{\"command\":\"ls\",\"runner\":\"remote\"}", .action = "run" },
        .{ .args = "{\"session_id\":\"shell-1\",\"chars\":\"y\",\"runner\":\"remote\"}", .action = "interact" },
        .{ .args = "{\"runner\":\"remote\"}", .action = null },
        .{ .args = "{}", .action = null },
    };
    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, case.args, .{});
        defer parsed.deinit();
        const inferred = inferAction(parsed.value.object);
        if (case.action) |expected| {
            try std.testing.expectEqualStrings(expected, inferred orelse return error.TestExpectedEqual);
        } else {
            try std.testing.expectEqual(@as(?[]const u8, null), inferred);
        }
    }
}

test "a call that names only runner is refused like an empty call" {
    const alloc = std.testing.allocator;
    var policy: sandbox_runner.Policy = undefined;
    const on: tool_dispatch.DispatchContext = .{ .allocator = alloc, .sandbox_policy = &policy };
    const runner_only = try decodeFailureText(alloc, on, "{\"runner\":\"remote\"}");
    defer alloc.free(runner_only);
    const empty = try decodeFailureText(alloc, on, "{}");
    defer alloc.free(empty);
    try std.testing.expectEqualStrings(empty, runner_only);
    try std.testing.expect(std.mem.find(u8, empty, "action is required.") != null);
}

test "runner on a run with the runner field off is refused as an unknown field, with no action problem" {
    const alloc = std.testing.allocator;
    const off: tool_dispatch.DispatchContext = .{ .allocator = alloc };
    const text = try decodeFailureText(alloc, off, "{\"action\":\"run\",\"command\":\"true\",\"runner\":\"remote\"}");
    defer alloc.free(text);
    try std.testing.expectEqualStrings(
        "{\"error\":{\"code\":\"invalid_shell_request\",\"executed\":false,\"problems\":[\"runner is not accepted for run.\"]}}",
        text,
    );
}

test "a suggested retry keeps a valid runner with the field on and adds none with it off" {
    const alloc = std.testing.allocator;
    var policy: sandbox_runner.Policy = undefined;
    const on: tool_dispatch.DispatchContext = .{ .allocator = alloc, .sandbox_policy = &policy };
    const off: tool_dispatch.DispatchContext = .{ .allocator = alloc };
    const with_field = try decodeFailureText(alloc, on, "{\"command\":\"true\",\"runner\":\"remote\"}");
    defer alloc.free(with_field);
    try std.testing.expect(std.mem.find(
        u8,
        with_field,
        "\"retry_with\":{\"action\":\"run\",\"command\":\"true\",\"runner\":\"remote\"}",
    ) != null);
    const without_field = try decodeFailureText(alloc, off, "{\"command\":\"true\",\"runner\":\"remote\"}");
    defer alloc.free(without_field);
    try std.testing.expect(std.mem.find(u8, without_field, "retry_with") == null);
}

test "shell timeout minimum is enforced before correction and execution" {
    const alloc = std.testing.allocator;
    const zero = try decode(.{ .allocator = alloc }, "{\"action\":\"run\",\"command\":\"true\",\"timeout_ms\":0}");
    switch (zero) {
        .input => |input| {
            input.deinit(alloc);
            return error.TestUnexpectedResult;
        },
        .failure => |failure| {
            defer alloc.free(failure);
            var parsed = try std.json.parseFromSlice(std.json.Value, alloc, failure, .{});
            defer parsed.deinit();
            const detail = parsed.value.object.get("error").?.object;
            try std.testing.expectEqualStrings("invalid_shell_request", detail.get("code").?.string);
            try std.testing.expect(!detail.get("executed").?.bool);
            try std.testing.expect(detail.get("retry_with") == null);
        },
    }
    for ([_][]const u8{
        "{\"action\":\"run\",\"command\":\"true\"}",
        "{\"action\":\"run\",\"command\":\"true\",\"timeout_ms\":1}",
    }) |args| {
        const decoded = try decode(.{ .allocator = alloc }, args);
        switch (decoded) {
            .input => |input| input.deinit(alloc),
            .failure => |failure| {
                alloc.free(failure);
                return error.TestUnexpectedResult;
            },
        }
    }
}

fn expectShellRepair(arguments: []const u8, expected: ?[]const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const contract: tool_repair.Contract = .{ .fields = &.{
        .{ .name = "action", .expected = .string, .required = true },
        .{ .name = "command", .expected = .string },
        .{ .name = "session_id", .expected = .string },
        .{ .name = "chars", .expected = .string },
    } };
    const outcome = try tool_repair.validateThenRepair(arena_state.allocator(), contract, input_rules, arguments);
    const wanted = expected orelse return std.testing.expect(outcome == .invalid);
    if (std.mem.eql(u8, wanted, arguments)) return std.testing.expect(outcome == .valid);
    try std.testing.expect(outcome == .repaired);
    try std.testing.expectEqualStrings(wanted, outcome.repaired.arguments_json);
}

test "shell intake runs a command line DeepSeek wrote as the action, and only then" {
    // deepseek/deepseek-v4.1-flash-1017 on the AI Gateway sent this shape.
    try expectShellRepair(
        "{\"action\": \"cd /w && which uv python3; uv --version 2>&1 | head -2\"}",
        "{\"action\":\"run\",\"command\":\"cd /w && which uv python3; uv --version 2>&1 | head -2\"}",
    );
    // Moving the command makes the placeholder session a field run does not
    // take, which the next round drops.
    try expectShellRepair("{\"action\":\"git status\",\"session_id\":\"none\",\"chars\":\"\"}", "{\"action\":\"run\",\"chars\":\"\",\"command\":\"git status\"}");
    // A valid call keeps its bytes.
    try expectShellRepair("{\"action\": \"run\", \"command\": \"ls\"}", "{\"action\": \"run\", \"command\": \"ls\"}");
    // One bare word may be a misspelled action, and a session's fields mean
    // the call is not a new run.
    try expectShellRepair("{\"action\":\"execute\"}", null);
    try expectShellRepair("{\"action\":\"ls\"}", null);
    try expectShellRepair("{\"action\":\"cd src && make\",\"session_id\":\"shell-1\"}", null);
    try expectShellRepair("{\"action\":\"cd src && make\",\"command\":\"make\"}", null);
}

test "shell action repair rejects leaked markup, bad prefixes, NUL, and oversize values while preserving valid repairs" {
    const tokens = [_][]const u8{
        "<arg_key>",         "</arg_key>",    "<arg_value>",  "</arg_value>",
        "｜DSML｜",
        "<|DSML|",           "<parameter",    "</parameter>", "</invoke>",
        "</function_calls>", "<tool_call>",   "</tool_call>", "<minimax:tool_call>",
        "<|im_end|>",        "<|endoftext|>",
    };
    const alloc = std.testing.allocator;
    for (tokens) |tok| {
        const js = try alloc.print("{{\"action\":\"echo '{s}'\"}}", .{tok});
        defer alloc.free(js);
        try expectShellRepair(js, null);
    }
    const bad = [_][]const u8{
        "run>out",      "RUN<in",         "run\"x",      "interact<in",   "stop>x",     "STOP\"x",
        "run \">",      "run\t\">",       "run\n\">\n",  "run\r\">",      "run\x0b\">", "run\x0c\">",
        "  RUN  \">  ", "interact\t\">x", "stop\x0b\">", "echo hi\x00ok", "",           "  \t\n ",
        "runn",         "RUN",            "run-tests",   "pwd",           " run ",
    };
    for (bad) |action| {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try out.writer.writeAll("{\"action\":");
        try text_utils.writeJsonCompact(action, &out.writer);
        try out.writer.writeByte('}');
        try expectShellRepair(out.written(), null);
    }
    try expectShellRepair("{\"action\":\"run>out\",\"command\":\"echo ok\"}", null);
    try expectShellRepair("{\"action\":\"echo ok\",\"command\":\"echo ok\"}", null);
    try expectShellRepair("{\"action\":\"echo ok\",\"chars\":\"x\"}", null);
    try expectShellRepair("{\"action\":\"echo ok\",\"force\":true}", null);
    try expectShellRepair("{\"action\":\"run\",\"command\":\"echo '<arg_key>'\"}", "{\"action\":\"run\",\"command\":\"echo '<arg_key>'\"}");
    try expectShellRepair("{\"action\":\"run\",\"command\":\"run>out\"}", "{\"action\":\"run\",\"command\":\"run>out\"}");
    const good = [_][]const u8{
        "cd src && make", "ls -la",        "cat < in.txt", "./script.sh",   "run --help",
        "run_tests.sh",   "run=1 echo ok", "run; echo ok", "<in.txt wc -l", "  echo hi  ",
    };
    for (good) |action| {
        const in_js = try alloc.print("{{\"action\":\"{s}\"}}", .{action});
        defer alloc.free(in_js);
        const exp_js = try alloc.print("{{\"action\":\"run\",\"command\":\"{s}\"}}", .{action});
        defer alloc.free(exp_js);
        try expectShellRepair(in_js, exp_js);
    }
    try expectShellRepair("{\"action\":\"echo ok\",\"session_id\":\"none\",\"chars\":\"\",\"force\":false}", "{\"action\":\"run\",\"chars\":\"\",\"force\":false,\"command\":\"echo ok\"}");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const over = try arena.alloc(u8, terminal_contracts.max_command_bytes + 1);
    @memset(over, 'a');
    over[1] = ' ';
    var obj: std.json.ObjectMap = .empty;
    try obj.put(arena, "action", .{ .string = over });
    try std.testing.expect((try repairCommandInAction(null, arena, &obj)) == null);
    try std.testing.expectEqual(ActionClassification.too_long, classifyAction(.{ .string = over }));
    try std.testing.expect(std.mem.find(u8, try invalidActionProblem(arena, .{ .string = over }, .too_long), "65536") != null);
    try obj.put(arena, "action", .{ .string = over[0..terminal_contracts.max_command_bytes] });
    try std.testing.expectEqualStrings("action", (try repairCommandInAction(null, arena, &obj)).?);
}

fn actionProblemFor(alloc: Allocator, args_json: []const u8) ![]u8 {
    const corr = try requestCorrectionFor(alloc, alloc, args_json, true, false);
    defer alloc.free(corr);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, corr, .{});
    defer parsed.deinit();
    const err = parsed.value.object.get("error").?.object;
    try std.testing.expectEqualStrings("invalid_shell_request", err.get("code").?.string);
    try std.testing.expect(!err.get("executed").?.bool);
    try std.testing.expect(err.get("retry_with") == null);
    try std.testing.expect((try tool_result_errors.inspectTerminalActionFieldCorrection(corr)) != null);
    const problem = err.get("problems").?.array.items[0].string;
    try std.testing.expect(text_utils.isTerminalSafe(problem));
    return try alloc.dupe(u8, problem);
}

test "shell action correction names the invalid action problem across all five formats" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expect(std.mem.find(u8, try actionProblemFor(a, "{\"action\":7}"), "number") != null);
    try std.testing.expect(std.mem.find(u8, try actionProblemFor(a, "{\"action\":true}"), "boolean") != null);
    try std.testing.expect(std.mem.find(u8, try actionProblemFor(a, "{\"action\":{}}"), "object") != null);
    try std.testing.expect(std.mem.find(u8, try actionProblemFor(a, "{\"action\":[]}"), "array") != null);
    try std.testing.expect(std.mem.find(u8, try actionProblemFor(a, "{\"action\":null}"), "null") != null);
    const p_empty = try actionProblemFor(a, "{\"action\":\"\"}");
    try std.testing.expect(std.mem.find(u8, p_empty, "empty") != null);
    try std.testing.expectEqualStrings(p_empty, try actionProblemFor(a, "{\"action\":\" \\t\\n\"}"));
    const p_order = try actionProblemFor(a, "{\"action\":\"" ++ text_utils.repeat("a", 32) ++ "</arg_value><arg_key>\"}");
    try std.testing.expect(std.mem.find(u8, p_order, "<arg_key>") != null and std.mem.find(u8, p_order, "</arg_value>") == null);
    const p_u2 = try actionProblemFor(a, "{\"action\":\"" ++ text_utils.repeat("\xc3\xa9", 20) ++ "<arg_key>\"}");
    try std.testing.expect(std.mem.find(u8, p_u2, text_utils.repeat("\xc3\xa9", 16)) != null and std.mem.find(u8, p_u2, text_utils.repeat("\xc3\xa9", 17)) == null);
    const p_u3 = try actionProblemFor(a, "{\"action\":\"a" ++ text_utils.repeat("\xe4\xb8\xad", 15) ++ "<arg_key>\"}");
    try std.testing.expect(std.mem.find(u8, p_u3, text_utils.repeat("\xe4\xb8\xad", 10)) != null and std.mem.find(u8, p_u3, text_utils.repeat("\xe4\xb8\xad", 11)) == null);
    const p_ansi = try actionProblemFor(a, "{\"action\":\"echo \\u001b[31mred <arg_key>\"}");
    try std.testing.expect(std.mem.findScalar(u8, p_ansi, 0x1b) == null and std.mem.find(u8, p_ansi, "<arg_key>") != null);
    const p_ia = try actionProblemFor(a, "{\"action\":\"interact<arg_key>a\"}");
    const p_ib = try actionProblemFor(a, "{\"action\":\"interact<arg_key>b\"}");
    const p_sb = try actionProblemFor(a, "{\"action\":\"stop<arg_key>b\"}");
    try std.testing.expect(!std.mem.eql(u8, p_ia, p_ib) and !std.mem.eql(u8, p_ib, p_sb) and !std.mem.eql(u8, p_ia, p_sb));
    const p_gt = try actionProblemFor(a, "{\"action\":\"run>out\"}");
    const p_qt = try actionProblemFor(a, "{\"action\":\"run\\\"x\"}");
    const p_runn = try actionProblemFor(a, "{\"action\":\"runn\"}");
    try std.testing.expect(!std.mem.eql(u8, p_gt, p_qt) and std.mem.find(u8, p_gt, "run>out") != null and std.mem.find(u8, p_qt, "run\"x") != null);
    try std.testing.expect(!std.mem.eql(u8, p_gt, try std.mem.replaceOwned(u8, a, p_runn, "runn", "run>out")));
    try std.testing.expect(std.mem.find(u8, p_runn, "runn") != null and !std.mem.eql(u8, p_runn, p_empty));
    const p_nul = try actionProblemFor(a, "{\"action\":\"echo\\u0000hi\"}");
    try std.testing.expect(std.mem.findScalar(u8, p_nul, 0) == null and std.mem.find(u8, p_nul, "NUL") != null);
    const p_cmd = try actionProblemFor(a, "{\"action\":\"cd src && make\",\"session_id\":\"s1\"}");
    try std.testing.expect(std.mem.find(u8, p_cmd, "cd src && make") != null);
}

test "invalid shell action preview masks secrets before truncating" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const pat_body = text_utils.repeat("A", 36);
    const pat = "ghp_" ++ pat_body;

    // A full GitHub PAT as `action` must be masked before the 32-byte preview
    // cut, so no truncated token prefix survives into diagnostic reports.
    const p_bare = try actionProblemFor(a, "{\"action\":\"" ++ pat ++ "\"}");
    try std.testing.expect(std.mem.find(u8, p_bare, "AAAAAA") == null);
    try std.testing.expect(std.mem.find(u8, p_bare, "ghp_") == null);

    // Same across leaked markup, known prefix, NUL byte, and Bearer tokens.
    const p_markup = try actionProblemFor(a, "{\"action\":\"" ++ pat ++ "<arg_key>\"}");
    try std.testing.expect(std.mem.find(u8, p_markup, "AAAAAA") == null);
    try std.testing.expect(std.mem.find(u8, p_markup, "<arg_key>") != null);

    const p_prefix = try actionProblemFor(a, "{\"action\":\"run>" ++ pat ++ "\"}");
    try std.testing.expect(std.mem.find(u8, p_prefix, "AAAAAA") == null);

    const p_nul = try actionProblemFor(a, "{\"action\":\"" ++ pat ++ "\\u0000x\"}");
    try std.testing.expect(std.mem.find(u8, p_nul, "AAAAAA") == null);

    const p_bearer = try actionProblemFor(a, "{\"action\":\"Bearer " ++ text_utils.repeat("B", 32) ++ "\"}");
    try std.testing.expect(std.mem.find(u8, p_bearer, "BBBBBB") == null);
}

test "shell intake drops a placeholder for a field the action does not take" {
    // DeepSeek fills every advertised field; "none" means no session.
    try expectShellRepair(
        "{\"command\":\"ls\",\"session_id\":\"none\",\"action\":\"run\",\"force\":false,\"chars\":\"\"}",
        "{\"command\":\"ls\",\"action\":\"run\",\"force\":false,\"chars\":\"\"}",
    );
    try expectShellRepair("{\"command\":\"ls\",\"session_id\":\"shell-1\",\"action\":\"run\"}", null);
}

test "a run with no command gets one clear problem" {
    // Mish's trace: deepseek/deepseek-v4.1-flash-1017 sent exactly this. No
    // field holds the command, so nothing can repair it.
    try expectShellRepair("{\"action\": \"run\"}", null);
    const correction = try requestCorrectionFor(std.testing.allocator, std.testing.allocator, "{\"action\": \"run\"}", true, false);
    defer std.testing.allocator.free(correction);
    try std.testing.expectEqualStrings(
        "{\"error\":{\"code\":\"invalid_shell_request\",\"executed\":false,\"problems\":[\"command is required for run.\"]}}",
        correction,
    );
}

test "shell request correction suggests only unambiguous repairs without executing" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { input: []const u8, retry: ?[]const u8 }{
        .{ .input = "{\"command\":\"sleep 30\",\"timeout_ms\":\"40000\",\"yield_time_ms\":\"30000\"}", .retry = "{\"action\":\"run\",\"command\":\"sleep 30\",\"yield_time_ms\":30000,\"timeout_ms\":40000}" },
        .{ .input = "{\"request\":{\"command\":\"sleep 30\"},\"yield_time_ms\":\"30000\"}", .retry = "{\"action\":\"run\",\"command\":\"sleep 30\",\"yield_time_ms\":30000}" },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"background\":null}", .retry = "{\"action\":\"run\",\"command\":\"true\"}" },
        .{ .input = "{\"request\":\"{\\\"action\\\":\\\"run\\\",\\\"command\\\":\\\"true\\\"}\"}", .retry = "{\"action\":\"run\",\"command\":\"true\"}" },
        .{ .input = "{\"request\":{\"action\":\"run\",\"command\":\"true\"}}", .retry = "{\"action\":\"run\",\"command\":\"true\"}" },
        .{ .input = "{\"action\":\"interact\",\"session_id\":\"shell-3\",\"yield_time_ms\":\"1000\",\"unused\":null}", .retry = "{\"action\":\"interact\",\"yield_time_ms\":1000,\"session_id\":\"shell-3\"}" },
        .{ .input = "{\"command\":\"true\",\"tty\":true}", .retry = null },
        .{ .input = "{}", .retry = null },
        .{ .input = "{\"action\":null,\"command\":\"true\"}", .retry = null },
        .{ .input = "{\"session_id\":\"shell-3\"}", .retry = null },
        .{ .input = "{\"command\":\"true\",\"session_id\":\"shell-3\"}", .retry = null },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"background\":true}", .retry = null },
        // A shell that is no host's login shell: the decoder drops a `shell`
        // naming the login shell on a run without a terminal, so a common path
        // such as /bin/bash would make this case depend on the host.
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"profile\":\"clean\",\"shell\":{\"kind\":\"executable\",\"path\":\"/opt/example/bin/bash\"}}", .retry = null },
        .{ .input = "{\"request\":{\"action\":\"run\",\"command\":\"true\",\"yield_time_ms\":\"1000\",\"timeout_ms\":0}}", .retry = null },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"yield_time_ms\":4294967296}", .retry = null },
        .{ .input = "{\"action\":\"stop\",\"session_id\":\"shell-3\",\"force\":\"true\"}", .retry = null },
        .{ .input = "{\"request\":{\"action\":\"run\",\"command\":\"true\"},\"command\":\"false\"}", .retry = null },
        // Text nested deeper than tool input may be, and an object encoded
        // twice, are refused without a suggestion.
        .{ .input = "{\"request\":\"" ++ text_utils.repeat("{\\\"a\\\":", 300) ++ "1" ++ text_utils.repeat("}", 300) ++ "\",\"yield_time_ms\":1}", .retry = null },
        .{ .input = "{\"request\":\"{\\\"action\\\":\\\"run\\\",\\\"command\\\":\\\"true\\\",\\\"x\\\":" ++ text_utils.repeat("{\\\"a\\\":", 300) ++ "1" ++ text_utils.repeat("}", 300) ++ "}\",\"yield_time_ms\":1}", .retry = null },
        .{ .input = "{\"request\":\"\\\"{\\\\\\\"action\\\\\\\":\\\\\\\"run\\\\\\\",\\\\\\\"command\\\\\\\":\\\\\\\"true\\\\\\\"}\\\"\"}", .retry = null },
        .{ .input = "{", .retry = null },
        .{ .input = "[]", .retry = null },
    };
    for (cases) |case| {
        const result = try decode(.{ .allocator = alloc }, case.input);
        const failure = switch (result) {
            .failure => |failure| failure,
            .input => |input| {
                input.deinit(alloc);
                return error.TestUnexpectedResult;
            },
        };
        defer alloc.free(failure);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, failure, .{});
        defer parsed.deinit();
        const detail = parsed.value.object.get("error").?.object;
        try std.testing.expectEqualStrings("invalid_shell_request", detail.get("code").?.string);
        try std.testing.expect(!detail.get("executed").?.bool);
        try std.testing.expect(detail.get("problems").?.array.items.len > 0);
        try std.testing.expect((try tool_result_errors.inspectTerminalActionFieldCorrection(failure)) != null);
        if (case.retry) |expected| {
            const json = try std.json.Stringify.valueAlloc(alloc, detail.get("retry_with").?, .{});
            defer alloc.free(json);
            try std.testing.expectEqualStrings(expected, json);
            const decoded = try decode(.{ .allocator = alloc }, json);
            switch (decoded) {
                .input => |input| input.deinit(alloc),
                .failure => |reason| {
                    alloc.free(reason);
                    return error.TestUnexpectedResult;
                },
            }
        } else {
            try std.testing.expect(detail.get("retry_with") == null);
        }
    }
}

fn isAsciiDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| {
        if (byte < '0' or byte > '9') return false;
    }
    return true;
}

fn expectDecodedMatchesStrictJson(arena: Allocator, raw_json: []const u8, decoded: Input) !void {
    var raw = try std.json.parseFromSliceLeaky(std.json.Value, arena, raw_json, .{
        .allocate = .alloc_always,
        .parse_numbers = false,
    });
    if (raw != .object) return error.TestUnexpectedResult;
    const raw_action = raw.object.get("action") orelse return error.TestUnexpectedResult;
    if (raw_action != .string) return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(@tagName(decoded.action), raw_action.string);
    elideKnownNullFields(&raw.object);
    elideEmptyFieldsOutsideAction(&raw.object, decoded.action);
    var login_buf: [4096]u8 = undefined;
    elideLoginShellOnPlainRun(&raw.object, decoded.action, shell_resolver.configuredLoginShellInto(&login_buf));
    try normalizeCompositeArgument(arena, &raw, "shell");

    var it = raw.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "action")) {
            if (value != .string) return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings(@tagName(decoded.action), value.string);
        } else if (std.mem.eql(u8, key, "command")) {
            if (value != .string) return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings(decoded.command orelse return error.TestUnexpectedResult, value.string);
        } else if (std.mem.eql(u8, key, "cwd")) {
            if (value != .string) return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings(decoded.cwd orelse return error.TestUnexpectedResult, value.string);
        } else if (std.mem.eql(u8, key, "session_id")) {
            if (value != .string) return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings(decoded.session_id orelse return error.TestUnexpectedResult, value.string);
        } else if (std.mem.eql(u8, key, "chars")) {
            if (value != .string) return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings(decoded.chars orelse return error.TestUnexpectedResult, value.string);
        } else if (std.mem.eql(u8, key, "profile")) {
            if (value != .string) return error.TestUnexpectedResult;
            const parsed_profile = std.meta.stringToEnum(command_environment.Profile, value.string) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(decoded.profile orelse return error.TestUnexpectedResult, parsed_profile);
        } else if (std.mem.eql(u8, key, "tty")) {
            if (value != .bool) return error.TestUnexpectedResult;
            try std.testing.expectEqual(decoded.tty, value.bool);
        } else if (std.mem.eql(u8, key, "reload")) {
            if (value != .bool) return error.TestUnexpectedResult;
            try std.testing.expectEqual(decoded.reload, value.bool);
        } else if (std.mem.eql(u8, key, "force")) {
            if (value != .bool) return error.TestUnexpectedResult;
            try std.testing.expectEqual(decoded.force, value.bool);
        } else if (has_run_in_background and std.mem.eql(u8, key, "run_in_background")) {
            if (value != .bool) return error.TestUnexpectedResult;
            try std.testing.expectEqual(decoded.action == .run and value.bool, decoded.run_in_background);
        } else if (std.mem.eql(u8, key, "yield_time_ms")) {
            if (value != .number_string or !isAsciiDigits(value.number_string)) return error.TestUnexpectedResult;
            const parsed_wait = std.fmt.parseInt(u32, value.number_string, 10) catch return error.TestUnexpectedResult;
            try std.testing.expectEqual(boundedYieldTime(decoded.action, parsed_wait), decoded.yield_time_ms);
        } else if (std.mem.eql(u8, key, "timeout_ms")) {
            if (value != .number_string or !isAsciiDigits(value.number_string)) return error.TestUnexpectedResult;
            const parsed_timeout = std.fmt.parseInt(u64, value.number_string, 10) catch return error.TestUnexpectedResult;
            try std.testing.expectEqual(decoded.timeout_ms orelse return error.TestUnexpectedResult, parsed_timeout);
        } else if (std.mem.eql(u8, key, "shell")) {
            if (value != .object) return error.TestUnexpectedResult;
            const sh = decoded.shell orelse return error.TestUnexpectedResult;
            var sh_it = value.object.iterator();
            while (sh_it.next()) |sh_entry| {
                const sk = sh_entry.key_ptr.*;
                if (!std.mem.eql(u8, sk, "kind") and !std.mem.eql(u8, sk, "path") and !std.mem.eql(u8, sk, "clean_start")) {
                    return error.TestUnexpectedResult;
                }
            }
            const kind_val = value.object.get("kind") orelse return error.TestUnexpectedResult;
            if (kind_val != .string) return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings(@tagName(sh.kind), kind_val.string);
            const path_val = value.object.get("path") orelse return error.TestUnexpectedResult;
            if (path_val != .string) return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings(sh.path, path_val.string);
            if (value.object.get("clean_start")) |cs_val| {
                if (cs_val != .bool) return error.TestUnexpectedResult;
                try std.testing.expectEqual(sh.clean_start, cs_val.bool);
            } else {
                try std.testing.expect(!sh.clean_start);
            }
        } else {
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expectEqual(decoded.command != null, raw.object.get("command") != null);
    try std.testing.expectEqual(decoded.cwd != null, raw.object.get("cwd") != null);
    try std.testing.expectEqual(decoded.session_id != null, raw.object.get("session_id") != null);
    try std.testing.expectEqual(decoded.chars != null, raw.object.get("chars") != null);
    try std.testing.expectEqual(decoded.profile != null, raw.object.get("profile") != null);
    try std.testing.expectEqual(decoded.timeout_ms != null, raw.object.get("timeout_ms") != null);
    try std.testing.expectEqual(decoded.shell != null, raw.object.get("shell") != null);
    if (raw.object.get("tty") == null) try std.testing.expect(!decoded.tty);
    if (raw.object.get("reload") == null) try std.testing.expect(!decoded.reload);
    if (raw.object.get("force") == null) try std.testing.expect(!decoded.force);
    if (comptime has_run_in_background) if (raw.object.get("run_in_background") == null) try std.testing.expect(!decoded.run_in_background);
    if (raw.object.get("yield_time_ms") == null) {
        try std.testing.expectEqual(defaultYieldTime(decoded.action), decoded.yield_time_ms);
    }
}

test "shell strict argument type validation rejects non-conforming JSON field values" {
    const alloc = std.testing.allocator;
    const ctx = tool_dispatch.DispatchContext{ .allocator = alloc, .scratch_allocator = alloc };

    const RejectCase = struct {
        input: []const u8,
        problem: []const u8,
        retry: ?[]const u8 = null,
    };
    const cases = [_]RejectCase{
        .{ .input = "{\"action\":\"run\",\"command\":[112,119,100]}", .problem = "command must be a string." },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"cwd\":[115,117,98]}", .problem = "cwd must be a string." },
        .{ .input = "{\"action\":\"interact\",\"session_id\":[115,49]}", .problem = "session_id must be a string." },
        .{ .input = "{\"action\":\"stop\",\"session_id\":[115,49]}", .problem = "session_id must be a string." },
        .{ .input = "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"chars\":[104,105]}", .problem = "chars must be a string." },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"tty\":true,\"shell\":{\"kind\":\"executable\",\"path\":[47,111,112,116]}}", .problem = "shell must be an object matching its schema." },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"profile\":0}", .problem = "profile must be an advertised value." },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"profile\":1}", .problem = "profile must be an advertised value." },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"profile\":\"0\"}", .problem = "profile must be an advertised value." },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"profile\":\"1\"}", .problem = "profile must be an advertised value." },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"tty\":true,\"shell\":{\"kind\":0,\"path\":\"/opt/example/bin/sh\"}}", .problem = "shell must be an object matching its schema." },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"tty\":true,\"shell\":{\"kind\":\"0\",\"path\":\"/opt/example/bin/sh\"}}", .problem = "shell must be an object matching its schema." },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"tty\":true,\"shell\":\"{\\\"kind\\\":0,\\\"path\\\":\\\"/opt/example/bin/sh\\\"}\"}", .problem = "shell must be an object matching its schema." },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"yield_time_ms\":10.0}", .problem = "yield_time_ms must be an integer." },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"yield_time_ms\":1e3}", .problem = "yield_time_ms must be an integer." },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"yield_time_ms\":\"1000\"}", .problem = "yield_time_ms must be an integer.", .retry = "{\"action\":\"run\",\"command\":\"true\",\"yield_time_ms\":1000}" },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"yield_time_ms\":4294967296}", .problem = "yield_time_ms must be an integer." },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"yield_time_ms\":-1}", .problem = "yield_time_ms must be an integer." },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"yield_time_ms\":-0}", .problem = "yield_time_ms must be an integer." },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"timeout_ms\":5000.0}", .problem = "timeout_ms must be an integer." },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"timeout_ms\":1e4}", .problem = "timeout_ms must be an integer." },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"timeout_ms\":\"5000\"}", .problem = "timeout_ms must be an integer.", .retry = "{\"action\":\"run\",\"command\":\"true\",\"timeout_ms\":5000}" },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"timeout_ms\":18446744073709551616}", .problem = "timeout_ms must be an integer." },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"timeout_ms\":-1}", .problem = "timeout_ms must be an integer." },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"timeout_ms\":-0}", .problem = "timeout_ms must be an integer." },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"tty\":\"true\"}", .problem = "tty must be a boolean." },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"tty\":1}", .problem = "tty must be a boolean." },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"reload\":\"true\"}", .problem = "reload must be a boolean." },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"reload\":1}", .problem = "reload must be a boolean." },
        .{ .input = "{\"action\":\"stop\",\"session_id\":\"shell-1\",\"force\":\"true\"}", .problem = "force must be a boolean." },
        .{ .input = "{\"action\":\"stop\",\"session_id\":\"shell-1\",\"force\":1}", .problem = "force must be a boolean." },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"tty\":true,\"shell\":{\"kind\":\"executable\",\"path\":\"/opt/example/bin/sh\",\"extra\":1}}", .problem = "shell must be an object matching its schema." },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"tty\":true,\"shell\":{\"kind\":\"executable\",\"path\":\"/opt/example/bin/sh\",\"clean_start\":null}}", .problem = "shell must be an object matching its schema." },
    };

    for (cases) |case| {
        errdefer std.debug.print("case failed: {s}\n", .{case.input});
        const decoded = try decode(ctx, case.input);
        const failure = switch (decoded) {
            .failure => |text| text,
            .input => |input| {
                input.deinit(alloc);
                return error.TestUnexpectedResult;
            },
        };
        defer alloc.free(failure);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, failure, .{});
        defer parsed.deinit();
        const detail = parsed.value.object.get("error").?.object;
        try std.testing.expectEqualStrings("invalid_shell_request", detail.get("code").?.string);
        try std.testing.expect(!detail.get("executed").?.bool);
        var saw_problem = false;
        for (detail.get("problems").?.array.items) |item| {
            if (item == .string and std.mem.eql(u8, item.string, case.problem)) {
                saw_problem = true;
                break;
            }
        }
        try std.testing.expect(saw_problem);
        if (case.retry) |expected_retry| {
            const retry_val = detail.get("retry_with") orelse return error.TestUnexpectedResult;
            const retry_json = try std.json.Stringify.valueAlloc(alloc, retry_val, .{});
            defer alloc.free(retry_json);
            try std.testing.expectEqualStrings(expected_retry, retry_json);
            const redecoded = try decode(ctx, retry_json);
            switch (redecoded) {
                .input => |input| input.deinit(alloc),
                .failure => |text| {
                    alloc.free(text);
                    return error.TestUnexpectedResult;
                },
            }
        } else {
            try std.testing.expect(detail.get("retry_with") == null);
        }
    }

    if (comptime has_runner) {
        var policy: sandbox_runner.Policy = undefined;
        const runner_ctx: tool_dispatch.DispatchContext = .{
            .allocator = alloc,
            .scratch_allocator = alloc,
            .sandbox_policy = &policy,
        };
        for ([_][]const u8{
            "{\"action\":\"run\",\"command\":\"true\",\"runner\":0}",
            "{\"action\":\"run\",\"command\":\"true\",\"runner\":[108,111,99,97,108]}",
        }) |bad_runner| {
            const text = try decodeFailureText(alloc, runner_ctx, bad_runner);
            defer alloc.free(text);
            try std.testing.expectEqualStrings("runner must be \"local\" or \"remote\"", text);
        }
    }
}

test "shell strict argument type validation accepts valid boundary controls" {
    const alloc = std.testing.allocator;
    const ctx = tool_dispatch.DispatchContext{ .allocator = alloc, .scratch_allocator = alloc };

    const max_timeout = try decodeOrFail(ctx, "{\"action\":\"run\",\"command\":\"true\",\"timeout_ms\":18446744073709551615}");
    defer max_timeout.deinit(alloc);
    try std.testing.expectEqual(std.math.maxInt(u64), max_timeout.as(OwnedInput).value.timeout_ms.?);

    const placeholders = try decodeOrFail(ctx, "{\"action\":\"run\",\"command\":\"true\",\"cwd\":null,\"profile\":\"null\",\"timeout_ms\":null,\"session_id\":\"null\"}");
    defer placeholders.deinit(alloc);
    try std.testing.expect(placeholders.as(OwnedInput).value.cwd == null);
    try std.testing.expect(placeholders.as(OwnedInput).value.profile == null);
    try std.testing.expect(placeholders.as(OwnedInput).value.timeout_ms == null);

    const string_shell = try decodeOrFail(ctx, "{\"action\":\"run\",\"command\":\"true\",\"tty\":true,\"shell\":\"{\\\"kind\\\":\\\"executable\\\",\\\"path\\\":\\\"/opt/example/bin/sh\\\"}\"}");
    defer string_shell.deinit(alloc);
    const sh = string_shell.as(OwnedInput).value.shell orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(ShellKind.executable, sh.kind);
    try std.testing.expectEqualStrings("/opt/example/bin/sh", sh.path);

    const clean_prof = try decodeOrFail(ctx, "{\"action\":\"run\",\"command\":\"true\",\"profile\":\"clean\"}");
    defer clean_prof.deinit(alloc);
    try std.testing.expectEqual(command_environment.Profile.clean, clean_prof.as(OwnedInput).value.profile.?);

    const user_prof = try decodeOrFail(ctx, "{\"action\":\"run\",\"command\":\"true\",\"profile\":\"user\"}");
    defer user_prof.deinit(alloc);
    try std.testing.expectEqual(command_environment.Profile.user, user_prof.as(OwnedInput).value.profile.?);
}

test "shell callRun rejects mismatched authority fingerprint without running command" {
    if (comptime host_target.is_wasm or builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sub");

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    const marker_path = try arena.print("{s}/marker", .{root});
    const command = try arena.print("touch {s}", .{marker_path});
    const base_ctx: tool_dispatch.DispatchContext = .{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .workspace_root = root,
    };
    const clean_env = try commandEnvironment(arena, base_ctx, .clean);
    const user_env = try commandEnvironment(arena, base_ctx, .user);

    const admitted_ctx: command_admission.CommandContext = .{
        .command = command,
        .resolved_cwd = root,
        .target_os = builtin.target.os.tag,
        .environment = clean_env,
    };
    const wrong_env_ctx: command_admission.CommandContext = .{
        .command = command,
        .resolved_cwd = root,
        .target_os = builtin.target.os.tag,
        .environment = user_env,
    };

    const Case = struct {
        authority: command_admission.CommandExecutionAuthority,
        cwd: ?[]const u8,
        expected_code: []const u8,
    };
    const cases = [_]Case{
        .{
            .authority = .{ .shell_allowed = .{ .fingerprint = .init(admitted_ctx), .source = .yolo } },
            .cwd = "sub",
            .expected_code = "CommandAuthorityContextMismatch",
        },
        .{
            .authority = .{ .shell_allowed = .{ .fingerprint = .init(wrong_env_ctx), .source = .yolo } },
            .cwd = null,
            .expected_code = "CommandAuthorityContextMismatch",
        },
        .{
            .authority = .{ .direct_only = .init(admitted_ctx) },
            .cwd = "sub",
            .expected_code = "CommandAdmissionChanged",
        },
        .{
            .authority = .{ .direct_only = .init(wrong_env_ctx) },
            .cwd = null,
            .expected_code = "CommandAdmissionChanged",
        },
    };

    var runtime = managed_execution.Runtime.init(alloc);
    defer runtime.deinit();

    for (cases) |case| {
        var result = try callRun(.{
            .allocator = alloc,
            .scratch_allocator = alloc,
            .workspace_root = root,
            .managed_executions = &runtime,
            .execution_authority = .{ .run_command = case.authority },
            .max_command_output_bytes = 4096,
        }, .{
            .action = .run,
            .command = command,
            .cwd = case.cwd,
            .profile = .clean,
            .yield_time_ms = 5_000,
        }, null);
        defer result.deinit(alloc);
        switch (result) {
            .failure => |text| try std.testing.expect(std.mem.find(u8, text, case.expected_code) != null),
            .success, .rich => return error.TestUnexpectedResult,
        }
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "marker", .{}));
    }
}

test "shell strict argument type validation holds on seeded random JSON payloads" {
    const alloc = std.testing.allocator;
    const ctx = tool_dispatch.DispatchContext{ .allocator = alloc, .scratch_allocator = alloc };
    var prng = std.Random.DefaultPrng.init(0x7368656c6c3031);
    const rand = prng.random();

    const actions = [_][]const u8{ "\"run\"", "\"interact\"", "\"stop\"", "0", "null", "[114,117,110]" };
    const strings = [_][]const u8{ "\"pwd\"", "\"sub\"", "\"null\"", "null", "[112,119,100]", "[]", "42" };
    const profiles = [_][]const u8{ "\"clean\"", "\"user\"", "\"null\"", "null", "0", "1", "\"0\"", "\"1\"" };
    const waits = [_][]const u8{ "0", "10", "1000", "10.0", "10.5", "1e3", "\"1000\"", "4294967296", "-1", "-0", "null" };
    const timeouts = [_][]const u8{ "1", "5000", "18446744073709551615", "5000.0", "1e4", "\"5000\"", "18446744073709551616", "-1", "-0", "null" };
    const bools = [_][]const u8{ "true", "false", "\"true\"", "1", "null" };
    const shells = [_][]const u8{
        "{\"kind\":\"executable\",\"path\":\"/opt/example/bin/sh\"}",
        "\"{\\\"kind\\\":\\\"executable\\\",\\\"path\\\":\\\"/opt/example/bin/sh\\\"}\"",
        "{\"kind\":0,\"path\":\"/opt/example/bin/sh\"}",
        "{\"kind\":\"0\",\"path\":\"/opt/example/bin/sh\"}",
        "{\"kind\":\"executable\",\"path\":[47,111,112,116]}",
        "{\"kind\":\"executable\",\"path\":\"/opt/example/bin/sh\",\"clean_start\":null}",
        "{\"kind\":\"executable\",\"path\":\"/opt/example/bin/sh\",\"extra\":1}",
        "null",
    };

    const pick = struct {
        fn one(r: std.Random, list: []const []const u8) []const u8 {
            return list[r.uintLessThan(usize, list.len)];
        }
    }.one;

    for (0..320) |_| {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var buf: std.Io.Writer.Allocating = .init(arena);
        try buf.writer.writeByte('{');
        try buf.writer.print("\"action\":{s}", .{pick(rand, &actions)});
        if (rand.boolean()) try buf.writer.print(",\"command\":{s}", .{pick(rand, &strings)});
        if (rand.boolean()) try buf.writer.print(",\"cwd\":{s}", .{pick(rand, &strings)});
        if (rand.boolean()) try buf.writer.print(",\"profile\":{s}", .{pick(rand, &profiles)});
        if (rand.boolean()) try buf.writer.print(",\"yield_time_ms\":{s}", .{pick(rand, &waits)});
        if (rand.boolean()) try buf.writer.print(",\"timeout_ms\":{s}", .{pick(rand, &timeouts)});
        if (rand.boolean()) try buf.writer.print(",\"tty\":{s}", .{pick(rand, &bools)});
        if (rand.boolean()) try buf.writer.print(",\"reload\":{s}", .{pick(rand, &bools)});
        if (rand.boolean()) try buf.writer.print(",\"session_id\":{s}", .{pick(rand, &strings)});
        if (rand.boolean()) try buf.writer.print(",\"chars\":{s}", .{pick(rand, &strings)});
        if (rand.boolean()) try buf.writer.print(",\"force\":{s}", .{pick(rand, &bools)});
        if (rand.uintLessThan(u8, 4) == 0) try buf.writer.print(",\"shell\":{s}", .{pick(rand, &shells)});
        if (rand.uintLessThan(u8, 5) == 0) try buf.writer.writeAll(",\"extra\":1");
        try buf.writer.writeByte('}');

        const payload = buf.written();
        errdefer std.debug.print("seed payload failed: {s}\n", .{payload});
        if (try decodeInputFor(alloc, payload, false)) |decoded| {
            defer decoded.deinit(alloc);
            try expectDecodedMatchesStrictJson(arena, payload, decoded.as(OwnedInput).value);
        } else {
            const res = try decode(ctx, payload);
            const failure = switch (res) {
                .failure => |text| text,
                .input => |input| {
                    input.deinit(alloc);
                    return error.TestUnexpectedResult;
                },
            };
            defer alloc.free(failure);
            try std.testing.expect(std.unicode.utf8ValidateSlice(failure));
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, failure, .{});
            const detail = parsed.object.get("error").?.object;
            try std.testing.expectEqualStrings("invalid_shell_request", detail.get("code").?.string);
            try std.testing.expect(!detail.get("executed").?.bool);
            if (detail.get("retry_with")) |retry_val| {
                const retry_json = try std.json.Stringify.valueAlloc(arena, retry_val, .{});
                const redecoded = try decode(ctx, retry_json);
                switch (redecoded) {
                    .input => |input| input.deinit(alloc),
                    .failure => |text| {
                        alloc.free(text);
                        return error.TestUnexpectedResult;
                    },
                }
            }
        }
    }
}

test "shell request correction does not read a text wrapper nested deeper than tool input may be" {
    const alloc = std.testing.allocator;
    const deep = text_utils.repeat("{\\\"a\\\":", 300) ++ "1" ++ text_utils.repeat("}", 300);
    const input = "{\"request\":\"{\\\"action\\\":\\\"run\\\",\\\"command\\\":\\\"true\\\",\\\"x\\\":" ++ deep ++ "}\",\"yield_time_ms\":1}";
    const failure = switch (try decode(.{ .allocator = alloc }, input)) {
        .failure => |failure| failure,
        .input => |decoded| {
            decoded.deinit(alloc);
            return error.TestUnexpectedResult;
        },
    };
    defer alloc.free(failure);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, failure, .{});
    defer parsed.deinit();
    const detail = parsed.value.object.get("error").?.object;
    // Only the wrapper is named: nothing inside the text was read.
    const problems = detail.get("problems").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), problems.len);
    try std.testing.expectEqualStrings("Put the action fields at the top level; shell takes no request wrapper.", problems[0].string);
    try std.testing.expect(detail.get("retry_with") == null);
}

fn check_request_correction_allocations(alloc: Allocator, args_json: []const u8) !void {
    const result = try decode(.{ .allocator = alloc }, args_json);
    switch (result) {
        .failure => |failure| alloc.free(failure),
        .input => |input| {
            input.deinit(alloc);
            return error.TestUnexpectedResult;
        },
    }
}

test "shell request correction releases partial allocations" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, check_request_correction_allocations, .{
        "{\"request\":{\"command\":\"true\"},\"yield_time_ms\":\"30000\"}",
    });
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, check_request_correction_allocations, .{
        "{\"command\":\"true\",\"tty\":true,\"shell\":{\"path\":\"/bin/bash\",\"kind\":\"executable\"}}",
    });
}

test "shell request correction canonicalizes nested shell members" {
    const alloc = std.testing.allocator;
    const first = try requestCorrectionFor(alloc, alloc,
        \\{"command":"true","tty":true,"shell":{"kind":"executable","path":"/bin/bash","clean_start":false}}
    , true, false);
    defer alloc.free(first);
    const reordered = try requestCorrectionFor(alloc, alloc,
        \\{"shell":{"clean_start":false,"path":"/bin/bash","kind":"executable"},"tty":true,"command":"true"}
    , true, false);
    defer alloc.free(reordered);
    try std.testing.expectEqualStrings(first, reordered);
    const omitted = try requestCorrectionFor(alloc, alloc,
        \\{"command":"true","tty":true,"shell":{"path":"/bin/bash","kind":"executable"}}
    , true, false);
    defer alloc.free(omitted);
    try std.testing.expect(std.mem.find(u8, omitted, "clean_start") == null);
}

test "shell request correction bounds feedback and preserves input bytes" {
    const alloc = std.testing.allocator;
    const command = "printf '\u{1f308}\\n'; echo \"$VALUE\"";
    const key = text_utils.repeat("x", 63) ++ "\u{1f308}";
    const source = try std.json.Stringify.valueAlloc(alloc, .{
        .command = command,
        .x = null,
    }, .{});
    defer alloc.free(source);
    const correction = try requestCorrectionFor(alloc, alloc, source, true, false);
    defer alloc.free(correction);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, correction, .{});
    defer parsed.deinit();
    const retry = parsed.value.object.get("error").?.object.get("retry_with").?.object;
    try std.testing.expectEqualStrings(command, retry.get("command").?.string);

    const long_key = try alloc.print("{{\"command\":\"true\",\"{s}\":null}}", .{key});
    defer alloc.free(long_key);
    const bounded = try requestCorrectionFor(alloc, alloc, long_key, true, false);
    defer alloc.free(bounded);
    try std.testing.expect(std.unicode.utf8ValidateSlice(bounded));
    const too_large = try alloc.alloc(u8, 16 * 1024 + 1);
    defer alloc.free(too_large);
    @memset(too_large, ' ');
    const failure = try requestCorrectionFor(alloc, alloc, too_large, true, false);
    defer alloc.free(failure);
    try std.testing.expect(failure.len < 512);
    try std.testing.expect(std.mem.find(u8, failure, "retry_with") == null);

    const tty = try requestCorrectionFor(alloc, alloc, "{\"command\":\"true\",\"tty\":true}", true, false);
    defer alloc.free(tty);
    try std.testing.expect(std.mem.find(u8, tty, "retry_with") != null);
}

test "a shell interact whose chars is a null placeholder reads as a check" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const args = try tool_args.parseToolArgsObject(arena_state.allocator(), "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"chars\":\"null\"}");
    const shown = presentation(args).?;
    try std.testing.expectEqualStrings("Waiting for", shown.action_label);
}

test "shell interact classification follows optional input" {
    const alloc = std.testing.allocator;
    const ctx = tool_dispatch.DispatchContext{ .allocator = alloc };
    const cases = [_]struct {
        json: []const u8,
        reads_only: bool,
        process_local: bool,
    }{
        .{
            .json = "{\"action\":\"interact\",\"session_id\":\"shell-1\"}",
            .reads_only = true,
            .process_local = true,
        },
        .{
            .json = "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"chars\":\"\"}",
            .reads_only = true,
            .process_local = true,
        },
        .{
            .json = "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"chars\":\"hello\\n\"}",
            .reads_only = false,
            .process_local = false,
        },
    };
    for (cases) |case| {
        const decoded = try decode(ctx, case.json);
        switch (decoded) {
            .failure => |failure| {
                defer alloc.free(failure);
                return error.TestUnexpectedResult;
            },
            .input => |input| {
                defer input.deinit(alloc);
                try std.testing.expectEqual(case.reads_only, readsOnly(input));
                try std.testing.expectEqual(case.process_local, isProcessLocal(input));
            },
        }
    }

    const oversized = try alloc.alloc(u8, terminal_contracts.max_write_bytes + 1);
    defer alloc.free(oversized);
    const failure = try validateInteract(ctx, .{
        .action = .interact,
        .session_id = "shell-1",
        .chars = oversized,
    }) orelse return error.TestUnexpectedResult;
    defer alloc.free(failure);
    try std.testing.expect(std.mem.find(u8, failure, "exceed") != null);
}

test "TTY execution requires matching shell authority" {
    const command_ctx = command_admission.CommandContext{
        .command = "pwd",
        .resolved_cwd = "/workspace",
        .target_os = builtin.target.os.tag,
        .environment = .{ .clean = "/bin/bash" },
        .execution_mode = .tty,
    };
    try std.testing.expectError(
        error.CommandAdmissionChanged,
        requireTtyShellAuthority(.{
            .allocator = std.testing.allocator,
            .execution_authority = .{ .run_command = .{
                .direct_only = .init(command_ctx),
            } },
        }, command_ctx),
    );

    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.auto_classifier,
        try requireTtyShellAuthority(.{
            .allocator = std.testing.allocator,
            .execution_authority = .{ .run_command = .{ .shell_allowed = .{
                .fingerprint = .init(command_ctx),
                .source = .auto_classifier,
            } } },
        }, command_ctx),
    );

    var changed = command_ctx;
    changed.environment = .{ .user = "/bin/bash" };
    try std.testing.expectError(
        error.CommandAuthorityContextMismatch,
        requireTtyShellAuthority(.{
            .allocator = std.testing.allocator,
            .execution_authority = .{ .run_command = .{ .shell_allowed = .{
                .fingerprint = .init(command_ctx),
                .source = .auto_classifier,
            } } },
        }, changed),
    );
}

test "shell decoder preserves null omission and rejects cross action fields" {
    const alloc = std.testing.allocator;
    const ctx = tool_dispatch.DispatchContext{ .allocator = alloc };
    const decoded = try decode(
        ctx,
        "{\"action\":\"run\",\"command\":\"true\",\"cwd\":null,\"profile\":null,\"tty\":false,\"yield_time_ms\":0,\"timeout_ms\":null}",
    );
    switch (decoded) {
        .failure => |failure| {
            defer alloc.free(failure);
            return error.TestUnexpectedResult;
        },
        .input => |input| {
            defer input.deinit(alloc);
            try std.testing.expect(isCapturedCommand(input));
        },
    }
    const invalid = try decode(
        ctx,
        "{\"action\":\"interact\",\"session_id\":\"shell-session\",\"command\":\"true\"}",
    );
    switch (invalid) {
        .input => |input| {
            defer input.deinit(alloc);
            return error.TestUnexpectedResult;
        },
        .failure => |failure| {
            defer alloc.free(failure);
            try std.testing.expect(std.mem.find(u8, failure, "invalid_shell_request") != null);
        },
    }
}

/// Decodes arguments a test expects to decode, printing the failure text
/// when they do not.
fn decodeOrFail(ctx: tool_dispatch.DispatchContext, args_json: []const u8) !tool_dispatch.ToolInput {
    return switch (try decode(ctx, args_json)) {
        .input => |input| input,
        .failure => |failure| {
            defer ctx.allocator.free(failure);
            std.debug.print("{s}\n", .{failure});
            return error.TestUnexpectedResult;
        },
    };
}

test "shell decoder drops empty fields the action does not take" {
    const alloc = std.testing.allocator;
    const ctx = tool_dispatch.DispatchContext{ .allocator = alloc };
    // Every advertised field filled in, the unused ones empty.
    {
        const input = try decodeOrFail(
            ctx,
            "{\"action\":\"run\",\"command\":\"true\",\"chars\":\"\",\"session_id\":\"\",\"force\":false,\"reload\":false,\"tty\":false}",
        );
        defer input.deinit(alloc);
        const value = input.as(OwnedInput).value;
        try std.testing.expect(isCapturedCommand(input));
        try std.testing.expect(value.chars == null and value.session_id == null and !value.force);
    }
    {
        const stop = try decodeOrFail(ctx, "{\"action\":\"stop\",\"session_id\":\"shell-1\",\"command\":\"\",\"tty\":false}");
        defer stop.deinit(alloc);
        try std.testing.expectEqual(Action.stop, stop.as(OwnedInput).value.action);
    }
    // Text to type, a true flag, or an unknown name still does not belong to run.
    for ([_][]const u8{
        "{\"action\":\"run\",\"command\":\"true\",\"chars\":\"y\"}",
        "{\"action\":\"run\",\"command\":\"true\",\"force\":true}",
        "{\"action\":\"run\",\"command\":\"true\",\"note\":\"\"}",
    }) |args| {
        switch (try decode(ctx, args)) {
            .input => |input| {
                defer input.deinit(alloc);
                return error.TestUnexpectedResult;
            },
            .failure => |failure| {
                defer alloc.free(failure);
                try std.testing.expect(std.mem.find(u8, failure, "invalid_shell_request") != null);
            },
        }
    }
}

test "a login shell on a run without a terminal is dropped" {
    const alloc = std.testing.allocator;
    const Case = struct { args: []const u8, dropped: bool };
    const cases = [_]Case{
        .{ .args = "{\"profile\":\"clean\",\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/zsh\"},\"tty\":false}", .dropped = true },
        .{ .args = "{\"profile\":\"clean\",\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/zsh\",\"clean_start\":true}}", .dropped = true },
        .{ .args = "{\"profile\":\"user\",\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/zsh\"}}", .dropped = true },
        // A clean start that profile does not ask for would be lost.
        .{ .args = "{\"profile\":\"user\",\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/zsh\",\"clean_start\":true}}", .dropped = false },
        // Without profile, the login shell with a default start changes nothing.
        .{ .args = "{\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/zsh\"}}", .dropped = true },
        .{ .args = "{\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/zsh\",\"clean_start\":false},\"tty\":false}", .dropped = true },
        .{ .args = "{\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/zsh\",\"clean_start\":true}}", .dropped = false },
        // Another shell or a terminal keeps shell and its checks.
        .{ .args = "{\"profile\":\"clean\",\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/bash\"}}", .dropped = false },
        .{ .args = "{\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/bash\"}}", .dropped = false },
        .{ .args = "{\"profile\":\"clean\",\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/zsh\"},\"tty\":true}", .dropped = false },
        .{ .args = "{\"profile\":\"clean\",\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/zsh\",\"extra\":1}}", .dropped = false },
    };
    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, case.args, .{});
        defer parsed.deinit();
        elideLoginShellOnPlainRun(&parsed.value.object, .run, "/bin/zsh");
        try std.testing.expectEqual(!case.dropped, parsed.value.object.contains("shell"));
    }
    // Only run takes the change, and no login shell means nothing to compare.
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, cases[0].args, .{});
    defer parsed.deinit();
    elideLoginShellOnPlainRun(&parsed.value.object, .interact, "/bin/zsh");
    elideLoginShellOnPlainRun(&parsed.value.object, .run, null);
    try std.testing.expect(parsed.value.object.contains("shell"));
}

test "shell decoder runs a call that names the login shell" {
    const alloc = std.testing.allocator;
    var login_shell_buffer: [4096]u8 = undefined;
    const login = shell_resolver.configuredLoginShellInto(&login_shell_buffer) orelse return error.SkipZigTest;
    const ctx = tool_dispatch.DispatchContext{ .allocator = alloc };
    const args = try std.mem.concat(alloc, u8, &.{ "{\"action\":\"run\",\"command\":\"true\",\"profile\":\"clean\",\"shell\":{\"kind\":\"executable\",\"path\":\"", login, "\"},\"tty\":false}" });
    defer alloc.free(args);
    const input = try decodeOrFail(ctx, args);
    defer input.deinit(alloc);
    const value = input.as(OwnedInput).value;
    try std.testing.expect(value.shell == null);
    try std.testing.expectEqual(command_environment.Profile.clean, value.profile.?);
}

test "shell decoder applies action specific observation defaults" {
    const alloc = std.testing.allocator;
    const ctx = tool_dispatch.DispatchContext{ .allocator = alloc };
    const run_decoded = try decode(ctx, "{\"action\":\"run\",\"command\":\"true\"}");
    switch (run_decoded) {
        .failure => |failure| {
            defer alloc.free(failure);
            return error.TestUnexpectedResult;
        },
        .input => |input| {
            defer input.deinit(alloc);
            try std.testing.expectEqual(
                @as(u32, 30_000),
                input.as(OwnedInput).value.yield_time_ms,
            );
        },
    }
    const interact_decoded = try decode(
        ctx,
        "{\"action\":\"interact\",\"session_id\":\"shell-session\"}",
    );
    switch (interact_decoded) {
        .failure => |failure| {
            defer alloc.free(failure);
            return error.TestUnexpectedResult;
        },
        .input => |input| {
            defer input.deinit(alloc);
            try std.testing.expectEqual(
                @as(u32, 5_000),
                input.as(OwnedInput).value.yield_time_ms,
            );
        },
    }
}

test "a command returned for steering tells the model it still runs" {
    const alloc = std.testing.allocator;
    const body = (try formatSnapshotWithLimitTracked(alloc, .{
        .execution_id = @constCast("shell-1"),
        .command = @constCast("sleep 10"),
        .cwd = @constCast("/tmp"),
        .retained = true,
        .state = .running,
        .output_delta = @constCast(""),
        .output_truncated = false,
    }, .{ .steering = true }, tool_result_limits.default_max_tool_result_bytes)).body;
    defer alloc.free(body);
    try std.testing.expectEqualStrings(
        "state=running session_id=shell-1 backend=captured persistence=process\nsteering_notice: " ++ steering_notice,
        body,
    );

    var flag = std.atomic.Value(bool).init(false);
    try std.testing.expect(!steerYieldRequested(.{ .allocator = alloc }));
    try std.testing.expect(!steerYieldRequested(.{ .allocator = alloc, .tool_yield_flag = &flag }));
    flag.store(true, .seq_cst);
    try std.testing.expect(steerYieldRequested(.{ .allocator = alloc, .tool_yield_flag = &flag }));

    const grace = managed_execution.steerYieldGraceMs();
    const now = io_mod.awakeMilliTimestamp();
    var since = std.atomic.Value(i64).init(0);
    try std.testing.expect(!steerYieldRequested(.{ .allocator = alloc, .mail_yield_since_ms = &since }));
    try std.testing.expect(!steerYieldRequested(.{ .allocator = alloc, .mail_yield_since_ms = &since, .steer_yield_immediate = true }));
    since.store(now +| 60_000, .seq_cst);
    try std.testing.expect(!steerYieldRequested(.{ .allocator = alloc, .mail_yield_since_ms = &since }));
    since.store(@max(@as(i64, 1), now), .seq_cst);
    const fresh = steerYieldRequested(.{ .allocator = alloc, .mail_yield_since_ms = &since });
    if (io_mod.awakeMilliTimestamp() -| now < grace) try std.testing.expect(!fresh);
    try std.testing.expect(steerYieldRequested(.{ .allocator = alloc, .mail_yield_since_ms = &since, .steer_yield_immediate = true }));
    if (now > grace +| 50) {
        since.store(@max(@as(i64, 1), now -| grace -| 50), .seq_cst);
        try std.testing.expect(steerYieldRequested(.{ .allocator = alloc, .mail_yield_since_ms = &since }));
    }
    const zero_ctx = withoutSteeringYield(.{ .allocator = alloc, .tool_yield_flag = &flag, .mail_yield_since_ms = &since }, 0);
    try std.testing.expect(zero_ctx.tool_yield_flag == null and zero_ctx.mail_yield_since_ms == null);
    const wait_ctx = withoutSteeringYield(.{ .allocator = alloc, .tool_yield_flag = &flag, .mail_yield_since_ms = &since }, 1);
    try std.testing.expect(wait_ctx.tool_yield_flag == &flag and wait_ctx.mail_yield_since_ms == &since);
}

test "shell interaction wait bounds empty observations without delaying writes" {
    const cases = [_]struct {
        backend: managed_contract.Backend,
        has_input: bool,
        requested_ms: u32,
        expected_ms: u32,
    }{
        .{ .backend = .tty, .has_input = false, .requested_ms = 0, .expected_ms = 5_000 },
        .{ .backend = .tty, .has_input = false, .requested_ms = 200, .expected_ms = 5_000 },
        .{ .backend = .tty, .has_input = false, .requested_ms = 1_000, .expected_ms = 5_000 },
        .{ .backend = .tty, .has_input = false, .requested_ms = 5_000, .expected_ms = 5_000 },
        .{ .backend = .tty, .has_input = false, .requested_ms = 29_999, .expected_ms = 29_999 },
        .{ .backend = .tty, .has_input = false, .requested_ms = 30_000, .expected_ms = 30_000 },
        .{ .backend = .tty, .has_input = false, .requested_ms = 45_000, .expected_ms = 45_000 },
        .{ .backend = .tty, .has_input = false, .requested_ms = 60_000, .expected_ms = 60_000 },
        .{ .backend = .tty, .has_input = false, .requested_ms = 300_000, .expected_ms = 120_000 },
        .{ .backend = .tty, .has_input = false, .requested_ms = 999_999, .expected_ms = 120_000 },
        .{ .backend = .captured, .has_input = false, .requested_ms = 0, .expected_ms = 30_000 },
        .{ .backend = .captured, .has_input = false, .requested_ms = 200, .expected_ms = 30_000 },
        .{ .backend = .captured, .has_input = false, .requested_ms = 5_000, .expected_ms = 30_000 },
        .{ .backend = .captured, .has_input = false, .requested_ms = 29_999, .expected_ms = 30_000 },
        .{ .backend = .captured, .has_input = false, .requested_ms = 30_000, .expected_ms = 30_000 },
        .{ .backend = .captured, .has_input = false, .requested_ms = 60_000, .expected_ms = 60_000 },
        .{ .backend = .captured, .has_input = false, .requested_ms = 300_000, .expected_ms = 120_000 },
        .{ .backend = .captured, .has_input = false, .requested_ms = 999_999, .expected_ms = 120_000 },
        .{ .backend = .tty, .has_input = true, .requested_ms = 0, .expected_ms = 0 },
        .{ .backend = .tty, .has_input = true, .requested_ms = 200, .expected_ms = 200 },
        .{ .backend = .tty, .has_input = true, .requested_ms = 1_000, .expected_ms = 1_000 },
        .{ .backend = .tty, .has_input = true, .requested_ms = 5_000, .expected_ms = 5_000 },
        .{ .backend = .tty, .has_input = true, .requested_ms = 29_999, .expected_ms = 29_999 },
        .{ .backend = .tty, .has_input = true, .requested_ms = 30_000, .expected_ms = 30_000 },
        .{ .backend = .tty, .has_input = true, .requested_ms = 60_000, .expected_ms = 30_000 },
        .{ .backend = .tty, .has_input = true, .requested_ms = 300_000, .expected_ms = 30_000 },
        .{ .backend = .tty, .has_input = true, .requested_ms = 999_999, .expected_ms = 30_000 },
        .{ .backend = .captured, .has_input = true, .requested_ms = 0, .expected_ms = 0 },
        .{ .backend = .captured, .has_input = true, .requested_ms = 200, .expected_ms = 200 },
        .{ .backend = .captured, .has_input = true, .requested_ms = 5_000, .expected_ms = 5_000 },
        .{ .backend = .captured, .has_input = true, .requested_ms = 29_999, .expected_ms = 29_999 },
        .{ .backend = .captured, .has_input = true, .requested_ms = 30_000, .expected_ms = 30_000 },
        .{ .backend = .captured, .has_input = true, .requested_ms = 60_000, .expected_ms = 30_000 },
        .{ .backend = .captured, .has_input = true, .requested_ms = 999_999, .expected_ms = 30_000 },
    };
    for (cases) |case| {
        try std.testing.expectEqual(
            case.expected_ms,
            effective_interact_yield_time(case.backend, case.has_input, case.requested_ms),
        );
    }

    const overflow = try decode(
        .{ .allocator = std.testing.allocator },
        "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"yield_time_ms\":4294967296}",
    );
    switch (overflow) {
        .input => |input| {
            defer input.deinit(std.testing.allocator);
            return error.TestUnexpectedResult;
        },
        .failure => |message| std.testing.allocator.free(message),
    }
}

test "shell caps a wait over the action limit instead of refusing the call" {
    // Models often ask run to wait minutes for a slow command. The call runs
    // with the longest wait the action allows; a command still going after
    // it returns its session_id for interact.
    const alloc = std.testing.allocator;
    const ctx = tool_dispatch.DispatchContext{ .allocator = alloc };
    const cases = [_]struct { args: []const u8, expected_ms: u32 }{
        .{ .args = "{\"action\":\"run\",\"command\":\"true\",\"yield_time_ms\":120000}", .expected_ms = 120_000 },
        .{ .args = "{\"action\":\"run\",\"command\":\"true\",\"tty\":true,\"yield_time_ms\":120001}", .expected_ms = 120_000 },
        .{ .args = "{\"action\":\"run\",\"command\":\"true\",\"yield_time_ms\":300001}", .expected_ms = managed_contract.max_wait_ceiling_ms },
        .{ .args = "{\"action\":\"run\",\"command\":\"true\",\"yield_time_ms\":1000}", .expected_ms = 1_000 },
        .{ .args = "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"yield_time_ms\":120001}", .expected_ms = 120_000 },
        .{ .args = "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"yield_time_ms\":300001}", .expected_ms = managed_contract.max_wait_ceiling_ms },
        .{ .args = "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"yield_time_ms\":45000}", .expected_ms = 45_000 },
    };
    for (cases) |case| {
        switch (try decode(ctx, case.args)) {
            .failure => |failure| {
                defer alloc.free(failure);
                return error.TestUnexpectedResult;
            },
            .input => |input| {
                defer input.deinit(alloc);
                try std.testing.expectEqual(case.expected_ms, input.as(OwnedInput).value.yield_time_ms);
            },
        }
    }
}

test "a run keeps the 30 s wait on fx acp and the longer wait elsewhere" {
    try std.testing.expectEqual(@as(u32, 30_000), runYieldTimeFor(.acp, 120_000));
    try std.testing.expectEqual(@as(u32, 20_000), runYieldTimeFor(.acp, 20_000));
    try std.testing.expectEqual(@as(u32, 0), runYieldTimeFor(.acp, 0));
    try std.testing.expectEqual(@as(u32, 120_000), runYieldTimeFor(.headless, 120_000));
    try std.testing.expectEqual(@as(u32, 300_000), runYieldTimeFor(.interactive, 300_000));
}

test "runInputFor applies the 10 s floor only to solo waiting captured runs" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        role: terminal_contracts.TransportRole = .interactive,
        tty: bool = false,
        has_trailing_ready_call: bool = false,
        requested_ms: u32,
        expected_ms: u32,
    }{
        .{ .requested_ms = 1_000, .expected_ms = 10_000 },
        .{ .role = .headless, .requested_ms = 1_000, .expected_ms = 10_000 },
        .{ .requested_ms = 0, .expected_ms = 0 },
        .{ .requested_ms = 10_000, .expected_ms = 10_000 },
        .{ .requested_ms = 15_000, .expected_ms = 15_000 },
        .{ .tty = true, .requested_ms = 1_000, .expected_ms = 1_000 },
        .{ .has_trailing_ready_call = true, .requested_ms = 1_000, .expected_ms = 1_000 },
        .{ .role = .acp, .requested_ms = 60_000, .expected_ms = 30_000 },
        .{ .role = .acp, .has_trailing_ready_call = true, .requested_ms = 60_000, .expected_ms = 30_000 },
        .{ .role = .acp, .requested_ms = 1_000, .expected_ms = 10_000 },
        .{ .role = .acp, .requested_ms = 0, .expected_ms = 0 },
        .{ .role = .acp, .tty = true, .requested_ms = 1_000, .expected_ms = 1_000 },
        .{ .role = .acp, .has_trailing_ready_call = true, .requested_ms = 1_000, .expected_ms = 1_000 },
    };
    for (cases) |case| {
        var flag = std.atomic.Value(bool).init(false);
        const ctx: tool_dispatch.DispatchContext = .{
            .allocator = alloc,
            .terminal_transport_role = case.role,
            .has_trailing_ready_call = case.has_trailing_ready_call,
            .tool_yield_flag = &flag,
        };
        const out = runInputFor(ctx, .{
            .action = .run,
            .command = "true",
            .tty = case.tty,
            .yield_time_ms = case.requested_ms,
            .timeout_ms = 2_000,
        });
        try std.testing.expectEqual(case.expected_ms, out.yield_time_ms);
        try std.testing.expectEqual(@as(?u64, 2_000), out.timeout_ms);
        if (case.requested_ms == 0) {
            try std.testing.expect(withoutSteeringYield(ctx, out.yield_time_ms).tool_yield_flag == null);
        } else {
            try std.testing.expect(withoutSteeringYield(ctx, out.yield_time_ms).tool_yield_flag == &flag);
        }
    }
}

test "runInputFor and clampYield enforce max_wait_ms after floors" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqual(@as(u32, 30_000), clampYield(30_000, null));
    try std.testing.expectEqual(@as(u32, 0), clampYield(30_000, 0));
    try std.testing.expectEqual(@as(u32, 2_500), clampYield(30_000, 2_500));
    try std.testing.expectEqual(@as(u32, 30_000), clampYield(30_000, 120_000));
    const run_cases = [_]struct {
        role: terminal_contracts.TransportRole = .interactive,
        tty: bool = false,
        trailing: bool = false,
        requested_ms: u32,
        max_wait_ms: ?u32,
        expected_ms: u32,
    }{
        .{ .requested_ms = 500, .max_wait_ms = null, .expected_ms = 10_000 },
        .{ .requested_ms = 500, .max_wait_ms = 120_000, .expected_ms = 10_000 },
        .{ .requested_ms = 500, .max_wait_ms = 2_500, .expected_ms = 2_500 },
        .{ .requested_ms = 500, .max_wait_ms = 0, .expected_ms = 0 },
        .{ .trailing = true, .requested_ms = 500, .max_wait_ms = 2_500, .expected_ms = 500 },
        .{ .requested_ms = 0, .max_wait_ms = 2_500, .expected_ms = 0 },
        .{ .tty = true, .requested_ms = 30_000, .max_wait_ms = 2_500, .expected_ms = 2_500 },
        .{ .tty = true, .requested_ms = 30_000, .max_wait_ms = 0, .expected_ms = 0 },
        .{ .role = .acp, .requested_ms = 60_000, .max_wait_ms = 120_000, .expected_ms = 30_000 },
        .{ .role = .acp, .requested_ms = 60_000, .max_wait_ms = 5_000, .expected_ms = 5_000 },
    };
    for (run_cases) |c| {
        const out = runInputFor(.{
            .allocator = alloc,
            .terminal_transport_role = c.role,
            .has_trailing_ready_call = c.trailing,
            .max_wait_ms = c.max_wait_ms,
        }, .{
            .action = .run,
            .command = "true",
            .tty = c.tty,
            .yield_time_ms = c.requested_ms,
            .timeout_ms = 2_000,
        });
        try std.testing.expectEqual(c.expected_ms, out.yield_time_ms);
    }
    try std.testing.expectEqual(@as(u32, 0), clampYield(effective_interact_yield_time(.captured, false, 30_000), 0));
    try std.testing.expectEqual(@as(u32, 2_500), clampYield(effective_interact_yield_time(.captured, false, 1_000), 2_500));
    try std.testing.expectEqual(@as(u32, 30_000), clampYield(effective_interact_yield_time(.captured, false, 1_000), 120_000));
    try std.testing.expectEqual(@as(u32, 0), clampYield(effective_interact_yield_time(.tty, false, 10_000), 0));
    try std.testing.expectEqual(@as(u32, 2_500), clampYield(effective_interact_yield_time(.tty, false, 1_000), 2_500));
    try std.testing.expectEqual(@as(u32, 0), clampYield(effective_interact_yield_time(.tty, true, 5_000), 0));
}

test "shell wait cap bounds run and interact at 120000 ms with quiet crossing" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqual(@as(u32, 30_000), defaultYieldTime(.run));
    try std.testing.expectEqual(@as(u32, 120_000), boundedYieldTime(.run, 120_000));
    try std.testing.expectEqual(@as(u32, 30_000), boundedYieldTime(.run, 30_000));
    try std.testing.expectEqual(@as(u32, 0), boundedYieldTime(.run, 0));
    try std.testing.expectEqual(@as(u32, 30_000), effective_interact_yield_time(.tty, true, 120_000));
    const limit = quiet_notice.limitFromValue(null);
    const t0: i64 = 1_000;
    const before = quiet_notice.poll(quiet_notice.beginWait(t0, t0, 120_000, limit), t0 + 119_999, t0, limit);
    try std.testing.expect(limit == 120_000 and before.end == null and !before.crossed and before.wait.armed);
    const at_cap = quiet_notice.poll(before.wait, t0 + 120_000, t0, limit);
    try std.testing.expect(at_cap.end == .ceiling and at_cap.crossed);
    const times = quiet_notice.timesFor(true, t0 + 120_000, t0, t0, limit).?;
    try std.testing.expect(times.running_ms == 120_000 and times.quiet_ms == 120_000 and times.notice);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ dir, "wait-cap.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "shell,managed-execution,core");
    var memory: ?types.ToolResultMemory = null;
    try publishQuietCrossing(.{ .allocator = alloc, .tool_result_memory_sink = &memory }, .{ .execution_id = @constCast("shell-cap"), .command = @constCast("true"), .cwd = @constCast("/tmp"), .retained = true, .state = .running, .output_delta = @constCast(""), .output_truncated = false, .running_ms = times.running_ms, .quiet_ms = times.quiet_ms, .quiet_notice = times.notice, .quiet_crossed = at_cap.crossed });
    defer if (memory) |m| types.freeToolResultMemory(alloc, m);
    var runtime = managed_execution.Runtime.init(alloc);
    defer runtime.deinit();
    var cancel = std.atomic.Value(bool).init(true);
    const auth: command_admission.CommandExecutionAuthority = .{ .shell_allowed = .{ .fingerprint = .init(.{ .command = "true", .resolved_cwd = "/tmp", .target_os = builtin.target.os.tag, .environment = .legacy }), .source = .yolo } };
    const over: managed_execution.StartCapturedInput = .{ .execution_id = "cap-over", .command = "true", .cwd = "/tmp", .environment = .legacy, .authority = auth, .max_output_bytes = 4096, .timeout_ms = 600_000, .command_artifact_dir = null, .yield_time_ms = 120_001, .cancel_flag = &cancel };
    const start_res = runtime.startCaptured(alloc, over);
    const wait_res = runtime.waitOrYield(alloc, "cap-over", 120_001, null, null, null, false);
    const trace = try readTraceForTest(alloc, trace_path);
    defer alloc.free(trace);
    _ = try traceLineWith(trace, "[shell] event=quiet_crossing", "quiet_ms=120000");
    try std.testing.expect(std.mem.find(u8, trace, "yielded for steering") == null and std.mem.find(u8, trace, "source=timeout") == null and std.mem.find(u8, trace, "quiet_crossing_dropped") == null);
    try std.testing.expectEqual(@as(u64, 120_000), memory.?.quiet_crossing.?.quiet_ms);
    try std.testing.expectEqual(@as(u32, 120_000), boundedYieldTime(.run, 300_000));
    try std.testing.expectEqual(@as(u32, 120_000), boundedYieldTime(.run, 120_001));
    try std.testing.expectEqual(@as(u32, 120_000), boundedYieldTime(.interact, 300_000));
    try std.testing.expectEqual(@as(u32, 120_000), effective_interact_yield_time(.captured, false, 300_000));
    try std.testing.expectEqual(@as(u32, 120_000), effective_interact_yield_time(.tty, false, 300_000));
    try std.testing.expectError(error.InvalidYieldTime, start_res);
    try std.testing.expectError(error.InvalidWaitCeiling, wait_res);
}

test "shell wait cap fuzz covers random, broken, and quiet poll laws" {
    const alloc = std.testing.allocator;
    var jbuf: [128]u8 = undefined;
    for ([_]struct { raw: []const u8, exp: ?u32 }{ .{ .raw = "-1", .exp = null }, .{ .raw = "1.5", .exp = null }, .{ .raw = "1e3", .exp = null }, .{ .raw = "\"abc\"", .exp = null }, .{ .raw = "4294967296", .exp = null }, .{ .raw = "\"120001\"", .exp = null }, .{ .raw = "-0", .exp = null }, .{ .raw = "true", .exp = null }, .{ .raw = "[]", .exp = null }, .{ .raw = "{}", .exp = null }, .{ .raw = "", .exp = null }, .{ .raw = "null", .exp = 30_000 } }) |c| {
        const raw = try std.mem.print(&jbuf, "{{\"action\":\"run\",\"command\":\"true\",\"yield_time_ms\":{s}}}", .{c.raw});
        if (try decodeInputFor(alloc, raw, false)) |in| {
            defer in.deinit(alloc);
            try std.testing.expectEqual(c.exp.?, in.as(OwnedInput).value.yield_time_ms);
        } else try std.testing.expect(c.exp == null);
    }
    var prng = std.Random.DefaultPrng.init(0x5eed_120c_a901_0001);
    const rng = prng.random();
    const edges = [_]u32{ 0, 1, 5_000, 10_000, 30_000, 119_999, 120_000, 120_001, 300_000, std.math.maxInt(u32) };
    const limit = quiet_notice.limitFromValue(null);
    var seen_capped, var seen_floored, var seen_passthrough, var seen_acp_capped, var seen_zero = .{ false, false, false, false, false };
    for (0..512) |i| {
        const action = rng.enumValue(Action);
        const backend = rng.enumValue(managed_contract.Backend);
        const role = rng.enumValue(terminal_contracts.TransportRole);
        const has_input, const tty, const trailing = .{ rng.boolean(), rng.boolean(), rng.boolean() };
        const req = if (i % 4 == 0) edges[rng.uintLessThan(usize, edges.len)] else rng.intRangeAtMost(u32, 0, 1_000_000);
        const timeout_ms: ?u64 = if (rng.boolean()) null else rng.intRangeAtMost(u64, 1, 3_600_000);
        const bounded = boundedYieldTime(action, req);
        if (action == .stop) {
            try std.testing.expectEqual(req, bounded);
            continue;
        }
        try std.testing.expectEqual(@min(req, @as(u32, 120_000)), bounded);
        const dj = try std.mem.print(&jbuf, "{{\"action\":\"{s}\",{s},\"yield_time_ms\":{d}}}", .{ @tagName(action), if (action == .run) (if (tty) "\"command\":\"true\",\"tty\":true" else "\"command\":\"true\"") else "\"session_id\":\"s1\"", req });
        const din = (try decodeInputFor(alloc, dj, false)) orelse return error.TestUnexpectedResult;
        defer din.deinit(alloc);
        try std.testing.expectEqual(bounded, din.as(OwnedInput).value.yield_time_ms);
        seen_capped = seen_capped or (req > 120_000);
        const step: struct { eff: u32, lo: u32, hi: u32 } = if (action == .run) blk: {
            const out = runInputFor(.{ .allocator = std.testing.allocator, .terminal_transport_role = role, .has_trailing_ready_call = trailing }, .{ .action = .run, .command = "true", .tty = tty, .yield_time_ms = bounded, .timeout_ms = timeout_ms });
            try std.testing.expectEqual(timeout_ms, out.timeout_ms);
            seen_zero = seen_zero or (req == 0);
            seen_acp_capped = seen_acp_capped or (role == .acp and bounded > 30_000);
            break :blk .{ .eff = out.yield_time_ms, .lo = if (!tty and req > 0 and !trailing) 10_000 else 0, .hi = if (role == .acp) 30_000 else 120_000 };
        } else .{ .eff = effective_interact_yield_time(backend, has_input, bounded), .lo = if (has_input) 0 else if (backend == .captured) 30_000 else 5_000, .hi = if (has_input) 30_000 else 120_000 };
        try std.testing.expect(step.lo <= step.hi and step.eff == @min(@max(bounded, step.lo), step.hi));
        const paths: u2 = @as(u2, @intFromBool(step.eff > req)) + @intFromBool(req > step.hi) + @intFromBool(step.eff == req);
        try std.testing.expectEqual(@as(u2, 1), paths);
        seen_floored = seen_floored or (step.eff > req);
        seen_passthrough = seen_passthrough or (step.eff == req and req > 0);
        const w = quiet_notice.beginWait(0, 0, step.eff, limit);
        if (step.eff > 0) try std.testing.expect(quiet_notice.poll(w, @as(i64, step.eff) - 1, 0, limit).end == null);
        const done = quiet_notice.poll(w, @as(i64, step.eff), 0, limit);
        try std.testing.expect(done.end == .ceiling and done.crossed == (step.eff >= limit));
    }
    try std.testing.expect(seen_capped and seen_floored and seen_passthrough and seen_acp_capped and seen_zero);
}

test "shell run_dispatch trace event fires on run" {
    if (comptime !has_run_in_background) return;
    const alloc = std.testing.allocator;
    var trace_file = try debug_trace.TestTraceFile.start(alloc, "run-dispatch.log", "shell");
    defer trace_file.deinit(alloc);
    var runtime = managed_execution.Runtime.init(alloc);
    defer runtime.deinit();
    var env_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer env_arena_state.deinit();
    const env_arena = env_arena_state.allocator();
    const environment = try commandEnvironment(env_arena, .{ .allocator = alloc, .workspace_root = "/tmp" }, .clean);
    const authority = command_admission.CommandExecutionAuthority{ .shell_allowed = .{
        .fingerprint = .init(.{
            .command = "true",
            .resolved_cwd = try resolveCwd(env_arena, .{ .allocator = alloc, .workspace_root = "/tmp" }, "/tmp", false),
            .target_os = builtin.target.os.tag,
            .environment = environment,
        }),
        .source = .yolo,
    } };
    const decoded = try decode(
        .{ .allocator = alloc, .scratch_allocator = alloc },
        "{\"action\":\"run\",\"command\":\"true\",\"cwd\":\"/tmp\",\"profile\":\"clean\"}",
    );
    const input = switch (decoded) {
        .input => |in| in,
        .failure => |reason| {
            defer alloc.free(reason);
            std.debug.print("unexpected decode failure: {s}\n", .{reason});
            return error.TestUnexpectedResult;
        },
    };
    defer input.deinit(alloc);
    const res = try call(.{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .workspace_root = "/tmp",
        .tool_call_id = "rb-dispatch-1",
        .terminal_transport_role = .headless,
        .managed_executions = &runtime,
        .execution_authority = .{ .run_command = authority },
        .max_command_output_bytes = 4096,
    }, input);
    defer res.deinit(alloc);
    _ = try expectSuccessText(res);
    const trace = try trace_file.finish(alloc, 1 << 20);
    defer alloc.free(trace);
    _ = try traceLineWith(
        trace,
        "[shell] event=run_dispatch",
        "v=1 tty=false bg=false requested_ms=30000 effective_ms=30000 deferred=false call_id=rb-dispatch-1",
    );
}

test "shell run_in_background decode override ignore and infer" {
    if (comptime !has_run_in_background) return;
    const alloc = std.testing.allocator;
    const ctx: tool_dispatch.DispatchContext = .{ .allocator = alloc, .scratch_allocator = alloc };
    const H = struct {
        fn decodeOk(a: Allocator, c: tool_dispatch.DispatchContext, raw: []const u8) !tool_dispatch.ToolInput {
            return switch (try decode(c, raw)) {
                .input => |in| in,
                .failure => |reason| {
                    defer a.free(reason);
                    std.debug.print("expected decode ok for {s}, got: {s}\n", .{ raw, reason });
                    return error.TestUnexpectedResult;
                },
            };
        }

        fn expectInvalid(a: Allocator, c: tool_dispatch.DispatchContext, raw: []const u8, needle: ?[]const u8, expect_retry: ?bool) ![]u8 {
            const failure = decodeFailureText(a, c, raw) catch |err| {
                std.debug.print("expected decode failure for {s}\n", .{raw});
                return err;
            };
            errdefer a.free(failure);
            var parsed = try std.json.parseFromSlice(std.json.Value, a, failure, .{});
            defer parsed.deinit();
            const err_obj = parsed.value.object.get("error").?.object;
            try std.testing.expectEqualStrings("invalid_shell_request", err_obj.get("code").?.string);
            try std.testing.expect(!err_obj.get("executed").?.bool);
            if (expect_retry) |want| {
                try std.testing.expectEqual(want, err_obj.get("retry_with") != null);
            }
            if (needle) |want_problem| {
                var found = false;
                for (err_obj.get("problems").?.array.items) |item| {
                    if (std.mem.eql(u8, item.string, want_problem)) found = true;
                }
                if (!found) {
                    std.debug.print("missing problem \"{s}\" in {s} for {s}\n", .{ want_problem, failure, raw });
                    return error.TestUnexpectedResult;
                }
            }
            return failure;
        }

        fn runTraced(a: Allocator, name: []const u8, call_id: []const u8, raw: []const u8) ![]u8 {
            var trace_file = try debug_trace.TestTraceFile.start(a, name, "shell");
            defer trace_file.deinit(a);
            var runtime = managed_execution.Runtime.init(a);
            defer runtime.deinit();
            var env_arena_state = std.heap.ArenaAllocator.init(a);
            defer env_arena_state.deinit();
            const env_arena = env_arena_state.allocator();
            const environment = try commandEnvironment(env_arena, .{ .allocator = a, .workspace_root = "/tmp" }, .clean);
            const authority = command_admission.CommandExecutionAuthority{ .shell_allowed = .{
                .fingerprint = .init(.{
                    .command = "true",
                    .resolved_cwd = try resolveCwd(env_arena, .{ .allocator = a, .workspace_root = "/tmp" }, "/tmp", false),
                    .target_os = builtin.target.os.tag,
                    .environment = environment,
                }),
                .source = .yolo,
            } };
            const in = try decodeOk(a, .{ .allocator = a, .scratch_allocator = a }, raw);
            defer in.deinit(a);
            const res = try call(.{
                .allocator = a,
                .scratch_allocator = a,
                .workspace_root = "/tmp",
                .tool_call_id = call_id,
                .terminal_transport_role = .headless,
                .managed_executions = &runtime,
                .execution_authority = .{ .run_command = authority },
                .max_command_output_bytes = 4096,
            }, in);
            defer res.deinit(a);
            _ = try expectSuccessText(res);
            return trace_file.finish(a, 1 << 20);
        }
    };

    // run + true (omitted yield_time_ms) preserves decoded default 30000 and yields 0 across all roles.
    {
        const in = try H.decodeOk(alloc, ctx, "{\"action\":\"run\",\"command\":\"true\",\"run_in_background\":true}");
        defer in.deinit(alloc);
        const val = in.as(OwnedInput).value;
        try std.testing.expectEqual(@as(u32, 30_000), val.yield_time_ms);
        for ([_]terminal_contracts.TransportRole{ .headless, .interactive, .acp }) |role| {
            const eff = runInputFor(.{ .allocator = alloc, .terminal_transport_role = role, .has_trailing_ready_call = false }, val);
            try std.testing.expectEqual(@as(u32, 0), eff.yield_time_ms);
        }
    }

    // run + true + explicit yield_time_ms preserves bounded decoded value and overrides runInputFor to 0.
    var buf: [256]u8 = undefined;
    for ([_]u32{ 0, 1, 500, 15_000, 120_000, 300_000 }) |req| {
        const raw = try std.mem.print(&buf, "{{\"action\":\"run\",\"command\":\"true\",\"run_in_background\":true,\"yield_time_ms\":{d}}}", .{req});
        const in = try H.decodeOk(alloc, ctx, raw);
        defer in.deinit(alloc);
        const val = in.as(OwnedInput).value;
        try std.testing.expectEqual(@min(req, @as(u32, 120_000)), val.yield_time_ms);
        try std.testing.expect(val.yield_time_ms <= 120_000);
        for ([_]terminal_contracts.TransportRole{ .headless, .acp }) |role| {
            const eff = runInputFor(.{ .allocator = alloc, .terminal_transport_role = role, .has_trailing_ready_call = false }, val);
            try std.testing.expectEqual(@as(u32, 0), eff.yield_time_ms);
        }
    }

    // run + false / null / "null" match absent, including 10000 ms solo floor for yield_time_ms=5000.
    {
        const base_default = try H.decodeOk(alloc, ctx, "{\"action\":\"run\",\"command\":\"true\"}");
        defer base_default.deinit(alloc);
        const base_floor = try H.decodeOk(alloc, ctx, "{\"action\":\"run\",\"command\":\"true\",\"yield_time_ms\":5000}");
        defer base_floor.deinit(alloc);
        for ([_][]const u8{ "false", "null", "\"null\"" }) |lit| {
            const raw_d = try std.mem.print(&buf, "{{\"action\":\"run\",\"command\":\"true\",\"run_in_background\":{s}}}", .{lit});
            const in_d = try H.decodeOk(alloc, ctx, raw_d);
            defer in_d.deinit(alloc);
            try std.testing.expectEqualDeep(base_default.as(OwnedInput).value, in_d.as(OwnedInput).value);
            try std.testing.expectEqual(@as(u32, 30_000), runInputFor(.{ .allocator = alloc, .terminal_transport_role = .headless }, in_d.as(OwnedInput).value).yield_time_ms);

            const raw_f = try std.mem.print(&buf, "{{\"action\":\"run\",\"command\":\"true\",\"yield_time_ms\":5000,\"run_in_background\":{s}}}", .{lit});
            const in_f = try H.decodeOk(alloc, ctx, raw_f);
            defer in_f.deinit(alloc);
            try std.testing.expectEqualDeep(base_floor.as(OwnedInput).value, in_f.as(OwnedInput).value);
            try std.testing.expectEqual(@as(u32, 10_000), runInputFor(.{ .allocator = alloc, .terminal_transport_role = .headless }, in_f.as(OwnedInput).value).yield_time_ms);
        }
    }

    // run + true + tty / timeout_ms.
    {
        const in_tty = try H.decodeOk(alloc, ctx, "{\"action\":\"run\",\"command\":\"true\",\"tty\":true,\"run_in_background\":true,\"yield_time_ms\":5000}");
        defer in_tty.deinit(alloc);
        const eff_tty = runInputFor(.{ .allocator = alloc, .terminal_transport_role = .interactive }, in_tty.as(OwnedInput).value);
        try std.testing.expectEqual(@as(u32, 0), eff_tty.yield_time_ms);
        try std.testing.expect(eff_tty.tty);

        const in_to = try H.decodeOk(alloc, ctx, "{\"action\":\"run\",\"command\":\"true\",\"timeout_ms\":100,\"run_in_background\":true}");
        defer in_to.deinit(alloc);
        const eff_to = runInputFor(.{ .allocator = alloc, .terminal_transport_role = .headless }, in_to.as(OwnedInput).value);
        try std.testing.expectEqual(@as(?u64, 100), eff_to.timeout_ms);
        try std.testing.expectEqual(@as(u32, 0), eff_to.yield_time_ms);
    }

    // run + non-bool rejected with no retry_with.
    for ([_][]const u8{ "\"true\"", "1", "0", "[]", "{}" }) |bad| {
        const raw = try std.mem.print(&buf, "{{\"action\":\"run\",\"command\":\"true\",\"run_in_background\":{s}}}", .{bad});
        const failure = try H.expectInvalid(alloc, ctx, raw, "run_in_background must be a boolean.", false);
        alloc.free(failure);
    }

    // run + missing command + invalid run_in_background reports both.
    {
        const failure = try H.expectInvalid(alloc, ctx, "{\"action\":\"run\",\"run_in_background\":\"yes\"}", "run_in_background must be a boolean.", false);
        defer alloc.free(failure);
        try std.testing.expect(std.mem.find(u8, failure, "command is required for run.") != null);
    }

    // run + true + invalid yield_time_ms rejected; string integer preserves run_in_background in retry_with.
    {
        const failure = try H.expectInvalid(alloc, ctx, "{\"action\":\"run\",\"command\":\"true\",\"run_in_background\":true,\"yield_time_ms\":\"1000\"}", "yield_time_ms must be an integer.", true);
        defer alloc.free(failure);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, failure, .{});
        defer parsed.deinit();
        const retry = parsed.value.object.get("error").?.object.get("retry_with").?.object;
        try std.testing.expectEqual(true, retry.get("run_in_background").?.bool);
        try std.testing.expectEqual(@as(i64, 1000), retry.get("yield_time_ms").?.integer);
    }
    for ([_][]const u8{ "-1", "1.5", "4294967296" }) |bad_y| {
        const raw = try std.mem.print(&buf, "{{\"action\":\"run\",\"command\":\"true\",\"run_in_background\":true,\"yield_time_ms\":{s}}}", .{bad_y});
        const failure = try H.expectInvalid(alloc, ctx, raw, null, false);
        alloc.free(failure);
    }

    // Duplicate run_in_background key rejected.
    {
        const failure = try decodeFailureText(alloc, ctx, "{\"action\":\"run\",\"command\":\"true\",\"run_in_background\":false,\"run_in_background\":true}");
        alloc.free(failure);
    }

    // interact and stop ignore true, false, null, "null", ""; reject 1 and "yes".
    {
        const base_int = try H.decodeOk(alloc, ctx, "{\"action\":\"interact\",\"session_id\":\"s1\",\"yield_time_ms\":45000}");
        defer base_int.deinit(alloc);
        const base_stop = try H.decodeOk(alloc, ctx, "{\"action\":\"stop\",\"session_id\":\"s1\",\"force\":true}");
        defer base_stop.deinit(alloc);
        for ([_][]const u8{ "true", "false", "null", "\"null\"", "\"\"" }) |lit| {
            const raw_i = try std.mem.print(&buf, "{{\"action\":\"interact\",\"session_id\":\"s1\",\"yield_time_ms\":45000,\"run_in_background\":{s}}}", .{lit});
            const in_i = try H.decodeOk(alloc, ctx, raw_i);
            defer in_i.deinit(alloc);
            try std.testing.expectEqualDeep(base_int.as(OwnedInput).value, in_i.as(OwnedInput).value);
            try std.testing.expectEqual(@as(u32, 45_000), in_i.as(OwnedInput).value.yield_time_ms);

            const raw_s = try std.mem.print(&buf, "{{\"action\":\"stop\",\"session_id\":\"s1\",\"force\":true,\"run_in_background\":{s}}}", .{lit});
            const in_s = try H.decodeOk(alloc, ctx, raw_s);
            defer in_s.deinit(alloc);
            try std.testing.expectEqualDeep(base_stop.as(OwnedInput).value, in_s.as(OwnedInput).value);
        }
        const retry_fail = try H.expectInvalid(alloc, ctx, "{\"action\":\"interact\",\"session_id\":\"s1\",\"run_in_background\":true,\"yield_time_ms\":\"1000\"}", "yield_time_ms must be an integer.", true);
        defer alloc.free(retry_fail);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, retry_fail, .{});
        defer parsed.deinit();
        const retry = parsed.value.object.get("error").?.object.get("retry_with").?.object;
        try std.testing.expect(retry.get("run_in_background") == null);

        for ([_][]const u8{ "1", "\"yes\"" }) |bad| {
            const raw_i = try std.mem.print(&buf, "{{\"action\":\"interact\",\"session_id\":\"s1\",\"run_in_background\":{s}}}", .{bad});
            alloc.free(try H.expectInvalid(alloc, ctx, raw_i, "run_in_background is not accepted for interact.", false));
            const raw_s = try std.mem.print(&buf, "{{\"action\":\"stop\",\"session_id\":\"s1\",\"run_in_background\":{s}}}", .{bad});
            alloc.free(try H.expectInvalid(alloc, ctx, raw_s, "run_in_background is not accepted for stop.", false));
        }
    }

    // inferAction skips boolean run_in_background.
    for ([_]struct { raw: []const u8, want: ?[]const u8 }{
        .{ .raw = "{\"command\":\"x\",\"run_in_background\":true}", .want = "run" },
        .{ .raw = "{\"session_id\":\"s1\",\"chars\":\"x\",\"run_in_background\":true}", .want = "interact" },
        .{ .raw = "{\"session_id\":\"s1\",\"chars\":\"\",\"run_in_background\":true}", .want = "interact" },
        .{ .raw = "{\"session_id\":\"s1\",\"force\":true,\"run_in_background\":true}", .want = "stop" },
        .{ .raw = "{\"session_id\":\"s1\",\"force\":false,\"run_in_background\":true}", .want = "stop" },
        .{ .raw = "{\"session_id\":\"s1\",\"run_in_background\":true}", .want = null },
    }) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, case.raw, .{});
        defer parsed.deinit();
        const got = inferAction(parsed.value.object);
        if (case.want) |want| {
            try std.testing.expectEqualStrings(want, got orelse return error.TestUnexpectedResult);
        } else {
            try std.testing.expect(got == null);
        }
    }

    // White-box call() trace check for bg=true vs bg=false at yield_time_ms=500.
    {
        const trace_true = try H.runTraced(alloc, "rb-true.log", "rb-bg-true", "{\"action\":\"run\",\"command\":\"true\",\"cwd\":\"/tmp\",\"profile\":\"clean\",\"run_in_background\":true,\"yield_time_ms\":500}");
        defer alloc.free(trace_true);
        _ = try traceLineWith(trace_true, "[shell] event=run_dispatch", "v=1 tty=false bg=true requested_ms=500 effective_ms=0 deferred=false call_id=rb-bg-true");
        try std.testing.expect(std.mem.find(u8, trace_true, "shell run yield floored") == null);

        const trace_false = try H.runTraced(alloc, "rb-false.log", "rb-bg-false", "{\"action\":\"run\",\"command\":\"true\",\"cwd\":\"/tmp\",\"profile\":\"clean\",\"run_in_background\":false,\"yield_time_ms\":500}");
        defer alloc.free(trace_false);
        _ = try traceLineWith(trace_false, "[shell] event=run_dispatch", "v=1 tty=false bg=false requested_ms=500 effective_ms=10000 deferred=false call_id=rb-bg-false");
        try std.testing.expect(std.mem.find(u8, trace_false, "shell run yield floored") != null);
    }
}

test "shell run_in_background fuzz fixed seed" {
    if (comptime !has_run_in_background) return;
    const alloc = std.testing.allocator;
    const ctx: tool_dispatch.DispatchContext = .{ .allocator = alloc, .scratch_allocator = alloc };
    const BgKind = enum { absent, kw_true, kw_false, kw_null, str_null, str_empty, str_true, str_yes, num_one, num_zero, arr, obj };
    var prng = std.Random.DefaultPrng.init(0x5eed_b91d_4001_0001);
    const rng = prng.random();
    const edges = [_]u32{ 0, 1, 500, 9_999, 10_000, 30_000, 120_000, 300_000 };
    var seen_override, var seen_override_default, var seen_floor_bypass = .{ false, false, false };
    var seen_false_absent, var seen_null_absent, var seen_interact_ignore, var seen_stop_ignore = .{ false, false, false, false };
    var seen_run_reject, var seen_other_reject, var seen_tty_bg = .{ false, false, false };
    var raw_buf: [320]u8 = undefined;
    var base_buf: [320]u8 = undefined;
    var y_buf: [48]u8 = undefined;
    var t_buf: [48]u8 = undefined;

    for (0..4096) |i| {
        const action = rng.enumValue(Action);
        const bg = rng.enumValue(BgKind);
        const has_yield = action != .stop and rng.uintLessThan(u8, 4) != 0;
        const req_yield: u32 = switch (rng.uintLessThan(u8, 4)) {
            0, 1 => edges[rng.uintLessThan(usize, edges.len)],
            2 => rng.intRangeAtMost(u32, 1, 9_999),
            else => rng.intRangeAtMost(u32, 0, 1_000_000),
        };
        const tty = action == .run and rng.boolean();
        const trailing = rng.boolean();
        const role = rng.enumValue(terminal_contracts.TransportRole);
        const timeout_ms: ?u64 = if (action == .run and rng.boolean()) rng.intRangeAtMost(u64, 1, 3_600_000) else null;

        const y_part: []const u8 = if (has_yield) try std.mem.print(&y_buf, ",\"yield_time_ms\":{d}", .{req_yield}) else "";
        const t_part: []const u8 = if (timeout_ms) |tm| try std.mem.print(&t_buf, ",\"timeout_ms\":{d}", .{tm}) else "";
        const tty_part: []const u8 = if (tty) ",\"tty\":true" else "";
        const bg_part: []const u8 = switch (bg) {
            .absent => "",
            .kw_true => ",\"run_in_background\":true",
            .kw_false => ",\"run_in_background\":false",
            .kw_null => ",\"run_in_background\":null",
            .str_null => ",\"run_in_background\":\"null\"",
            .str_empty => ",\"run_in_background\":\"\"",
            .str_true => ",\"run_in_background\":\"true\"",
            .str_yes => ",\"run_in_background\":\"yes\"",
            .num_one => ",\"run_in_background\":1",
            .num_zero => ",\"run_in_background\":0",
            .arr => ",\"run_in_background\":[]",
            .obj => ",\"run_in_background\":{}",
        };
        const core: []const u8 = switch (action) {
            .run => "\"command\":\"true\"",
            .interact => "\"session_id\":\"s1\"",
            .stop => "\"session_id\":\"s1\",\"force\":true",
        };
        const base_raw = try std.mem.print(&base_buf, "{{\"action\":\"{s}\",{s}{s}{s}{s}}}", .{ @tagName(action), core, tty_part, y_part, t_part });
        const raw = try std.mem.print(&raw_buf, "{{\"action\":\"{s}\",{s}{s}{s}{s}{s}}}", .{ @tagName(action), core, tty_part, y_part, t_part, bg_part });
        errdefer std.debug.print("fuzz iter={d} raw={s}\n", .{ i, raw });

        const want_accept = switch (action) {
            .run => switch (bg) {
                .absent, .kw_true, .kw_false, .kw_null, .str_null => true,
                else => false,
            },
            .interact, .stop => switch (bg) {
                .absent, .kw_true, .kw_false, .kw_null, .str_null, .str_empty => true,
                else => false,
            },
        };
        const decoded = try decode(ctx, raw);
        if (!want_accept) {
            const failure = switch (decoded) {
                .failure => |text| text,
                .input => |in| {
                    in.deinit(alloc);
                    return error.TestUnexpectedResult;
                },
            };
            defer alloc.free(failure);
            try std.testing.expect(std.unicode.utf8ValidateSlice(failure));
            var parsed = try std.json.parseFromSlice(std.json.Value, alloc, failure, .{});
            defer parsed.deinit();
            const err_obj = parsed.value.object.get("error").?.object;
            try std.testing.expectEqualStrings("invalid_shell_request", err_obj.get("code").?.string);
            try std.testing.expect(!err_obj.get("executed").?.bool);
            try std.testing.expect(err_obj.get("retry_with") == null);
            if (action == .run) {
                seen_run_reject = true;
                try std.testing.expect(std.mem.find(u8, failure, "run_in_background must be a boolean.") != null);
            } else {
                seen_other_reject = true;
                try std.testing.expect(std.mem.find(u8, failure, "run_in_background is not accepted for ") != null);
            }
            continue;
        }
        const in = switch (decoded) {
            .input => |v| v,
            .failure => |text| {
                defer alloc.free(text);
                std.debug.print("fuzz iter={d} unexpected failure: {s}\n", .{ i, text });
                return error.TestUnexpectedResult;
            },
        };
        defer in.deinit(alloc);
        const val = in.as(OwnedInput).value;
        const base_in = (try decode(ctx, base_raw)).input;
        defer base_in.deinit(alloc);
        const base_val = base_in.as(OwnedInput).value;

        if (action == .run and bg == .kw_true) {
            const want_decoded: u32 = if (has_yield) @min(req_yield, @as(u32, 120_000)) else 30_000;
            try std.testing.expectEqual(want_decoded, val.yield_time_ms);
            const eff = runInputFor(.{ .allocator = alloc, .terminal_transport_role = role, .has_trailing_ready_call = trailing }, val);
            try std.testing.expectEqual(@as(u32, 0), eff.yield_time_ms);
            try std.testing.expectEqual(timeout_ms, eff.timeout_ms);
            seen_override = true;
            if (!has_yield) seen_override_default = true;
            if (!tty and !trailing and want_decoded > 0 and want_decoded < 10_000) seen_floor_bypass = true;
            if (tty) seen_tty_bg = true;
        } else {
            try std.testing.expectEqualDeep(base_val, val);
            if (action == .run) {
                const eff = runInputFor(.{ .allocator = alloc, .terminal_transport_role = role, .has_trailing_ready_call = trailing }, val);
                const base_eff = runInputFor(.{ .allocator = alloc, .terminal_transport_role = role, .has_trailing_ready_call = trailing }, base_val);
                try std.testing.expectEqual(base_eff.yield_time_ms, eff.yield_time_ms);
                if (bg == .kw_false) seen_false_absent = true;
                if (bg == .kw_null or bg == .str_null) seen_null_absent = true;
            } else if (action == .interact and bg == .kw_true) {
                seen_interact_ignore = true;
            } else if (action == .stop and bg == .kw_true) {
                seen_stop_ignore = true;
            }
        }
    }
    const coverage = [_]struct { name: []const u8, hit: bool }{
        .{ .name = "seen_override", .hit = seen_override },
        .{ .name = "seen_override_default", .hit = seen_override_default },
        .{ .name = "seen_floor_bypass", .hit = seen_floor_bypass },
        .{ .name = "seen_false_absent", .hit = seen_false_absent },
        .{ .name = "seen_null_absent", .hit = seen_null_absent },
        .{ .name = "seen_interact_ignore", .hit = seen_interact_ignore },
        .{ .name = "seen_stop_ignore", .hit = seen_stop_ignore },
        .{ .name = "seen_run_reject", .hit = seen_run_reject },
        .{ .name = "seen_other_reject", .hit = seen_other_reject },
        .{ .name = "seen_tty_bg", .hit = seen_tty_bg },
    };
    for (coverage) |entry| {
        if (!entry.hit) {
            std.debug.print("fuzz coverage flag not hit: {s}\n", .{entry.name});
            return error.TestUnexpectedResult;
        }
    }
}

test "shell decoder rejects removed handoff and legacy actions" {
    const alloc = std.testing.allocator;
    const ctx = tool_dispatch.DispatchContext{ .allocator = alloc };
    const run_decoded = try decode(
        ctx,
        "{\"action\":\"run\",\"command\":\"sleep 30\",\"yield_time_ms\":0,\"handoff\":\"next_turn\"}",
    );
    switch (run_decoded) {
        .failure => |failure| alloc.free(failure),
        .input => |input| {
            defer input.deinit(alloc);
            return error.TestUnexpectedResult;
        },
    }

    const wait_decoded = try decode(
        ctx,
        "{\"action\":\"wait\",\"session_id\":\"shell-session\"}",
    );
    switch (wait_decoded) {
        .input => |input| {
            defer input.deinit(alloc);
            return error.TestUnexpectedResult;
        },
        .failure => |failure| {
            defer alloc.free(failure);
        },
    }
}

test "stopped execution is a successful shell observation without command failure metadata" {
    const alloc = std.testing.allocator;
    const statuses = [_]command_contract.CommandStatus{
        .{ .signal = 15 },
        .{ .exit_code = 143 },
    };
    for (statuses) |status| {
        var memory: ?types.ToolResultMemory = null;
        try publishSnapshotMetadata(.{
            .allocator = alloc,
            .tool_result_memory_sink = &memory,
        }, .{
            .execution_id = @constCast("shell-stopped"),
            .command = @constCast("sleep 60"),
            .cwd = @constCast("/tmp"),
            .retained = true,
            .state = .{ .stopped = status },
            .output_delta = @constCast(""),
            .output_truncated = false,
        }, false);
        try std.testing.expect(memory != null);
        try std.testing.expect(memory.?.command_process_presentation == null);
    }
}

test "only a result whose wait ended past the limit after seeing it under carries the crossing" {
    const alloc = std.testing.allocator;
    for ([_]bool{ true, false }) |crossed| {
        var memory: ?types.ToolResultMemory = null;
        try publishSnapshotMetadata(.{
            .allocator = alloc,
            .tool_result_memory_sink = &memory,
        }, .{
            .execution_id = @constCast("shell-quiet"),
            .command = @constCast("node verify.mjs --mock"),
            .cwd = @constCast("/tmp"),
            .retained = true,
            .state = .running,
            .output_delta = @constCast(""),
            .output_truncated = false,
            .running_ms = 130_000,
            .quiet_ms = 125_000,
            .quiet_notice = true,
            // A later wait in the same spell gets the notice without crossing.
            .quiet_crossed = crossed,
        }, false);
        if (!crossed) {
            try std.testing.expect(memory == null);
            continue;
        }
        defer types.freeToolResultMemory(alloc, memory.?);
        const crossing = memory.?.quiet_crossing.?;
        try std.testing.expectEqualStrings("node verify.mjs --mock", crossing.command);
        try std.testing.expectEqual(@as(u64, 125_000), crossing.quiet_ms);
        try std.testing.expect(memory.?.command_process_presentation == null);
    }
}

test "lost shell snapshot preserves indeterminate execution guidance" {
    const alloc = std.testing.allocator;
    const body = (try formatSnapshotWithLimitTracked(alloc, .{
        .execution_id = @constCast("shell-lost"),
        .command = @constCast("mutating-command"),
        .cwd = @constCast("/tmp"),
        .retained = true,
        .state = .lost,
        .output_delta = @constCast(""),
        .output_truncated = false,
    }, .{}, tool_result_limits.default_max_tool_result_bytes)).body;
    defer alloc.free(body);

    const parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, body)).?;
    defer alloc.free(parsed_j);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, parsed_j, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expect(object.get("termination_indeterminate").?.bool);
    try std.testing.expect(std.mem.find(
        u8,
        object.get("retry_guidance").?.string,
        "do not blindly rerun",
    ) != null);
}

test "a finished command that printed nothing reads as its status alone" {
    const alloc = std.testing.allocator;
    const body = (try formatSnapshotWithLimitTracked(alloc, .{
        .execution_id = @constCast("shell-quiet"),
        .command = @constCast("true"),
        .cwd = @constCast("/tmp"),
        .retained = false,
        .state = .{ .completed = .{ .exit_code = 0 } },
        .output_delta = @constCast(""),
        .output_truncated = false,
        .duration_ms = 12,
    }, .{}, tool_result_limits.default_max_tool_result_bytes)).body;
    defer alloc.free(body);
    try std.testing.expectEqualStrings(
        "state=completed exit_code=0 duration_ms=12",
        body,
    );
}

test "a finished terminal run still names its backend" {
    const alloc = std.testing.allocator;
    const body = (try formatSnapshotWithLimitTracked(alloc, .{
        .execution_id = @constCast("shell-tty"),
        .command = @constCast("tty"),
        .cwd = @constCast("/tmp"),
        .retained = false,
        .state = .{ .completed = .{ .exit_code = 7 } },
        .backend = .tty,
        .output_delta = @constCast("/dev/ttys001\n"),
        .output_truncated = false,
    }, .{}, tool_result_limits.default_max_tool_result_bytes)).body;
    defer alloc.free(body);
    try std.testing.expectEqualStrings(
        "state=completed backend=tty exit_code=7\noutput:\n/dev/ttys001\n",
        body,
    );
}

test "a command still running names its session with the backend and persistence" {
    const alloc = std.testing.allocator;
    const body = (try formatSnapshotWithLimitTracked(alloc, .{
        .execution_id = @constCast("shell-live"),
        .command = @constCast("sleep 30"),
        .cwd = @constCast("/tmp"),
        .retained = true,
        .state = .running,
        .output_delta = @constCast("partial\n"),
        .output_truncated = false,
    }, .{}, tool_result_limits.default_max_tool_result_bytes)).body;
    defer alloc.free(body);
    try std.testing.expectEqualStrings(
        "state=running session_id=shell-live backend=captured persistence=process\noutput:\npartial\n",
        body,
    );
}

test "a running command says how long it has run and been quiet, and asks for a check at the limit" {
    const alloc = std.testing.allocator;
    const under = (try formatSnapshotWithLimitTracked(alloc, .{
        .execution_id = @constCast("shell-live"),
        .command = @constCast("sleep 30"),
        .cwd = @constCast("/tmp"),
        .retained = true,
        .state = .running,
        .output_delta = @constCast(""),
        .output_truncated = false,
        .running_ms = 4_000,
        .quiet_ms = 3_000,
    }, .{}, tool_result_limits.default_max_tool_result_bytes)).body;
    defer alloc.free(under);
    try std.testing.expectEqualStrings(
        "state=running session_id=shell-live backend=captured persistence=process running_ms=4000 quiet_ms=3000",
        under,
    );
    const quiet = (try formatSnapshotWithLimitTracked(alloc, .{
        .execution_id = @constCast("shell-live"),
        .command = @constCast("sleep 300"),
        .cwd = @constCast("/tmp"),
        .retained = true,
        .state = .running,
        .output_delta = @constCast(""),
        .output_truncated = false,
        .running_ms = 185_000,
        .quiet_ms = 150_000,
        .quiet_notice = true,
    }, .{}, tool_result_limits.default_max_tool_result_bytes)).body;
    defer alloc.free(quiet);
    try std.testing.expectEqualStrings(
        "state=running session_id=shell-live backend=captured persistence=process running_ms=185000 quiet_ms=150000\nquiet_notice: No output for 2 min. Check whether this command is still working or has hung; a server or watcher can stay quiet while it works.",
        quiet,
    );
}

test "the quiet notice names seconds under a minute and fits its buffer for any quiet time" {
    var buffer: [quiet_notice_max_bytes]u8 = undefined;
    try std.testing.expect(std.mem.startsWith(u8, quietNoticeText(&buffer, 1_500, .{}), "No output for 1 s. "));
    try std.testing.expect(std.mem.startsWith(u8, quietNoticeText(&buffer, 59_999, .{}), "No output for 59 s. "));
    try std.testing.expect(std.mem.startsWith(u8, quietNoticeText(&buffer, 60_000, .{}), "No output for 1 min. "));
    try std.testing.expect(std.mem.endsWith(u8, quietNoticeText(&buffer, std.math.maxInt(u64), .{}), quiet_notice_check));
}

test "quietNoticeText reports active CPU, writes, or both, and leaves inactive text unchanged" {
    var buffer: [quiet_notice_max_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(
        "No output for 2 min. Check whether this command is still working or has hung; a server or watcher can stay quiet while it works.",
        quietNoticeText(&buffer, 125_000, .{}),
    );
    try std.testing.expectEqualStrings(
        "No output for 2 min, still active (using CPU).",
        quietNoticeText(&buffer, 125_000, .{ .cpu = true }),
    );
    try std.testing.expectEqualStrings(
        "No output for 2 s, still active (writing files).",
        quietNoticeText(&buffer, 2_000, .{ .writes = true }),
    );
    try std.testing.expectEqualStrings(
        "No output for 2 min, still active (using CPU and writing files).",
        quietNoticeText(&buffer, 125_000, .{ .cpu = true, .writes = true }),
    );

    const alloc = std.testing.allocator;
    const active_json = (try formatSnapshotWithLimitTracked(alloc, .{
        .execution_id = @constCast("shell-active"),
        .command = @constCast("clang -c foo.c"),
        .cwd = @constCast("/tmp"),
        .retained = true,
        .state = .running,
        .output_delta = @constCast(""),
        .output_truncated = false,
        .running_ms = 185_000,
        .quiet_ms = 150_000,
        .quiet_notice = true,
        .quiet_activity = .{ .cpu = true },
    }, .{}, tool_result_limits.default_max_tool_result_bytes)).body;
    defer alloc.free(active_json);
    try std.testing.expectEqualStrings(
        "state=running session_id=shell-active backend=captured persistence=process running_ms=185000 quiet_ms=150000\nquiet_notice: No output for 2 min, still active (using CPU).",
        active_json,
    );
}

test "completed shell snapshot reports incomplete output without losing status" {
    const alloc = std.testing.allocator;
    const body = (try formatSnapshotWithLimitTracked(alloc, .{
        .execution_id = @constCast("shell-incomplete"),
        .command = @constCast("mutating-command"),
        .cwd = @constCast("/tmp"),
        .retained = false,
        .state = .{ .completed = .{ .exit_code = 0 } },
        .output_delta = @constCast("partial output"),
        .output_truncated = false,
        .output_incomplete = true,
    }, .{}, tool_result_limits.default_max_tool_result_bytes)).body;
    defer alloc.free(body);

    const parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, body)).?;
    defer alloc.free(parsed_j);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, parsed_j, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqualStrings("completed", object.get("state").?.string);
    try std.testing.expectEqual(@as(i64, 0), object.get("exit_code").?.integer);
    try std.testing.expect(object.get("output_incomplete").?.bool);
    try std.testing.expect(std.mem.find(
        u8,
        object.get("retry_guidance").?.string,
        "do not blindly rerun",
    ) != null);
}

test "completed shell snapshot with shell parse error carries rewrite guidance" {
    const alloc = std.testing.allocator;
    const body = (try formatSnapshotWithLimitTracked(alloc, .{
        .execution_id = @constCast("shell-parse-error"),
        .command = @constCast("grep -rn '"),
        .cwd = @constCast("/tmp"),
        .retained = false,
        .state = .{ .completed = .{ .exit_code = 1 } },
        .output_delta = @constCast("zsh:1: unmatched '\n"),
        .output_truncated = false,
        .stderr_bytes = "zsh:1: unmatched '\n".len,
    }, .{}, tool_result_limits.default_max_tool_result_bytes)).body;
    defer alloc.free(body);

    const parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, body)).?;
    defer alloc.free(parsed_j);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, parsed_j, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqualStrings("completed", object.get("state").?.string);
    try std.testing.expectEqual(@as(i64, 1), object.get("exit_code").?.integer);
    try std.testing.expectEqualStrings(
        zsh_parse_retry_guidance,
        object.get("retry_guidance").?.string,
    );
}

test "completed zsh parse error after earlier delivered output carries no guidance" {
    // An earlier `running` observation already delivered `built\n`, so the
    // command ran before an `eval` inside it failed to parse.
    const alloc = std.testing.allocator;
    const body = (try formatSnapshotWithLimitTracked(alloc, .{
        .execution_id = @constCast("shell-parse-error-later"),
        .command = @constCast("echo built; sleep 2; eval 'echo \"'"),
        .cwd = @constCast("/tmp"),
        .retained = false,
        .state = .{ .completed = .{ .exit_code = 1 } },
        .output_delta = @constCast("(eval):1: unmatched \"\n"),
        .output_truncated = false,
        .stdout_bytes = "built\n".len,
        .stderr_bytes = "(eval):1: unmatched \"\n".len,
    }, .{}, tool_result_limits.default_max_tool_result_bytes)).body;
    defer alloc.free(body);

    const parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, body)).?;
    defer alloc.free(parsed_j);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, parsed_j, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("retry_guidance") == null);
}

test "completed shell snapshot with usage error carries argument guidance" {
    const alloc = std.testing.allocator;
    const body = (try formatSnapshotWithLimitTracked(alloc, .{
        .execution_id = @constCast("shell-usage-error"),
        .command = @constCast("grep -n"),
        .cwd = @constCast("/tmp"),
        .retained = false,
        .state = .{ .completed = .{ .exit_code = 2 } },
        .output_delta = @constCast("usage: grep [-abcdDEFGHhIiJLlMmnOopqRSsUVvwXxZz] [-A num] [-B num]\n\t[-e pattern] [-f file] [--binary-files=value]\n"),
        .output_truncated = false,
    }, .{}, tool_result_limits.default_max_tool_result_bytes)).body;
    defer alloc.free(body);

    const parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, body)).?;
    defer alloc.free(parsed_j);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, parsed_j, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 2), object.get("exit_code").?.integer);
    try std.testing.expectEqualStrings(
        usage_error_retry_guidance,
        object.get("retry_guidance").?.string,
    );
}

test "completed shell snapshot with ordinary failure has no retry guidance" {
    const alloc = std.testing.allocator;
    const body = (try formatSnapshotWithLimitTracked(alloc, .{
        .execution_id = @constCast("shell-ordinary-failure"),
        .command = @constCast("grep needle /nonexistent"),
        .cwd = @constCast("/tmp"),
        .retained = false,
        .state = .{ .completed = .{ .exit_code = 2 } },
        .output_delta = @constCast("grep: /nonexistent: No such file or directory\n"),
        .output_truncated = false,
    }, .{}, tool_result_limits.default_max_tool_result_bytes)).body;
    defer alloc.free(body);

    const parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, body)).?;
    defer alloc.free(parsed_j);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, parsed_j, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("retry_guidance") == null);
}

test "failure guidance detects signatures in raw output when emitted text is encoded" {
    const alloc = std.testing.allocator;
    const body = (try formatSnapshotWithLimitTracked(alloc, .{
        .execution_id = @constCast("shell-usage-encoded"),
        .command = @constCast("grep -n"),
        .cwd = @constCast("/tmp"),
        .retained = false,
        .state = .{ .completed = .{ .exit_code = 2 } },
        .output_delta = @constCast("usage: grep [-abcdDEFGHhIiJLlMmnOopqRSsUVvwXxZz]\npartial \x00 binary\n"),
        .output_truncated = false,
    }, .{}, tool_result_limits.default_max_tool_result_bytes)).body;
    defer alloc.free(body);

    const parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, body)).?;
    defer alloc.free(parsed_j);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, parsed_j, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqualStrings(
        usage_error_retry_guidance,
        object.get("retry_guidance").?.string,
    );
}

test "incomplete output guidance takes precedence over failure guidance" {
    const alloc = std.testing.allocator;
    const body = (try formatSnapshotWithLimitTracked(alloc, .{
        .execution_id = @constCast("shell-incomplete-usage"),
        .command = @constCast("grep -n"),
        .cwd = @constCast("/tmp"),
        .retained = false,
        .state = .{ .completed = .{ .exit_code = 2 } },
        .output_delta = @constCast("usage: grep [-abcdDEFGHhIiJLlMmnOopqRSsUVvwXxZz]\n"),
        .output_truncated = false,
        .output_incomplete = true,
    }, .{}, tool_result_limits.default_max_tool_result_bytes)).body;
    defer alloc.free(body);

    const parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, body)).?;
    defer alloc.free(parsed_j);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, parsed_j, .{});
    defer parsed.deinit();
    try std.testing.expect(std.mem.find(
        u8,
        parsed.value.object.get("retry_guidance").?.string,
        "do not blindly rerun",
    ) != null);
}

test "failure guidance detectors match only their signatures" {
    try std.testing.expectEqual(
        zsh_parse_retry_guidance,
        failureRetryGuidance(1, "zsh:1: unmatched '\n", true),
    );
    // fx spawns the resolved login shell with an absolute argv[0], so bash
    // errors carry a /bin/bash prefix; bare-basename forms also occur when a
    // command spawns a shell subprocess itself.
    try std.testing.expectEqual(
        line_shell_parse_retry_guidance,
        failureRetryGuidance(2, "/bin/bash: -c: line 1: syntax error: unexpected end of file\n", true),
    );
    try std.testing.expectEqual(
        line_shell_parse_retry_guidance,
        failureRetryGuidance(2, "bash: -c: line 1: syntax error near unexpected token `)'\n", true),
    );
    try std.testing.expectEqual(
        line_shell_parse_retry_guidance,
        failureRetryGuidance(2, "/bin/dash: 1: Syntax error: Unterminated quoted string\n", true),
    );
    try std.testing.expectEqual(
        zsh_parse_retry_guidance,
        failureRetryGuidance(1, "zsh: parse error near '\\n'\n", true),
    );
    // Snapshot and terminal runs evaluate the command, so zsh reports `(eval)`
    // and bash reports the sourced snapshot script followed by `eval:`.
    try std.testing.expectEqual(
        zsh_parse_retry_guidance,
        failureRetryGuidance(1, "(eval):1: unmatched \"\n", true),
    );
    try std.testing.expectEqual(
        zsh_parse_retry_guidance,
        failureRetryGuidance(1, "(eval):1: parse error near `)'\r\n", true),
    );
    try std.testing.expectEqual(
        line_shell_parse_retry_guidance,
        failureRetryGuidance(1, "/dev/fd/0: eval: line 2: unexpected EOF while looking for matching `\"'\n/dev/fd/0: eval: line 3: syntax error: unexpected end of file\n", true),
    );
    // bash 5.2 prints only the unexpected EOF line for an unclosed quote.
    try std.testing.expectEqual(
        line_shell_parse_retry_guidance,
        failureRetryGuidance(1, "/dev/fd/0: eval: line 40: unexpected EOF while looking for matching `\"'\n", true),
    );
    // bash 3.2 evaluates the snapshot script, so it names the shell instead.
    try std.testing.expectEqual(
        line_shell_parse_retry_guidance,
        failureRetryGuidance(1, "/bin/bash: eval: line 11: unexpected EOF while looking for matching `\"'\n/bin/bash: eval: line 12: syntax error: unexpected end of file\n", true),
    );
    try std.testing.expectEqual(
        line_shell_parse_retry_guidance,
        failureRetryGuidance(2, "/bin/bash: -c: line 1: unexpected EOF while looking for matching `\"'\n", true),
    );
    try std.testing.expectEqual(
        usage_error_retry_guidance,
        failureRetryGuidance(2, "usage: grep [-abcdDEFGHhIiJLlMmnOopqRSsUVvwXxZz]\n", true),
    );
    try std.testing.expectEqual(
        usage_error_retry_guidance,
        failureRetryGuidance(64, "Usage: ls [-ABCFGHabcdfghiklmnopqrstuvwx1] [file ...]\n", true),
    );
    try std.testing.expectEqual(
        usage_error_retry_guidance,
        failureRetryGuidance(2, "grep: unknown option\nusage: grep [-abcdDEFGHhIiJLlMmnOopqRSsUVvwXxZz]\n", true),
    );

    // Exit zero never carries failure guidance.
    try std.testing.expectEqual(@as(?[]const u8, null), failureRetryGuidance(0, "usage: grep\n", true));
    try std.testing.expectEqual(@as(?[]const u8, null), failureRetryGuidance(null, "zsh:1: unmatched '\n", true));
    // A compiler-style syntax error without a shell prefix is not a shell parse error.
    try std.testing.expectEqual(@as(?[]const u8, null), failureRetryGuidance(1, "main.c:4:5: error: expected ';' after expression (syntax error)\n", true));
    // A non-shell token before the colon is not a shell prefix even when a shell name appears later.
    try std.testing.expectEqual(@as(?[]const u8, null), failureRetryGuidance(1, "error: bash: syntax error\n", true));
    // An eval source alone is not enough; the line must still name a parse error.
    try std.testing.expectEqual(@as(?[]const u8, null), failureRetryGuidance(1, "(eval):1: no such file or directory: missing\n", true));
    // A bash run-time error under the snapshot names `/dev/fd/0` without `eval:`.
    try std.testing.expectEqual(@as(?[]const u8, null), failureRetryGuidance(1, "/dev/fd/0: line 3: 1 +  : syntax error: operand expected (error token is \" \")\n", true));
    // zsh's `[` builtin reports a bad expression at run time, after the command
    // parsed. A `[[` test missing an operand prints the same text and is dropped too.
    try std.testing.expectEqual(@as(?[]const u8, null), failureRetryGuidance(1, "(eval):3: parse error: condition expected: =\n", true));
    try std.testing.expectEqual(@as(?[]const u8, null), failureRetryGuidance(1, "zsh:2: parse error: condition expected: $a\n", true));
    // Other output beside a zsh parse error means something ran, so the error
    // may have come from an `eval` in a startup file or in the command.
    // Captured runs can also place later stdout before stderr, so the order
    // of that output proves nothing.
    try std.testing.expectEqual(@as(?[]const u8, null), failureRetryGuidance(1, "(eval):1: unmatched \"\r\nls: /missing: No such file or directory\r\n", true));
    try std.testing.expectEqual(@as(?[]const u8, null), failureRetryGuidance(1, "BEFORE\nzsh:1: unmatched '\nAFTER\n", true));
    try std.testing.expectEqual(@as(?[]const u8, null), failureRetryGuidance(1, "RAN\n(eval):1: unmatched \"\n", true));
    try std.testing.expectEqual(@as(?[]const u8, null), failureRetryGuidance(1, "zsh:1: unmatched \"\nbye\n", true));
    // Output an earlier observation delivered counts as other output for zsh.
    // bash guidance already allows for lines that ran.
    try std.testing.expectEqual(@as(?[]const u8, null), failureRetryGuidance(1, "(eval):1: unmatched \"\n", false));
    try std.testing.expectEqual(
        line_shell_parse_retry_guidance,
        failureRetryGuidance(1, "/dev/fd/0: eval: line 2: unexpected EOF while looking for matching `\"'\n", false),
    );
    // The `eval` of a bash script the command runs is not the snapshot's.
    try std.testing.expectEqual(@as(?[]const u8, null), failureRetryGuidance(3, "./build.sh: eval: line 4: unexpected EOF while looking for matching `\"'\n", true));
    // Ordinary failures keep null guidance.
    try std.testing.expectEqual(@as(?[]const u8, null), failureRetryGuidance(2, "grep: /nonexistent: No such file or directory\n", true));
    try std.testing.expectEqual(@as(?[]const u8, null), failureRetryGuidance(1, "", true));
    // A usage-looking line deep in output is not an argument rejection banner.
    try std.testing.expectEqual(@as(?[]const u8, null), failureRetryGuidance(1, "line one\nline two\nline three\nline four\nusage: not a banner\n", true));
}

test "shell snapshot keeps bounded head tail and control metadata" {
    const alloc = std.testing.allocator;
    const output = "HEAD_SENTINEL\n" ++ text_utils.repeat("x", 70 * 1024) ++ "\nTAIL_SENTINEL";
    const body = (try formatSnapshotWithLimitTracked(alloc, .{
        .execution_id = @constCast("shell-large"),
        .command = @constCast("large-output"),
        .cwd = @constCast("/tmp"),
        .retained = true,
        .state = .{ .completed = .{ .exit_code = 0 } },
        .output_delta = @constCast(output),
        .output_truncated = false,
        .output_file = @constCast("fx-command-replay-large.bin"),
    }, .{}, tool_result_limits.default_max_tool_result_bytes)).body;
    defer alloc.free(body);

    try std.testing.expect(body.len > 12 * 1024 and body.len <= 16 * 1024);
    const parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, body)).?;
    defer alloc.free(parsed_j);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, parsed_j, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqualStrings(
        "fx-command-replay-large.bin",
        object.get("full_output_handle").?.string,
    );
    try std.testing.expect(object.get("output_truncated").?.bool);
    const projected = object.get("output_delta").?.string;
    try std.testing.expect(std.mem.find(u8, projected, "HEAD_SENTINEL") != null);
    try std.testing.expect(std.mem.find(u8, projected, "TAIL_SENTINEL") != null);
    try std.testing.expect(std.mem.find(u8, projected, "bytes omitted") != null);
}

test "shell snapshot keeps 48 KiB output inline and truncates over 64 KiB with handle" {
    const alloc = std.testing.allocator;
    const completed: managed_execution.SnapshotState = .{ .completed = .{ .exit_code = 0 } };

    // 48 KiB completed output fits inside the 64 KiB inline cap without truncation.
    const output_48k = "HEAD_48K\n" ++ text_utils.repeat("a", 48 * 1024) ++ "\nTAIL_48K";
    const inline_body = (try formatSnapshotWithLimitTracked(alloc, testReplaySnapshot(completed, output_48k, false, false, test_replay_handle), .{}, tool_result_limits.default_max_tool_result_bytes)).body;
    defer alloc.free(inline_body);
    try std.testing.expect(inline_body.len > 48 * 1024 and inline_body.len <= 64 * 1024);
    const inline_parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, inline_body)).?;
    defer alloc.free(inline_parsed_j);
    var inline_parsed = try std.json.parseFromSlice(std.json.Value, alloc, inline_parsed_j, .{});
    defer inline_parsed.deinit();
    const inline_obj = inline_parsed.value.object;
    try std.testing.expect(inline_obj.get("output_truncated") == null);
    try std.testing.expect(inline_obj.get("full_output_handle") == null);
    try std.testing.expectEqualStrings(output_48k, inline_obj.get("output_delta").?.string);

    // 40 KiB running snapshot also stays inline without truncation.
    const output_40k = "RUN_HEAD\n" ++ text_utils.repeat("r", 40 * 1024) ++ "\nRUN_TAIL";
    const running_body = (try formatSnapshotWithLimitTracked(alloc, testReplaySnapshot(.running, output_40k, false, false, null), .{}, tool_result_limits.default_max_tool_result_bytes)).body;
    defer alloc.free(running_body);
    try std.testing.expect(running_body.len <= 64 * 1024);
    const running_parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, running_body)).?;
    defer alloc.free(running_parsed_j);
    var running_parsed = try std.json.parseFromSlice(std.json.Value, alloc, running_parsed_j, .{});
    defer running_parsed.deinit();
    try std.testing.expect(running_parsed.value.object.get("output_truncated") == null);
    try std.testing.expectEqualStrings(output_40k, running_parsed.value.object.get("output_delta").?.string);

    // 50 KiB raw output whose terminal-safe encoded form exceeds 64 KiB truncates to a 16 KiB preview with handle.
    const escaped_over = "ESC_HEAD\n" ++ text_utils.repeat("a", 30 * 1024) ++ text_utils.repeat("\x00", 20 * 1024) ++ "ESC_TAIL";
    const escaped_body = (try formatSnapshotWithLimitTracked(alloc, testReplaySnapshot(completed, escaped_over, false, false, test_replay_handle), .{}, tool_result_limits.default_max_tool_result_bytes)).body;
    defer alloc.free(escaped_body);
    try std.testing.expect(escaped_body.len > 12 * 1024 and escaped_body.len <= 16 * 1024);
    const escaped_parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, escaped_body)).?;
    defer alloc.free(escaped_parsed_j);
    var escaped_parsed = try std.json.parseFromSlice(std.json.Value, alloc, escaped_parsed_j, .{});
    defer escaped_parsed.deinit();
    const escaped_obj = escaped_parsed.value.object;
    try std.testing.expect(escaped_obj.get("output_truncated").?.bool);
    try std.testing.expectEqualStrings(test_replay_handle, escaped_obj.get("full_output_handle").?.string);
    const escaped_delta = escaped_obj.get("output_delta").?.string;
    try std.testing.expect(std.mem.find(u8, escaped_delta, "ESC_HEAD") != null);
    try std.testing.expect(std.mem.find(u8, escaped_delta, "ESC_TAIL") != null);
    try std.testing.expect(std.mem.find(u8, escaped_delta, "bytes omitted") != null);
}

test "shell snapshot exact 64 KiB boundary and 70 KiB without replay handle" {
    const alloc = std.testing.allocator;
    const completed: managed_execution.SnapshotState = .{ .completed = .{ .exit_code = 0 } };
    const states = [_]managed_execution.SnapshotState{ .running, completed };

    // 70 KiB with no replay handle truncates into the 64 KiB cap (not 16 KiB) and omits handle wording.
    const output_70k = "NH_HEAD\n" ++ text_utils.repeat("n", 70 * 1024) ++ "\nNH_TAIL";
    for (states) |state| {
        const res = try formatSnapshotWithLimitTracked(alloc, testReplaySnapshot(state, output_70k, false, false, null), .{}, 64 * 1024);
        defer alloc.free(res.body);
        try std.testing.expect(res.inexact);
        try std.testing.expect(res.body.len > 60 * 1024 and res.body.len <= 64 * 1024);
        const parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, res.body)).?;
        defer alloc.free(parsed_j);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, parsed_j, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        try std.testing.expect(obj.get("output_truncated").?.bool);
        try std.testing.expect(obj.get("full_output_handle") == null);
        const delta = obj.get("output_delta").?.string;
        try std.testing.expect(std.mem.find(u8, delta, "bytes omitted") != null);
        try std.testing.expect(std.mem.find(u8, delta, "use read_tool_result with handle") == null);
    }

    // Exact 64 KiB serialized JSON stays inline; 64 KiB + 1 drops to 16 KiB with handle or 64 KiB without.
    const empty_body = try formatSnapshotRaw(alloc, testReplaySnapshot(completed, "", false, false, test_replay_handle), .{}, "", false, false);
    defer alloc.free(empty_body);
    const exact_payload_len = 64 * 1024 - empty_body.len - "\noutput:\n".len;
    const exact_buf = try alloc.alloc(u8, exact_payload_len + 1);
    defer alloc.free(exact_buf);
    @memset(exact_buf, 'a');

    const fit = try formatSnapshotWithLimitTracked(alloc, testReplaySnapshot(completed, exact_buf[0..exact_payload_len], false, false, test_replay_handle), .{}, 64 * 1024);
    defer alloc.free(fit.body);
    try std.testing.expectEqual(@as(usize, 64 * 1024), fit.body.len);
    try std.testing.expect(!fit.inexact);
    const fit_parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, fit.body)).?;
    defer alloc.free(fit_parsed_j);
    var fit_parsed = try std.json.parseFromSlice(std.json.Value, alloc, fit_parsed_j, .{});
    defer fit_parsed.deinit();
    try std.testing.expect(fit_parsed.value.object.get("output_truncated") == null);
    try std.testing.expect(fit_parsed.value.object.get("full_output_handle") == null);

    const over_with_handle = try formatSnapshotWithLimitTracked(alloc, testReplaySnapshot(completed, exact_buf, false, false, test_replay_handle), .{}, 64 * 1024);
    defer alloc.free(over_with_handle.body);
    try std.testing.expect(over_with_handle.inexact);
    try std.testing.expect(over_with_handle.body.len > 12 * 1024 and over_with_handle.body.len <= 16 * 1024);
    const owh_parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, over_with_handle.body)).?;
    defer alloc.free(owh_parsed_j);
    var owh_parsed = try std.json.parseFromSlice(std.json.Value, alloc, owh_parsed_j, .{});
    defer owh_parsed.deinit();
    try std.testing.expect(owh_parsed.value.object.get("output_truncated").?.bool);
    try std.testing.expectEqualStrings(test_replay_handle, owh_parsed.value.object.get("full_output_handle").?.string);

    const over_no_handle = try formatSnapshotWithLimitTracked(alloc, testReplaySnapshot(completed, exact_buf, false, false, null), .{}, 64 * 1024);
    defer alloc.free(over_no_handle.body);
    try std.testing.expect(over_no_handle.inexact);
    try std.testing.expect(over_no_handle.body.len > 60 * 1024 and over_no_handle.body.len <= 64 * 1024);
    const onh_parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, over_no_handle.body)).?;
    defer alloc.free(onh_parsed_j);
    var onh_parsed = try std.json.parseFromSlice(std.json.Value, alloc, onh_parsed_j, .{});
    defer onh_parsed.deinit();
    try std.testing.expect(onh_parsed.value.object.get("output_truncated").?.bool);
    try std.testing.expect(onh_parsed.value.object.get("full_output_handle") == null);

    // 32 KiB escaped (NUL/invalid UTF-8) stays inline with handle; ANSI SGR stays model-safe without handle.
    const esc_32k = text_utils.repeat("e", 32 * 1024) ++ "\x00\xff";
    const esc_res = try formatSnapshotWithLimitTracked(alloc, testReplaySnapshot(completed, esc_32k, false, false, test_replay_handle), .{}, 64 * 1024);
    defer alloc.free(esc_res.body);
    try std.testing.expect(esc_res.inexact and esc_res.body.len <= 64 * 1024);
    const esc_parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, esc_res.body)).?;
    defer alloc.free(esc_parsed_j);
    var esc_parsed = try std.json.parseFromSlice(std.json.Value, alloc, esc_parsed_j, .{});
    defer esc_parsed.deinit();
    try std.testing.expect(esc_parsed.value.object.get("output_truncated") == null);
    try std.testing.expect(esc_parsed.value.object.get("output_terminal_safe").?.bool);
    try std.testing.expectEqualStrings(test_replay_handle, esc_parsed.value.object.get("full_output_handle").?.string);

    const ansi_32k = "\x1b[1m" ++ text_utils.repeat("s", 32 * 1024) ++ "\x1b[0m";
    const ansi_res = try formatSnapshotWithLimitTracked(alloc, testReplaySnapshot(completed, ansi_32k, false, false, test_replay_handle), .{}, 64 * 1024);
    defer alloc.free(ansi_res.body);
    try std.testing.expect(!ansi_res.inexact and ansi_res.body.len <= 64 * 1024);
    const ansi_parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, ansi_res.body)).?;
    defer alloc.free(ansi_parsed_j);
    var ansi_parsed = try std.json.parseFromSlice(std.json.Value, alloc, ansi_parsed_j, .{});
    defer ansi_parsed.deinit();
    try std.testing.expect(ansi_parsed.value.object.get("output_terminal_safe") == null);
    try std.testing.expect(ansi_parsed.value.object.get("full_output_handle") == null);
}

test "shell snapshot formatSnapshotWithLimitTracked invariants across seeded inputs" {
    const alloc = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0x7709_0002);
    const rand = prng.random();
    const key_caps = [_]usize{ 0, 10, 128, 1024, 8 * 1024, 16 * 1024, 32 * 1024, 64 * 1024, 128 * 1024 };
    const utf8_chunks = [_][]const u8{ "\xc3\xa9", "\xe2\x98\x83", "\xf0\x9f\x98\x80", "a" };
    const esc_bytes = "a\"b\\c\nd\re\tf";
    const hostile_bytes = [_]u8{ 0x00, 0xff, 0x1b, 'x', 'y', '\n' };
    var payload_buf = try alloc.alloc(u8, 80 * 1024);
    defer alloc.free(payload_buf);

    for (0..256) |_| {
        const max_bytes: usize = if (rand.intRangeAtMost(u8, 0, 9) < 6)
            key_caps[rand.intRangeLessThan(usize, 0, key_caps.len)]
        else
            rand.intRangeAtMost(usize, 0, 128 * 1024);

        const len: usize = switch (rand.intRangeAtMost(u8, 0, 3)) {
            0 => rand.intRangeAtMost(usize, 0, 64),
            1 => rand.intRangeAtMost(usize, 16 * 1024 - 512, 16 * 1024 + 512),
            2 => rand.intRangeAtMost(usize, 64 * 1024 - 512, 64 * 1024 + 512),
            else => rand.intRangeAtMost(usize, 0, payload_buf.len),
        };
        const byte_class = rand.intRangeAtMost(u8, 0, 3);
        var pos: usize = 0;
        switch (byte_class) {
            0 => while (pos < len) : (pos += 1) {
                payload_buf[pos] = 'a' + rand.intRangeLessThan(u8, 0, 26);
            },
            1 => while (pos < len) : (pos += 1) {
                payload_buf[pos] = esc_bytes[rand.intRangeLessThan(usize, 0, esc_bytes.len)];
            },
            2 => while (pos < len) {
                const chunk = utf8_chunks[rand.intRangeLessThan(usize, 0, utf8_chunks.len)];
                if (pos + chunk.len <= len) {
                    @memcpy(payload_buf[pos .. pos + chunk.len], chunk);
                    pos += chunk.len;
                } else {
                    payload_buf[pos] = 'u';
                    pos += 1;
                }
            },
            else => while (pos < len) : (pos += 1) {
                payload_buf[pos] = hostile_bytes[rand.intRangeLessThan(usize, 0, hostile_bytes.len)];
            },
        }

        const has_handle = rand.boolean();
        const is_running = rand.boolean();
        const in_truncated = rand.boolean();
        const in_incomplete = rand.boolean();
        const in_prior_truncated = rand.boolean();
        const accepted_bytes: ?u32 = if (rand.boolean()) 42 else null;
        const state: managed_execution.SnapshotState = if (is_running) .running else .{ .completed = .{ .exit_code = 0 } };
        var snap = testReplaySnapshot(
            state,
            payload_buf[0..len],
            in_truncated,
            in_incomplete,
            if (has_handle) test_replay_handle else null,
        );
        snap.prior_output_truncated = in_prior_truncated;
        if (len >= 16 and in_truncated and rand.boolean()) {
            const head_len = rand.intRangeAtMost(usize, 0, len / 2);
            const tail_start = rand.intRangeAtMost(usize, head_len, len);
            snap.output_gap = .{
                .head_len = head_len,
                .tail_start = tail_start,
                .tail_starts_line = rand.boolean(),
                .omitted_bytes = 100,
            };
        }

        const res = try formatSnapshotWithLimitTracked(alloc, snap, .{ .accepted_bytes = accepted_bytes }, max_bytes);
        defer alloc.free(res.body);
        try std.testing.expect(std.unicode.utf8ValidateSlice(res.body));
        const parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, res.body)).?;
        defer alloc.free(parsed_j);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, parsed_j, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        const delta_str = obj.get("output_delta").?.string;
        try std.testing.expect(std.unicode.utf8ValidateSlice(delta_str));
        const res_truncated = if (obj.get("output_truncated")) |v| v.bool else false;
        const res_escaped = if (obj.get("output_terminal_safe")) |v| v.bool else false;
        const res_handle = obj.get("full_output_handle");

        const inline_cap = tool_result_limits.effectiveInlineCap(max_bytes, .shell);
        const preview_cap = if (has_handle)
            tool_result_limits.effectiveInlineCap(max_bytes, .unsized_external)
        else
            inline_cap;

        const expect_handle = has_handle and (res_truncated or in_incomplete or res_escaped or in_prior_truncated);
        try std.testing.expectEqual(expect_handle, res_handle != null);

        if (!res_truncated) {
            try std.testing.expectEqual(res_escaped or in_truncated or in_incomplete, res.inexact);
            if (len > 0) try std.testing.expect(res.body.len <= inline_cap);
        } else {
            try std.testing.expect(res.inexact);
            if (delta_str.len > 0) {
                if (!in_truncated) {
                    try std.testing.expect(res.body.len <= preview_cap);
                } else {
                    try std.testing.expect(res.body.len <= inline_cap);
                }
            } else {
                const empty_trunc = try formatSnapshotRaw(alloc, snap, .{ .accepted_bytes = accepted_bytes }, "", true, true);
                defer alloc.free(empty_trunc);
                if (len > 0 and !in_truncated and snap.output_gap == null) {
                    try std.testing.expect(preview_cap < empty_trunc.len + truncation_marker_max_bytes + 64);
                }
            }
        }
    }
}

test "shell snapshot projects hostile bytes as readable terminal-safe text" {
    const alloc = std.testing.allocator;
    const raw = "\x1b[31mRED\x1b[0m\rREWRITE\t\x00\xff\nCONTROL_TAIL\n";
    const body = (try formatSnapshotWithLimitTracked(alloc, .{
        .execution_id = @constCast("shell-hostile"),
        .command = @constCast("hostile-output"),
        .cwd = @constCast("/tmp"),
        .retained = true,
        .state = .{ .completed = .{ .exit_code = 0 } },
        .output_delta = @constCast(raw),
        .output_truncated = false,
        .output_file = @constCast("fx-command-replay-hostile.bin"),
    }, .{}, tool_result_limits.default_max_tool_result_bytes)).body;
    defer alloc.free(body);

    const parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, body)).?;
    defer alloc.free(parsed_j);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, parsed_j, .{});
    defer parsed.deinit();
    const output_value = parsed.value.object.get("output_delta") orelse
        return error.TestExpectedEqual;
    if (output_value != .string) return error.TestUnexpectedResult;
    const terminal_safe = parsed.value.object.get("output_terminal_safe") orelse
        return error.TestExpectedEqual;
    try std.testing.expect(terminal_safe.bool);
    try std.testing.expect(std.mem.find(u8, output_value.string, "\\x1b") != null);
    try std.testing.expect(std.mem.find(u8, output_value.string, "\\x00") != null);
    try std.testing.expect(std.mem.find(u8, output_value.string, "\\xff") != null);
    try std.testing.expect(std.mem.find(u8, output_value.string, "CONTROL_TAIL") != null);
    try std.testing.expectEqualStrings(
        "fx-command-replay-hostile.bin",
        parsed.value.object.get("full_output_handle").?.string,
    );
}

test "shell snapshot keeps a hostile output tail within the result limit" {
    const alloc = std.testing.allocator;
    const raw = text_utils.repeat("\xff", 70 * 1024) ++ "\nCONTROL_TAIL";
    const body = (try formatSnapshotWithLimitTracked(alloc, .{
        .execution_id = @constCast("shell-hostile-large"),
        .command = @constCast("hostile-large-output"),
        .cwd = @constCast("/tmp"),
        .retained = true,
        .state = .{ .completed = .{ .exit_code = 0 } },
        .output_delta = @constCast(raw),
        .output_truncated = false,
        .output_file = @constCast("fx-command-replay-hostile-large.bin"),
    }, .{}, tool_result_limits.default_max_tool_result_bytes)).body;
    defer alloc.free(body);

    try std.testing.expect(body.len <= 16 * 1024);
    const parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, body)).?;
    defer alloc.free(parsed_j);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, parsed_j, .{});
    defer parsed.deinit();
    const output_value = parsed.value.object.get("output_delta") orelse
        return error.TestExpectedEqual;
    if (output_value != .string) return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, output_value.string, "\\xff") != null);
    try std.testing.expect(std.mem.find(u8, output_value.string, "bytes omitted") != null);
    try std.testing.expect(std.mem.find(u8, output_value.string, "CONTROL_TAIL") != null);
    try std.testing.expect(parsed.value.object.get("output_truncated").?.bool);
}

const test_replay_handle = "fx-command-replay-test.bin";

fn testReplaySnapshot(
    state: managed_execution.SnapshotState,
    output: []const u8,
    output_truncated: bool,
    output_incomplete: bool,
    output_file: ?[]const u8,
) managed_execution.Snapshot {
    return .{
        .execution_id = @constCast("shell-replay"),
        .command = @constCast("replay-fixture"),
        .cwd = @constCast("/tmp"),
        .retained = state == .running,
        .state = state,
        .output_delta = @constCast(output),
        .output_truncated = output_truncated,
        .output_incomplete = output_incomplete,
        .output_file = if (output_file) |handle| @constCast(handle) else null,
    };
}

fn expectReplayHandle(snapshot: managed_execution.Snapshot, expected: ?[]const u8) !void {
    const alloc = std.testing.allocator;
    const body = (try formatSnapshotWithLimitTracked(alloc, snapshot, .{}, tool_result_limits.default_max_tool_result_bytes)).body;
    defer alloc.free(body);
    const parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, body)).?;
    defer alloc.free(parsed_j);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, parsed_j, .{});
    defer parsed.deinit();
    const handle = parsed.value.object.get("full_output_handle");
    if (expected) |value| {
        try std.testing.expectEqualStrings(value, handle.?.string);
    } else {
        try std.testing.expect(handle == null);
    }
}

test "a complete printable shell result leaves out its replay handle" {
    const alloc = std.testing.allocator;
    const body = (try formatSnapshotWithLimitTracked(alloc, testReplaySnapshot(
        .{ .completed = .{ .exit_code = 0 } },
        "hi\n\x1b[1mbold\x1b[0m\n",
        false,
        false,
        test_replay_handle,
    ), .{}, tool_result_limits.default_max_tool_result_bytes)).body;
    defer alloc.free(body);
    try std.testing.expectEqualStrings(
        "state=completed exit_code=0\noutput:\nhi\n\x1b[1mbold\x1b[0m\n",
        body,
    );
}

test "a shell result without exact output, or without a saved copy, says so through its handle" {
    const completed: managed_execution.SnapshotState = .{ .completed = .{ .exit_code = 0 } };
    // Nothing printed, or nothing saved: there is nothing to read back.
    try expectReplayHandle(testReplaySnapshot(completed, "", false, false, null), null);
    try expectReplayHandle(testReplaySnapshot(completed, "ok\n", false, false, null), null);
    try expectReplayHandle(testReplaySnapshot(completed, "\xff\n", false, false, null), null);
    // Capture dropped bytes, or the output is partial: the handle reads the rest.
    try expectReplayHandle(testReplaySnapshot(completed, "tail\n", true, false, test_replay_handle), test_replay_handle);
    try expectReplayHandle(testReplaySnapshot(completed, "partial", false, true, test_replay_handle), test_replay_handle);
    // NUL and invalid UTF-8 are written as escapes, so the text is not the bytes.
    try expectReplayHandle(testReplaySnapshot(completed, "a\x00b\n", false, false, test_replay_handle), test_replay_handle);
    try expectReplayHandle(testReplaySnapshot(completed, "a\xffb\n", false, false, test_replay_handle), test_replay_handle);
}

test "each observation of a running command carries a handle only when its own delta is not exact" {
    const running: managed_execution.SnapshotState = .running;
    const completed: managed_execution.SnapshotState = .{ .completed = .{ .exit_code = 0 } };
    try expectReplayHandle(testReplaySnapshot(running, "first\n", false, false, test_replay_handle), null);
    try expectReplayHandle(testReplaySnapshot(completed, "second\n", false, false, test_replay_handle), null);
    try expectReplayHandle(testReplaySnapshot(running, "first\xff\n", false, false, test_replay_handle), test_replay_handle);
    try expectReplayHandle(testReplaySnapshot(completed, "second\n", true, false, test_replay_handle), test_replay_handle);
}

test "ended captured shell emits full_output_handle after JSON-truncated running snapshot" {
    if (comptime builtin.target.os.tag == .wasi or builtin.target.os.tag == .windows) return;
    const alloc = std.testing.allocator;
    const zio = io_mod.getIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);

    var runtime = managed_execution.Runtime.init(alloc);
    defer runtime.deinit();

    const ready_prefix = "ready\n";
    const burst_len: usize = 20 * 1024 + 1;
    const Progress = struct {
        seen: std.atomic.Value(usize) = .init(0),
        ready: std.Io.Event = .unset,
        burst: std.Io.Event = .unset,

        fn onChunk(
            raw: *anyopaque,
            _: ?types.ToolLifecycleId,
            _: command_contract.CommandOutputStream,
            chunk: []const u8,
        ) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const total = self.seen.fetchAdd(chunk.len, .acq_rel) + chunk.len;
            if (total >= ready_prefix.len) self.ready.set(io_mod.getIo());
            if (total >= ready_prefix.len + burst_len) self.burst.set(io_mod.getIo());
        }
    };
    var progress: Progress = .{};

    const command = "mkfifo go gate && printf 'ready\\n' && { read -r _ < go || true; } && dd if=/dev/zero bs=1024 count=20 2>/dev/null | tr '\\0' 'x' && printf '\\n' && { read -r _ < gate || true; } && printf 'done\\n'";
    const command_ctx = command_admission.CommandContext{
        .command = command,
        .resolved_cwd = cwd,
        .target_os = builtin.target.os.tag,
        .environment = .legacy,
    };
    const execution_id = "trunc-running-captured";
    var started = try runtime.startCaptured(alloc, .{
        .execution_id = execution_id,
        .command = command_ctx.command,
        .cwd = command_ctx.resolved_cwd,
        .environment = command_ctx.environment,
        .authority = .{ .shell_allowed = .{
            .fingerprint = .init(command_ctx),
            .source = .yolo,
        } },
        .max_output_bytes = 64 * 1024,
        .timeout_ms = 30_000,
        .command_artifact_dir = null,
        .output_chunk_ctx = &progress,
        .on_output_chunk = Progress.onChunk,
        .yield_time_ms = 0,
    });
    defer started.deinit(alloc);
    try progress.ready.waitTimeout(zio, .{ .duration = .{ .raw = .fromMilliseconds(5_000), .clock = .awake } });
    const ctx: tool_dispatch.DispatchContext = .{ .allocator = alloc, .max_tool_result_bytes = 16 * 1024 };
    var started_res = try finishPrepared(ctx, &runtime, &started, .run);
    defer started_res.deinit(alloc);
    try std.testing.expect(started_res == .success);

    {
        var go_file = try tmp.dir.openFile(zio, "go", .{ .mode = .write_only });
        go_file.close(zio);
    }
    try progress.burst.waitTimeout(zio, .{ .duration = .{ .raw = .fromMilliseconds(5_000), .clock = .awake } });

    var mid = try runtime.wait(alloc, execution_id, 0, null);
    defer mid.deinit(alloc);
    var mid_res = try finishPrepared(ctx, &runtime, &mid, .command);
    defer mid_res.deinit(alloc);
    try std.testing.expect(mid_res == .success);
    const mid_parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, mid_res.success)).?;
    defer alloc.free(mid_parsed_j);
    var mid_parsed = try std.json.parseFromSlice(std.json.Value, alloc, mid_parsed_j, .{});
    defer mid_parsed.deinit();
    const mid_obj = mid_parsed.value.object;
    try std.testing.expectEqualStrings("running", mid_obj.get("state").?.string);
    try std.testing.expect(mid_obj.get("output_truncated").?.bool);
    try std.testing.expect(mid_obj.get("full_output_handle") == null);

    {
        var gate_file = try tmp.dir.openFile(zio, "gate", .{ .mode = .write_only });
        gate_file.close(zio);
    }

    var done = try runtime.wait(alloc, execution_id, 5_000, null);
    defer done.deinit(alloc);
    var done_res = try finishPrepared(ctx, &runtime, &done, .command);
    defer done_res.deinit(alloc);
    try std.testing.expect(done_res == .success);
    const done_parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, done_res.success)).?;
    defer alloc.free(done_parsed_j);
    var done_parsed = try std.json.parseFromSlice(std.json.Value, alloc, done_parsed_j, .{});
    defer done_parsed.deinit();
    const done_obj = done_parsed.value.object;
    try std.testing.expectEqualStrings("completed", done_obj.get("state").?.string);
    try std.testing.expectEqual(@as(i64, 0), done_obj.get("exit_code").?.integer);
    try std.testing.expect(done_obj.get("output_truncated") == null);
    try std.testing.expect(std.mem.find(u8, done_obj.get("output_delta").?.string, "done\n") != null);
    const handle = done_obj.get("full_output_handle") orelse return error.TestExpectedEqual;
    try std.testing.expect(handle == .string and handle.string.len > 0);
}

test "ended TTY shell emits full_output_handle after escaped accepted or runner-truncated snapshot" {
    const alloc = std.testing.allocator;
    var runtime = managed_execution.Runtime.init(alloc);
    defer runtime.deinit();

    // Case 1: escaped running snapshot via finishPreparedWithAccepted.
    {
        var p1 = try runtime.registerTty(alloc, .{
            .execution_id = "tty-escaped-running",
            .command = "tty-escaped",
            .state = .running,
            .output = "ok\n",
            .max_output_bytes = 4096,
            .published_running = true,
        });
        defer p1.deinit(alloc);
        var r1 = try finishPrepared(.{ .allocator = alloc }, &runtime, &p1, .run);
        defer r1.deinit(alloc);

        var p2 = try runtime.updateTty(alloc, .{
            .execution_id = "tty-escaped-running",
            .command = "tty-escaped",
            .state = .running,
            .output = "raw\x00byte\n",
            .max_output_bytes = 4096,
            .published_running = true,
        });
        defer p2.deinit(alloc);
        var r2 = try finishPreparedWithAccepted(.{ .allocator = alloc }, &runtime, &p2, 3);
        defer r2.deinit(alloc);
        const parsed2_j = (try text_utils.shell_result.toLegacyJson(alloc, r2.success)).?;
        defer alloc.free(parsed2_j);
        var parsed2 = try std.json.parseFromSlice(std.json.Value, alloc, parsed2_j, .{});
        defer parsed2.deinit();
        try std.testing.expectEqualStrings("running", parsed2.value.object.get("state").?.string);
        try std.testing.expect(parsed2.value.object.get("output_terminal_safe").?.bool);
        try std.testing.expect(parsed2.value.object.get("output_truncated") == null);
        try std.testing.expect(parsed2.value.object.get("full_output_handle") == null);

        var p3 = try runtime.updateTty(alloc, .{
            .execution_id = "tty-escaped-running",
            .command = "tty-escaped",
            .state = .{ .completed = .{ .exit_code = 0 } },
            .output = "done\n",
            .max_output_bytes = 4096,
            .published_running = true,
        });
        defer p3.deinit(alloc);
        var r3 = try finishPrepared(.{ .allocator = alloc }, &runtime, &p3, .command);
        defer r3.deinit(alloc);
        const parsed3_j = (try text_utils.shell_result.toLegacyJson(alloc, r3.success)).?;
        defer alloc.free(parsed3_j);
        var parsed3 = try std.json.parseFromSlice(std.json.Value, alloc, parsed3_j, .{});
        defer parsed3.deinit();
        try std.testing.expectEqualStrings("completed", parsed3.value.object.get("state").?.string);
        try std.testing.expect(parsed3.value.object.get("output_truncated") == null);
        try std.testing.expect(parsed3.value.object.get("output_terminal_safe") == null);
        const handle = parsed3.value.object.get("full_output_handle") orelse return error.TestExpectedEqual;
        try std.testing.expect(handle == .string and handle.string.len > 0);
    }

    // Case 2: runner-cap truncation (appendBoundedOutput) committed without finishPrepared.
    {
        var p1 = try runtime.registerTty(alloc, .{
            .execution_id = "tty-runner-trunc",
            .command = "tty-trunc",
            .state = .running,
            .output = text_utils.repeat("a", 64),
            .max_output_bytes = 16,
            .published_running = true,
        });
        defer p1.deinit(alloc);
        try std.testing.expect(p1.snapshot.output_truncated);
        try runtime.commitDelivery(p1.snapshot.execution_id, p1.reservation_id);

        var p2 = try runtime.updateTty(alloc, .{
            .execution_id = "tty-runner-trunc",
            .command = "tty-trunc",
            .state = .{ .completed = .{ .exit_code = 0 } },
            .output = "ok\n",
            .max_output_bytes = 16,
            .published_running = true,
        });
        defer p2.deinit(alloc);
        try std.testing.expect(!p2.snapshot.output_truncated);
        var r2 = try finishPrepared(.{ .allocator = alloc }, &runtime, &p2, .command);
        defer r2.deinit(alloc);
        const parsed2_j = (try text_utils.shell_result.toLegacyJson(alloc, r2.success)).?;
        defer alloc.free(parsed2_j);
        var parsed2 = try std.json.parseFromSlice(std.json.Value, alloc, parsed2_j, .{});
        defer parsed2.deinit();
        try std.testing.expect(parsed2.value.object.get("output_truncated") == null);
        const handle = parsed2.value.object.get("full_output_handle") orelse return error.TestExpectedEqual;
        try std.testing.expect(handle == .string and handle.string.len > 0);
    }

    // Case 3: exact running and terminal snapshots still omit full_output_handle.
    {
        var p1 = try runtime.registerTty(alloc, .{
            .execution_id = "tty-exact-running",
            .command = "tty-exact",
            .state = .running,
            .output = "first\n",
            .max_output_bytes = 4096,
            .published_running = true,
        });
        defer p1.deinit(alloc);
        var r1 = try finishPrepared(.{ .allocator = alloc }, &runtime, &p1, .run);
        defer r1.deinit(alloc);

        var p2 = try runtime.updateTty(alloc, .{
            .execution_id = "tty-exact-running",
            .command = "tty-exact",
            .state = .{ .completed = .{ .exit_code = 0 } },
            .output = "second\n",
            .max_output_bytes = 4096,
            .published_running = true,
        });
        defer p2.deinit(alloc);
        var r2 = try finishPrepared(.{ .allocator = alloc }, &runtime, &p2, .command);
        defer r2.deinit(alloc);
        const parsed2_j = (try text_utils.shell_result.toLegacyJson(alloc, r2.success)).?;
        defer alloc.free(parsed2_j);
        var parsed2 = try std.json.parseFromSlice(std.json.Value, alloc, parsed2_j, .{});
        defer parsed2.deinit();
        try std.testing.expect(parsed2.value.object.get("output_truncated") == null);
        try std.testing.expect(parsed2.value.object.get("full_output_handle") == null);
    }
}

test "ended shell emits full_output_handle after inexact lost snapshot without output_file" {
    const alloc = std.testing.allocator;
    var runtime = managed_execution.Runtime.init(alloc);
    defer runtime.deinit();

    // finishPrepared: StopSettlementTimedOut returns a local .lost snapshot with output_file == null.
    {
        var p1 = try runtime.registerTty(alloc, .{
            .execution_id = "tty-lost-stop",
            .command = "tty-lost-stop",
            .state = .running,
            .output = "ok\n",
            .max_output_bytes = 4096,
            .published_running = true,
        });
        defer p1.deinit(alloc);
        var r1 = try finishPrepared(.{ .allocator = alloc }, &runtime, &p1, .run);
        defer r1.deinit(alloc);

        var p2 = try runtime.updateTty(alloc, .{
            .execution_id = "tty-lost-stop",
            .command = "tty-lost-stop",
            .state = .running,
            .output = "partial\n",
            .max_output_bytes = 4096,
            .published_running = true,
        });
        defer p2.deinit(alloc);
        try std.testing.expect(p2.snapshot.output_file == null);
        p2.snapshot.state = .lost;
        p2.snapshot.output_incomplete = true;
        if (p2.snapshot.error_name) |name| alloc.free(name);
        p2.snapshot.error_name = try alloc.dupe(u8, "StopSettlementTimedOut");
        var r2 = try finishPrepared(.{ .allocator = alloc }, &runtime, &p2, .stop);
        defer r2.deinit(alloc);
        try std.testing.expect(r2 == .failure);
        const parsed2_j = (try text_utils.shell_result.toLegacyJson(alloc, r2.failure)).?;
        defer alloc.free(parsed2_j);
        var parsed2 = try std.json.parseFromSlice(std.json.Value, alloc, parsed2_j, .{});
        defer parsed2.deinit();
        try std.testing.expectEqualStrings("lost", parsed2.value.object.get("state").?.string);
        try std.testing.expect(parsed2.value.object.get("output_incomplete").?.bool);
        try std.testing.expect(parsed2.value.object.get("full_output_handle") == null);

        var p3 = try runtime.updateTty(alloc, .{
            .execution_id = "tty-lost-stop",
            .command = "tty-lost-stop",
            .state = .{ .completed = .{ .exit_code = 0 } },
            .output = "done\n",
            .max_output_bytes = 4096,
            .published_running = true,
        });
        defer p3.deinit(alloc);
        var r3 = try finishPrepared(.{ .allocator = alloc }, &runtime, &p3, .command);
        defer r3.deinit(alloc);
        const parsed3_j = (try text_utils.shell_result.toLegacyJson(alloc, r3.success)).?;
        defer alloc.free(parsed3_j);
        var parsed3 = try std.json.parseFromSlice(std.json.Value, alloc, parsed3_j, .{});
        defer parsed3.deinit();
        const handle = parsed3.value.object.get("full_output_handle") orelse return error.TestExpectedEqual;
        try std.testing.expect(handle == .string and handle.string.len > 0);
    }

    // finishPreparedWithAccepted: same non-running, output_file == null inexact path.
    {
        var p1 = try runtime.registerTty(alloc, .{
            .execution_id = "tty-lost-accepted",
            .command = "tty-lost-accepted",
            .state = .running,
            .output = "ok\n",
            .max_output_bytes = 4096,
            .published_running = true,
        });
        defer p1.deinit(alloc);
        var r1 = try finishPrepared(.{ .allocator = alloc }, &runtime, &p1, .run);
        defer r1.deinit(alloc);

        var p2 = try runtime.updateTty(alloc, .{
            .execution_id = "tty-lost-accepted",
            .command = "tty-lost-accepted",
            .state = .running,
            .output = "raw\x00byte\n",
            .max_output_bytes = 4096,
            .published_running = true,
        });
        defer p2.deinit(alloc);
        try std.testing.expect(p2.snapshot.output_file == null);
        p2.snapshot.state = .lost;
        var r2 = try finishPreparedWithAccepted(.{ .allocator = alloc }, &runtime, &p2, 3);
        defer r2.deinit(alloc);
        const parsed2_j = (try text_utils.shell_result.toLegacyJson(alloc, r2.success)).?;
        defer alloc.free(parsed2_j);
        var parsed2 = try std.json.parseFromSlice(std.json.Value, alloc, parsed2_j, .{});
        defer parsed2.deinit();
        try std.testing.expectEqualStrings("lost", parsed2.value.object.get("state").?.string);
        try std.testing.expect(parsed2.value.object.get("output_terminal_safe").?.bool);
        try std.testing.expect(parsed2.value.object.get("full_output_handle") == null);

        var p3 = try runtime.updateTty(alloc, .{
            .execution_id = "tty-lost-accepted",
            .command = "tty-lost-accepted",
            .state = .{ .completed = .{ .exit_code = 0 } },
            .output = "done\n",
            .max_output_bytes = 4096,
            .published_running = true,
        });
        defer p3.deinit(alloc);
        var r3 = try finishPrepared(.{ .allocator = alloc }, &runtime, &p3, .command);
        defer r3.deinit(alloc);
        const parsed3_j = (try text_utils.shell_result.toLegacyJson(alloc, r3.success)).?;
        defer alloc.free(parsed3_j);
        var parsed3 = try std.json.parseFromSlice(std.json.Value, alloc, parsed3_j, .{});
        defer parsed3.deinit();
        const handle = parsed3.value.object.get("full_output_handle") orelse return error.TestExpectedEqual;
        try std.testing.expect(handle == .string and handle.string.len > 0);
    }
}

test "a shell result clipped only by the result limit keeps its handle" {
    const alloc = std.testing.allocator;
    const output = "HEAD\n" ++ text_utils.repeat("y", 4 * 1024) ++ "\nTAIL";
    const snapshot = testReplaySnapshot(
        .{ .completed = .{ .exit_code = 0 } },
        output,
        false,
        false,
        test_replay_handle,
    );
    const body = (try formatSnapshotWithLimitTracked(alloc, snapshot, .{}, 1024)).body;
    defer alloc.free(body);
    try std.testing.expect(body.len <= 1024);
    const parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, body)).?;
    defer alloc.free(parsed_j);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, parsed_j, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expect(object.get("output_truncated").?.bool);
    try std.testing.expectEqualStrings(test_replay_handle, object.get("full_output_handle").?.string);
    try std.testing.expect(std.mem.find(u8, object.get("output_delta").?.string, "use read_tool_result with handle") != null);
}

fn parseOmittedMarker(delta: []const u8) !struct { head: []const u8, marker: []const u8, tail: []const u8, count: u64 } {
    const tag = " bytes omitted";
    const tag_pos = std.mem.find(u8, delta, tag) orelse return error.TestExpectedEqual;
    const line_start = std.mem.findScalarLast(u8, delta[0..tag_pos], '\n') orelse return error.TestExpectedEqual;
    const line_end_rel = std.mem.findScalar(u8, delta[tag_pos..], '\n') orelse return error.TestExpectedEqual;
    const line_end = tag_pos + line_end_rel;
    const prefix = "\n... ";
    try std.testing.expect(std.mem.startsWith(u8, delta[line_start..], prefix));
    if (tag_pos <= line_start + prefix.len) return error.TestExpectedEqual;
    const count_slice = delta[line_start + prefix.len .. tag_pos];
    const count = try std.fmt.parseInt(u64, count_slice, 10);
    return .{
        .head = delta[0..line_start],
        .marker = delta[line_start + 1 .. line_end],
        .tail = delta[line_end + 1 ..],
        .count = count,
    };
}

test "truncated shell snapshot without output_file omits the full_output_handle hint" {
    const alloc = std.testing.allocator;
    const output = "HEAD\n" ++ text_utils.repeat("r", 4 * 1024) ++ "\nTAIL";
    const body = (try formatSnapshotWithLimitTracked(alloc, testReplaySnapshot(.running, output, false, false, null), .{}, 1024)).body;
    defer alloc.free(body);
    try std.testing.expect(body.len <= 1024);
    const parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, body)).?;
    defer alloc.free(parsed_j);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, parsed_j, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expect(obj.get("full_output_handle") == null);
    try std.testing.expect(obj.get("output_truncated").?.bool);
    const delta = obj.get("output_delta").?.string;
    try std.testing.expect(std.mem.find(u8, delta, "use read_tool_result with handle") == null);
    try std.testing.expect(std.mem.find(u8, delta, "full_output_handle") == null);
    const parts = try parseOmittedMarker(delta);
    try std.testing.expectEqual(@as(u64, output.len), parts.head.len + parts.count + parts.tail.len);
    try std.testing.expect(std.mem.startsWith(u8, output, parts.head));
    try std.testing.expect(std.mem.endsWith(u8, output, parts.tail));

    // Tiny budget fallback with an empty delta must not flip output_truncated true.
    const empty_body = (try formatSnapshotWithLimitTracked(alloc, testReplaySnapshot(.{ .completed = .{ .exit_code = 0 } }, "", false, false, null), .{}, 16)).body;
    defer alloc.free(empty_body);
    const empty_parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, empty_body)).?;
    defer alloc.free(empty_parsed_j);
    var empty_parsed = try std.json.parseFromSlice(std.json.Value, alloc, empty_parsed_j, .{});
    defer empty_parsed.deinit();
    try std.testing.expect(empty_parsed.value.object.get("output_truncated") == null);
}

test "truncated shell snapshot reports exact omitted byte counts across digit boundary and output_gap" {
    const alloc = std.testing.allocator;
    const completed: managed_execution.SnapshotState = .{ .completed = .{ .exit_code = 0 } };

    // Sweep limits around the 99 -> 100 omitted-byte digit-width transition.
    // Mark prior_output_truncated so the exact envelope already carries full_output_handle,
    // allowing omitted counts below 100 before the untruncated payload fits.
    const small = text_utils.repeat("a", 500);
    for ([_]?[]const u8{ test_replay_handle, null }) |maybe_handle| {
        var saw_two_digit = false;
        var saw_three_digit = false;
        var small_snap = testReplaySnapshot(completed, small, false, false, maybe_handle);
        small_snap.prior_output_truncated = true;
        for (450..650) |limit| {
            const body = (try formatSnapshotWithLimitTracked(alloc, small_snap, .{}, limit)).body;
            defer alloc.free(body);
            try std.testing.expect(body.len <= limit);
            const parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, body)).?;
            defer alloc.free(parsed_j);
            var parsed = try std.json.parseFromSlice(std.json.Value, alloc, parsed_j, .{});
            defer parsed.deinit();
            const obj = parsed.value.object;
            if (obj.get("output_truncated")) |flag| {
                try std.testing.expectEqual(true, flag.bool);
                const parts = try parseOmittedMarker(obj.get("output_delta").?.string);
                try std.testing.expect(parts.count > 0);
                try std.testing.expectEqual(@as(u64, small.len), parts.head.len + parts.count + parts.tail.len);
                const has_hint = std.mem.find(u8, parts.marker, "use read_tool_result with handle") != null;
                try std.testing.expectEqual(maybe_handle != null, has_hint);
                if (parts.count < 100) saw_two_digit = true;
                if (parts.count >= 100) saw_three_digit = true;
            }
        }
        try std.testing.expectEqual(true, saw_two_digit);
        try std.testing.expectEqual(true, saw_three_digit);
    }

    // UTF-8 multi-byte boundaries keep exact byte counts.
    const utf8 = text_utils.repeat("h\xc3\xa9llo\n", 400);
    const utf8_body = (try formatSnapshotWithLimitTracked(alloc, testReplaySnapshot(completed, utf8, false, false, test_replay_handle), .{}, 1024)).body;
    defer alloc.free(utf8_body);
    const utf8_parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, utf8_body)).?;
    defer alloc.free(utf8_parsed_j);
    var utf8_parsed = try std.json.parseFromSlice(std.json.Value, alloc, utf8_parsed_j, .{});
    defer utf8_parsed.deinit();
    const utf8_parts = try parseOmittedMarker(utf8_parsed.value.object.get("output_delta").?.string);
    try std.testing.expectEqual(@as(u64, utf8.len), utf8_parts.head.len + utf8_parts.count + utf8_parts.tail.len);
    try std.testing.expect(std.mem.startsWith(u8, utf8, utf8_parts.head));
    try std.testing.expect(std.mem.endsWith(u8, utf8, utf8_parts.tail));

    // Pre-truncated snapshot with output_gap reports combined omitted bytes and drops the inner marker.
    const kept_head = "HEAD_" ++ text_utils.repeat("a", 32 * 1024 - 5);
    const kept_tail = text_utils.repeat("a", 32 * 1024 - 5) ++ "_TAIL";
    const gap_omitted: u64 = 14_464;
    const inner = "\n[... 14464 bytes truncated ...]\n";
    const delta = try std.mem.concat(alloc, u8, &.{ kept_head, inner, kept_tail });
    defer alloc.free(delta);
    var snap = testReplaySnapshot(completed, delta, true, false, test_replay_handle);
    snap.output_gap = .{
        .head_len = kept_head.len,
        .tail_start = kept_head.len + inner.len,
        .tail_starts_line = false,
        .omitted_bytes = gap_omitted,
    };
    const gap_body = (try formatSnapshotWithLimitTracked(alloc, snap, .{}, 64 * 1024)).body;
    defer alloc.free(gap_body);
    const gap_parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, gap_body)).?;
    defer alloc.free(gap_parsed_j);
    var gap_parsed = try std.json.parseFromSlice(std.json.Value, alloc, gap_parsed_j, .{});
    defer gap_parsed.deinit();
    const gap_delta = gap_parsed.value.object.get("output_delta").?.string;
    try std.testing.expect(std.mem.find(u8, gap_delta, "bytes truncated") == null);
    const gap_parts = try parseOmittedMarker(gap_delta);
    const expected_total: u64 = kept_head.len + gap_omitted + kept_tail.len;
    try std.testing.expectEqual(expected_total, gap_parts.head.len + gap_parts.count + gap_parts.tail.len);
}

test "truncated shell snapshot preserves CR LF TAB and marker newlines while escaping head and tail hazards" {
    const alloc = std.testing.allocator;
    const completed: managed_execution.SnapshotState = .{ .completed = .{ .exit_code = 0 } };
    const head_raw = "H1\r\nH2\t\x1b[31mRED\x1b[0m\x00AFTER\n";
    const tail_raw = "\nT1\t\x1b[32mGRN\x1b[0m\xc2\x9b\u{202e}\xffTAIL\r\n";
    const raw = head_raw ++ text_utils.repeat("m", 4 * 1024) ++ tail_raw;
    const body = (try formatSnapshotWithLimitTracked(alloc, testReplaySnapshot(completed, raw, false, false, test_replay_handle), .{}, 1024)).body;
    defer alloc.free(body);
    try std.testing.expect(body.len <= 1024);
    const parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, body)).?;
    defer alloc.free(parsed_j);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, parsed_j, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expect(obj.get("output_terminal_safe").?.bool);
    const delta = obj.get("output_delta").?.string;
    try std.testing.expect(std.mem.find(u8, delta, "\\x0a") == null);
    try std.testing.expect(std.mem.find(u8, delta, "\\x0d") == null);
    try std.testing.expect(std.mem.find(u8, delta, "\\x09") == null);
    try std.testing.expect(std.mem.startsWith(u8, delta, "H1\r\nH2\t\\x1b[31mRED\\x1b[0m\\x00AFTER\n"));
    try std.testing.expect(std.mem.endsWith(u8, delta, "\nT1\t\\x1b[32mGRN\\x1b[0m\\u{009b}\\u{202e}\\xffTAIL\r\n"));
    const parts = try parseOmittedMarker(delta);
    try std.testing.expect(std.mem.find(u8, parts.marker, "use read_tool_result with handle") != null);

    // When only head contains NUL, tail's raw ESC is still escaped because output_terminal_safe is true.
    const one_side = "A\x00B\n" ++ text_utils.repeat("z", 4 * 1024) ++ "\n\x1b[32mOK\n";
    const one_body = (try formatSnapshotWithLimitTracked(alloc, testReplaySnapshot(completed, one_side, false, false, test_replay_handle), .{}, 1024)).body;
    defer alloc.free(one_body);
    const one_parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, one_body)).?;
    defer alloc.free(one_parsed_j);
    var one_parsed = try std.json.parseFromSlice(std.json.Value, alloc, one_parsed_j, .{});
    defer one_parsed.deinit();
    const one_delta = one_parsed.value.object.get("output_delta").?.string;
    try std.testing.expect(std.mem.findScalar(u8, one_delta, 0x1b) == null);
    try std.testing.expect(std.mem.endsWith(u8, one_delta, "\n\\x1b[32mOK\n"));
}

test "running shell snapshot leaves continuation intent to the caller" {
    const alloc = std.testing.allocator;
    const body = (try formatSnapshotWithLimitTracked(alloc, .{
        .execution_id = @constCast("shell-running"),
        .command = @constCast("long-command"),
        .cwd = @constCast("/tmp"),
        .retained = true,
        .state = .running,
        .output_delta = @constCast(""),
        .output_truncated = false,
    }, .{}, tool_result_limits.default_max_tool_result_bytes)).body;
    defer alloc.free(body);

    const parsed_j = (try text_utils.shell_result.toLegacyJson(alloc, body)).?;
    defer alloc.free(parsed_j);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, parsed_j, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("next_action") == null);
    try std.testing.expectEqualStrings(
        "shell-running",
        parsed.value.object.get("session_id").?.string,
    );
    try std.testing.expectEqualStrings(
        "running",
        parsed.value.object.get("state").?.string,
    );
}

test "registered shell empty observation waits through one managed execution" {
    if (comptime @import("builtin").target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var runtime = managed_execution.Runtime.init(alloc);
    defer runtime.deinit();
    var streamed_bytes = std.atomic.Value(usize).init(0);
    const StreamCapture = struct {
        fn append(
            raw: *anyopaque,
            _: ?types.ToolLifecycleId,
            _: command_contract.CommandOutputStream,
            chunk: []const u8,
        ) !void {
            const count: *std.atomic.Value(usize) = @ptrCast(@alignCast(raw));
            _ = count.fetchAdd(chunk.len, .seq_cst);
        }
    };
    const spec = tool_dispatch.Tool{
        .name = "shell",
        .description = "shell",
        .model_schema = .{ .name = "shell", .description = "shell" },
        .executor_kind = .terminal,
        .activity_kind = .command,
        .requires_approval = true,
        .decode = decode,
        .validate = validate,
        .call = call,
        .captured_command_action = "run",
        .captured_command_fn = isCapturedCommand,
        .process_local_fn = isProcessLocal,
        .reads_only_fn = readsOnly,
    };
    const registry = tool_dispatch.Registry{ .tools = &.{spec} };
    var environment_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer environment_arena_state.deinit();
    const environment = try commandEnvironment(
        environment_arena_state.allocator(),
        .{ .allocator = alloc, .workspace_root = "/tmp" },
        .clean,
    );
    const command_ctx = command_admission.CommandContext{
        .command = "sleep 2; printf done",
        .resolved_cwd = try resolveCwd(environment_arena_state.allocator(), .{ .allocator = alloc, .workspace_root = "/tmp" }, "/tmp", false),
        .target_os = @import("builtin").target.os.tag,
        .environment = environment,
    };
    const authority = command_admission.CommandExecutionAuthority{
        .shell_allowed = .{
            .fingerprint = .init(command_ctx),
            .source = .yolo,
        },
    };
    const started = try tool_dispatch.dispatchAuthorizedToolCall(
        .{
            .allocator = alloc,
            .workspace_root = "/tmp",
            .tool_call_id = "shell-integration",
            .managed_executions = &runtime,
            .execution_authority = .{ .run_command = authority },
            .max_command_output_bytes = 4096,
            .output_chunk_lifecycle_id = .{
                .turn_id = 1,
                .call_id = "shell-integration",
            },
            .output_chunk_ctx = &streamed_bytes,
            .on_output_chunk = StreamCapture.append,
        },
        registry,
        .{
            .id = "shell-integration",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"sleep 2; printf done\",\"cwd\":\"/tmp\",\"profile\":\"clean\",\"yield_time_ms\":0}",
        },
    );
    defer started.deinit(alloc);
    try std.testing.expectEqual(tool_dispatch.AuthorizedDispatchResult.Status.success, started.status);
    try std.testing.expect(std.mem.find(u8, started.body, "state=running ") != null);
    const started_json_j = (try text_utils.shell_result.toLegacyJson(alloc, started.body)).?;
    defer alloc.free(started_json_j);
    var started_json = try std.json.parseFromSlice(std.json.Value, alloc, started_json_j, .{});
    defer started_json.deinit();
    const execution_id = started_json.value.object.get("session_id") orelse
        return error.TestExpectedEqual;
    const interact_arguments = try alloc.print(
        "{{\"action\":\"interact\",\"session_id\":\"{s}\",\"yield_time_ms\":1000}}",
        .{execution_id.string},
    );
    defer alloc.free(interact_arguments);

    var command_result_json: ?[]const u8 = null;
    defer if (command_result_json) |json| alloc.free(@constCast(json));
    var tool_result_memory: ?types.ToolResultMemory = null;
    defer if (tool_result_memory) |memory| {
        if (memory.command_output_replay) |replay| switch (replay) {
            .available => |descriptor| alloc.free(@constCast(descriptor.handle)),
            .unavailable => {},
        };
    };
    const waited = try tool_dispatch.dispatchAuthorizedToolCall(
        .{
            .allocator = alloc,
            .workspace_root = "/tmp",
            .tool_call_id = "shell-wait",
            .managed_executions = &runtime,
            .max_command_output_bytes = 4096,
            .command_result_json_sink = &command_result_json,
            .tool_result_memory_sink = &tool_result_memory,
        },
        registry,
        .{
            .id = "shell-wait",
            .name = "shell",
            .arguments_json = interact_arguments,
        },
    );
    defer waited.deinit(alloc);
    try std.testing.expectEqual(tool_dispatch.AuthorizedDispatchResult.Status.success, waited.status);
    try std.testing.expect(std.mem.find(u8, waited.body, "state=completed ") != null);
    try std.testing.expect(std.mem.find(u8, waited.body, "done") != null);
    try std.testing.expectEqual(@as(usize, "done".len), streamed_bytes.load(.seq_cst));
    try std.testing.expect(std.mem.find(
        u8,
        command_result_json orelse return error.TestExpectedEqual,
        "\"kind\":\"command\"",
    ) != null);
    const replay = tool_result_memory.?.command_output_replay orelse
        return error.TestExpectedEqual;
    try std.testing.expect(replay == .available);
}

test "a shell correction parses in the scratch allocator and leaves only its text in the turn" {
    var args: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer args.deinit();
    try args.writer.writeAll("{\"action\":\"run\",\"bogus\":1,\"command\":\"");
    for (0..12 * 1024 / "echo a\\n".len) |_| try args.writer.writeAll("echo a\\n");
    try args.writer.writeAll("\"}");
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    const correction = try requestCorrectionFor(turn.allocator(), std.testing.allocator, args.written(), false, false);
    try std.testing.expect(std.mem.find(u8, correction, "bogus is not accepted for run.") != null);
    try std.testing.expect(std.mem.find(u8, correction, "retry_with") == null);
    // The parse of the 12 KiB command went back when the correction was made.
    try std.testing.expect(turn.requested_bytes < 4096);
}

test "shell validate checks a run in the scratch allocator and leaves the turn untouched" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const decoded = try decode(.{ .allocator = std.testing.allocator }, "{\"action\":\"run\",\"command\":\"printf done\",\"cwd\":\"/tmp\",\"profile\":\"clean\"}");
    const input = decoded.input;
    defer input.deinit(std.testing.allocator);
    var scratch: testing_allocator.Counting = .{};
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    const refusal = try validate(.{
        .allocator = turn.allocator(),
        .scratch_allocator = scratch.allocator(),
        .workspace_root = "/tmp",
    }, input);
    try std.testing.expectEqual(@as(?[]u8, null), refusal);
    try std.testing.expectEqual(@as(usize, 0), turn.requested_bytes);
    try std.testing.expect(scratch.requested_bytes > 0);
}

/// The text of `result`, which must be a success. Any other result fails the
/// test and shows what came back, instead of a union access that aborts the
/// whole test binary.
fn expectSuccessText(result: tool_dispatch.ToolResult) ![]const u8 {
    switch (result) {
        .success => |text| return text,
        .failure => |text| std.debug.print("expected a success, got the failure: {s}\n", .{text}),
        .rich => |rich| std.debug.print("expected a success, got a rich result: {s}\n", .{rich.text}),
    }
    return error.TestExpectedSuccess;
}

test "a shell run that goes on in the background keeps only its result in the turn" {
    if (comptime builtin.target.os.tag == .wasi) return;
    // The command runs through the installed fx binary (`self_exe.pathForReexec`).
    try self_exe.requireInstalledForTest();
    const alloc = std.testing.allocator;
    var runtime = managed_execution.Runtime.init(alloc);
    defer runtime.deinit();
    var environment_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer environment_arena_state.deinit();
    const environment = try commandEnvironment(environment_arena_state.allocator(), .{ .allocator = alloc, .workspace_root = "/tmp" }, .clean);
    const command = "sleep 1; printf done";
    const authority = command_admission.CommandExecutionAuthority{ .shell_allowed = .{
        .fingerprint = .init(.{
            .command = command,
            .resolved_cwd = try resolveCwd(environment_arena_state.allocator(), .{ .allocator = alloc, .workspace_root = "/tmp" }, "/tmp", false),
            .target_os = builtin.target.os.tag,
            .environment = environment,
        }),
        .source = .yolo,
    } };
    const decoded = try decode(.{ .allocator = alloc }, "{\"action\":\"run\",\"command\":\"" ++ command ++ "\",\"cwd\":\"/tmp\",\"profile\":\"clean\",\"yield_time_ms\":0}");
    const input = decoded.input;
    defer input.deinit(alloc);

    var scratch: testing_allocator.Counting = .{};
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    const started = try call(.{
        .allocator = turn.allocator(),
        .scratch_allocator = scratch.allocator(),
        .workspace_root = "/tmp",
        .tool_call_id = "background-run",
        .managed_executions = &runtime,
        .execution_authority = .{ .run_command = authority },
        .max_command_output_bytes = 4096,
    }, input);
    const body = try expectSuccessText(started);
    try std.testing.expect(std.mem.find(u8, body, "state=running ") != null);
    // The working folder, environment, and placement are built in the
    // scratch; the turn keeps the result, well under 1 KiB.
    try std.testing.expect(scratch.requested_bytes > 0);
    try std.testing.expect(turn.requested_bytes < 1024);

    // The command goes on after its call's scratch is gone, and its output
    // still comes back whole.
    const started_json_j = (try text_utils.shell_result.toLegacyJson(alloc, body)).?;
    defer alloc.free(started_json_j);
    var started_json = try std.json.parseFromSlice(std.json.Value, alloc, started_json_j, .{});
    defer started_json.deinit();
    const session_id = started_json.value.object.get("session_id").?.string;
    const interact_arguments = try alloc.print("{{\"action\":\"interact\",\"session_id\":\"{s}\",\"yield_time_ms\":5000}}", .{session_id});
    defer alloc.free(interact_arguments);
    const interact = (try decode(.{ .allocator = alloc }, interact_arguments)).input;
    defer interact.deinit(alloc);
    const waited = try call(.{
        .allocator = alloc,
        .workspace_root = "/tmp",
        .tool_call_id = "background-wait",
        .managed_executions = &runtime,
        .max_command_output_bytes = 4096,
    }, interact);
    defer waited.deinit(alloc);
    const waited_body = try expectSuccessText(waited);
    try std.testing.expect(std.mem.find(u8, waited_body, "state=completed ") != null);
    try std.testing.expect(std.mem.find(u8, waited_body, "done") != null);
}

/// The setup the steering cancel tests share: the managed runtime, the
/// shell tool, a clean command environment, and a steering wait that never
/// ends, as when the user types while a command runs.
const SteeringCancelTest = struct {
    alloc: Allocator,
    runtime: managed_execution.Runtime,
    environment_arena: std.heap.ArenaAllocator,
    environment: command_environment.Environment,
    yield_flag: std.atomic.Value(bool),
    has_trailing_ready_call: bool = false,

    const Started = struct { id: []u8, notice: bool, yielded: bool };

    const registry = tool_dispatch.Registry{ .tools = &.{tool_dispatch.Tool{
        .name = "shell",
        .description = "shell",
        .model_schema = .{ .name = "shell", .description = "shell" },
        .executor_kind = .terminal,
        .activity_kind = .command,
        .requires_approval = true,
        .decode = decode,
        .validate = validate,
        .call = call,
        .captured_command_action = "run",
        .captured_command_fn = isCapturedCommand,
        .process_local_fn = isProcessLocal,
        .reads_only_fn = readsOnly,
    }} };

    fn init(self: *SteeringCancelTest, alloc: Allocator) !void {
        self.* = .{
            .alloc = alloc,
            .runtime = managed_execution.Runtime.init(alloc),
            .environment_arena = std.heap.ArenaAllocator.init(alloc),
            .environment = undefined,
            .yield_flag = .init(true),
        };
        errdefer self.deinit();
        self.environment = try commandEnvironment(
            self.environment_arena.allocator(),
            .{ .allocator = alloc, .workspace_root = "/tmp" },
            .clean,
        );
    }

    fn deinit(self: *SteeringCancelTest) void {
        self.environment_arena.deinit();
        self.runtime.deinit();
    }

    /// Dispatches one shell call with `arguments` in turn `turn_id` while
    /// steering waits. Its result must show the command running. Returns
    /// the command's session id, which the caller frees, and whether the
    /// result got the steering notice.
    fn dispatch(
        self: *SteeringCancelTest,
        command: []const u8,
        arguments: []const u8,
        turn_id: u64,
    ) !Started {
        const resolved_cwd = try resolveCwd(self.environment_arena.allocator(), .{ .allocator = self.alloc, .workspace_root = "/tmp" }, "/tmp", false);
        const authority = command_admission.CommandExecutionAuthority{ .shell_allowed = .{
            .fingerprint = .init(.{
                .command = command,
                .resolved_cwd = resolved_cwd,
                .target_os = @import("builtin").target.os.tag,
                .environment = self.environment,
            }),
            .source = .yolo,
        } };
        var yielded = false;
        const result = try tool_dispatch.dispatchAuthorizedToolCall(.{
            .allocator = self.alloc,
            .workspace_root = "/tmp",
            .tool_call_id = "steered-call",
            .managed_executions = &self.runtime,
            .execution_authority = .{ .run_command = authority },
            .max_command_output_bytes = 4096,
            .tool_yield_flag = &self.yield_flag,
            .has_trailing_ready_call = self.has_trailing_ready_call,
            .yielded_for_steering_sink = &yielded,
            .output_chunk_lifecycle_id = .{ .turn_id = turn_id, .call_id = "steered-call" },
        }, registry, .{ .id = "steered-call", .name = "shell", .arguments_json = arguments });
        defer result.deinit(self.alloc);
        const parsed_j = (try text_utils.shell_result.toLegacyJson(self.alloc, result.body)).?;
        defer self.alloc.free(parsed_j);
        var parsed = try std.json.parseFromSlice(std.json.Value, self.alloc, parsed_j, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("running", parsed.value.object.get("state").?.string);
        return .{
            .id = try self.alloc.dupe(u8, parsed.value.object.get("session_id").?.string),
            .notice = parsed.value.object.get("steering_notice") != null,
            .yielded = yielded,
        };
    }

    /// Starts `command` in turn `turn_id` with a `run` that waits up to
    /// `yield_time_ms`.
    fn startCommand(self: *SteeringCancelTest, command: []const u8, yield_time_ms: u32, turn_id: u64) !Started {
        const arguments = try self.alloc.print(
            "{{\"action\":\"run\",\"command\":\"{s}\",\"cwd\":\"/tmp\",\"profile\":\"clean\",\"yield_time_ms\":{d}}}",
            .{ command, yield_time_ms },
        );
        defer self.alloc.free(arguments);
        return self.dispatch(command, arguments, turn_id);
    }

    /// Waits on the output of `started`, which runs `command`, with an
    /// `interact` poll in turn `turn_id`.
    fn poll(self: *SteeringCancelTest, command: []const u8, started: Started, turn_id: u64) !Started {
        const arguments = try self.alloc.print(
            "{{\"action\":\"interact\",\"session_id\":\"{s}\",\"yield_time_ms\":30000}}",
            .{started.id},
        );
        defer self.alloc.free(arguments);
        return self.dispatch(command, arguments, turn_id);
    }

    /// What an explicit cancel of turn `turn_id` does. Its stops may still
    /// run when it returns. Their job uses the testing allocator, so a job
    /// the runtime's shutdown does not free fails the test.
    fn cancelTurn(self: *SteeringCancelTest, turn_id: u64) !void {
        try stopDetachedForTurn(.{
            .allocator = self.alloc,
            .lifecycle_allocator = self.alloc,
            .managed_executions = &self.runtime,
        }, turn_id, false);
    }

    fn state(self: *SteeringCancelTest, started: Started) ?managed_execution.SnapshotState {
        return self.runtime.stateFor(started.id);
    }
};

test "subagent turn cancel stops timeout-yielded commands of that turn and keeps background and earlier ones" {
    if (comptime @import("builtin").target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var t: SteeringCancelTest = undefined;
    try t.init(alloc);
    defer t.deinit();
    // Bypass the 10 s solo-run floor so the 20 ms timed yields finish promptly.
    t.yield_flag.store(false, .seq_cst);
    t.has_trailing_ready_call = true;

    // Turn 1: one timeout-yielded command (yield_time_ms=20).
    const earlier = try t.startCommand("sleep 30", 20, 1);
    defer alloc.free(earlier.id);
    // Turn 2: one timeout-yielded, one intentionally backgrounded, and an interact poll of turn 1.
    const timed = try t.startCommand("sleep 30", 20, 2);
    defer alloc.free(timed.id);
    const bg = try t.startCommand("sleep 30", 0, 2);
    defer alloc.free(bg.id);
    // Steer-yielded interact poll of turn 1's command during turn 2 must not move it into turn 2.
    t.yield_flag.store(true, .seq_cst);
    const polled = try t.poll("sleep 30", earlier, 2);
    defer alloc.free(polled.id);
    t.yield_flag.store(false, .seq_cst);

    // Main-agent cancel (include_timeout_yielded = false) leaves all running.
    try stopDetachedForTurn(.{
        .allocator = alloc,
        .lifecycle_allocator = alloc,
        .managed_executions = &t.runtime,
    }, 2, false);
    try std.testing.expectEqual(managed_execution.SnapshotState.running, t.state(timed).?);

    // Subagent cancel of turn 2 (include_timeout_yielded = true) stops only turn 2's timeout-yielded command.
    try stopDetachedForTurn(.{
        .allocator = alloc,
        .lifecycle_allocator = alloc,
        .managed_executions = &t.runtime,
    }, 2, true);
    const deadline = io_mod.awakeMilliTimestamp() + 10_000;
    while (t.state(timed).? == .running and io_mod.awakeMilliTimestamp() < deadline) {
        std.Thread.yield() catch {};
    }
    try std.testing.expect(t.state(timed).? != .running);
    try std.testing.expectEqual(managed_execution.SnapshotState.running, t.state(bg).?);
    try std.testing.expectEqual(managed_execution.SnapshotState.running, t.state(earlier).?);

    // Runtime remains reusable after subagent stop (not permanently shut down).
    const after = try t.startCommand("sleep 30", 0, 3);
    defer alloc.free(after.id);
    try std.testing.expectEqual(managed_execution.SnapshotState.running, t.state(after).?);
}

test "shell reports steering yield on run and interact waits, not zero-yield or normal waits" {
    if (comptime @import("builtin").target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var t: SteeringCancelTest = undefined;
    try t.init(alloc);
    defer t.deinit();

    // 1. run with yield_time_ms > 0 while steering waits reports yielded = true.
    const steered_run = try t.startCommand("sleep 30", 30_000, 1);
    defer alloc.free(steered_run.id);
    try std.testing.expect(steered_run.notice);
    try std.testing.expect(steered_run.yielded);

    // 2. run with yield_time_ms == 0 never waited, so yielded = false even while steering waits.
    const bg_run = try t.startCommand("sleep 30", 0, 1);
    defer alloc.free(bg_run.id);
    try std.testing.expect(!bg_run.notice);
    try std.testing.expect(!bg_run.yielded);

    // 3. interact poll while steering waits also reports yielded = true.
    const steered_poll = try t.poll("sleep 30", bg_run, 1);
    defer alloc.free(steered_poll.id);
    try std.testing.expect(steered_poll.notice);
    try std.testing.expect(steered_poll.yielded);

    // 4. Normal yield_time_ms timeout without steering reports yielded = false.
    // Bypass the 10 s solo-run floor so the 20 ms timed yield finishes promptly.
    t.yield_flag.store(false, .seq_cst);
    t.has_trailing_ready_call = true;
    const normal_run = try t.startCommand("sleep 30", 20, 1);
    defer alloc.free(normal_run.id);
    try std.testing.expect(!normal_run.notice);
    try std.testing.expect(!normal_run.yielded);
}

test "a turn cancel stops the command steering detached and keeps a background one" {
    if (comptime @import("builtin").target.os.tag == .wasi) return;
    var t: SteeringCancelTest = undefined;
    try t.init(std.testing.allocator);
    defer t.deinit();

    // Two commands steering moved, which stop on threads of their own.
    const steered = [_]SteeringCancelTest.Started{
        try t.startCommand("sleep 30", 30_000, 5),
        try t.startCommand("sleep 32", 30_000, 5),
    };
    defer for (steered) |started| t.alloc.free(started.id);
    for (steered) |started| try std.testing.expect(started.notice);
    // A call that asked to return at once was not moved by steering.
    const background = try t.startCommand("sleep 31", 0, 5);
    defer t.alloc.free(background.id);
    try std.testing.expect(!background.notice);

    // A cancel of another turn stops nothing.
    try t.cancelTurn(6);
    for (steered) |started| try std.testing.expectEqual(managed_execution.SnapshotState.running, t.state(started).?);

    try t.cancelTurn(5);
    const deadline_ms = io_mod.milliTimestamp() + 10_000;
    for (steered) |started| while (t.state(started)) |state| {
        if (state != .running) break;
        if (io_mod.milliTimestamp() > deadline_ms) return error.TestUnexpectedResult;
        io_mod.sleep(20 * std.time.ns_per_ms);
    };
    try std.testing.expectEqual(managed_execution.SnapshotState.running, t.state(background).?);
}

test "a turn cancel stops more steered commands than run at once, also when no task can start" {
    if (comptime @import("builtin").target.os.tag == .wasi) return;
    for ([_]bool{ false, true }) |no_task| {
        var t: SteeringCancelTest = undefined;
        try t.init(std.testing.allocator);
        defer t.deinit();

        var steered: [max_parallel_detached_stops + 2]SteeringCancelTest.Started = undefined;
        var started: usize = 0;
        defer for (steered[0..started]) |command| t.alloc.free(command.id);
        for (&steered) |*command| {
            command.* = try t.startCommand("sleep 30", 30_000, 5);
            started += 1;
            try std.testing.expect(command.notice);
        }

        if (no_task) {
            // No background task can start, as in a single-threaded build,
            // so the stops run on the caller before the cancel returns. The
            // limit holds only for the cancel: the commands' own waits
            // start tasks too.
            const previous_limit = std.testing.io_instance.concurrent_limit;
            std.testing.io_instance.concurrent_limit = .nothing;
            defer std.testing.io_instance.concurrent_limit = previous_limit;
            try t.cancelTurn(5);
            for (steered) |command| try std.testing.expect(t.state(command).? != .running);
            continue;
        }
        try t.cancelTurn(5);
        const deadline_ms = io_mod.milliTimestamp() + 10_000;
        for (steered) |command| while (t.state(command)) |state| {
            if (state != .running) break;
            if (io_mod.milliTimestamp() > deadline_ms) return error.TestUnexpectedResult;
            io_mod.sleep(20 * std.time.ns_per_ms);
        };
    }
}

test "shutdown while a turn cancel's stops run ends every command and frees the stops" {
    if (comptime @import("builtin").target.os.tag == .wasi) return;
    // An agent or instance close lets the stops finish; process exit cuts
    // them short and ends the commands itself.
    for ([_]bool{ false, true }) |process_exit| {
        var t: SteeringCancelTest = undefined;
        try t.init(std.testing.allocator);
        defer t.deinit();

        // Commands that ignore SIGTERM, so each graceful stop waits.
        const stubborn = "trap '' TERM; while :; do sleep 1; done";
        var steered: [3]SteeringCancelTest.Started = undefined;
        var started: usize = 0;
        defer for (steered[0..started]) |command| t.alloc.free(command.id);
        for (&steered) |*command| {
            command.* = try t.startCommand(stubborn, 30_000, 5);
            started += 1;
            try std.testing.expect(command.notice);
        }

        // The cancel returns while its stops still run, and shutdown awaits
        // them. The job uses the testing allocator, so one left behind
        // fails.
        try t.cancelTurn(5);
        if (process_exit) t.runtime.terminateForProcessExit() else t.runtime.shutdown();
        try std.testing.expectEqual(process_exit, t.runtime.backgroundCancelled());
        for (steered) |command| try std.testing.expect(t.state(command).? != .running);
    }
}

test "a turn cancel keeps a command that steering cut short only in an interact poll" {
    if (comptime @import("builtin").target.os.tag == .wasi) return;
    var t: SteeringCancelTest = undefined;
    try t.init(std.testing.allocator);
    defer t.deinit();

    // The model starts a server in the background itself, then polls it
    // while steering waits. The poll returns for steering, but the cancel
    // of its turn keeps the server.
    const background = try t.startCommand("sleep 30", 0, 5);
    defer t.alloc.free(background.id);
    try std.testing.expect(!background.notice);
    const polled = try t.poll("sleep 30", background, 5);
    defer t.alloc.free(polled.id);
    try std.testing.expect(polled.notice);
    try t.cancelTurn(5);
    try std.testing.expectEqual(managed_execution.SnapshotState.running, t.state(background).?);

    // A command steering cut short in turn 7 and polled in turn 8 stays
    // with turn 7: the cancel of turn 8 keeps it.
    const steered = try t.startCommand("sleep 31", 30_000, 7);
    defer t.alloc.free(steered.id);
    try std.testing.expect(steered.notice);
    const later_poll = try t.poll("sleep 31", steered, 8);
    defer t.alloc.free(later_poll.id);
    try std.testing.expect(later_poll.notice);
    try t.cancelTurn(8);
    try std.testing.expectEqual(managed_execution.SnapshotState.running, t.state(steered).?);
    try std.testing.expectEqual(managed_execution.SnapshotState.running, t.state(background).?);
}

/// The steering cancel setup with a real terminal: the shell tool runs tty
/// commands through an in-process terminal client in a private profile.
const TtySteeringCancelTest = struct {
    const owner_session_id = "steered-stop-owner";
    const shell_path = "/bin/bash";
    const terminal_client = @import("../../core/terminal/client.zig");

    alloc: Allocator,
    tmp: std.testing.TmpDir,
    home: []u8,
    capability: session_child_store.SessionChildCapability,
    client: terminal_client.Runtime,
    runtime: managed_execution.Runtime,
    yield_flag: std.atomic.Value(bool),
    /// The call's user-cancel flag; null for a call that nobody cancels.
    cancel: ?*std.atomic.Value(bool),

    fn init(self: *TtySteeringCancelTest) !void {
        const host = @import("../../core/hosts/host.zig");
        if (comptime !host.terminalSupportForOs(builtin.target.os.tag).isSupported()) {
            return error.SkipZigTest;
        }
        const alloc = std.testing.allocator;
        self.alloc = alloc;
        self.yield_flag = .init(true);
        self.cancel = null;
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.home = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, ".");
        errdefer alloc.free(self.home);
        var root = io_mod.VerifiedDir{ .dir = try self.tmp.dir.openDir(
            std.testing.io,
            ".",
            .{ .iterate = true, .follow_symlinks = false },
        ) };
        defer root.close();
        var fx_dir = try io_mod.openOrCreateVerifiedPrivateDir(&root, ".fx");
        defer fx_dir.close();
        var sessions = try io_mod.openOrCreateVerifiedPrivateDir(&fx_dir, "sessions");
        defer sessions.close();
        var owner = try io_mod.openOrCreateVerifiedPrivateDir(&sessions, owner_session_id);
        defer owner.close();
        const session_path = try std.Io.Dir.path.join(alloc, &.{ self.home, ".fx", "sessions", owner_session_id });
        defer alloc.free(session_path);
        self.capability = try session_child_store.SessionChildCapability.initForTesting(
            alloc,
            owner.dir,
            session_path,
            .writable,
            .{},
        );
        errdefer self.capability.deinit();
        self.client = terminal_client.Runtime.init(@import("process_provider.zig").provider);
        self.client.profile_home = self.home;
        self.runtime = managed_execution.Runtime.init(alloc);
    }

    fn deinit(self: *TtySteeringCancelTest) void {
        self.client.closeOwnedTerminals();
        self.client.joinExitDrainForTest(10_000);
        self.client.deinit();
        self.runtime.deinit();
        self.capability.deinit();
        self.alloc.free(self.home);
        self.tmp.cleanup();
    }

    /// Starts writing the shell's trace lines to a file in the profile and
    /// returns its path, which the caller frees. The caller resets the trace.
    fn startTrace(self: *TtySteeringCancelTest) ![]u8 {
        const trace_path = try std.Io.Dir.path.join(self.alloc, &.{ self.home, "trace.log" });
        errdefer self.alloc.free(trace_path);
        debug_trace.resetForTest();
        try debug_trace.configureForTestWithScopes(self.alloc, trace_path, "shell");
        return trace_path;
    }

    /// The context of a call outside any turn, as the cancel uses.
    fn context(self: *TtySteeringCancelTest) tool_dispatch.DispatchContext {
        return .{
            .allocator = self.alloc,
            .lifecycle_allocator = self.alloc,
            .workspace_root = self.home,
            .managed_executions = &self.runtime,
            .terminal_client = &self.client,
            .session_child_capability = &self.capability,
            .terminal_owner_session_id = owner_session_id,
            .max_command_output_bytes = 4096,
        };
    }

    /// Dispatches the `shell` call `run` with a tty as the agent does, and
    /// returns the result body, which the caller frees. With `steered` the
    /// start returns once the command runs and a steering wait follows;
    /// without it the start waits for the command to exit, for at most
    /// `yield_ms`.
    fn dispatchRun(
        self: *TtySteeringCancelTest,
        command: []const u8,
        turn_id: u64,
        yield_ms: u32,
        steered: bool,
    ) ![]u8 {
        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var login_shell_buffer: [4096]u8 = undefined;
        const environment = try shell_resolver.environmentForShellSpec(
            arena,
            shell_resolver.configuredLoginShellInto(&login_shell_buffer),
            .{ .executable = .{ .path = shell_path, .clean_start = true } },
        );
        const authority = command_admission.CommandExecutionAuthority{ .shell_allowed = .{
            .fingerprint = .init(.{
                .command = command,
                .resolved_cwd = self.home,
                .target_os = builtin.target.os.tag,
                .environment = environment,
                .execution_mode = .tty,
            }),
            .source = .yolo,
        } };
        const arguments = try arena.print(
            "{{\"action\":\"run\",\"tty\":true,\"command\":\"{s}\",\"shell\":{{\"kind\":\"executable\",\"path\":\"{s}\",\"clean_start\":true}},\"yield_time_ms\":{d}}}",
            .{ command, shell_path, yield_ms },
        );
        var ctx = self.context();
        ctx.tool_call_id = "steered-tty-call";
        ctx.execution_authority = .{ .run_command = authority };
        ctx.tool_yield_flag = if (steered) &self.yield_flag else null;
        ctx.cancel_flag = self.cancel;
        ctx.output_chunk_lifecycle_id = .{ .turn_id = turn_id, .call_id = "steered-tty-call" };
        const result = try tool_dispatch.dispatchAuthorizedToolCall(
            ctx,
            SteeringCancelTest.registry,
            .{ .id = "steered-tty-call", .name = "shell", .arguments_json = arguments },
        );
        defer result.deinit(self.alloc);
        return self.alloc.dupe(u8, result.body);
    }

    /// Runs `command` in a tty in turn `turn_id` while steering waits, and
    /// returns its session id, which the caller frees.
    fn startSteeredTty(self: *TtySteeringCancelTest, command: []const u8, turn_id: u64) ![]u8 {
        const body = try self.dispatchRun(command, turn_id, 30000, true);
        defer self.alloc.free(body);
        const parsed_j = (try text_utils.shell_result.toLegacyJson(self.alloc, body)).?;
        defer self.alloc.free(parsed_j);
        var parsed = try std.json.parseFromSlice(std.json.Value, self.alloc, parsed_j, .{});
        defer parsed.deinit();
        std.testing.expectEqualStrings("running", parsed.value.object.get("state").?.string) catch |err| {
            std.debug.print("tty run result: {s}\n", .{body});
            return err;
        };
        try std.testing.expect(parsed.value.object.get("steering_notice") != null);
        return self.alloc.dupe(u8, parsed.value.object.get("session_id").?.string);
    }

    /// Admits waits for the exit of `session_id` until the client has
    /// refused them for 200 ms, so every request slot is taken and not only
    /// the intake queue. Returns how many it admitted.
    fn fill(self: *TtySteeringCancelTest, session_id: []const u8, out: []terminal_contracts.CorrelationId) !usize {
        var authority = try reloadTerminalAuthority(self.context(), session_id);
        defer authority.deinit();
        var count: usize = 0;
        var refused_since_ms: ?i64 = null;
        while (count < out.len) {
            const correlation_id = self.client.nextCorrelationId();
            self.client.admit(self.alloc, correlation_id, .{ .wait = .{
                .session_id = session_id,
                .return_when = .exit,
                .safety_ceiling_ms = 30_000,
                .authority = authority.view(),
            } }) catch |err| switch (err) {
                error.QueueFull => {
                    const now_ms = io_mod.milliTimestamp();
                    const since_ms = refused_since_ms orelse now_ms;
                    if (now_ms - since_ms >= 200) return count;
                    refused_since_ms = since_ms;
                    io_mod.sleep(10 * std.time.ns_per_ms);
                    continue;
                },
                else => return err,
            };
            refused_since_ms = null;
            out[count] = correlation_id;
            count += 1;
        }
        return error.TestUnexpectedResult;
    }

    /// Cancels the waits `fill` admitted and takes their completions, which
    /// frees their slots.
    fn release(self: *TtySteeringCancelTest, ids: []const terminal_contracts.CorrelationId) void {
        for (ids) |id| _ = self.client.cancel(id);
        const deadline_ms = io_mod.milliTimestamp() + 10_000;
        for (ids) |id| while (io_mod.milliTimestamp() < deadline_ms) {
            if (self.client.takeCompletionFor(id)) |completion_value| {
                var completion = completion_value;
                completion.deinit();
                break;
            }
            io_mod.sleep(5 * std.time.ns_per_ms);
        };
    }

    /// Waits for `retryWhileBusy` to record a refusal, frees `ids`, then lets
    /// a held retry proceed. Always releases `ids` and `test_busy_proceed` so a
    /// timed-out wait never hangs either task.
    fn releaseAfterRefusal(self: *TtySteeringCancelTest, ids: []const terminal_contracts.CorrelationId) void {
        defer test_busy_proceed.set(io_mod.getIo());
        _ = testing_event.setInTime(&test_busy_refused);
        self.release(ids);
    }
};

const BusyRefusalGate = struct {
    fn arm(hold: bool) void {
        test_busy_refused.reset();
        test_busy_proceed.reset();
        test_busy_refusal_hold.store(hold, .release);
        test_busy_refusal_armed.store(true, .release);
    }

    fn disarm() void {
        test_busy_refusal_armed.store(false, .release);
        test_busy_refusal_hold.store(false, .release);
        const io = io_mod.getIo();
        test_busy_refused.set(io);
        test_busy_proceed.set(io);
    }
};

/// Holds a start at a point of `start`, an `inspect` that holds a copy, and a
/// tty `run` call just after its start returned, so a test can run another
/// call while the terminal is not indexed yet. Every hold ends after
/// `max_wait_ms`, so a test that fails cannot hang.
const StartGate = struct {
    const native = @import("../../core/terminal/native_session.zig");
    const max_wait_ms: i64 = 10_000;

    var hold_start_at: ?native.GapPoint = null;
    var hold_copy = false;
    var hold_after_start = false;
    /// The start has saved its record, and `id` names it.
    var saved: std.Io.Event = .unset;
    /// The start waits at `hold_start_at`.
    var held: std.Io.Event = .unset;
    var release_start: std.Io.Event = .unset;
    /// The command runs and the start waits for it.
    var launched: std.Io.Event = .unset;
    /// An `inspect` holds a copy, or the second caller finished.
    var progress: std.Io.Event = .unset;
    var release_copy: std.Io.Event = .unset;
    /// The `run` call holds with the registry's start returned.
    var shell_held: std.Io.Event = .unset;
    var release_shell: std.Io.Event = .unset;
    var copies = std.atomic.Value(u32).init(0);
    /// Holds that ended at `max_wait_ms` rather than at their release.
    var timeouts = std.atomic.Value(u32).init(0);
    var id_buf: [128]u8 = undefined;
    var id_len: usize = 0;

    fn arm(hold_at: ?native.GapPoint, hold_open_copy: bool, hold_after_return: bool) void {
        hold_start_at = hold_at;
        hold_copy = hold_open_copy;
        hold_after_start = hold_after_return;
        saved = .unset;
        held = .unset;
        release_start = .unset;
        launched = .unset;
        progress = .unset;
        release_copy = .unset;
        shell_held = .unset;
        release_shell = .unset;
        copies.store(0, .release);
        timeouts.store(0, .release);
        id_len = 0;
        native.test_gap = &hook;
        test_after_start = &afterStart;
    }

    fn disarm() void {
        native.test_gap = null;
        test_after_start = null;
        releaseAll();
    }

    fn releaseAll() void {
        release_start.set(std.testing.io);
        release_copy.set(std.testing.io);
        release_shell.set(std.testing.io);
    }

    fn id() []const u8 {
        return id_buf[0..id_len];
    }

    fn afterStart(session_id: []const u8) void {
        _ = session_id;
        if (!hold_after_start) return;
        shell_held.set(std.testing.io);
        waitBounded(&release_shell);
    }

    fn hook(point: native.GapPoint, session_id: []const u8) void {
        switch (point) {
            .record_saved => {
                id_len = @min(session_id.len, id_buf.len);
                @memcpy(id_buf[0..id_len], session_id[0..id_len]);
                saved.set(std.testing.io);
            },
            .launched => launched.set(std.testing.io),
            .resident_registered => {},
            .copy_held => {
                _ = copies.fetchAdd(1, .acq_rel);
                progress.set(std.testing.io);
                if (hold_copy) waitBounded(&release_copy);
                return;
            },
        }
        if (hold_start_at == point) {
            held.set(std.testing.io);
            waitBounded(&release_start);
        }
    }

    fn timeout() std.Io.Timeout {
        return .{ .duration = .{ .raw = .fromMilliseconds(max_wait_ms), .clock = .awake } };
    }

    fn waitBounded(event: *std.Io.Event) void {
        // A timeout lets the held call go on, so a test that failed still
        // ends, and it counts, so a test can see that no release came.
        event.waitTimeout(std.testing.io, timeout()) catch {
            _ = timeouts.fetchAdd(1, .acq_rel);
        };
    }

    fn waitFor(event: *std.Io.Event) !void {
        event.waitTimeout(std.testing.io, timeout()) catch return error.TestStartGateTimedOut;
    }
};

/// How a case starts its terminal. A real agent turn passes the yield flag,
/// so its `run` with a nonzero yield asks the registry to return at
/// `.started` and waits in the shell tool; `steered` does the same with the
/// flag clear until the test sets it.
const StartMode = struct { steered: bool, yield_ms: u32 };

/// A `shell` call `run` on its own thread.
const StartCallTest = struct {
    t: *TtySteeringCancelTest,
    command: []const u8,
    yield_ms: u32,
    steered: bool = false,
    body: ?[]u8 = null,
    failure: ?anyerror = null,
    returned: std.Io.Event = .unset,

    fn callShell(self: *StartCallTest) void {
        defer self.returned.set(std.testing.io);
        self.body = self.t.dispatchRun(self.command, 5, self.yield_ms, self.steered) catch |err| {
            self.failure = err;
            return;
        };
    }

    fn deinit(self: *StartCallTest) void {
        if (self.body) |body| self.t.alloc.free(body);
    }

    /// The string field `key` of the result body, which the caller frees.
    fn field(self: *StartCallTest, key: []const u8) !?[]u8 {
        const body = self.body orelse return null;
        const parsed_j = (try text_utils.shell_result.toLegacyJson(self.t.alloc, body)) orelse body;
        defer if (parsed_j.ptr != body.ptr) self.t.alloc.free(parsed_j);
        var parsed = try std.json.parseFromSlice(std.json.Value, self.t.alloc, parsed_j, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return null;
        const value = parsed.value.object.get(key) orelse return null;
        if (value != .string) return null;
        return try self.t.alloc.dupe(u8, value.string);
    }

    /// The call returned a result that is not an error, in `state`.
    fn expectState(self: *StartCallTest, state: []const u8) !void {
        if (self.failure) |err| return err;
        errdefer std.debug.print("start result: {?s}\n", .{self.body});
        const body = self.body orelse return error.TestUnexpectedResult;
        const line1 = body[0 .. std.mem.findScalar(u8, body, '\n') orelse body.len];
        try std.testing.expect(if (std.mem.startsWith(u8, body, "state=")) std.mem.find(u8, line1, " error=") == null else std.mem.find(u8, body, "\"error\"") == null);
        const actual = try self.field("state") orelse return error.TestUnexpectedResult;
        defer self.t.alloc.free(actual);
        try std.testing.expectEqualStrings(state, actual);
    }
};

/// What a `shell` call that names a terminal id the managed runtime does not
/// know does first, on its own thread.
const SyncCall = struct {
    t: *TtySteeringCancelTest,
    named_id: []const u8,
    outcome: anyerror!terminal_managed_observer.SyncOutcome = error.TestSyncNotRun,
    finished: std.Io.Event = .unset,

    fn syncNamedTerminal(self: *SyncCall) void {
        defer self.finished.set(std.testing.io);
        defer StartGate.progress.set(std.testing.io);
        self.outcome = ensureOwnedTtyIndexed(self.t.context(), &self.t.runtime, self.named_id);
    }
};

/// A named pipe that the test writes one byte to, to let a command go on. The
/// test holds both ends open, so the command's `read` blocks on that byte and
/// a hang-up cannot pass for it. The command names the pipe relative to its
/// working directory, which is `dir`.
const GoSignal = struct {
    const fifo_c = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    };

    const name = "go";

    read_fd: std.posix.fd_t,
    write_fd: std.posix.fd_t,

    fn init(signal: *GoSignal, dir: []const u8) !void {
        var path_buf: [std.posix.PATH_MAX]u8 = undefined;
        const fifo = try std.mem.printSentinel(&path_buf, "{s}/" ++ name, .{dir}, 0);
        if (fifo_c.mkfifo(fifo, 0o600) != 0) return error.TestGoSignalFailed;
        signal.read_fd = std.c.open(fifo, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true });
        if (signal.read_fd < 0) return error.TestGoSignalFailed;
        errdefer _ = std.c.close(signal.read_fd);
        signal.write_fd = std.c.open(fifo, .{ .ACCMODE = .WRONLY, .CLOEXEC = true });
        if (signal.write_fd < 0) return error.TestGoSignalFailed;
    }

    fn deinit(signal: *GoSignal) void {
        _ = std.c.close(signal.write_fd);
        _ = std.c.close(signal.read_fd);
    }

    fn send(signal: *GoSignal) !void {
        if (std.c.write(signal.write_fd, "\n", 1) != 1) return error.TestGoSignalFailed;
    }
};

const unknown_terminal_id = "terminal-not-known-to-this-process";

/// A command that never forks: the shell becomes `sleep`, so the exit close,
/// which records the process tree once, always reaches it. A forked `sleep`
/// that the tree misses outlives its terminal and keeps the PTY open.
const idle_command = "exec sleep 30";

/// Waits for `text` in the output of a running terminal, as another call that names it would.
fn waitForTerminalOutput(t: *TtySteeringCancelTest, session_id: []const u8, text: []const u8) !void {
    const store = t.client.storeForTest() orelse return error.TestNoBackend;
    var authority = try reloadTerminalAuthority(t.context(), session_id);
    defer authority.deinit();
    const deadline_ms = io_mod.awakeMilliTimestamp() + 10_000;
    var cursor: terminal_contracts.RawCursor = .{ .segment = 1, .offset = 0 };
    var seen: std.ArrayList(u8) = .empty;
    defer seen.deinit(t.alloc);
    while (true) {
        const seq = store.output_seq_for_test();
        var executed = try executeTerminal(t.context(), .{ .read = .{
            .session_id = session_id,
            .cursor = cursor,
            .authority = authority.view(),
        } });
        defer executed.deinit(t.alloc);
        const page = switch (executed.result.view()) {
            .success => |success| switch (success) {
                .read => |value| value,
                else => return error.TestUnexpectedResult,
            },
            .failure => return error.TestUnexpectedResult,
        };
        if (page.output.len != 0) try seen.appendSlice(t.alloc, page.output);
        if (page.raw_range) |range| cursor = range.end;
        if (std.mem.find(u8, seen.items, text) != null) return;
        if (page.output.len == 0 and page.session.lifecycle != .starting and page.session.lifecycle != .running) {
            return error.TestUnexpectedResult;
        }
        try store.wait_output_change_for_test(seq, deadline_ms);
    }
}

const plain_mode = StartMode{ .steered = false, .yield_ms = 0 };
const exit_wait_mode = StartMode{ .steered = false, .yield_ms = 20_000 };
const steered_mode = StartMode{ .steered = true, .yield_ms = 20_000 };

const SecondCall = struct {
    outcome: anyerror!terminal_managed_observer.SyncOutcome,
    /// The managed runtime knew the started terminal right after the call.
    indexed: bool,
};

/// The sync that `interact` and `stop` run first, for an id the runtime does
/// not know, on this thread.
fn secondCall(t: *TtySteeringCancelTest, named_id: []const u8) SecondCall {
    const outcome = ensureOwnedTtyIndexed(t.context(), &t.runtime, named_id);
    return .{ .outcome = outcome, .indexed = t.runtime.stateFor(StartGate.id()) != null };
}

fn forgetIndex(t: *TtySteeringCancelTest) void {
    t.runtime.deinit();
    t.runtime = managed_execution.Runtime.init(t.alloc);
}

/// Once the call has returned, the terminal is listed like any other: a
/// runtime that forgot it indexes it again.
fn expectVisibleAgain(t: *TtySteeringCancelTest, session_id: []const u8) !void {
    forgetIndex(t);
    _ = try ensureOwnedTtyIndexed(t.context(), &t.runtime, unknown_terminal_id);
    try std.testing.expect(t.runtime.stateFor(session_id) != null);
}

fn expectIndexedOutcome(result: SecondCall) !void {
    try std.testing.expectEqual(terminal_managed_observer.SyncOutcome.indexed, try result.outcome);
}

fn caseBeforeResidentRegistered(mode: StartMode, starter: *testing_threads.Starter) !void {
    if (comptime builtin.target.os.tag == .wasi) return;
    var t: TtySteeringCancelTest = undefined;
    try t.init();
    defer t.deinit();
    t.yield_flag.store(false, .release);
    StartGate.arm(.record_saved, true, true);
    defer StartGate.disarm();
    var start = StartCallTest{ .t = &t, .command = idle_command, .yield_ms = mode.yield_ms, .steered = mode.steered };
    defer start.deinit();
    const start_thread = try starter.spawn(StartCallTest.callShell, .{&start});
    defer start_thread.join();
    // A failed wait or second spawn must release the start before its join, and
    // a steered case must put the yield flag back first, or the start waits out
    // its steer yield.
    errdefer {
        if (mode.steered) t.yield_flag.store(true, .release);
        StartGate.releaseAll();
    }
    try StartGate.waitFor(&StartGate.held);

    // The record is on disk and the start waits before it registers its
    // resident. The second caller either finishes or holds a copy.
    var sync = SyncCall{ .t = &t, .named_id = unknown_terminal_id };
    const sync_thread = try starter.spawn(SyncCall.syncNamedTerminal, .{&sync});
    defer sync_thread.join();
    defer StartGate.releaseAll();
    try StartGate.waitFor(&StartGate.progress);
    try std.testing.expect(t.runtime.stateFor(StartGate.id()) == null);

    StartGate.release_start.set(std.testing.io);
    try StartGate.waitFor(&StartGate.shell_held);
    // The registry's start has returned and the call has not indexed the
    // terminal yet.
    const after = secondCall(&t, unknown_terminal_id);
    if (mode.steered) t.yield_flag.store(true, .release);
    StartGate.release_shell.set(std.testing.io);
    try StartGate.waitFor(&start.returned);
    try StartGate.waitFor(&sync.finished);
    try std.testing.expectEqual(@as(u32, 0), StartGate.copies.load(.acquire));
    try std.testing.expectEqual(terminal_managed_observer.SyncOutcome.indexed, try sync.outcome);
    try expectIndexedOutcome(after);
    try std.testing.expect(!after.indexed);
    try start.expectState("running");
    try std.testing.expect(t.runtime.stateFor(StartGate.id()) != null);
    try expectVisibleAgain(&t, StartGate.id());
}

fn caseBeforeSlotReserved(mode: StartMode) !void {
    if (comptime builtin.target.os.tag == .wasi) return;
    var t: TtySteeringCancelTest = undefined;
    try t.init();
    defer t.deinit();
    t.yield_flag.store(false, .release);
    StartGate.arm(.resident_registered, false, true);
    defer StartGate.disarm();
    var start = StartCallTest{ .t = &t, .command = idle_command, .yield_ms = mode.yield_ms, .steered = mode.steered };
    defer start.deinit();
    const start_thread = try std.Thread.spawn(.{}, StartCallTest.callShell, .{&start});
    defer start_thread.join();
    defer StartGate.releaseAll();
    try StartGate.waitFor(&StartGate.held);

    // The resident is registered and the registry cannot find the session.
    const during = secondCall(&t, unknown_terminal_id);
    StartGate.release_start.set(std.testing.io);
    try StartGate.waitFor(&StartGate.shell_held);
    const after = secondCall(&t, unknown_terminal_id);
    if (mode.steered) t.yield_flag.store(true, .release);
    StartGate.release_shell.set(std.testing.io);
    try StartGate.waitFor(&start.returned);
    try expectIndexedOutcome(during);
    try std.testing.expect(!during.indexed);
    try expectIndexedOutcome(after);
    try std.testing.expect(!after.indexed);
    try start.expectState("running");
    try std.testing.expect(t.runtime.stateFor(StartGate.id()) != null);
    try expectVisibleAgain(&t, StartGate.id());
}

fn caseNamesForgottenTerminal(mode: StartMode) !void {
    if (comptime builtin.target.os.tag == .wasi) return;
    var t: TtySteeringCancelTest = undefined;
    try t.init();
    defer t.deinit();
    t.yield_flag.store(false, .release);
    // X is a terminal of this owner that the managed runtime does not know,
    // as after a resume.
    var first = StartCallTest{ .t = &t, .command = idle_command, .yield_ms = 0 };
    defer first.deinit();
    first.callShell();
    try first.expectState("running");
    const x_id = try first.field("session_id") orelse return error.TestUnexpectedResult;
    defer t.alloc.free(x_id);
    forgetIndex(&t);
    try std.testing.expect(t.runtime.stateFor(x_id) == null);

    StartGate.arm(.resident_registered, false, true);
    defer StartGate.disarm();
    var second = StartCallTest{ .t = &t, .command = idle_command, .yield_ms = mode.yield_ms, .steered = mode.steered };
    defer second.deinit();
    const second_thread = try std.Thread.spawn(.{}, StartCallTest.callShell, .{&second});
    defer second_thread.join();
    defer StartGate.releaseAll();
    try StartGate.waitFor(&StartGate.held);

    const during = secondCall(&t, x_id);
    const x_indexed = t.runtime.stateFor(x_id) != null;
    StartGate.release_start.set(std.testing.io);
    try StartGate.waitFor(&StartGate.shell_held);
    const after = secondCall(&t, unknown_terminal_id);
    if (mode.steered) t.yield_flag.store(true, .release);
    StartGate.release_shell.set(std.testing.io);
    try StartGate.waitFor(&second.returned);
    try expectIndexedOutcome(during);
    try std.testing.expect(x_indexed);
    try std.testing.expect(!during.indexed);
    try expectIndexedOutcome(after);
    try std.testing.expect(!after.indexed);
    try second.expectState("running");

    // Once the call has returned, a sync lists it like any other terminal.
    try expectVisibleAgain(&t, StartGate.id());
}

fn caseWideWindow(mode: StartMode) !void {
    if (comptime builtin.target.os.tag == .wasi) return;
    var t: TtySteeringCancelTest = undefined;
    try t.init();
    defer t.deinit();
    t.yield_flag.store(false, .release);
    var go: GoSignal = undefined;
    try go.init(t.home);
    defer go.deinit();
    StartGate.arm(null, false, true);
    defer StartGate.disarm();
    var start = StartCallTest{
        .t = &t,
        .command = "printf FIRST; read -r _ < ./" ++ GoSignal.name ++ "; printf SECOND",
        .yield_ms = mode.yield_ms,
        .steered = mode.steered,
    };
    defer start.deinit();
    const start_thread = try std.Thread.spawn(.{}, StartCallTest.callShell, .{&start});
    defer start_thread.join();
    defer StartGate.releaseAll();
    // A test that failed lets the command go on, so the start returns.
    defer go.send() catch {};

    var second: ?SecondCall = null;
    const first = blk: {
        if (mode.steered) {
            // The registry returned at `.started`, and the call holds before
            // it waits for the exit and indexes the terminal.
            try StartGate.waitFor(&StartGate.shell_held);
            try waitForTerminalOutput(&t, StartGate.id(), "FIRST");
            const seen = secondCall(&t, unknown_terminal_id);
            StartGate.release_shell.set(std.testing.io);
            try go.send();
            break :blk seen;
        }
        // The registry's start waits for the exit.
        try StartGate.waitFor(&StartGate.launched);
        try waitForTerminalOutput(&t, StartGate.id(), "FIRST");
        const seen = secondCall(&t, unknown_terminal_id);
        try go.send();
        // It returned, and the call has not indexed the terminal yet.
        try StartGate.waitFor(&StartGate.shell_held);
        second = secondCall(&t, unknown_terminal_id);
        StartGate.release_shell.set(std.testing.io);
        break :blk seen;
    };
    try StartGate.waitFor(&start.returned);
    try start.expectState("completed");
    const output = try start.field("output_delta") orelse return error.TestUnexpectedResult;
    defer t.alloc.free(output);
    try std.testing.expectEqualStrings("FIRSTSECOND", output);
    try expectIndexedOutcome(first);
    try std.testing.expect(!first.indexed);
    if (second) |late| {
        try expectIndexedOutcome(late);
        try std.testing.expect(!late.indexed);
    }
}

test "start in flight: a sync before the resident is registered opens no copy and the start survives" {
    var starter: testing_threads.Starter = .{};
    try caseBeforeResidentRegistered(plain_mode, &starter);
}

test "start in flight, steered: a sync before the resident is registered opens no copy and the start survives" {
    var starter: testing_threads.Starter = .{};
    try caseBeforeResidentRegistered(steered_mode, &starter);
}

test "a start in flight, plain or steered, joins inside the gate's wait when the sync cannot start" {
    // The failed sync must release the gate's holds, or each waits out its
    // bound, and must put the yield flag back, or a steered start waits out
    // its steer yield. So no hold ends at its bound, and a steered start's
    // wait ends on the yield flag.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    defer debug_trace.resetForTest();
    for ([_]StartMode{ plain_mode, steered_mode }) |mode| {
        const trace_path = try std.Io.Dir.path.join(alloc, &.{ dir, if (mode.steered) "steered.log" else "plain.log" });
        defer alloc.free(trace_path);
        debug_trace.resetForTest();
        try debug_trace.configureForTestWithScopes(alloc, trace_path, "shell");
        var starter: testing_threads.Starter = .{ .fail_at = 1 };
        try std.testing.expectError(error.SystemResources, caseBeforeResidentRegistered(mode, &starter));
        try std.testing.expectEqual(@as(u32, 0), StartGate.timeouts.load(.acquire));
        const trace = try readTraceForTest(alloc, trace_path);
        defer alloc.free(trace);
        try std.testing.expectEqual(mode.steered, std.mem.find(u8, trace, "tty wait yielded for steering session=") != null);
    }
}

test "start in flight: a sync before the slot is reserved finds nothing to inspect and succeeds" {
    try caseBeforeSlotReserved(plain_mode);
}

test "start in flight, steered: a sync before the slot is reserved finds nothing to inspect and succeeds" {
    try caseBeforeSlotReserved(steered_mode);
}

test "start in flight: a sync that names a forgotten terminal indexes it while another start waits to be reserved" {
    try caseNamesForgottenTerminal(plain_mode);
}

test "start in flight, steered: a sync that names a forgotten terminal indexes it while another start waits to be reserved" {
    try caseNamesForgottenTerminal(steered_mode);
}

test "start in flight: a sync during a start that waits for exit does not double its output" {
    try caseWideWindow(exit_wait_mode);
}

test "start in flight, steered: a sync during a start that waits for exit does not double its output" {
    try caseWideWindow(steered_mode);
}

/// The command of a terminal that prints a marker once it runs, then stays
/// idle. `exec` leaves no child behind.
const ready_idle_command = "printf READY; exec sleep 30";

const EarlyFailure = enum {
    /// The instance shuts down between the start and `registerTty`, so
    /// `registerTty` refuses with `RuntimeStopping`.
    register_fails,
    /// The user cancels the call while it waits for the command.
    wait_cancelled,
};

const RecordedShell = struct {
    pid: std.posix.pid_t,
    closed: bool,
};

/// The shell's pid and whether its lifecycle is closed, from the terminal's
/// durable record.
fn recordedShell(t: *TtySteeringCancelTest, session_id: []const u8) !RecordedShell {
    const name = try t.alloc.print("record-{s}.json", .{session_id});
    defer t.alloc.free(name);
    const path = try std.Io.Dir.path.join(t.alloc, &.{
        ".fx", "sessions", TtySteeringCancelTest.owner_session_id, "terminal", "state", name,
    });
    defer t.alloc.free(path);
    const bytes = try t.tmp.dir.readFileAlloc(std.testing.io, path, t.alloc, .limited(1024 * 1024));
    defer t.alloc.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, t.alloc, bytes, .{});
    defer parsed.deinit();
    const record = parsed.value.object;
    const pid_text = (record.get("pid") orelse return error.TestMissingPid).string;
    const lifecycle = (record.get("lifecycle") orelse return error.TestUnexpectedResult).string;
    return .{
        .pid = try testing_pid.parse(pid_text),
        .closed = std.mem.eql(u8, lifecycle, "closed"),
    };
}

fn processGone(pid: std.posix.pid_t) bool {
    std.posix.kill(pid, @fromBackingInt(@intCast(0))) catch |err| return err == error.ProcessNotFound;
    return false;
}

fn processGoneWithin(pid: std.posix.pid_t, timeout_ms: i64) bool {
    const deadline = io_mod.milliTimestamp() + timeout_ms;
    while (io_mod.milliTimestamp() < deadline) {
        if (processGone(pid)) return true;
        io_mod.sleep(10 * std.time.ns_per_ms);
    }
    return processGone(pid);
}

/// Waits until the terminal client runs a request, which here is the call's
/// own wait. The client moves a request from its queue to its active table in
/// two steps, and a cancel that lands between them finds the request in
/// neither, so a test that cancels a wait lets the wait start first.
fn waitForActiveRequest(t: *TtySteeringCancelTest) !void {
    const zio = io_mod.getIo();
    const deadline = io_mod.milliTimestamp() + StartGate.max_wait_ms;
    while (io_mod.milliTimestamp() < deadline) {
        t.client.mutex.lockUncancelable(zio);
        const active = t.client.active_count;
        t.client.mutex.unlock(zio);
        if (active != 0) return;
        io_mod.sleep(1 * std.time.ns_per_ms);
    }
    return error.TestStartGateTimedOut;
}

/// A steered tty `run` whose path after `start` returned fails at `failure`.
/// The call must return a failure, close the terminal, end the in-flight
/// mark and register nothing, so no hidden terminal and no process is left.
fn caseFailsAfterStart(failure: EarlyFailure) !void {
    if (comptime builtin.target.os.tag == .wasi) return;
    var t: TtySteeringCancelTest = undefined;
    try t.init();
    defer t.deinit();
    t.yield_flag.store(false, .release);
    var cancel_flag = std.atomic.Value(bool).init(false);
    t.cancel = &cancel_flag;
    StartGate.arm(null, false, true);
    defer StartGate.disarm();
    var start = StartCallTest{
        .t = &t,
        .command = ready_idle_command,
        .yield_ms = steered_mode.yield_ms,
        .steered = true,
    };
    defer start.deinit();
    const start_thread = try std.Thread.spawn(.{}, StartCallTest.callShell, .{&start});
    defer start_thread.join();
    defer StartGate.releaseAll();

    // The registry's start returned and the command runs; the call holds
    // before it waits for the command and indexes the terminal.
    try StartGate.waitFor(&StartGate.shell_held);
    const session_id = StartGate.id();
    try waitForTerminalOutput(&t, session_id, "READY");
    switch (failure) {
        .register_fails => {
            t.runtime.shutdown();
            t.yield_flag.store(true, .release);
        },
        .wait_cancelled => {},
    }
    StartGate.release_shell.set(std.testing.io);
    if (failure == .wait_cancelled) {
        try waitForActiveRequest(&t);
        cancel_flag.store(true, .seq_cst);
    }
    try StartGate.waitFor(&start.returned);

    // The call failed. A cancel may come back as the dispatcher's own error.
    errdefer std.debug.print("start result: {?s} failure: {?}\n", .{ start.body, start.failure });
    if (start.failure) |err| {
        try std.testing.expectEqual(EarlyFailure.wait_cancelled, failure);
        try std.testing.expectEqual(error.Cancelled, err);
    } else {
        const body = start.body orelse return error.TestUnexpectedResult;
        const code: []const u8 = switch (failure) {
            .register_fails => "RuntimeStopping",
            .wait_cancelled => "cancelled",
        };
        try std.testing.expect(std.mem.find(u8, body, code) != null);
    }
    // It left nothing behind: no registered terminal, no hidden one, no process.
    try std.testing.expect(t.runtime.stateFor(session_id) == null);
    const store = t.client.storeForTest() orelse return error.TestNoBackend;
    try std.testing.expect(!store.is_starting(session_id));
    const shell = try recordedShell(&t, session_id);
    try std.testing.expect(shell.closed);
    try std.testing.expect(processGoneWithin(shell.pid, 5_000));
}

test "start in flight: a steered run whose registerTty fails ends the mark and closes the terminal" {
    try caseFailsAfterStart(.register_fails);
}

test "start in flight: a steered run whose wait is cancelled ends the mark and closes the terminal" {
    try caseFailsAfterStart(.wait_cancelled);
}

test "a stop failure counts as busy only for a retryable capacity refusal" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { body: []const u8, busy: bool, code: []const u8 }{
        // A cloned terminal failure, as the client's admission refusal gives.
        .{ .body = "{\"failure\":{\"action\":\"signal\",\"code\":\"capacity_exceeded\",\"retryable\":true}}", .busy = true, .code = "capacity_exceeded" },
        // The host's own limit, which a retry does not lift.
        .{ .body = "{\"failure\":{\"action\":\"wait\",\"code\":\"capacity_exceeded\",\"retryable\":false}}", .busy = false, .code = "capacity_exceeded" },
        // A lost host session is retryable for a wait, but not busy.
        .{ .body = "{\"failure\":{\"action\":\"wait\",\"code\":\"session_lost\",\"retryable\":true}}", .busy = false, .code = "session_lost" },
        // A shell failure.
        .{ .body = "{\"error\":{\"tool\":\"shell\",\"code\":\"TerminalCapacityExceeded\",\"retryable\":true}}", .busy = true, .code = "TerminalCapacityExceeded" },
        .{ .body = "{\"error\":{\"tool\":\"shell\",\"code\":\"TerminalObservationFailed\",\"retryable\":false}}", .busy = false, .code = "TerminalObservationFailed" },
        .{ .body = "{\"error\":{\"tool\":\"shell\",\"code\":\"TerminalCapacityExceeded\",\"retryable\":\"true\"}}", .busy = false, .code = "TerminalCapacityExceeded" },
        // Bodies that are not a failure object.
        .{ .body = "not json", .busy = false, .code = "none" },
        .{ .body = "[true]", .busy = false, .code = "none" },
        .{ .body = "{\"retryable\":true}", .busy = false, .code = "none" },
        .{ .body = "{\"error\":{\"retryable\":true}}", .busy = false, .code = "none" },
    };
    for (cases) |case| {
        const body = try alloc.dupe(u8, case.body);
        const result: tool_dispatch.ToolResult = .{ .failure = body };
        defer result.deinit(alloc);
        var code_buffer: [64]u8 = undefined;
        const failure = try stopFailure(alloc, result, &code_buffer);
        std.testing.expectEqual(case.busy, failure.busy) catch |err| {
            std.debug.print("body: {s}\n", .{case.body});
            return err;
        };
        try std.testing.expectEqualStrings(case.code, failure.code);
    }
    const success: tool_dispatch.ToolResult = .{ .success = try alloc.dupe(u8, "{\"retryable\":true}") };
    defer success.deinit(alloc);
    var code_buffer: [64]u8 = undefined;
    try std.testing.expect(!(try stopFailure(alloc, success, &code_buffer)).busy);
}

test "stopFailure returns OutOfMemory instead of none on parse OOM" {
    const alloc = testing_allocator.no_resize;
    const body = try alloc.dupe(u8, "{\"error\":{\"code\":\"TerminalCapacityExceeded\",\"retryable\":true}}");
    const result: tool_dispatch.ToolResult = .{ .failure = body };
    defer result.deinit(alloc);
    var code_buffer: [64]u8 = undefined;
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, stopFailure(failing.allocator(), result, &code_buffer));
    try std.testing.expect(failing.has_induced_failure);
}

test "a turn cancel stops a steered tty command while the terminal client is full" {
    if (comptime builtin.target.os.tag == .wasi) return;
    var t: TtySteeringCancelTest = undefined;
    try t.init();
    defer t.deinit();

    const steered = try t.startSteeredTty("sleep 30", 5);
    defer t.alloc.free(steered);

    // Other agents hold every request slot of the terminal client.
    var fillers: [64]terminal_contracts.CorrelationId = undefined;
    const filled = try t.fill(steered, &fillers);
    try std.testing.expect(filled > 0);
    {
        var authority = try reloadTerminalAuthority(t.context(), steered);
        defer authority.deinit();
        var refused = try terminal_action_executor.execute(.{
            .alloc = t.alloc,
            .lifecycle_allocator = t.alloc,
            .runtime = &t.client,
        }, .{ .screen = .{ .session_id = steered, .authority = authority.view() } });
        defer refused.deinit(t.alloc);
        switch (refused.view()) {
            .failure => |failure| try std.testing.expect(failure.retryable),
            .success => return error.TestUnexpectedResult,
        }
    }

    // Free the slots after the first stop is refused, then let the retry run
    // and end the command.
    const io = io_mod.getIo();
    BusyRefusalGate.arm(true);
    defer BusyRefusalGate.disarm();
    var releaser: std.Io.Group = .init;
    releaser.concurrent(io, TtySteeringCancelTest.releaseAfterRefusal, .{ &t, fillers[0..filled] }) catch {
        t.release(fillers[0..filled]);
        return error.SkipZigTest;
    };
    // The release task borrows `t` and its fillers: a test that fails before
    // the await disarms the gate and leaves nothing running against them.
    errdefer {
        BusyRefusalGate.disarm();
        releaser.await(io) catch {};
    }
    try stopDetachedForTurn(t.context(), 5, false);
    // The stops run in the background; a close's shutdown awaits them.
    t.runtime.shutdown();
    BusyRefusalGate.disarm();
    releaser.await(io) catch {};
    // A stopped command is either marked stopped or already gone.
    if (t.runtime.stateFor(steered)) |state| try std.testing.expect(state != .running);
}

test "shell delivery advances only after result commit" {
    if (comptime @import("builtin").target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var runtime = managed_execution.Runtime.init(alloc);
    defer runtime.deinit();
    const command_ctx = command_admission.CommandContext{
        .command = "printf commit-token",
        .resolved_cwd = "/tmp",
        .target_os = @import("builtin").target.os.tag,
        .environment = .legacy,
    };
    var prepared = try runtime.startCaptured(alloc, .{
        .execution_id = "delivery-commit",
        .command = command_ctx.command,
        .cwd = command_ctx.resolved_cwd,
        .environment = command_ctx.environment,
        .authority = .{ .shell_allowed = .{
            .fingerprint = .init(command_ctx),
            .source = .yolo,
        } },
        .max_output_bytes = 4096,
        .timeout_ms = 2000,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
    });
    defer prepared.deinit(alloc);
    var commit_token: ?result_commit.Token = null;
    var result = try finishPrepared(
        .{
            .allocator = alloc,
            .result_commit_sink = &commit_token,
        },
        &runtime,
        &prepared,
        .command,
    );
    defer result.deinit(alloc);
    try std.testing.expect(commit_token != null);
    try std.testing.expectError(
        error.ExecutionBusy,
        runtime.wait(alloc, "delivery-commit", 0, null),
    );
    commit_token.?.cancel();
    var replayed = try runtime.wait(alloc, "delivery-commit", 2000, null);
    defer replayed.deinit(alloc);
    try std.testing.expect(std.mem.find(
        u8,
        replayed.snapshot.output_delta,
        "commit-token",
    ) != null);
    try runtime.commitDelivery(
        replayed.snapshot.execution_id,
        replayed.reservation_id,
    );
}

fn timedOutSnapshotCapture(_: shell_snapshot.CaptureRequest) shell_snapshot.CaptureOutcome {
    return .{ .failed = .timed_out };
}

test "shell run result carries a snapshot fallback notice once" {
    const alloc = std.testing.allocator;
    shell_snapshot.resetProcessOwnerForTest(timedOutSnapshotCapture);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    try std.testing.expect((try shell_snapshot.processOwner().acquire("/bin/zsh", "/tmp", .{})) == .full_startup);
    var runtime = managed_execution.Runtime.init(alloc);
    defer runtime.deinit();
    var p1 = try runtime.registerTty(alloc, .{ .execution_id = "shell-n1", .command = "true", .state = .{ .completed = .{ .exit_code = 0 } }, .max_output_bytes = 4096, .published_running = false });
    defer p1.deinit(alloc);
    const first = try finishPreparedWith(.{ .allocator = alloc }, &runtime, &p1, .run, null);
    defer first.deinit(alloc);
    try std.testing.expect(std.mem.startsWith(u8, first.success, "state=completed "));
    try std.testing.expect(std.mem.find(u8, first.success, "\nnotice: ") != null);
    try std.testing.expect(std.mem.find(u8, first.success, "did not finish within 10 s") != null);

    var p2 = try runtime.registerTty(alloc, .{ .execution_id = "shell-n2", .command = "true", .state = .{ .completed = .{ .exit_code = 0 } }, .max_output_bytes = 4096, .published_running = false });
    defer p2.deinit(alloc);
    const second = try finishPreparedWith(.{ .allocator = alloc }, &runtime, &p2, .run, null);
    defer second.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, second.success, "\nnotice: ") == null);
}

test "a reason line is the notice of a shell result, once" {
    const alloc = std.testing.allocator;
    const line = "fx: ran on local because of your rule for echo*";
    const body = (try formatSnapshotWithLimitTracked(alloc, testReplaySnapshot(.{ .completed = .{ .exit_code = 0 } }, "hi\n", false, false, null), .{ .notices = &.{line} }, tool_result_limits.default_max_tool_result_bytes)).body;
    defer alloc.free(body);
    try std.testing.expectEqualStrings("state=completed exit_code=0\nnotice: " ++ line ++ "\noutput:\nhi\n", body);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, "\nnotice: "));
}

test "a host timeout line is the notice of its result, once, after the reason line" {
    const alloc = std.testing.allocator;
    const reason = "fx: ran on remote because of your rule for make*";
    const timeout = "fx: timed out after 1000 ms";
    var snap = testReplaySnapshot(.{ .stopped = null }, "", false, false, null);
    snap.error_name = @constCast("TimeoutExpired");
    const body = (try formatSnapshotWithLimitTracked(alloc, snap, .{ .notices = &.{ reason, timeout } }, tool_result_limits.default_max_tool_result_bytes)).body;
    defer alloc.free(body);
    try std.testing.expectEqualStrings("state=stopped error=TimeoutExpired\nnotice: " ++ reason ++ "\nnotice: " ++ timeout, body);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, body, "\nnotice: "));
}

test "joinedNotice keeps the present lines in order and gives nothing when none is present" {
    const alloc = std.testing.allocator;
    const all = (try text_utils.shell_result.joinNotices(alloc, "notice: snapshot notice\nnotice: fx: ran on local because of your rule for echo*\nnotice: fx: timed out after 1000 ms", "")).?;
    defer alloc.free(all);
    try std.testing.expectEqualStrings("snapshot notice\nfx: ran on local because of your rule for echo*\nfx: timed out after 1000 ms", all);
    const reason_only = (try text_utils.shell_result.joinNotices(alloc, "notice: fx: ran isolated because of your folder rule for /w", "")).?;
    defer alloc.free(reason_only);
    try std.testing.expectEqualStrings("fx: ran isolated because of your folder rule for /w", reason_only);
    try std.testing.expect((try text_utils.shell_result.joinNotices(alloc, "", "")) == null);
}

test "a pending process notice and a reason line share one notice, process first" {
    const alloc = std.testing.allocator;
    shell_snapshot.resetProcessOwnerForTest(timedOutSnapshotCapture);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    try std.testing.expect((try shell_snapshot.processOwner().acquire("/bin/zsh", "/tmp", .{})) == .full_startup);
    const line = "fx: ran on local because of your rule for echo*";
    var runtime = managed_execution.Runtime.init(alloc);
    defer runtime.deinit();
    var p = try runtime.registerTty(alloc, .{ .execution_id = "shell-n3", .command = "true", .state = .{ .completed = .{ .exit_code = 0 } }, .max_output_bytes = 4096, .published_running = false });
    defer p.deinit(alloc);
    const result = try finishPreparedWith(.{ .allocator = alloc }, &runtime, &p, .run, line);
    defer result.deinit(alloc);
    const parsed = text_utils.shell_result.parse(result.success).?;
    const notice = (try text_utils.shell_result.joinNotices(alloc, parsed.prose, "")).?;
    defer alloc.free(notice);
    try std.testing.expect(std.mem.endsWith(u8, notice, "\n" ++ line));
    const process = notice[0 .. notice.len - line.len - 1];
    try std.testing.expect(std.mem.find(u8, process, "did not finish within 10 s") != null);
}

test "a turn cancel gives up a steered tty stop the full terminal client keeps refusing" {
    if (comptime builtin.target.os.tag == .wasi) return;
    var t: TtySteeringCancelTest = undefined;
    try t.init();
    defer t.deinit();

    const trace_path = try t.startTrace();
    defer t.alloc.free(trace_path);
    defer debug_trace.resetForTest();

    const steered = try t.startSteeredTty("sleep 30", 5);
    defer t.alloc.free(steered);
    var fillers: [64]terminal_contracts.CorrelationId = undefined;
    const filled = try t.fill(steered, &fillers);
    defer t.release(fillers[0..filled]);

    // The client stays full, so the graceful and the forced stop each run
    // `max_busy_terminal_attempts` times and give up, and the command still
    // runs. The waits between the runs add up to about 3.1 s.
    const started_ms = io_mod.milliTimestamp();
    try stopDetachedForTurn(t.context(), 5, false);
    // The stops run in the background; a close's shutdown awaits them, and
    // does not cut the retries short.
    t.runtime.shutdown();
    const took_ms = io_mod.milliTimestamp() - started_ms;
    try std.testing.expect(took_ms >= 2 * 1_550);
    try std.testing.expectEqual(managed_execution.SnapshotState.running, t.runtime.stateFor(steered).?);

    // The graceful stop's give-up drops nothing, since the forced stop runs
    // next. Only the forced stop's give-up leaves the command running.
    const trace = try readTraceForTest(t.alloc, trace_path);
    defer t.alloc.free(trace);
    const graceful = try traceLineWith(trace, "steering-detached command stop gave up session_id=", " force=false attempts=6 reason=terminal_busy");
    try std.testing.expect(std.mem.find(u8, graceful, "dropped=") == null);
    const forced = try traceLineWith(trace, "steering-detached command stop gave up session_id=", " force=true attempts=6 reason=terminal_busy");
    try std.testing.expect(std.mem.find(u8, forced, "dropped=") == null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "dropped=background_command_stop"));
    _ = try traceLineWith(trace, "steering-detached command stop failed session_id=", " err=terminal_busy dropped=background_command_stop");
}

test "a turn-end lease release runs again while the terminal client is full" {
    if (comptime builtin.target.os.tag == .wasi) return;
    var t: TtySteeringCancelTest = undefined;
    try t.init();
    defer t.deinit();

    const steered = try t.startSteeredTty("sleep 30", 5);
    defer t.alloc.free(steered);
    var fillers: [64]terminal_contracts.CorrelationId = undefined;
    const filled = try t.fill(steered, &fillers);

    // Free the slots after the release's first run is refused, then let it run
    // again.
    const io = io_mod.getIo();
    BusyRefusalGate.arm(true);
    defer BusyRefusalGate.disarm();
    var releaser: std.Io.Group = .init;
    releaser.concurrent(io, TtySteeringCancelTest.releaseAfterRefusal, .{ &t, fillers[0..filled] }) catch {
        t.release(fillers[0..filled]);
        return error.SkipZigTest;
    };
    const result = releaseAgentWriteLease(t.context(), steered);
    BusyRefusalGate.disarm();
    releaser.await(io) catch {};
    try result;

    // With the client still full at the end, the release gives up.
    const refilled = try t.fill(steered, &fillers);
    defer t.release(fillers[0..refilled]);
    try std.testing.expectError(error.TerminalLeaseCleanupFailed, releaseAgentWriteLease(t.context(), steered));
}

test "waitTtyExitOrYield stays running when mail or tool yield flag clears between cancel and completion" {
    if (comptime builtin.target.os.tag == .wasi or builtin.single_threaded) return;
    var t: TtySteeringCancelTest = undefined;
    try t.init();
    defer t.deinit();

    const session_id = try t.startSteeredTty("sleep 30", 5);
    defer t.alloc.free(session_id);

    const Hook = struct {
        var vtable: std.Io.VTable = undefined;
        var waiter_tid: ?std.Thread.Id = null;
        var mail_ptr: ?*std.atomic.Value(i64) = null;
        var flag_ptr: ?*std.atomic.Value(bool) = null;
        var cleared: std.atomic.Value(bool) = .init(false);

        fn onPoll(_: ?*anyopaque, _: std.Io.Timeout) std.Io.Cancelable!void {
            if (waiter_tid) |tid| if (std.Thread.getCurrentId() == tid and !cleared.swap(true, .seq_cst)) {
                if (mail_ptr) |m| m.store(0, .seq_cst);
                if (flag_ptr) |f| f.store(false, .seq_cst);
            };
            std.Thread.yield() catch {};
        }
    };

    for ([_]bool{ true, false }) |use_mail| {
        var cancel = std.atomic.Value(bool).init(false);
        var mail_since = std.atomic.Value(i64).init(if (use_mail) 1 else 0);
        var yield_flag = std.atomic.Value(bool).init(!use_mail);
        var ctx = t.context();
        ctx.cancel_flag = &cancel;
        ctx.mail_yield_since_ms = &mail_since;
        ctx.tool_yield_flag = &yield_flag;
        ctx.steer_yield_immediate = true;

        const base = io_mod.getIo();
        Hook.vtable = base.vtable.*;
        Hook.vtable.sleep = Hook.onPoll;
        Hook.waiter_tid = std.Thread.getCurrentId();
        Hook.mail_ptr = &mail_since;
        Hook.flag_ptr = &yield_flag;
        Hook.cleared.store(false, .seq_cst);
        const prev = io_mod.replaceIoForTest(.{ .userdata = base.userdata, .vtable = &Hook.vtable });
        const outcome = waitTtyExitOrYield(ctx, session_id, 30_000);
        io_mod.restoreIoForTest(prev);

        try std.testing.expect(Hook.cleared.load(.seq_cst));
        try std.testing.expectEqual(@as(i64, 0), mail_since.load(.seq_cst));
        try std.testing.expect(!yield_flag.load(.seq_cst));
        switch (try outcome) {
            .state => |state| try std.testing.expectEqual(managed_execution.SnapshotState.running, state),
            .failure => |res| {
                defer res.deinit(t.alloc);
                std.debug.print("unexpected failure (use_mail={}): {s}\n", .{ use_mail, switch (res) {
                    .failure, .success => |b| b,
                    .rich => |r| r.text,
                } });
                return error.TestUnexpectedResult;
            },
        }
    }

    var authority = try reloadTerminalAuthority(t.context(), session_id);
    defer authority.deinit();
    var inspected = try terminal_action_executor.execute(.{
        .alloc = t.alloc,
        .lifecycle_allocator = t.alloc,
        .runtime = &t.client,
    }, .{ .inspect = .{ .session_id = session_id, .authority = authority.view() } });
    defer inspected.deinit(t.alloc);
    try std.testing.expect(inspected.view().success.inspect.session.lifecycle == .running);
}

test "an unpublished tty close runs again while the terminal client is full" {
    if (comptime builtin.target.os.tag == .wasi) return;
    var t: TtySteeringCancelTest = undefined;
    try t.init();
    defer t.deinit();

    const command = try t.startSteeredTty("sleep 30", 5);
    defer t.alloc.free(command);
    var fillers: [64]terminal_contracts.CorrelationId = undefined;
    const filled = try t.fill(command, &fillers);

    // Free the slots after the close's first run is refused, then let it run
    // again and end the terminal.
    const io = io_mod.getIo();
    BusyRefusalGate.arm(true);
    defer BusyRefusalGate.disarm();
    var releaser: std.Io.Group = .init;
    releaser.concurrent(io, TtySteeringCancelTest.releaseAfterRefusal, .{ &t, fillers[0..filled] }) catch {
        t.release(fillers[0..filled]);
        return error.SkipZigTest;
    };
    closeTtyBestEffort(t.context(), command);
    BusyRefusalGate.disarm();
    releaser.await(io) catch {};

    // A closed terminal's authority is revoked; a running one still loads.
    var authority = reloadTerminalAuthority(t.context(), command) catch |err| {
        try std.testing.expectEqual(error.AuthorityRevoked, err);
        return;
    };
    defer authority.deinit();
    var inspected = try terminal_action_executor.execute(.{
        .alloc = t.alloc,
        .lifecycle_allocator = t.alloc,
        .runtime = &t.client,
    }, .{ .inspect = .{ .session_id = command, .authority = authority.view() } });
    defer inspected.deinit(t.alloc);
    switch (inspected.view()) {
        .failure => |failure| try std.testing.expectEqual(terminal_contracts.StructuredErrorCode.session_not_found, failure.code),
        .success => |success| switch (success) {
            .inspect => |value| try std.testing.expect(value.session.lifecycle != .running),
            else => return error.TestUnexpectedResult,
        },
    }
}

test "process exit during a busy-client retry ends the steered stop at once and logs it dropped" {
    if (comptime builtin.target.os.tag == .wasi or builtin.single_threaded) return;
    var t: TtySteeringCancelTest = undefined;
    try t.init();
    defer t.deinit();
    const trace_path = try t.startTrace();
    defer t.alloc.free(trace_path);
    defer debug_trace.resetForTest();

    const steered = try t.startSteeredTty("sleep 30", 5);
    defer t.alloc.free(steered);
    var fillers: [64]terminal_contracts.CorrelationId = undefined;
    const filled = try t.fill(steered, &fillers);
    defer t.release(fillers[0..filled]);

    // Wait for the stop's first run to be refused and enter retry backoff
    // before triggering process exit.
    BusyRefusalGate.arm(false);
    defer BusyRefusalGate.disarm();
    try stopDetachedForTurn(t.context(), 5, false);
    try std.testing.expect(testing_event.setInTime(&test_busy_refused));

    // Exit ends the waits at once, and the stop logs what it dropped.
    const sleeps_before = test_busy_sleeps_after_exit.load(.monotonic);
    t.runtime.terminateForProcessExit();
    try expectExitEndedBusyWait(sleeps_before);
    const trace = try readTraceForTest(t.alloc, trace_path);
    defer t.alloc.free(trace);
    _ = try traceLineWith(trace, "steering-detached command stop refused session_id=", " reason=terminal_busy");
    _ = try traceLineWith(trace, "steering-detached command stop gave up session_id=", " reason=runtime_stopping");
    _ = try traceLineWith(trace, "steering-detached command stop failed session_id=", " err=runtime_stopping dropped=background_command_stop");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "dropped=background_command_stop"));
}

test "capability parallel tty stops of one subagent turn do not leak file descriptors" {
    const os_tag = builtin.target.os.tag;
    if (comptime builtin.single_threaded or (os_tag != .linux and os_tag != .macos)) return error.SkipZigTest;

    const Helper = struct {
        fn countOpenFdsUnder(root_path: []const u8) !usize {
            const fd_dir_path = comptime switch (os_tag) {
                .linux => "/proc/self/fd",
                .macos => "/dev/fd",
                else => unreachable,
            };
            const io = io_mod.getIo();
            var dir = try std.Io.Dir.openDirAbsolute(io, fd_dir_path, .{ .iterate = true });
            defer dir.close(io);
            var total: usize = 0;
            var it = dir.iterate();
            while (try it.next(io)) |entry| {
                const fd = std.fmt.parseInt(std.posix.fd_t, entry.name, 10) catch continue;
                if (fd == dir.handle) continue;
                var path_buf: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
                const resolved: []const u8 = comptime_blk: switch (os_tag) {
                    .macos => {
                        if (std.c.fcntl(fd, @as(c_int, 50), @intFromPtr(&path_buf)) == -1) continue;
                        break :comptime_blk std.mem.sliceTo(&path_buf, 0);
                    },
                    .linux => {
                        const len = dir.readLink(io, entry.name, path_buf[0..]) catch continue;
                        const raw = path_buf[0..len];
                        const deleted = " (deleted)";
                        break :comptime_blk if (std.mem.endsWith(u8, raw, deleted)) raw[0 .. raw.len - deleted.len] else raw;
                    },
                    else => unreachable,
                };
                if (std.mem.eql(u8, resolved, root_path) or
                    (resolved.len > root_path.len and std.mem.startsWith(u8, resolved, root_path) and resolved[root_path.len] == '/'))
                {
                    total += 1;
                }
            }
            return total;
        }

        fn stopSteeredBatch(alloc: Allocator, iter: usize, session_count: usize) !void {
            var memory = session_child_store.MemoryBlobsForTesting.init(alloc);
            defer memory.deinit();

            var t: TtySteeringCancelTest = undefined;
            try t.init();
            var torn_down = false;
            errdefer if (!torn_down) t.deinit();

            // Use a v2 blob-backed capability so detached stops share a fresh
            // duplicate with cold terminal directory slots.
            const terminal_path = try std.Io.Dir.path.join(
                alloc,
                &.{ t.home, ".fx", "terminal", TtySteeringCancelTest.owner_session_id },
            );
            defer alloc.free(terminal_path);
            const v2_cap = try session_child_store.SessionChildCapability.initBlobs(
                alloc,
                memory.blobs(),
                terminal_path,
                .writable,
            );
            t.capability.deinit();
            t.capability = v2_cap;
            try t.tmp.dir.deleteDir(io_mod.getIo(), ".fx/sessions/" ++ TtySteeringCancelTest.owner_session_id);
            try std.testing.expectEqual(@as(usize, 0), try countOpenFdsUnder(terminal_path));

            var ids: [2][]u8 = undefined;
            var started: usize = 0;
            defer for (ids[0..started]) |id| alloc.free(id);
            while (started < session_count) : (started += 1) {
                ids[started] = try t.startSteeredTty("sleep 30", 5);
            }

            try stopDetachedForTurn(t.context(), 5, true);
            t.runtime.shutdown();
            for (ids[0..started]) |id| {
                if (t.runtime.stateFor(id)) |state| try std.testing.expect(state != .running);
            }
            // Confirm the path filter observes the owner capability's live fds.
            try std.testing.expect((try countOpenFdsUnder(terminal_path)) > 0);

            // Inspect backend_drained before client.deinit() resets it, and
            // count remaining fds before tmp.cleanup() removes the directory.
            t.client.closeOwnedTerminals();
            t.client.joinExitDrainForTest(10_000);
            const drained = t.client.backend_drained;
            t.client.deinit();
            t.runtime.deinit();
            t.capability.deinit();
            torn_down = true;
            defer {
                t.alloc.free(t.home);
                t.tmp.cleanup();
            }
            try std.testing.expect(drained);
            const leaked_fds = try countOpenFdsUnder(terminal_path);
            if (leaked_fds != 0) {
                std.debug.print(
                    "capability parallel tty stop leaked fds at iter={d} sessions={d}: leaked={d}\n",
                    .{ iter, session_count, leaked_fds },
                );
                try std.testing.expectEqual(@as(usize, 0), leaked_fds);
            }
        }
    };

    const alloc = std.testing.allocator;
    // Prime one-time runtime state with a single-session stop (no concurrency).
    try Helper.stopSteeredBatch(alloc, 0, 1);

    for (0..8) |iter| {
        try Helper.stopSteeredBatch(alloc, iter, 2);
    }
}

/// Fails unless the retry wait that process exit interrupted ended at its
/// next exit check: at most one of its sleeps began after exit began. A wait
/// that ran on to its end would begin one every `busy_wait_exit_check_ms`.
fn expectExitEndedBusyWait(sleeps_before: usize) !void {
    try std.testing.expect(test_busy_sleeps_after_exit.load(.monotonic) - sleeps_before <= 1);
}

/// Flushes the trace and returns the file at `trace_path`, which the caller
/// frees.
fn readTraceForTest(alloc: Allocator, trace_path: []const u8) ![]u8 {
    debug_trace.shutdown();
    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &trace_file, 1 << 20);
}

/// The first line of `trace` that holds `start` and, after it, `rest`.
fn traceLineWith(trace: []const u8, start: []const u8, rest: []const u8) ![]const u8 {
    var lines = std.mem.splitScalar(u8, trace, '\n');
    while (lines.next()) |line| {
        const at = std.mem.find(u8, line, start) orelse continue;
        if (std.mem.find(u8, line[at..], rest) != null) return line;
    }
    std.debug.print("no trace line with {s}...{s} in:\n{s}\n", .{ start, rest, trace });
    return error.TestUnexpectedResult;
}

test "a request the busy client refuses runs at most six times with doubling waits" {
    const expected = [_]?u64{ 50, 100, 200, 400, 800, null };
    for (expected, 1..) |delay_ms, attempt| {
        try std.testing.expectEqual(delay_ms, busyRetryDelayMs(attempt));
    }
}

/// Runs `releaseAgentWriteLease` and keeps its result, for a test task.
fn releaseLeaseForTest(ctx: tool_dispatch.DispatchContext, session_id: []const u8, result: *anyerror!void) void {
    result.* = releaseAgentWriteLease(ctx, session_id);
}

test "process exit during a busy-client retry of the lease release ends it at once and logs it dropped" {
    if (comptime builtin.target.os.tag == .wasi or builtin.single_threaded) return;
    var t: TtySteeringCancelTest = undefined;
    try t.init();
    defer t.deinit();
    const trace_path = try t.startTrace();
    defer t.alloc.free(trace_path);
    defer debug_trace.resetForTest();

    const command = try t.startSteeredTty("sleep 30", 5);
    defer t.alloc.free(command);
    var fillers: [64]terminal_contracts.CorrelationId = undefined;
    const filled = try t.fill(command, &fillers);
    defer t.release(fillers[0..filled]);

    // Wait for the release's first run to be refused and enter retry backoff
    // before triggering process exit.
    BusyRefusalGate.arm(false);
    defer BusyRefusalGate.disarm();
    const io = io_mod.getIo();
    var task: std.Io.Group = .init;
    var result: anyerror!void = {};
    task.concurrent(io, releaseLeaseForTest, .{ t.context(), command, &result }) catch return error.SkipZigTest;
    {
        errdefer {
            t.runtime.terminateForProcessExit();
            task.await(io) catch {};
        }
        try std.testing.expect(testing_event.setInTime(&test_busy_refused));
    }

    const sleeps_before = test_busy_sleeps_after_exit.load(.monotonic);
    t.runtime.terminateForProcessExit();
    task.await(io) catch {};
    try expectExitEndedBusyWait(sleeps_before);
    try std.testing.expectError(error.TerminalLeaseCleanupFailed, result);
    const trace = try readTraceForTest(t.alloc, trace_path);
    defer t.alloc.free(trace);
    _ = try traceLineWith(trace, "terminal lease release refused session_id=", " reason=terminal_busy");
    _ = try traceLineWith(trace, "terminal lease release gave up session_id=", " reason=runtime_stopping dropped=agent_write_lease_release");
}

test "process exit during a busy-client retry of the unpublished tty close ends it at once and logs it dropped" {
    if (comptime builtin.target.os.tag == .wasi or builtin.single_threaded) return;
    var t: TtySteeringCancelTest = undefined;
    try t.init();
    defer t.deinit();
    const trace_path = try t.startTrace();
    defer t.alloc.free(trace_path);
    defer debug_trace.resetForTest();

    const command = try t.startSteeredTty("sleep 30", 5);
    defer t.alloc.free(command);
    var fillers: [64]terminal_contracts.CorrelationId = undefined;
    const filled = try t.fill(command, &fillers);
    defer t.release(fillers[0..filled]);

    // Wait for the close's first run to be refused and enter retry backoff
    // before triggering process exit.
    BusyRefusalGate.arm(false);
    defer BusyRefusalGate.disarm();
    const io = io_mod.getIo();
    var task: std.Io.Group = .init;
    task.concurrent(io, closeTtyBestEffort, .{ t.context(), command }) catch return error.SkipZigTest;
    {
        errdefer {
            t.runtime.terminateForProcessExit();
            task.await(io) catch {};
        }
        try std.testing.expect(testing_event.setInTime(&test_busy_refused));
    }

    const sleeps_before = test_busy_sleeps_after_exit.load(.monotonic);
    t.runtime.terminateForProcessExit();
    task.await(io) catch {};
    try expectExitEndedBusyWait(sleeps_before);
    const trace = try readTraceForTest(t.alloc, trace_path);
    defer t.alloc.free(trace);
    _ = try traceLineWith(trace, "unpublished TTY cleanup refused session_id=", " reason=terminal_busy");
    _ = try traceLineWith(trace, "unpublished TTY cleanup gave up session_id=", " reason=runtime_stopping dropped=unpublished_tty_close");
}

test "captured shell run exports the chat and the agent of its call, not the session that owns its terminals" {
    if (comptime builtin.target.os.tag == .wasi or builtin.target.os.tag == .windows) return;
    const alloc = std.testing.allocator;
    var runtime = managed_execution.Runtime.init(alloc);
    defer runtime.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);

    const command = "printf 'ids=%s/%s' \"${FX_SESSION_ID-unset}\" \"${FX_AGENT-unset}\"";
    const env = try commandEnvironment(alloc, .{ .allocator = alloc }, .clean);
    defer switch (env) {
        .clean => |path| alloc.free(path),
        .user => |path| alloc.free(path),
        .legacy, .workspace_clean => {},
    };
    const authority = command_admission.CommandExecutionAuthority{ .shell_allowed = .{
        .fingerprint = .init(.{
            .command = command,
            .resolved_cwd = cwd,
            .target_os = builtin.target.os.tag,
            .environment = env,
        }),
        .source = .yolo,
    } };

    var with_session = try callRun(.{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .workspace_root = cwd,
        .managed_executions = &runtime,
        .execution_authority = .{ .run_command = authority },
        .terminal_owner_session_id = "subagent-session-42",
        .program_identity = .{ .session_id = "chat-42", .agent = "reviewer/helper" },
        .max_command_output_bytes = 4096,
    }, .{
        .action = .run,
        .command = command,
        .profile = .clean,
    }, null);
    defer with_session.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, with_session.success, "ids=chat-42/reviewer/helper") != null);

    var without_session = try callRun(.{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .workspace_root = cwd,
        .managed_executions = &runtime,
        .execution_authority = .{ .run_command = authority },
        .terminal_owner_session_id = "subagent-session-42",
        .max_command_output_bytes = 4096,
    }, .{
        .action = .run,
        .command = command,
        .profile = .clean,
    }, null);
    defer without_session.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, without_session.success, "ids=unset/unset") != null);
}

const shell_action_repair_buffer_bytes: usize = 512;

fn fuzzShellActionRepair(_: void, smith: *std.testing.Smith) !void {
    var buffer: [shell_action_repair_buffer_bytes]u8 = undefined;
    const raw = buffer[0..smith.slice(&buffer)];
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const raw_corr = try requestCorrectionFor(arena, arena, raw, false, false);
    try std.testing.expect(std.unicode.utf8ValidateSlice(raw_corr));
    if (!std.unicode.utf8ValidateSlice(raw)) return;
    var encoded: std.Io.Writer.Allocating = .init(arena);
    try encoded.writer.writeAll("{\"action\":");
    try text_utils.writeJsonCompact(raw, &encoded.writer);
    try encoded.writer.writeByte('}');
    var parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, encoded.written(), .{});
    const cls = classifyAction(.{ .string = raw });
    const repaired = try repairCommandInAction(null, arena, &parsed.object) != null;
    try std.testing.expectEqual(cls == .command_line, repaired);
    if (cls == .valid) return;
    if (repaired) {
        try std.testing.expectEqualStrings("run", parsed.object.get("action").?.string);
        try std.testing.expectEqualStrings(raw, parsed.object.get("command").?.string);
        try std.testing.expect(std.mem.findScalar(u8, raw, 0) == null);
    }
    const corr = try requestCorrectionFor(arena, arena, encoded.written(), false, false);
    try std.testing.expect(std.unicode.utf8ValidateSlice(corr) and corr.len <= 1024);
    const err = (try std.json.parseFromSliceLeaky(std.json.Value, arena, corr, .{})).object.get("error").?.object;
    try std.testing.expectEqualStrings("invalid_shell_request", err.get("code").?.string);
    try std.testing.expect(!err.get("executed").?.bool and err.get("retry_with") == null);
    const problems = err.get("problems").?.array.items;
    try std.testing.expect(problems.len == 1 and text_utils.isTerminalSafe(problems[0].string));
}

test "shell action repair and rejection stay safe, bounded, and consistent on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzShellActionRepair, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",                                  "run",                    "runn",        "run>out", "run\n\">",          "interact<arg_key>a",
            "echo \xef\xbd\x9cDSML\xef\xbd\x9c", "echo \x1b[31m<arg_key>", "echo \x00ok", "ls -la",  "run_in_background", "run<arg_key>run_in_background",
            "echo hi run_in_background",
        }) ++ @import("fuzz_corpus").shell_action_repair.*),
    });
}

const ShellCwdFixture = struct {
    tmp: std.testing.TmpDir,
    workspace: []u8,
    locked_000: []u8,
    locked_444: []u8,
    exec_only: []u8,
    enforce_modes: bool,

    fn init(alloc: Allocator) !ShellCwdFixture {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "valid");
        try tmp.dir.createDirPath(io, "exec_only");
        try tmp.dir.createDirPath(io, "locked_000");
        try tmp.dir.createDirPath(io, "locked_444");
        var plain = try tmp.dir.createFile(io, "plain", .{});
        plain.close(io);
        try tmp.dir.symLink(io, "valid", "link_dir", .{ .is_directory = true });
        try tmp.dir.symLink(io, "plain", "link_file", .{});
        try tmp.dir.symLink(io, "absent", "link_dangling", .{});
        try tmp.dir.symLink(io, "loop", "loop", .{});

        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        errdefer alloc.free(workspace);
        const locked_000 = try std.Io.Dir.path.join(alloc, &.{ workspace, "locked_000" });
        errdefer alloc.free(locked_000);
        const locked_444 = try std.Io.Dir.path.join(alloc, &.{ workspace, "locked_444" });
        errdefer alloc.free(locked_444);
        const exec_only = try std.Io.Dir.path.join(alloc, &.{ workspace, "exec_only" });
        errdefer alloc.free(exec_only);

        var enforce_modes = false;
        if (comptime builtin.target.os.tag != .windows and !host_target.is_wasm) {
            try std.Io.Dir.cwd().setFilePermissions(io, locked_000, std.Io.File.Permissions.fromMode(0o000), .{});
            errdefer restoreFixtureDirMode(locked_000);
            try std.Io.Dir.cwd().setFilePermissions(io, locked_444, std.Io.File.Permissions.fromMode(0o444), .{});
            errdefer restoreFixtureDirMode(locked_444);
            try std.Io.Dir.cwd().setFilePermissions(io, exec_only, std.Io.File.Permissions.fromMode(0o111), .{});
            errdefer restoreFixtureDirMode(exec_only);
            enforce_modes = if (std.Io.Dir.accessAbsolute(io, locked_000, .{ .execute = true })) |_| false else |_| true;
        }
        return .{
            .tmp = tmp,
            .workspace = workspace,
            .locked_000 = locked_000,
            .locked_444 = locked_444,
            .exec_only = exec_only,
            .enforce_modes = enforce_modes,
        };
    }

    fn deinit(self: *ShellCwdFixture, alloc: Allocator) void {
        if (comptime builtin.target.os.tag != .windows and !host_target.is_wasm) {
            restoreFixtureDirMode(self.locked_000);
            restoreFixtureDirMode(self.locked_444);
            restoreFixtureDirMode(self.exec_only);
        }
        alloc.free(self.exec_only);
        alloc.free(self.locked_444);
        alloc.free(self.locked_000);
        alloc.free(self.workspace);
        self.tmp.cleanup();
    }
};

fn restoreFixtureDirMode(path: []const u8) void {
    std.Io.Dir.cwd().setFilePermissions(
        std.testing.io,
        path,
        std.Io.File.Permissions.fromMode(0o755),
        .{},
    ) catch {
        // Best-effort cleanup so `tmp.cleanup()` can remove the fixture directory during deinit.
    };
}

fn checkCwdClassification(
    workspace: []const u8,
    enforce_modes: bool,
    cwd: ?[]const u8,
    tty: bool,
    check_primary: bool,
) !void {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .workspace_root = workspace,
        .captured_command_host = .workspace_clean,
    };
    const resolved_err: ?anyerror = if (resolveCwd(arena, ctx, cwd, check_primary)) |_| null else |err| err;
    const refusal = try validateRun(ctx, arena, .{
        .action = .run,
        .command = "pwd",
        .cwd = cwd,
        .tty = tty,
    });
    defer if (refusal) |text| alloc.free(text);

    if (resolved_err) |err| {
        const expected = try arena.print("shell run cwd is invalid: {s}", .{@errorName(err)});
        try std.testing.expectEqualStrings(expected, refusal orelse return error.TestExpectedEqual);
    } else {
        try std.testing.expectEqual(@as(?[]u8, null), refusal);
    }

    const name = cwd orelse return;
    if (std.mem.eql(u8, name, "valid") or std.mem.eql(u8, name, "link_dir") or std.mem.eql(u8, name, "exec_only") or std.mem.eql(u8, name, ".")) {
        try std.testing.expectEqual(@as(?anyerror, null), resolved_err);
    } else if (std.mem.eql(u8, name, "plain") or std.mem.eql(u8, name, "link_file") or std.mem.eql(u8, name, "plain/child")) {
        try std.testing.expectEqual(@as(?anyerror, error.NotDir), resolved_err);
    } else if (std.mem.eql(u8, name, "missing") or std.mem.eql(u8, name, "link_dangling")) {
        try std.testing.expectEqual(@as(?anyerror, error.FileNotFound), resolved_err);
    } else if (std.mem.eql(u8, name, "loop")) {
        try std.testing.expectEqual(@as(?anyerror, error.SymLinkLoop), resolved_err);
    } else if (enforce_modes and (std.mem.eql(u8, name, "locked_000") or std.mem.eql(u8, name, "locked_444"))) {
        const err = resolved_err orelse return error.TestExpectedEqual;
        try std.testing.expect(err == error.AccessDenied or err == error.PermissionDenied);
    }
}

test "resolveCwd and validateRun reject non-directory and unsearchable cwd paths for non-TTY and TTY" {
    if (comptime host_target.is_wasm or builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture = try ShellCwdFixture.init(alloc);
    defer fixture.deinit(alloc);

    const names = [_]?[]const u8{
        null,
        ".",
        "valid",
        "link_dir",
        "exec_only",
        "plain",
        "link_file",
        "plain/child",
        "missing",
        "link_dangling",
        "loop",
        "locked_000",
        "locked_444",
    };
    for (names) |name| {
        for ([_]bool{ false, true }) |tty| {
            for ([_]bool{ false, true }) |check_primary| {
                try checkCwdClassification(fixture.workspace, fixture.enforce_modes, name, tty, check_primary);
            }
        }
    }

    // Synthetic missing workspace_root remains accepted in validateRun when cwd is omitted or ".",
    // while check_primary = true catches missing/non-directory/unsearchable roots without leaking.
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const missing_ctx: tool_dispatch.DispatchContext = .{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .workspace_root = "/nonexistent-fx-synthetic-workspace",
        .captured_command_host = .workspace_clean,
    };
    try std.testing.expectEqual(@as(?[]u8, null), try validateRun(missing_ctx, arena_state.allocator(), .{ .action = .run, .command = "pwd" }));
    try std.testing.expectEqual(@as(?[]u8, null), try validateRun(missing_ctx, arena_state.allocator(), .{ .action = .run, .command = "pwd", .cwd = "." }));
    try std.testing.expectError(error.FileNotFound, resolveCwd(alloc, missing_ctx, null, true));
    try std.testing.expectError(error.FileNotFound, resolveCwd(alloc, missing_ctx, ".", true));

    const plain_root = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, "plain" });
    defer alloc.free(plain_root);
    try std.testing.expectError(error.NotDir, resolveCwd(alloc, .{ .allocator = alloc, .workspace_root = plain_root }, null, true));

    if (fixture.enforce_modes) {
        try std.testing.expectError(error.AccessDenied, resolveCwd(alloc, .{ .allocator = alloc, .workspace_root = fixture.locked_000 }, null, true));
        try std.testing.expectError(error.AccessDenied, resolveCwd(alloc, .{ .allocator = alloc, .workspace_root = fixture.locked_444 }, ".", true));
    }
}

test "fixed-seed PRNG checks resolveCwd and validateRun consistency" {
    if (comptime host_target.is_wasm or builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture = try ShellCwdFixture.init(alloc);
    defer fixture.deinit(alloc);

    const names = [_]?[]const u8{
        null,
        ".",
        "valid",
        "link_dir",
        "exec_only",
        "plain",
        "link_file",
        "plain/child",
        "missing",
        "link_dangling",
        "loop",
        "locked_000",
        "locked_444",
    };
    var prng = std.Random.DefaultPrng.init(0x5eedb722);
    const rng = prng.random();
    for (0..256) |_| {
        const cwd = names[rng.uintLessThan(usize, names.len)];
        try checkCwdClassification(fixture.workspace, fixture.enforce_modes, cwd, rng.boolean(), rng.boolean());
    }
}

const shell_validate_cwd_buffer_bytes: usize = 256;

const ShellCwdFuzzContext = struct {
    workspace: []const u8,
    enforce_modes: bool,
};

fn fuzzShellValidateCwd(ctx: ShellCwdFuzzContext, smith: *std.testing.Smith) !void {
    var buf: [shell_validate_cwd_buffer_bytes]u8 = undefined;
    const bytes = buf[0..smith.slice(&buf)];
    const known = [_]?[]const u8{
        null,
        ".",
        "valid",
        "link_dir",
        "exec_only",
        "plain",
        "link_file",
        "plain/child",
        "missing",
        "link_dangling",
        "loop",
        "locked_000",
        "locked_444",
    };
    if (bytes.len == 0 or (bytes[0] & 1) == 0) {
        for (bytes[0..@min(bytes.len, 16)]) |b| {
            const cwd = known[b % known.len];
            try checkCwdClassification(ctx.workspace, ctx.enforce_modes, cwd, (b & 16) != 0, (b & 32) != 0);
        }
        return;
    }

    // Build a bounded relative path without ".." so fuzzing never leaves `ctx.workspace`.
    const alphabet = "validplnm04_/";
    var rel_buf: [64]u8 = undefined;
    const raw = bytes[1..];
    const len = @min(raw.len, rel_buf.len);
    for (raw[0..len], 0..) |b, i| {
        const ch = alphabet[b % alphabet.len];
        rel_buf[i] = if (i == 0 and ch == '/') 'a' else ch;
    }
    const cwd: ?[]const u8 = if (len == 0) null else rel_buf[0..len];
    try checkCwdClassification(ctx.workspace, ctx.enforce_modes, cwd, (bytes[0] & 2) != 0, (bytes[0] & 4) != 0);
}

test "shell_validate_cwd: resolveCwd and validateRun classify directories and non-enterable paths consistently" {
    if (comptime host_target.is_wasm or builtin.target.os.tag == .windows) return error.SkipZigTest;
    var fixture = try ShellCwdFixture.init(std.testing.allocator);
    defer fixture.deinit(std.testing.allocator);
    try std.testing.fuzz(
        ShellCwdFuzzContext{ .workspace = fixture.workspace, .enforce_modes = fixture.enforce_modes },
        fuzzShellValidateCwd,
        .{
            .corpus = &(@import("fuzz_seed").slices(.{
                "",
                "\x00\x05\x06\x0b\x0c",
                "\x12\x24\x09\x0a\x02",
                "\x01plain/child",
            }) ++ @import("fuzz_corpus").shell_validate_cwd.*),
        },
    );
}

test "every saved input of the shell_validate_cwd fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(
        @import("fuzz_corpus").shell_validate_cwd,
        shell_validate_cwd_buffer_bytes,
    );
}

const shell_decode_buffer_bytes: usize = 512;

fn fuzzShellDecode(_: void, smith: *std.testing.Smith) !void {
    var buffer: [shell_decode_buffer_bytes]u8 = undefined;
    const raw = buffer[0..smith.slice(&buffer)];
    const alloc = std.testing.allocator;
    const ctx = tool_dispatch.DispatchContext{ .allocator = alloc, .scratch_allocator = alloc };
    const result = try decode(ctx, raw);
    switch (result) {
        .input => |decoded| {
            defer decoded.deinit(alloc);
            var arena_state = std.heap.ArenaAllocator.init(alloc);
            defer arena_state.deinit();
            const input = decoded.as(OwnedInput).value;
            try expectDecodedMatchesStrictJson(arena_state.allocator(), raw, input);
            if (input.action == .run) {
                if (input.command) |cmd| try std.testing.expect(std.mem.findScalar(u8, cmd, 0) == null);
                if (input.cwd) |cwd| try std.testing.expect(std.mem.findScalar(u8, cwd, 0) == null);
                if (input.shell) |sh| try std.testing.expect(std.mem.findScalar(u8, sh.path, 0) == null);
            }
        },
        .failure => |failure| {
            defer alloc.free(failure);
            try std.testing.expect(std.unicode.utf8ValidateSlice(failure));
        },
    }
}

test "shell_decode: shell argument decode enforces strict JSON types on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzShellDecode, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "{",
            "[]",
            "{\"action\":\"run\",\"command\":\"pwd\",\"cwd\":\"sub\",\"profile\":\"clean\",\"yield_time_ms\":10000}",
            "{\"action\":\"run\",\"command\":\"true\",\"timeout_ms\":18446744073709551615}",
            "{\"action\":\"run\",\"command\":\"true\",\"cwd\":[115,117,98]}",
            "{\"action\":\"run\",\"command\":[112,119,100]}",
            "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"chars\":[104,105,10]}",
            "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"chars\":\"a\\u0000b\"}",
            "{\"action\":\"interact\",\"session_id\":[115,104,101,108,108,45,49]}",
            "{\"action\":\"stop\",\"session_id\":[115,49],\"force\":true}",
            "{\"action\":\"run\",\"command\":\"echo a\\u0000b\"}",
            "{\"action\":\"run\",\"command\":\"true\",\"cwd\":\"sub\\u0000extra\"}",
            "{\"action\":\"run\",\"command\":\"true\",\"tty\":true,\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/sh\\u0000extra\"}}",
            "{\"action\":\"run\",\"command\":\"true\",\"tty\":true,\"shell\":{\"kind\":\"executable\",\"path\":[47,111,112,116]}}",
            "{\"action\":\"run\",\"command\":\"true\",\"tty\":true,\"shell\":{\"kind\":0,\"path\":\"/opt/example/bin/sh\"}}",
            "{\"action\":\"run\",\"command\":\"true\",\"tty\":true,\"shell\":\"{\\\"kind\\\":\\\"executable\\\",\\\"path\\\":\\\"/opt/example/bin/sh\\\"}\"}",
            "{\"action\":\"run\",\"command\":\"true\",\"profile\":0}",
            "{\"action\":\"run\",\"command\":\"true\",\"profile\":\"0\"}",
            "{\"action\":\"run\",\"command\":\"true\",\"yield_time_ms\":10.0}",
            "{\"action\":\"run\",\"command\":\"true\",\"yield_time_ms\":\"1000\"}",
            "{\"action\":\"run\",\"command\":\"true\",\"timeout_ms\":1e4}",
            "{\"action\":\"run\",\"command\":\"true\",\"timeout_ms\":-0}",
            "{\"action\":\"run\",\"command\":\"true\",\"run_in_background\":true}",
            "{\"action\":\"run\",\"command\":\"true\",\"run_in_background\":false}",
            "{\"action\":\"run\",\"command\":\"true\",\"run_in_background\":null}",
            "{\"action\":\"run\",\"command\":\"true\",\"run_in_background\":\"null\"}",
            "{\"action\":\"run\",\"command\":\"true\",\"run_in_background\":true,\"yield_time_ms\":60000}",
            "{\"action\":\"run\",\"command\":\"true\",\"run_in_background\":true,\"yield_time_ms\":4294967295}",
            "{\"action\":\"run\",\"command\":\"true\",\"run_in_background\":true,\"yield_time_ms\":\"1000\"}",
            "{\"action\":\"run\",\"command\":\"true\",\"run_in_background\":\"true\"}",
            "{\"action\":\"run\",\"command\":\"true\",\"run_in_background\":1}",
            "{\"action\":\"run\",\"command\":\"true\",\"run_in_background\":0}",
            "{\"action\":\"run\",\"command\":\"true\",\"run_in_background\":[]}",
            "{\"action\":\"run\",\"command\":\"true\",\"run_in_background\":{}}",
            "{\"action\":\"run\",\"command\":\"true\",\"run_in_background\":false,\"run_in_background\":true}",
            "{\"action\":\"run\",\"command\":\"true\",\"tty\":true,\"run_in_background\":true}",
            "{\"action\":\"interact\",\"session_id\":\"s1\",\"run_in_background\":true}",
            "{\"action\":\"interact\",\"session_id\":\"s1\",\"run_in_background\":false}",
            "{\"action\":\"interact\",\"session_id\":\"s1\",\"run_in_background\":1}",
            "{\"action\":\"stop\",\"session_id\":\"s1\",\"run_in_background\":true}",
            "{\"action\":\"stop\",\"session_id\":\"s1\",\"run_in_background\":false}",
            "{\"action\":\"stop\",\"session_id\":\"s1\",\"run_in_background\":\"yes\"}",
        }) ++ @import("fuzz_corpus").shell_decode.*),
    });
}

test "every saved input of the shell_decode fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(
        @import("fuzz_corpus").shell_decode,
        shell_decode_buffer_bytes,
    );
}

fn expectInvalidNulDecode(
    alloc: Allocator,
    ctx: tool_dispatch.DispatchContext,
    payload: []const u8,
    expected_problem: ?[]const u8,
) !void {
    errdefer std.debug.print("expected decode refusal for payload len={d}\n", .{payload.len});
    const decoded = try decode(ctx, payload);
    const failure = switch (decoded) {
        .failure => |text| text,
        .input => |input| {
            input.deinit(alloc);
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
    try std.testing.expect(detail.get("retry_with") == null);
    const problems = detail.get("problems").?.array.items;
    try std.testing.expect(problems.len > 0);
    var saw_expected = expected_problem == null;
    for (problems) |item| {
        try std.testing.expect(item == .string);
        try std.testing.expect(std.mem.findScalar(u8, item.string, 0) == null);
        if (expected_problem) |want| {
            if (std.mem.eql(u8, item.string, want)) saw_expected = true;
        }
    }
    try std.testing.expect(saw_expected);
}

test "embedded NUL: decode and validate reject NUL in run fields and allow interact chars" {
    const alloc = std.testing.allocator;
    const ctx = tool_dispatch.DispatchContext{ .allocator = alloc, .scratch_allocator = alloc, .workspace_root = "/tmp" };

    const Case = struct {
        payload: []const u8,
        problem: ?[]const u8,
    };
    const reject_cases = [_]Case{
        .{ .payload = "{\"action\":\"run\",\"command\":\"\\u0000echo a\"}", .problem = "command must not contain a NUL byte." },
        .{ .payload = "{\"action\":\"run\",\"command\":\"echo a\\u0000echo b\"}", .problem = "command must not contain a NUL byte." },
        .{ .payload = "{\"action\":\"run\",\"command\":\"echo a\\u0000\"}", .problem = "command must not contain a NUL byte." },
        .{ .payload = "{\"action\":\"run\",\"command\":\"\\u0000\"}", .problem = "command must not contain a NUL byte." },
        .{ .payload = "{\"action\":\"run\",\"command\":\"true\",\"cwd\":\"\\u0000sub\"}", .problem = "cwd must not contain a NUL byte." },
        .{ .payload = "{\"action\":\"run\",\"command\":\"true\",\"cwd\":\"sub\\u0000extra\"}", .problem = "cwd must not contain a NUL byte." },
        .{ .payload = "{\"action\":\"run\",\"command\":\"true\",\"cwd\":\"sub\\u0000\"}", .problem = "cwd must not contain a NUL byte." },
        .{ .payload = "{\"action\":\"run\",\"command\":\"true\",\"cwd\":\"\\u0000\"}", .problem = "cwd must not contain a NUL byte." },
        .{ .payload = "{\"action\":\"run\",\"command\":\"true\",\"tty\":true,\"shell\":{\"kind\":\"executable\",\"path\":\"\\u0000/bin/sh\"}}", .problem = "shell.path must not contain a NUL byte." },
        .{ .payload = "{\"action\":\"run\",\"command\":\"true\",\"tty\":true,\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/sh\\u0000extra\"}}", .problem = "shell.path must not contain a NUL byte." },
        .{ .payload = "{\"action\":\"run\",\"command\":\"true\",\"tty\":true,\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/sh\\u0000\"}}", .problem = "shell.path must not contain a NUL byte." },
        .{ .payload = "{\"action\":\"run\",\"command\":\"true\",\"tty\":true,\"shell\":{\"kind\":\"executable\",\"path\":\"\\u0000\"}}", .problem = "shell.path must not contain a NUL byte." },
        // Stringified JSON shell is normalized in decodeInputFor and rejected as non-object in requestCorrectionFor.
        .{ .payload = "{\"action\":\"run\",\"command\":\"true\",\"tty\":true,\"shell\":\"{\\\"kind\\\":\\\"executable\\\",\\\"path\\\":\\\"/bin/sh\\\\u0000extra\\\"}\"}", .problem = null },
    };
    for (reject_cases) |case| {
        try expectInvalidNulDecode(alloc, ctx, case.payload, case.problem);
    }

    // Validate rejects NUL-bearing Input directly as well.
    var val_arena = std.heap.ArenaAllocator.init(alloc);
    defer val_arena.deinit();
    const val_cases = [_]struct { input: Input, problem: []const u8 }{
        .{ .input = .{ .action = .run, .command = "echo a\x00b" }, .problem = "command must not contain a NUL byte." },
        .{ .input = .{ .action = .run, .command = "true", .cwd = "sub\x00extra" }, .problem = "cwd must not contain a NUL byte." },
        .{ .input = .{ .action = .run, .command = "true", .tty = true, .shell = .{ .kind = .executable, .path = "/bin/sh\x00extra" } }, .problem = "shell.path must not contain a NUL byte." },
    };
    for (val_cases) |case| {
        const refusal = try validateRun(ctx, val_arena.allocator(), case.input) orelse return error.TestExpectedError;
        defer alloc.free(refusal);
        try std.testing.expectEqualStrings(case.problem, refusal);
    }

    // Command larger than 16 KiB with embedded NUL is still rejected.
    var big_cmd = try alloc.alloc(u8, 17 * 1024);
    defer alloc.free(big_cmd);
    @memset(big_cmd, 'a');
    big_cmd[8192] = 0;
    const big_payload = try std.json.Stringify.valueAlloc(alloc, .{
        .action = "run",
        .command = big_cmd,
    }, .{});
    defer alloc.free(big_payload);
    try expectInvalidNulDecode(alloc, ctx, big_payload, null);

    // interact.chars permits embedded NUL bytes and preserves them verbatim.
    for ([_]struct { payload: []const u8, expected: []const u8 }{
        .{ .payload = "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"chars\":\"a\\u0000b\"}", .expected = "a\x00b" },
        .{ .payload = "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"chars\":\"\\u0000\"}", .expected = "\x00" },
    }) |case| {
        const decoded = try decodeOrFail(ctx, case.payload);
        defer decoded.deinit(alloc);
        try std.testing.expectEqualStrings(case.expected, decoded.as(OwnedInput).value.chars.?);
        const refusal = try validate(ctx, decoded);
        if (refusal) |text| {
            alloc.free(text);
            return error.TestUnexpectedResult;
        }
    }

    // Valid run fields without NUL remain accepted.
    for ([_][]const u8{
        "{\"action\":\"run\",\"command\":\"printf OK\"}",
        "{\"action\":\"run\",\"command\":\"printf OK\",\"cwd\":\"/tmp\"}",
        "{\"action\":\"run\",\"command\":\"printf OK\",\"tty\":true,\"shell\":{\"kind\":\"executable\",\"path\":\"/opt/example/bin/sh\"}}",
        "{\"action\":\"run\",\"command\":\"printf OK\",\"tty\":true,\"shell\":\"{\\\"kind\\\":\\\"executable\\\",\\\"path\\\":\\\"/opt/example/bin/sh\\\"}\"}",
    }) |valid_payload| {
        const decoded = try decodeOrFail(ctx, valid_payload);
        decoded.deinit(alloc);
    }
}

fn fillRandomField(
    rng: std.Random,
    buf: []u8,
    prefix: []const u8,
    inject_nul: bool,
) []const u8 {
    const alphabet = "abcdefghijklmnopqrstuvwxyz0123456789_/- ";
    @memcpy(buf[0..prefix.len], prefix);
    const extra = 1 + rng.uintLessThan(usize, 20);
    const total = prefix.len + extra;
    for (prefix.len..total) |i| {
        buf[i] = alphabet[rng.uintLessThan(usize, alphabet.len)];
    }
    if (inject_nul) {
        const count = 1 + rng.uintLessThan(usize, 3);
        for (0..count) |_| {
            buf[rng.uintLessThan(usize, total)] = 0;
        }
    }
    return buf[0..total];
}

test "embedded NUL: fixed-seed randomized shell decode invariant" {
    const alloc = std.testing.allocator;
    const ctx = tool_dispatch.DispatchContext{ .allocator = alloc, .scratch_allocator = alloc };
    var prng = std.Random.DefaultPrng.init(0x4e55_4c01);
    const rng = prng.random();

    var cmd_buf: [64]u8 = undefined;
    var cwd_buf: [64]u8 = undefined;
    var shell_buf: [64]u8 = undefined;
    var chars_buf: [64]u8 = undefined;

    for (0..1024) |iter| {
        errdefer std.debug.print("randomized shell decode iteration {d} failed\n", .{iter});
        const has_cwd = rng.boolean();
        const has_shell = rng.boolean();
        const nul_cmd = rng.boolean();
        const nul_cwd = has_cwd and rng.boolean();
        const nul_shell = has_shell and rng.boolean();
        const any_nul = nul_cmd or nul_cwd or nul_shell;

        const cmd = fillRandomField(rng, &cmd_buf, "cmd_", nul_cmd);
        const cwd: ?[]const u8 = if (has_cwd) fillRandomField(rng, &cwd_buf, "dir_", nul_cwd) else null;
        const shell_path: ?[]const u8 = if (has_shell) fillRandomField(rng, &shell_buf, "/bin/", nul_shell) else null;
        const shell_val: ?ShellInput = if (shell_path) |path| .{ .kind = .executable, .path = path } else null;

        const payload = try std.json.Stringify.valueAlloc(alloc, .{
            .action = "run",
            .command = cmd,
            .cwd = cwd,
            .tty = has_shell or rng.boolean(),
            .shell = shell_val,
        }, .{ .emit_null_optional_fields = false });
        defer alloc.free(payload);

        if (any_nul) {
            try expectInvalidNulDecode(alloc, ctx, payload, null);
        } else {
            const decoded = try decodeOrFail(ctx, payload);
            defer decoded.deinit(alloc);
            const val = decoded.as(OwnedInput).value;
            try std.testing.expectEqualStrings(cmd, val.command.?);
            if (cwd) |want_cwd| {
                try std.testing.expectEqualStrings(want_cwd, val.cwd.?);
            } else {
                try std.testing.expect(val.cwd == null);
            }
            if (shell_path) |want_path| {
                try std.testing.expectEqualStrings(want_path, val.shell.?.path);
            } else {
                try std.testing.expect(val.shell == null);
            }
        }

        const chars = fillRandomField(rng, &chars_buf, "k_", rng.boolean());
        const interact_payload = try std.json.Stringify.valueAlloc(alloc, .{
            .action = "interact",
            .session_id = "shell-1",
            .chars = chars,
        }, .{});
        defer alloc.free(interact_payload);
        const interact_decoded = try decodeOrFail(ctx, interact_payload);
        defer interact_decoded.deinit(alloc);
        try std.testing.expectEqualStrings(chars, interact_decoded.as(OwnedInput).value.chars.?);
    }
}

test "shell publishSnapshotMetadata truncated reflects escape-expansion cut without flagging inline escaped output" {
    const alloc = std.testing.allocator;
    const completed: managed_execution.SnapshotState = .{ .completed = .{ .exit_code = 0 } };

    // Raw <= 64 KiB that expands past 64 KiB when escaped gets cut to 16 KiB and sets CommandResult.truncated = true.
    const escaped_over = "H\n" ++ text_utils.repeat("a", 30 * 1024) ++ text_utils.repeat("\x00", 20 * 1024) ++ "T";
    const snap_over = testReplaySnapshot(completed, escaped_over, false, false, test_replay_handle);
    const fmt_over = try formatSnapshotWithLimitTracked(alloc, snap_over, .{}, tool_result_limits.default_max_tool_result_bytes);
    defer alloc.free(fmt_over.body);
    try std.testing.expect(fmt_over.body.len <= 16 * 1024);
    try std.testing.expect(fmt_over.truncated);
    var json_over: ?[]const u8 = null;
    defer if (json_over) |j| alloc.free(j);
    var mem_over: ?types.ToolResultMemory = null;
    defer if (mem_over) |m| types.freeToolResultMemory(alloc, m);
    try publishSnapshotMetadata(.{
        .allocator = alloc,
        .command_result_json_sink = &json_over,
        .tool_result_memory_sink = &mem_over,
    }, snap_over, fmt_over.truncated);
    try std.testing.expect(std.mem.find(u8, json_over.?, "\"truncated\":true") != null);
    try std.testing.expect(mem_over.?.truncated);

    // Inline escaped-only output `a\x00\xffb` fits without truncation -> CommandResult.truncated = false.
    const snap_inline = testReplaySnapshot(completed, "a\x00\xffb", false, false, test_replay_handle);
    const fmt_inline = try formatSnapshotWithLimitTracked(alloc, snap_inline, .{}, tool_result_limits.default_max_tool_result_bytes);
    defer alloc.free(fmt_inline.body);
    try std.testing.expect(fmt_inline.inexact);
    try std.testing.expect(!fmt_inline.truncated);
    var json_inline: ?[]const u8 = null;
    defer if (json_inline) |j| alloc.free(j);
    var mem_inline: ?types.ToolResultMemory = null;
    defer if (mem_inline) |m| types.freeToolResultMemory(alloc, m);
    try publishSnapshotMetadata(.{
        .allocator = alloc,
        .command_result_json_sink = &json_inline,
        .tool_result_memory_sink = &mem_inline,
    }, snap_inline, fmt_inline.truncated);
    try std.testing.expect(std.mem.find(u8, json_inline.?, "\"truncated\":false") != null);
    try std.testing.expect(!mem_inline.?.truncated);

    // Trace emits shell_result_format_v1 and shell_result_parse_v1 for plain and legacy JSON paths.
    var tf = try debug_trace.TestTraceFile.start(alloc, "shell-result-format.log", "shell");
    defer tf.deinit(alloc);
    var runtime = managed_execution.Runtime.init(alloc);
    defer runtime.deinit();
    var p = try runtime.registerTty(alloc, .{
        .execution_id = "shell-trace-1",
        .command = "echo ok",
        .state = .{ .completed = .{ .exit_code = 0 } },
        .max_output_bytes = 4096,
        .published_running = false,
    });
    defer p.deinit(alloc);
    const res = try finishPreparedWith(.{ .allocator = alloc }, &runtime, &p, .run, null);
    defer res.deinit(alloc);
    const plain_delta = (try managed_execution.modelOutputDelta(alloc, "state=completed exit_code=0\noutput:\nhi")).?;
    defer alloc.free(plain_delta);
    try std.testing.expectEqualStrings("hi", plain_delta);
    const json_delta = (try managed_execution.modelOutputDelta(alloc, "{\"state\":\"completed\",\"output_delta\":\"old\"}")).?;
    defer alloc.free(json_delta);
    try std.testing.expectEqualStrings("old", json_delta);
    const trace = try tf.finish(alloc, 64 * 1024);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "shell_result_format_v1") != null);
    try std.testing.expect(std.mem.find(u8, trace, "format=plain state=completed") != null);
    try std.testing.expect(std.mem.find(u8, trace, "shell_result_parse_v1") != null);
    try std.testing.expect(std.mem.find(u8, trace, "caller=output_delta format=plain") != null);
    try std.testing.expect(std.mem.find(u8, trace, "caller=output_delta format=json") != null);
}
