const std = @import("std");
const experiment_build = @import("../../core/config/experiment_build.zig");
const fmt_rt = @import("../../core/shared/fmt_rt.zig");
const model_contract = @import("../../core/subagent/model_contract.zig");
const refusal = @import("../../core/subagent/refusal.zig");
const tool_provider = @import("../../core/subagent/tool_provider.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const tool_args = @import("../../core/tooling/tool_args.zig");

const Allocator = std.mem.Allocator;

const Input = struct {
    request: model_contract.Request,

    pub fn deinit(self: *Input, alloc: Allocator) void {
        self.request.deinit(alloc);
        self.* = undefined;
    }
};

const DecodeError = error{
    OutOfMemory,
    InvalidFieldType,
    MissingField,
    UnknownField,
    ConflictingFields,
    InvalidEnum,
};

/// Fields each action takes. The flat model schema for this tool in
/// src/builtins/tools.zig advertises exactly these, which a test there checks.
pub const message_fields = [_][]const u8{ "action", "agent", "instructions", "message", "report", "model", "effort", "profile" };
/// wait wakes on the next report or message from any subagent. Models
/// often name the one they started, so agent is accepted and does not
/// narrow the wait; the report that arrives names its sender.
pub const wait_fields = [_][]const u8{ "action", "agent" };
pub const status_fields = [_][]const u8{ "action", "agent" };
pub const stop_fields = [_][]const u8{ "action", "agent" };
pub const close_fields = [_][]const u8{ "action", "agent", "agents" };
pub const approve_fields = [_][]const u8{ "action", "agent" };
pub const deny_fields = [_][]const u8{ "action", "agent", "message" };

/// Where a rejected call went wrong, so the correction can name it.
const Problem = struct {
    field: []const u8 = "",
    action: []const u8 = "",
};

/// Subagent targets extracted for parallel batch grouping. Slices live in the
/// caller-provided arena.
pub const Target = union(enum) { none, named: []const u8, many: []const []const u8, unknown };

/// Pure target extractor sharing `parseRoot` with `decode`. Returns `.unknown`
/// on malformed JSON, invalid actions, sibling keys beside `request`, empty
/// `agents`, empty names, or `wait` (which shares a single waiter slot and must
/// run alone), and `.none` only for nameless `status`.
pub fn parseTargets(arena: Allocator, args_json: []const u8) Allocator.Error!Target {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .unknown;
    var problem: Problem = .{};
    var ignored_wait_agent: ?[]const u8 = null;
    const request_input = parseRoot(arena, parsed, &problem, &ignored_wait_agent) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .unknown;
    return switch (request_input) {
        .wait => .unknown,
        .status => |status| if (status.agent) |agent| .{ .named = agent } else .none,
        .message => |message| nonEmptyTarget(message.agent),
        .stop => |stop| nonEmptyTarget(stop.agent),
        .approve => |approve| nonEmptyTarget(approve.agent),
        .deny => |deny| nonEmptyTarget(deny.agent),
        .close => |close| if (close.agents) |agents| blk: {
            if (agents.len == 0) break :blk .unknown;
            for (agents) |name| if (name.len == 0) break :blk .unknown;
            break :blk .{ .many = agents };
        } else if (close.agent) |agent| nonEmptyTarget(agent) else .unknown,
    };
}

fn nonEmptyTarget(agent: []const u8) Target {
    return if (agent.len == 0) .unknown else .{ .named = agent };
}

pub fn decode(
    ctx: tool_dispatch.DispatchContext,
    args_json: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var parsed = std.json.parseFromSlice(std.json.Value, arena, args_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return refused(ctx, .invalid_json),
    };
    defer parsed.deinit();

    var problem: Problem = .{};
    var ignored_wait_agent: ?[]const u8 = null;
    const request_input = parseRoot(arena, parsed.value, &problem, &ignored_wait_agent) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        debug_trace.logf("subagent", "request decode rejected code={s} field={s}", .{ decodeErrorCode(err), problem.field });
        const correction = try problemText(arena, err, problem);
        return try decodeFailure(ctx, decodeErrorCode(err), correction);
    };
    if (ignored_wait_agent) |agent| {
        debug_trace.logf(
            "subagent",
            "wait ignored agent=\"{f}\": wait returns the next report from any subagent",
            .{std.zig.fmtString(agent)},
        );
    }
    const request = model_contract.validateRequest(ctx.allocator, request_input) catch |err| {
        const refused_with = try refusal.fromValidation(err);
        debug_trace.logf("subagent", "request validation rejected code={s}", .{refused_with.code()});
        return refused(ctx, refused_with);
    };
    errdefer {
        var owned = request;
        owned.deinit(ctx.allocator);
    }

    const input = try ctx.allocator.create(Input);
    input.* = .{ .request = request };
    return .{ .input = .{ .ptr = input, .deinit_fn = inputDeinit } };
}

fn inputDeinit(ptr: *anyopaque, alloc: Allocator) void {
    const input: *Input = @ptrCast(@alignCast(ptr));
    input.deinit(alloc);
    alloc.destroy(input);
}

fn decodeFailure(
    ctx: tool_dispatch.DispatchContext,
    code: []const u8,
    correction: []const u8,
) !tool_dispatch.DecodeResult {
    return .{ .failure = try model_contract.encodeResultAlloc(ctx.allocator, .{
        .ok = false,
        .result = correction,
        .error_code = code,
    }) };
}

fn refused(ctx: tool_dispatch.DispatchContext, why: refusal.Refusal) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    return .{ .failure = try why.body(ctx.allocator) };
}

/// Pure: the correction a model sees for a call that failed to decode.
fn problemText(arena: Allocator, err: DecodeError, problem: Problem) Allocator.Error![]const u8 {
    const fields = "message takes agent, message, instructions, report, model, effort, and profile; wait and status take an optional agent; stop and approve take agent; close takes agent or agents; deny takes agent and an optional message.";
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidEnum => "action must be \"message\", \"wait\", \"status\", \"stop\", \"close\", \"approve\", or \"deny\".",
        error.MissingField => if (std.mem.eql(u8, problem.field, "action"))
            "action is required: \"message\" with agent and message, \"wait\", \"status\", or \"stop\" or \"close\" or \"approve\" or \"deny\" with agent."
        else if (std.mem.eql(u8, problem.action, "stop"))
            "stop needs agent."
        else if (std.mem.eql(u8, problem.action, "close"))
            "close needs agent or agents."
        else if (std.mem.eql(u8, problem.action, "approve"))
            "approve needs agent."
        else if (std.mem.eql(u8, problem.action, "deny"))
            "deny needs agent."
        else
            "message needs agent and message.",
        error.UnknownField => if (problem.action.len == 0)
            try fmt_rt.allocPrint(arena, "{s} cannot sit beside request. Put every field at the top level without request.", .{problem.field})
        else
            try fmt_rt.allocPrint(arena, "{s} does not apply to {s}. " ++ fields, .{ problem.field, problem.action }),
        error.ConflictingFields => "close takes either agent or agents, not both.",
        error.InvalidFieldType => if (problem.field.len == 0)
            "subagent arguments must be a JSON object."
        else if (std.mem.eql(u8, problem.field, "request"))
            "request must be an object. Put the fields at the top level instead."
        else if (std.mem.eql(u8, problem.field, "agents"))
            "agents must be a list of strings."
        else
            try fmt_rt.allocPrint(arena, "{s} must be a string.", .{problem.field}),
    };
}

fn decodeErrorCode(err: DecodeError) []const u8 {
    return switch (err) {
        error.OutOfMemory => unreachable,
        error.InvalidFieldType => "invalid_field_type",
        error.MissingField => "missing_field",
        error.UnknownField => "unknown_field",
        error.ConflictingFields => "conflicting_fields",
        error.InvalidEnum => "invalid_enum",
    };
}

fn parseRoot(arena: Allocator, value: std.json.Value, problem: *Problem, ignored_wait_agent: *?[]const u8) DecodeError!model_contract.RequestInput {
    const root = try objectValue(value);
    const request = if (root.get("request")) |request_value| blk: {
        try rejectUnknown(root, &.{"request"}, problem);
        problem.field = "request";
        const object = try objectValue(request_value);
        problem.field = "";
        break :blk object;
    } else root;
    const action = try requiredString(request, "action", problem);

    if (std.mem.eql(u8, action, "message")) {
        problem.action = "message";
        try rejectOutsideAction(request, &message_fields, problem);
        return .{ .message = .{
            .agent = try requiredString(request, "agent", problem),
            .instructions = try optionalFilledString(request, "instructions", problem),
            .message = try requiredString(request, "message", problem),
            .report = try optionalFilledString(request, "report", problem),
            .model = try optionalFilledString(request, "model", problem),
            .effort = try optionalFilledString(request, "effort", problem),
            .profile = try optionalFilledString(request, "profile", problem),
        } };
    }
    if (std.mem.eql(u8, action, "wait")) {
        problem.action = "wait";
        try rejectOutsideAction(request, &wait_fields, problem);
        ignored_wait_agent.* = try optionalFilledString(request, "agent", problem);
        return .wait;
    }
    if (std.mem.eql(u8, action, "status")) {
        problem.action = "status";
        try rejectOutsideAction(request, &status_fields, problem);
        return .{ .status = .{ .agent = try optionalFilledString(request, "agent", problem) } };
    }
    if (std.mem.eql(u8, action, "stop")) {
        problem.action = "stop";
        try rejectOutsideAction(request, &stop_fields, problem);
        return .{ .stop = .{ .agent = try requiredString(request, "agent", problem) } };
    }
    if (std.mem.eql(u8, action, "close")) {
        problem.action = "close";
        try rejectOutsideAction(request, &close_fields, problem);
        const has_agent = request.get("agent") != null;
        const has_agents = request.get("agents") != null;
        if (has_agent and has_agents) {
            problem.field = "agents";
            return error.ConflictingFields;
        }
        if (has_agents) {
            problem.field = "agents";
            const raw_agents = request.get("agents").?;
            if (raw_agents != .array) return error.InvalidFieldType;
            const items = raw_agents.array.items;
            const names = try arena.alloc([]const u8, items.len);
            for (items, names) |item, *out| {
                out.* = try stringValue(item);
            }
            return .{ .close = .{ .agents = names } };
        }
        return .{ .close = .{ .agent = try requiredString(request, "agent", problem) } };
    }
    if (std.mem.eql(u8, action, "approve")) {
        problem.action = "approve";
        try rejectOutsideAction(request, &approve_fields, problem);
        return .{ .approve = .{ .agent = try requiredString(request, "agent", problem) } };
    }
    if (std.mem.eql(u8, action, "deny")) {
        problem.action = "deny";
        try rejectOutsideAction(request, &deny_fields, problem);
        return .{ .deny = .{
            .agent = try requiredString(request, "agent", problem),
            .message = try optionalFilledString(request, "message", problem),
        } };
    }
    return error.InvalidEnum;
}

fn objectValue(value: std.json.Value) DecodeError!std.json.ObjectMap {
    return if (value == .object) value.object else error.InvalidFieldType;
}

fn stringValue(value: std.json.Value) DecodeError![]const u8 {
    return if (value == .string) value.string else error.InvalidFieldType;
}

fn requiredString(
    object: std.json.ObjectMap,
    key: []const u8,
    problem: *Problem,
) DecodeError![]const u8 {
    problem.field = key;
    const value = object.get(key) orelse return error.MissingField;
    return stringValue(value);
}

fn optionalString(
    object: std.json.ObjectMap,
    key: []const u8,
    problem: *Problem,
) DecodeError!?[]const u8 {
    problem.field = key;
    const value = object.get(key) orelse return null;
    return try stringValue(value);
}

/// An optional string, except that one set to an empty string is absent: it
/// asks for nothing, so it means the same as a missing key, as an empty field
/// does on an action that does not take it (`rejectOutsideAction`). Use it for
/// a field the action takes but does not need: the optional fields of
/// `message`, and the `agent` of `status` and `wait`. Only zero bytes count, as
/// in `tool_args.isEmptyArgumentValue`: a field of spaces is text, and
/// `model_contract.validateRequest` still judges it. Validation and planning
/// never see an empty optional string, so an empty field never decides what a
/// message does on a new, idle, or working subagent.
fn optionalFilledString(
    object: std.json.ObjectMap,
    key: []const u8,
    problem: *Problem,
) DecodeError!?[]const u8 {
    const text = try optionalString(object, key, problem) orelse return null;
    return if (tool_args.isEmptyArgumentValue(.{ .string = text })) null else text;
}

fn rejectUnknown(
    object: std.json.ObjectMap,
    allowed: []const []const u8,
    problem: *Problem,
) DecodeError!void {
    var fields = object.iterator();
    while (fields.next()) |entry| {
        if (listsField(allowed, entry.key_ptr.*)) continue;
        problem.field = entry.key_ptr.*;
        return error.UnknownField;
    }
}

/// Rejects the fields `action` does not take, except a known subagent field
/// set to an empty string or false: it asks for nothing, so it means the same
/// as leaving it out, as in the shell decoder. Some models fill every
/// advertised field this way. Unknown names and any other value are still
/// rejected, since they can carry intent that ignoring them would lose.
fn rejectOutsideAction(
    request: std.json.ObjectMap,
    allowed: []const []const u8,
    problem: *Problem,
) DecodeError!void {
    var fields = request.iterator();
    while (fields.next()) |entry| {
        const name = entry.key_ptr.*;
        if (listsField(allowed, name)) continue;
        if (listsField(message_fields[1..], name) and tool_args.isEmptyArgumentValue(entry.value_ptr.*)) continue;
        problem.field = name;
        return error.UnknownField;
    }
}

fn listsField(names: []const []const u8, name: []const u8) bool {
    for (names) |listed| {
        if (std.mem.eql(u8, listed, name)) return true;
    }
    return false;
}

pub fn validate(
    _: tool_dispatch.DispatchContext,
    _: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!?[]u8 {
    return null;
}

pub fn call(
    ctx: tool_dispatch.DispatchContext,
    erased: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const provider = ctx.subagent_provider orelse {
        const unavailable: refusal.Refusal = .host_unavailable;
        const body = try unavailable.body(ctx.allocator);
        return .{ .failure = body };
    };
    const request = &erased.as(Input).request;
    debug_trace.logf(
        "subagent",
        "request accepted action={s} agent={s} model_override={s} effort_override={s}",
        .{
            @tagName(request.action()),
            request.agentName() orelse "none",
            request.override().model orelse "none",
            if (request.override().effort) |effort| effort.label() else "none",
        },
    );
    if ((comptime experiment_build.native) and request.toParent()) request.message.progress = true;
    const result = try provider.execute(
        ctx.allocator,
        request,
        ctx.tool_call_id,
    );
    if (result.started) tool_dispatch.reportToolResultMemory(ctx, .{ .subagent_started = true });
    return switch (result.status) {
        .success => .{ .success = result.body },
        .failure => .{ .failure = result.body },
    };
}

/// `wait` and `status` change nothing.
pub fn readsOnly(erased: tool_dispatch.ToolInput) bool {
    return switch (erased.as(Input).request) {
        .wait, .status => true,
        .message, .stop, .close, .approve, .deny => false,
    };
}

fn expectDecodeFailure(args_json: []const u8, code: []const u8) !void {
    const alloc = std.testing.allocator;
    const result = try decode(.{ .allocator = alloc }, args_json);
    switch (result) {
        .input => |input| {
            input.deinit(alloc);
            return error.TestUnexpectedResult;
        },
        .failure => |message| {
            defer alloc.free(message);
            const needle = try fmt_rt.allocPrint(alloc, "\"error_code\":\"{s}\"", .{code});
            defer alloc.free(needle);
            try std.testing.expect(std.mem.find(u8, message, needle) != null);
        },
    }
}

fn expectRequestTag(
    args_json: []const u8,
    expected: model_contract.Action,
) !void {
    const alloc = std.testing.allocator;
    const result = try decode(.{ .allocator = alloc }, args_json);
    switch (result) {
        .failure => |message| {
            defer alloc.free(message);
            return error.TestUnexpectedResult;
        },
        .input => |input| {
            defer input.deinit(alloc);
            try std.testing.expectEqual(expected, input.as(Input).request.action());
        },
    }
}

test "call executes a validated managed request through the provider" {
    const Fixture = struct {
        calls: usize = 0,
        request: ?*model_contract.Request = null,
        invocation_id: ?[]const u8 = null,

        fn execute(
            raw_context: ?*anyopaque,
            alloc: Allocator,
            request: *model_contract.Request,
            invocation_id: []const u8,
        ) Allocator.Error!tool_provider.Result {
            const self: *@This() = @ptrCast(@alignCast(raw_context.?));
            self.calls += 1;
            self.request = request;
            self.invocation_id = invocation_id;
            return .{
                .status = .success,
                .body = try alloc.dupe(u8, "{\"ok\":true}"),
            };
        }
    };

    const alloc = std.testing.allocator;
    const decoded = try decode(
        .{ .allocator = alloc, .tool_call_id = "call-1" },
        "{\"request\":{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"review this\"}}",
    );
    var fixture = Fixture{};
    switch (decoded) {
        .failure => |reason| {
            defer alloc.free(reason);
            return error.TestUnexpectedResult;
        },
        .input => |input| {
            defer input.deinit(alloc);
            const result = try call(.{
                .allocator = alloc,
                .tool_call_id = "call-1",
                .subagent_provider = .{
                    .context = &fixture,
                    .execute_fn = Fixture.execute,
                },
            }, input);
            defer result.deinit(alloc);
            switch (result) {
                .rich => return error.TestUnexpectedRichResult,
                .success => |body| try std.testing.expectEqualStrings("{\"ok\":true}", body),
                .failure => return error.TestUnexpectedResult,
            }
            try std.testing.expect(fixture.request.? == &input.as(Input).request);
            try std.testing.expectEqual(model_contract.Action.message, fixture.request.?.action());
            try std.testing.expectEqualStrings("call-1", fixture.invocation_id.?);
        },
    }
    try std.testing.expectEqual(@as(usize, 1), fixture.calls);
}

test "a message that made its subagent marks the call's row, not what the model reads" {
    const Fixture = struct {
        started: bool,

        fn execute(
            raw_context: ?*anyopaque,
            alloc: Allocator,
            _: *model_contract.Request,
            _: []const u8,
        ) Allocator.Error!tool_provider.Result {
            const self: *@This() = @ptrCast(@alignCast(raw_context.?));
            return .{ .status = .success, .body = try alloc.dupe(u8, "{\"ok\":true}"), .started = self.started };
        }
    };
    const alloc = std.testing.allocator;
    for ([_]bool{ true, false }) |started| {
        const decoded = try decode(
            .{ .allocator = alloc, .tool_call_id = "call-1" },
            "{\"request\":{\"action\":\"message\",\"agent\":\"scout\",\"message\":\"map it\"}}",
        );
        const input = switch (decoded) {
            .failure => |reason| {
                alloc.free(reason);
                return error.TestUnexpectedResult;
            },
            .input => |input| input,
        };
        defer input.deinit(alloc);
        var fixture = Fixture{ .started = started };
        var memory: ?@import("../../core/shared/types.zig").ToolResultMemory = null;
        const result = try call(.{
            .allocator = alloc,
            .tool_call_id = "call-1",
            .tool_result_memory_sink = &memory,
            .subagent_provider = .{ .context = &fixture, .execute_fn = Fixture.execute },
        }, input);
        defer result.deinit(alloc);
        try std.testing.expectEqualStrings("{\"ok\":true}", result.success);
        try std.testing.expectEqual(started, if (memory) |value| value.subagent_started else false);
    }
}

test "decode accepts the seven actions and nothing else" {
    try expectRequestTag("{\"request\":{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"next\"}}", .message);
    try expectRequestTag("{\"request\":{\"action\":\"message\",\"agent\":\"reviewer\",\"instructions\":\"Review strictly.\",\"message\":\"next\"}}", .message);
    try expectRequestTag("{\"request\":{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"next\",\"model\":\"gpt-5.6-sol-fast\"}}", .message);
    try expectRequestTag("{\"request\":{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"next\",\"effort\":\"high\",\"report\":\"never\"}}", .message);
    try expectRequestTag("{\"action\":\"wait\"}", .wait);
    try expectRequestTag("{\"action\":\"status\"}", .status);
    try expectRequestTag("{\"action\":\"status\",\"agent\":\"reviewer\"}", .status);
    try expectRequestTag("{\"action\":\"stop\",\"agent\":\"reviewer\"}", .stop);
    try expectRequestTag("{\"action\":\"close\",\"agent\":\"reviewer\"}", .close);
    try expectRequestTag("{\"action\":\"approve\",\"agent\":\"reviewer\"}", .approve);
    try expectRequestTag("{\"action\":\"deny\",\"agent\":\"reviewer\",\"message\":\"not now\"}", .deny);
    try expectRequestTag("{\"action\":\"deny\",\"agent\":\"reviewer\"}", .deny);
    try expectDecodeFailure("{\"request\":{\"action\":\"run\",\"task\":\"do it\"}}", "invalid_enum");
    try expectDecodeFailure("{\"request\":{\"action\":\"stop\",\"child_id\":\"01J00000000000000000000000\"}}", "unknown_field");
    try expectDecodeFailure("{\"request\":{\"action\":\"cancel\",\"child_id\":\"01J00000000000000000000000\"}}", "invalid_enum");
}

test "decode parses in the scratch allocator and leaves only the request in the turn" {
    const line = "line\n";
    const line_count = 32 * 1024 / line.len;
    var args: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer args.deinit();
    try args.writer.writeAll("{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"");
    for (0..line_count) |_| try args.writer.writeAll("line\\n");
    try args.writer.writeAll("\"}");

    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    const decoded = try decode(.{
        .allocator = turn.allocator(),
        .scratch_allocator = std.testing.allocator,
    }, args.written());
    const input = switch (decoded) {
        .input => |value| value,
        .failure => return error.TestUnexpectedResult,
    };
    defer input.deinit(turn.allocator());
    const message = input.as(Input).request.message.message;
    try std.testing.expectEqual(line_count, std.mem.count(u8, message, line));
    try std.testing.expectEqual(line_count * line.len, message.len);
    // The turn keeps the validated request, one copy of the message. The
    // parse of the arguments, another copy, went back when decode returned.
    try std.testing.expect(turn.requested_bytes < message.len + 4096);
}

fn expectCorrection(args_json: []const u8, code: []const u8, correction: []const u8) !void {
    const alloc = std.testing.allocator;
    try expectDecodeFailure(args_json, code);
    const result = try decode(.{ .allocator = alloc }, args_json);
    const body = switch (result) {
        .input => |input| {
            input.deinit(alloc);
            return error.TestUnexpectedResult;
        },
        .failure => |message| message,
    };
    defer alloc.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const text = parsed.value.object.get("result").?.string;
    try std.testing.expect(std.mem.find(u8, text, correction) != null);
}

test "decode accepts flat calls and names what a rejected call got wrong" {
    try expectRequestTag("{\"action\":\"message\",\"agent\":\"reviewer\",\"instructions\":\"Review strictly.\",\"message\":\"next\"}", .message);
    try expectCorrection("{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"next\",\"task\":\"x\"}", "unknown_field", "task does not apply to message. message takes agent");
    try expectRequestTag("{\"action\":\"wait\",\"agent\":\"reviewer\"}", .wait);
    try expectCorrection("{\"action\":\"wait\",\"agent\":7}", "invalid_field_type", "agent must be a string.");
    try expectCorrection("{\"action\":\"wait\",\"message\":\"x\"}", "unknown_field", "message does not apply to wait.");
    try expectCorrection("{\"action\":\"stop\"}", "missing_field", "stop needs agent.");
    try expectCorrection("{\"action\":\"close\"}", "missing_field", "close needs agent or agents.");
    try expectCorrection("{\"action\":\"message\",\"agent\":\"reviewer\"}", "missing_field", "message needs agent and message.");
    try expectCorrection("{\"task\":\"x\"}", "missing_field", "action is required");
    try expectCorrection("{\"request\":{\"action\":\"wait\"},\"task\":\"y\"}", "unknown_field", "task cannot sit beside request");
    try expectCorrection("{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":7}", "invalid_field_type", "message must be a string.");
    try expectCorrection("{\"request\":null}", "invalid_field_type", "request must be an object");
    try expectCorrection("[]", "invalid_field_type", "must be a JSON object");
    try expectCorrection("{\"action\":\"run\"}", "invalid_enum", "action must be \"message\", \"wait\", \"status\", \"stop\", \"close\", \"approve\", or \"deny\"");
}

test "decode ignores empty fields the action does not take" {
    try expectRequestTag("{\"action\":\"wait\",\"message\":\"\",\"instructions\":\"\",\"model\":\"\"}", .wait);
    try expectRequestTag("{\"action\":\"stop\",\"agent\":\"reviewer\",\"message\":\"\",\"report\":false}", .stop);
    try expectRequestTag("{\"action\":\"status\",\"profile\":\"\"}", .status);
    try expectRequestTag("{\"action\":\"status\",\"agent\":\"\"}", .status);
    // Text, a true flag, or an unknown name still does not belong to the action.
    try expectCorrection("{\"action\":\"wait\",\"message\":\"x\"}", "unknown_field", "message does not apply to wait.");
    try expectCorrection("{\"action\":\"close\",\"agent\":\"reviewer\",\"report\":true}", "unknown_field", "report does not apply to close.");
    try expectCorrection("{\"action\":\"wait\",\"task\":\"\"}", "unknown_field", "task does not apply to wait.");
    // Fields beside a request wrapper are still rejected.
    try expectCorrection("{\"request\":{\"action\":\"wait\"},\"message\":\"\"}", "unknown_field", "message cannot sit beside request");
}

/// Decodes `args_json`, which must be a request for `action`, and runs `check`
/// on the request while it is alive. A refusal fails the test with its body in
/// the string diff, so a failing test shows the code the model would have got.
fn withRequest(
    args_json: []const u8,
    action: model_contract.Action,
    comptime check: fn (model_contract.Request) anyerror!void,
) !void {
    const alloc = std.testing.allocator;
    const result = try decode(.{ .allocator = alloc }, args_json);
    switch (result) {
        .failure => |body| {
            defer alloc.free(body);
            try std.testing.expectEqualStrings("a request that decodes", body);
            return error.TestUnexpectedResult;
        },
        .input => |input| {
            defer input.deinit(alloc);
            const request = input.as(Input).request;
            try std.testing.expectEqual(action, request.action());
            try check(request);
        },
    }
}

fn withMessage(args_json: []const u8, comptime check: fn (model_contract.Request) anyerror!void) !void {
    return withRequest(args_json, .message, check);
}

fn checkNoAgent(request: model_contract.Request) anyerror!void {
    try std.testing.expect(request.agentName() == null);
}

fn checkAgentIsReviewer(request: model_contract.Request) anyerror!void {
    try std.testing.expectEqualStrings("reviewer", request.agentName().?);
}

test "an empty agent on status or wait means no agent, and a required agent is still refused" {
    // `agent` is optional for status: with none it lists every subagent. An
    // empty one asks for nothing more, so it is the same call.
    try withRequest("{\"action\":\"status\"}", .status, checkNoAgent);
    try withRequest("{\"action\":\"status\",\"agent\":\"\"}", .status, checkNoAgent);
    try withRequest("{\"request\":{\"action\":\"status\",\"agent\":\"\"}}", .status, checkNoAgent);
    try withRequest("{\"action\":\"status\",\"agent\":\"reviewer\"}", .status, checkAgentIsReviewer);
    // `wait` does not check its agent: it ignores a string, whether empty, of
    // spaces, or not a name. A value that is not a string is refused below.
    try withRequest("{\"action\":\"wait\",\"agent\":\"\"}", .wait, checkNoAgent);
    try withRequest("{\"action\":\"wait\",\"agent\":\"  \"}", .wait, checkNoAgent);
    try withRequest("{\"action\":\"wait\",\"agent\":\"Not A Name\"}", .wait, checkNoAgent);
    // Where the agent is checked, a field of spaces is not empty and is refused.
    try expectDecodeFailure("{\"action\":\"status\",\"agent\":\"  \"}", "invalid_agent");
    try expectDecodeFailure("{\"action\":\"status\",\"agent\":\"Not A Name\"}", "invalid_agent");
    try expectDecodeFailure("{\"action\":\"message\",\"agent\":\"  \",\"message\":\"next\"}", "invalid_agent");
    try expectDecodeFailure("{\"action\":\"stop\",\"agent\":\"  \"}", "invalid_agent");
    try expectDecodeFailure("{\"action\":\"close\",\"agent\":\"  \"}", "invalid_agent");
    // stop and close need an agent, so an empty one is a mistake.
    try expectDecodeFailure("{\"action\":\"stop\",\"agent\":\"\"}", "invalid_agent");
    try expectDecodeFailure("{\"action\":\"close\",\"agent\":\"\"}", "invalid_agent");
    // A value that is not a string is still refused, as before.
    try expectDecodeFailure("{\"action\":\"status\",\"agent\":null}", "invalid_field_type");
    try expectDecodeFailure("{\"action\":\"wait\",\"agent\":7}", "invalid_field_type");
}

const optional_message_fields = [_][]const u8{ "instructions", "report", "model", "effort", "profile" };

/// No optional field survived decoding, so the message plans as a plain one on
/// every path: a new subagent, an idle or interrupted one, and one at work.
/// A present `instructions` would be refused as `child_busy` for a subagent at
/// work, and any override would change the reply (`Runtime.keptSettings`).
fn checkNoOptionalFields(request: model_contract.Request) anyerror!void {
    const sent = request.message;
    try std.testing.expect(sent.instructions == null);
    try std.testing.expect(sent.report == null);
    try std.testing.expect(sent.model == null);
    try std.testing.expect(sent.effort == null);
    try std.testing.expect(sent.profile == null);
    try std.testing.expect(!request.override().present());
    const Plan = model_contract.Plan;
    try std.testing.expectEqual(Plan.create_persistent, model_contract.plan(request, null));
    try std.testing.expectEqual(Plan.continue_persistent, model_contract.plan(request, .{ .kind = .persistent, .phase = .idle }));
    try std.testing.expectEqual(Plan.continue_persistent, model_contract.plan(request, .{ .kind = .persistent, .phase = .interrupted }));
    try std.testing.expectEqual(Plan.steer_persistent, model_contract.plan(request, .{ .kind = .persistent, .phase = .running }));
    try std.testing.expectEqual(Plan.steer_persistent, model_contract.plan(request, .{ .kind = .persistent, .phase = .awaiting_approval }));
}

test "an empty optional field on message means the field is absent, on every path" {
    const alloc = std.testing.allocator;
    for (optional_message_fields) |field| {
        const flat = try alloc.print("{{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"next\",\"{s}\":\"\"}}", .{field});
        defer alloc.free(flat);
        try withMessage(flat, checkNoOptionalFields);
        const wrapped = try alloc.print("{{\"request\":{{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"next\",\"{s}\":\"\"}}}}", .{field});
        defer alloc.free(wrapped);
        try withMessage(wrapped, checkNoOptionalFields);
    }
    // Every optional field set at once.
    try withMessage("{\"action\":\"message\",\"agent\":\"reviewer\",\"instructions\":\"\",\"message\":\"next\",\"report\":\"\",\"model\":\"\",\"effort\":\"\",\"profile\":\"\"}", checkNoOptionalFields);
}

fn checkToParent(request: model_contract.Request) anyerror!void {
    try std.testing.expect(request.toParent());
    try std.testing.expectEqualStrings("done", request.message.message);
    try std.testing.expect(!request.override().present());
}

test "a message to the parent with empty optional fields is still only the message" {
    try withMessage("{\"action\":\"message\",\"agent\":\"parent\",\"message\":\"done\",\"instructions\":\"\",\"report\":\"\",\"model\":\"\",\"effort\":\"\",\"profile\":\"\"}", checkToParent);
}

fn checkInstructionsAreWhitespace(request: model_contract.Request) anyerror!void {
    try std.testing.expectEqualStrings("  ", request.message.instructions.?);
}

test "a message still refuses what an empty optional field does not excuse" {
    // An empty or missing agent or message text is a mistake, not an optional field.
    try expectDecodeFailure("{\"action\":\"message\",\"agent\":\"\",\"message\":\"next\",\"instructions\":\"\",\"model\":\"\"}", "invalid_agent");
    try expectCorrection("{\"action\":\"message\",\"message\":\"next\",\"model\":\"\"}", "missing_field", "message needs agent and message.");
    try expectDecodeFailure("{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"\",\"model\":\"\"}", "invalid_message");
    try expectCorrection("{\"action\":\"message\",\"agent\":\"reviewer\",\"effort\":\"\"}", "missing_field", "message needs agent and message.");
    // A non-empty invalid value is refused beside empty ones, as before.
    try expectDecodeFailure("{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"next\",\"instructions\":\"\",\"report\":\"often\",\"model\":\"\"}", "invalid_report");
    try expectDecodeFailure("{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"next\",\"report\":\"\",\"effort\":\"not an effort!\"}", "invalid_effort");
    try expectDecodeFailure("{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"next\",\"profile\":\"\",\"model\":\"x\\u0000y\"}", "invalid_model");
    try expectDecodeFailure("{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"next\",\"model\":\"\",\"profile\":\"Not A Name\"}", "invalid_profile");
    // Empty means no bytes. A field of spaces is text: where a present value is
    // refused today it is still refused, and elsewhere it is still kept.
    try expectDecodeFailure("{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"next\",\"effort\":\"  \"}", "invalid_effort");
    try expectDecodeFailure("{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"next\",\"report\":\"  \"}", "invalid_report");
    try expectDecodeFailure("{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"next\",\"profile\":\"  \"}", "invalid_profile");
    // A model is held to the saved model rule, which refuses a space at either end.
    try expectDecodeFailure("{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"next\",\"model\":\"  \"}", "invalid_model");
    try withMessage("{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"next\",\"instructions\":\"  \"}", checkInstructionsAreWhitespace);
    // A message to the parent that carries a real field is still refused.
    try expectDecodeFailure("{\"action\":\"message\",\"agent\":\"parent\",\"message\":\"done\",\"instructions\":\"\",\"effort\":\"high\"}", "invalid_parent_message");
}

test "decode rejects invalid creation overrides and report rules" {
    try expectDecodeFailure("{\"request\":{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"do it\",\"model\":\"x\\u0000y\"}}", "invalid_model");
    try expectDecodeFailure("{\"request\":{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"do it\",\"effort\":\"not an effort!\"}}", "invalid_effort");
    try expectDecodeFailure("{\"request\":{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"next\",\"model\":7}}", "invalid_field_type");
    try expectDecodeFailure("{\"request\":{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"do it\",\"provider\":\"gateway\"}}", "unknown_field");
    try expectDecodeFailure("{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"do it\",\"report\":\"often\"}", "invalid_report");
    try expectDecodeFailure("{\"action\":\"message\",\"agent\":\"parent\",\"message\":\"done\",\"report\":\"never\"}", "invalid_parent_message");
}

/// Adds a line to `problems` unless `args_json` fails to decode with `code`
/// and a one-line sentence in `result`.
fn checkDecodeSentence(problems: *std.ArrayList(u8), args_json: []const u8, code: []const u8) !void {
    const alloc = std.testing.allocator;
    const decoded = try decode(.{ .allocator = alloc }, args_json);
    const body = switch (decoded) {
        .input => |input| {
            input.deinit(alloc);
            return problems.print(alloc, "{s}: decoded, expected {s}\n", .{ args_json, code });
        },
        .failure => |message| message,
    };
    defer alloc.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    const sentence: ?[]const u8 = if (object.get("result")) |value| (if (value == .string) value.string else null) else null;
    const got_code = if (object.get("error_code").? == .string) object.get("error_code").?.string else "";
    const fits = if (sentence) |text|
        text.len > 0 and text.len <= 400 and text[text.len - 1] == '.' and std.mem.findScalar(u8, text, '\n') == null
    else
        false;
    if (!object.get("ok").?.bool and std.mem.eql(u8, got_code, code) and fits) return;
    try problems.print(alloc, "{s}: expected a {s} refusal with a one-line sentence, got {s}\n", .{ args_json, code, body });
}

test "every call the decoder refuses tells the model what is wrong and what to do next" {
    var problems: std.ArrayList(u8) = .empty;
    defer problems.deinit(std.testing.allocator);
    const message = "\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"do it\"";
    const cases = [_]struct { args: []const u8, code: []const u8 }{
        // Only a direct call of `decode` reaches this; see `Refusal.invalid_json`.
        .{ .args = "{not json", .code = "invalid_json" },
        .{ .args = "[]", .code = "invalid_field_type" },
        .{ .args = "{\"action\":\"message\",\"agent\":5,\"message\":\"do it\"}", .code = "invalid_field_type" },
        .{ .args = "{\"agent\":\"reviewer\"}", .code = "missing_field" },
        .{ .args = "{\"action\":\"stop\"}", .code = "missing_field" },
        .{ .args = "{\"action\":\"wait\",\"task\":\"x\"}", .code = "unknown_field" },
        .{ .args = "{\"action\":\"fly\"}", .code = "invalid_enum" },
        .{ .args = "{\"action\":\"message\",\"agent\":\"Bad Name\",\"message\":\"do it\"}", .code = "invalid_agent" },
        .{ .args = "{\"action\":\"status\",\"agent\":\"Bad Name\"}", .code = "invalid_agent" },
        .{ .args = "{\"action\":\"stop\",\"agent\":\"Ghost\"}", .code = "invalid_agent" },
        .{ .args = "{\"action\":\"stop\",\"agent\":\"parent\"}", .code = "invalid_agent" },
        .{ .args = "{\"action\":\"close\",\"agent\":\"parent\"}", .code = "invalid_agent" },
        .{ .args = "{\"action\":\"close\",\"agent\":\"a\",\"agents\":[\"b\"]}", .code = "conflicting_fields" },
        .{ .args = "{\"action\":\"close\",\"agents\":[]}", .code = "invalid_agent" },
        .{ .args = "{\"action\":\"close\",\"agents\":[\"a\",7]}", .code = "invalid_field_type" },
        .{ .args = "{\"action\":\"close\",\"agents\":[\"parent\"]}", .code = "invalid_agent" },
        .{ .args = "{\"action\":\"wait\",\"agents\":[\"a\"]}", .code = "unknown_field" },
        .{ .args = "{\"action\":\"approve\",\"agent\":\"parent\"}", .code = "invalid_agent" },
        .{ .args = "{\"action\":\"deny\",\"agent\":\"parent\"}", .code = "invalid_agent" },
        .{ .args = "{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"\"}", .code = "invalid_message" },
        .{ .args = "{" ++ message ++ ",\"instructions\":\"a\\u0000b\"}", .code = "invalid_instructions" },
        .{ .args = "{" ++ message ++ ",\"report\":\"often\"}", .code = "invalid_report" },
        .{ .args = "{" ++ message ++ ",\"model\":\"a\\u0000b\"}", .code = "invalid_model" },
        .{ .args = "{" ++ message ++ ",\"effort\":\"not an effort!\"}", .code = "invalid_effort" },
        .{ .args = "{" ++ message ++ ",\"profile\":\"Bad Profile\"}", .code = "invalid_profile" },
        .{ .args = "{\"action\":\"message\",\"agent\":\"parent\",\"message\":\"done\",\"report\":\"never\"}", .code = "invalid_parent_message" },
    };
    for (cases) |case| try checkDecodeSentence(&problems, case.args, case.code);
    try std.testing.expectEqualStrings("", problems.items);
}

test "decode rejects manager input cross-action fields and unknown actions" {
    try expectDecodeFailure("{\"command\":{\"create\":{\"name\":\"worker\"}}}", "missing_field");
    try expectDecodeFailure("{\"request\":{\"action\":\"wait\",\"child_id\":\"01J00000000000000000000000\",\"task\":\"wrong\"}}", "unknown_field");
    try expectDecodeFailure("{\"request\":{\"action\":\"inspect\",\"child_id\":\"01J00000000000000000000000\"}}", "invalid_enum");
    try expectDecodeFailure("{\"request\":null}", "invalid_field_type");
}

test "call reports compact host unavailability" {
    const alloc = std.testing.allocator;
    const decoded = try decode(
        .{ .allocator = alloc },
        "{\"request\":{\"action\":\"wait\"}}",
    );
    switch (decoded) {
        .failure => |reason| {
            defer alloc.free(reason);
            return error.TestUnexpectedResult;
        },
        .input => |input| {
            defer input.deinit(alloc);
            const result = try call(.{ .allocator = alloc }, input);
            defer result.deinit(alloc);
            switch (result) {
                .rich => return error.TestUnexpectedRichResult,
                .success => return error.TestUnexpectedResult,
                .failure => |body| try std.testing.expect(std.mem.find(
                    u8,
                    body,
                    "\"error_code\":\"host_unavailable\"",
                ) != null),
            }
        },
    }
}

test "decode accepts batch close, folds duplicates, and refuses invalid agents shapes" {
    try expectRequestTag("{\"action\":\"close\",\"agents\":[\"alpha\",\"beta\"]}", .close);
    try expectRequestTag("{\"action\":\"close\",\"agents\":[\"alpha\",\"beta\",\"alpha\"]}", .close);
    try expectDecodeFailure("{\"action\":\"close\",\"agent\":\"alpha\",\"agents\":[\"beta\"]}", "conflicting_fields");
    try expectDecodeFailure("{\"action\":\"close\"}", "missing_field");
    try expectDecodeFailure("{\"action\":\"close\",\"agents\":[]}", "invalid_agent");
    try expectDecodeFailure("{\"action\":\"close\",\"agents\":\"alpha\"}", "invalid_field_type");
    try expectDecodeFailure("{\"action\":\"close\",\"agents\":[\"alpha\",7]}", "invalid_field_type");
    try expectDecodeFailure("{\"action\":\"close\",\"agents\":[\"alpha\",\"Bad Name\"]}", "invalid_agent");
    try expectDecodeFailure("{\"action\":\"close\",\"agents\":[\"parent\"]}", "invalid_agent");
    try expectDecodeFailure("{\"action\":\"message\",\"agent\":\"alpha\",\"message\":\"hi\",\"agents\":[\"beta\"]}", "unknown_field");
    try expectDecodeFailure("{\"action\":\"wait\",\"agents\":[\"beta\"]}", "unknown_field");
    try expectDecodeFailure("{\"action\":\"wait\",\"agents\":[]}", "unknown_field");

    const alloc = std.testing.allocator;
    var too_many: std.ArrayList(u8) = .empty;
    defer too_many.deinit(alloc);
    try too_many.appendSlice(alloc, "{\"action\":\"close\",\"agents\":[");
    for (0..257) |i| {
        if (i > 0) try too_many.append(alloc, ',');
        try too_many.print(alloc, "\"a{d}\"", .{i});
    }
    try too_many.appendSlice(alloc, "]}");
    try expectDecodeFailure(too_many.items, "invalid_agent");

    // Verify duplicate folding preserves first-seen order in the validated request.
    const alloc2 = std.testing.allocator;
    const deduped = try decode(.{ .allocator = alloc2 }, "{\"action\":\"close\",\"agents\":[\"alpha\",\"beta\",\"alpha\"]}");
    switch (deduped) {
        .failure => |msg| {
            defer alloc2.free(msg);
            return error.TestUnexpectedResult;
        },
        .input => |input| {
            defer input.deinit(alloc2);
            const names = input.as(Input).request.close.many;
            try std.testing.expectEqual(@as(usize, 2), names.len);
            try std.testing.expectEqualStrings("alpha", names[0]);
            try std.testing.expectEqualStrings("beta", names[1]);
        },
    }
}

test "decode returns OutOfMemory instead of invalid_json on scratch OOM and keeps invalid_json for malformed JSON" {
    const alloc = testing_allocator.no_resize;
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    if (decode(.{ .allocator = alloc, .scratch_allocator = failing.allocator() }, "{\"action\":\"wait\"}")) |res| {
        switch (res) {
            .failure => |body| alloc.free(body),
            .input => |input| input.deinit(alloc),
        }
        return error.TestUnexpectedResult;
    } else |err| {
        try std.testing.expectEqual(error.OutOfMemory, err);
    }

    try expectDecodeFailure("{not json", "invalid_json");
}

test "parallel batch contract: parseTargets covers flattened legacy and invalid subagent calls" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("alpha", (try parseTargets(arena, "{\"action\":\"status\",\"agent\":\"alpha\"}")).named);
    try std.testing.expectEqualStrings("beta", (try parseTargets(arena, "{\"request\":{\"action\":\"stop\",\"agent\":\"beta\"}}")).named);
    try std.testing.expectEqualStrings("gamma", (try parseTargets(arena, "{\"action\":\"approve\",\"agent\":\"gamma\"}")).named);
    try std.testing.expectEqualStrings("delta", (try parseTargets(arena, "{\"action\":\"deny\",\"agent\":\"delta\"}")).named);
    try std.testing.expectEqualStrings("eps", (try parseTargets(arena, "{\"action\":\"close\",\"agent\":\"eps\"}")).named);
    const many = (try parseTargets(arena, "{\"action\":\"close\",\"agents\":[\"a\",\"b\"]}")).many;
    try std.testing.expectEqual(@as(usize, 2), many.len);
    try std.testing.expect((try parseTargets(arena, "{\"action\":\"wait\"}")) == .unknown);
    try std.testing.expect((try parseTargets(arena, "{\"action\":\"wait\",\"agent\":\"alpha\"}")) == .unknown);
    try std.testing.expect((try parseTargets(arena, "{\"request\":{\"action\":\"wait\"}}")) == .unknown);
    try std.testing.expect((try parseTargets(arena, "{\"action\":\"status\"}")) == .none);
    try std.testing.expect((try parseTargets(arena, "{\"request\":{\"action\":\"status\",\"agent\":\"\"}}")) == .none);

    for ([_][]const u8{
        "{bad",
        "{\"action\":\"run\"}",
        "{\"request\":{\"action\":\"status\"},\"sibling\":true}",
        "{\"action\":\"close\",\"agents\":[]}",
        "{\"action\":\"close\",\"agents\":[\"a\",\"\"]}",
        "{\"action\":\"close\",\"agent\":\"\"}",
        "{\"action\":\"stop\",\"agent\":\"\"}",
        "{\"action\":\"message\",\"agent\":\"\",\"message\":\"x\"}",
        "{\"action\":\"close\",\"agent\":\"a\",\"agents\":[\"b\"]}",
    }) |bad| {
        try std.testing.expect((try parseTargets(arena, bad)) == .unknown);
    }
}
