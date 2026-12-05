const std = @import("std");
const builtin = @import("builtin");
const command_policy = @import("command_policy.zig");
const managed_execution = @import("../execution/managed_execution.zig");
const file_mutation_contract = @import("../../host/tools/file_mutation_contract.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const text_utils = @import("../shared/text_utils.zig");
const shared_theme = @import("../shared/theme.zig");
const tool_args = @import("tool_args.zig");
const tool_dispatch = @import("tool_dispatch.zig");
const toolbox = @import("toolbox.zig");
const terminal_contracts = @import("../terminal/contracts.zig");
const terminal_client_runtime = @import("../terminal/client.zig");
const terminal_ui_projection = @import("../terminal/ui_projection.zig");
const types = @import("../shared/types.zig");
const test_builtin_tools = if (builtin.is_test)
    @import("../../builtins/tools.zig")
else
    struct {};

const Allocator = std.mem.Allocator;
const ToolCall = types.ToolCall;
const max_run_command_activity_bytes = 120;
const max_run_command_activity_source_bytes = max_run_command_activity_bytes * max_run_command_activity_bytes;
pub const max_run_command_reflow_bytes = max_run_command_activity_source_bytes;

pub const ToolActionInput = struct {
    tool_registry: tool_dispatch.Registry,
    call: ToolCall,
    workspace_root: []const u8 = "",
    display_target: ?[]const u8 = null,
    is_available_dynamic_mcp_tool: bool = false,
    command_placement: ?types.CommandPlacement = null,
};

/// Formats a command action label with its non-local placement suffix (`"on remote"`,
/// `"on isolated"`). Local or unplaced runs keep `base_label` unchanged.
/// Returned slices either borrow `base_label` or live in `alloc`.
pub fn formatCommandPlacementLabel(
    alloc: Allocator,
    base_label: []const u8,
    placement: ?types.CommandPlacement,
) Allocator.Error![]const u8 {
    const value = placement orelse return base_label;
    const suffix = value.runnerPhrase() orelse return base_label;
    return alloc.print("{s} {s}", .{ base_label, suffix });
}

pub const SubagentActionState = union(enum) {
    identity,
    active,
    pending,
    completed,
    feedback: types.SteeringDelivery,
    stopped: []const u8,
};

pub const SubagentAction = struct {
    label: []u8,
    detail: []u8,

    pub fn deinit(self: SubagentAction, alloc: Allocator) void {
        alloc.free(self.label);
        alloc.free(self.detail);
    }
};

/// The caller owns the returned label and detail. Invalid requests have no projection.
pub fn subagentAction(
    alloc: Allocator,
    call: ToolCall,
    state: SubagentActionState,
) Allocator.Error!?SubagentAction {
    if (!std.mem.eql(u8, call.name, "subagent")) return null;
    var scratch_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer mem_utils.deinit_arena(scratch_state);
    const scratch = scratch_state.allocator();
    const outer = tool_args.parseToolArgsObject(scratch, call.arguments_json) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    const args = (try tool_args.unwrapRequest(scratch, outer)) orelse return null;
    const action = tool_args.optionalStringArg(args, "action") orelse return null;
    // Every other action says what it does to whom, with nothing to preview.
    if (action_words.get(action)) |words| {
        const named = try namedTarget(scratch, args, action);
        // A call that concerns every subagent, a wait or a status that names
        // none, names them when its host listed them in the call's
        // `resolved_display_target`; without the list it says "subagents".
        const roster = if (words.target != null or named.name == null) call.resolved_display_target else null;
        const raw_target = roster orelse words.target orelse named.name orelse words.no_agent orelse return null;
        const target = try text_utils.encodeTerminalSafe(scratch, raw_target, if (roster != null or named.many) 96 else 64);
        const label = switch (state) {
            .active, .pending => try alloc.print("{s} {s}", .{ words.doing, target.bytes }),
            .stopped => |reason| if (std.mem.eql(u8, reason, "Failed"))
                try alloc.print("couldn't {s} {s}", .{ words.verb, target.bytes })
            else
                try alloc.print("{s} {s}", .{ reason, target.bytes }),
            .identity, .completed, .feedback => try alloc.print("{s} {s}", .{ words.done, target.bytes }),
        };
        errdefer alloc.free(label);
        return .{ .label = label, .detail = try alloc.dupe(u8, "") };
    }
    // Otherwise only a message names a subagent and carries text to preview.
    if (!std.mem.eql(u8, action, "message")) return null;
    const raw_name = tool_args.optionalStringArg(args, "agent") orelse return null;
    const raw_preview = tool_args.optionalStringArg(args, "message") orelse return null;
    const name = try text_utils.encodeTerminalSafe(scratch, raw_name, 64);
    const preview = try subagentPreview(scratch, raw_preview);
    const label = switch (state) {
        .identity => try alloc.dupe(u8, name.bytes),
        .active => try alloc.print("{s} working", .{name.bytes}),
        .pending => try alloc.print("{s} still running", .{name.bytes}),
        // The message returns before the subagent works on it; its reply
        // arrives later, as a report.
        .completed => try alloc.print("sent to {s}", .{name.bytes}),
        .feedback => |delivery| try alloc.print("{s} feedback {s}", .{ name.bytes, switch (delivery) {
            .queued => "queued",
            .applied => "applied",
            .not_applied => "not applied",
        } }),
        .stopped => |reason| if (std.mem.eql(u8, reason, "Failed"))
            try alloc.print("{s} failed", .{name.bytes})
        else if (std.mem.eql(u8, reason, "Busy"))
            try alloc.print("{s} busy; message not sent", .{name.bytes})
        else if (std.mem.eql(u8, reason, "Cancelled") or std.mem.eql(u8, reason, "Interrupted"))
            try alloc.print("{s} interrupted", .{name.bytes})
        else
            try alloc.print("{s} {s}", .{ reason, name.bytes }),
    };
    errdefer alloc.free(label);
    const detail = if (preview.len == 0)
        try alloc.dupe(u8, "")
    else
        try alloc.print("· {s}", .{preview});
    return .{ .label = label, .detail = detail };
}

/// How a subagent row words an action other than a message: what it names
/// always (`target`), or when the call names no agent (`no_agent`).
const ActionWords = struct {
    verb: []const u8,
    doing: []const u8,
    done: []const u8,
    target: ?[]const u8 = null,
    no_agent: ?[]const u8 = null,
};

const action_words = std.StaticStringMap(ActionWords).initComptime(.{
    .{ "close", ActionWords{ .verb = "close", .doing = "closing", .done = "closed" } },
    .{ "stop", ActionWords{ .verb = "stop", .doing = "stopping", .done = "stopped" } },
    .{ "status", ActionWords{ .verb = "check", .doing = "checking", .done = "checked", .no_agent = "subagents" } },
    // A wait takes every report, whatever agent it names.
    .{ "wait", ActionWords{ .verb = "wait for", .doing = "waiting for", .done = "waited for", .target = "subagents" } },
});

/// Which of its caller's subagents a `subagent` call concerns when it
/// concerns them all, so its row can name them: those working for a `wait`,
/// whose reports it waits for, and every open one for a `status` that names
/// none. Null for any other call.
pub const SubagentRoster = enum { working, open };

pub fn subagentRoster(call: ToolCall) Allocator.Error!?SubagentRoster {
    if (!std.mem.eql(u8, call.name, "subagent")) return null;
    var scratch_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer mem_utils.deinit_arena(scratch_state);
    const scratch = scratch_state.allocator();
    const outer = tool_args.parseToolArgsObject(scratch, call.arguments_json) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    const args = (try tool_args.unwrapRequest(scratch, outer)) orelse return null;
    const action = tool_args.optionalStringArg(args, "action") orelse return null;
    if (std.mem.eql(u8, action, "wait")) return .working;
    if (std.mem.eql(u8, action, "status") and namedAgent(args, action) == null) return .open;
    return null;
}

const NamedTarget = struct {
    name: ?[]const u8 = null,
    many: bool = false,
};

fn namedTarget(scratch: Allocator, args: std.json.ObjectMap, action: []const u8) Allocator.Error!NamedTarget {
    if (namedAgent(args, action)) |agent| return .{ .name = agent, .many = false };
    if (!std.mem.eql(u8, action, "close")) return .{};
    const raw_agents = args.get("agents") orelse return .{};
    if (raw_agents != .array or raw_agents.array.items.len == 0) return .{};
    var joined: std.ArrayList(u8) = .empty;
    for (raw_agents.array.items) |item| {
        if (item != .string or item.string.len == 0) return .{};
        if (joined.items.len > 0) try joined.appendSlice(scratch, ", ");
        try joined.appendSlice(scratch, item.string);
    }
    return .{ .name = joined.items, .many = true };
}

/// The `agent` a `subagent` call of `action` names, or null. The decoder reads
/// an empty `agent` on a `status` or a `wait` as none, so such a call's row
/// reads as it does without the key. A `stop`, `close`, or `message` needs an
/// agent, so for those an empty one stays as written.
fn namedAgent(args: std.json.ObjectMap, action: []const u8) ?[]const u8 {
    const agent = tool_args.optionalStringArg(args, "agent") orelse return null;
    const optional = std.mem.eql(u8, action, "status") or std.mem.eql(u8, action, "wait");
    return if (agent.len == 0 and optional) null else agent;
}

/// The `agent` a `subagent` call names, read from its arguments while they
/// still stream in and may stop anywhere: the `request` object's, or the
/// call's own when it has no `request`. Null until that name is a complete
/// string, and for a name with an escape in it, which a row would show
/// wrongly; the finished call's row names it once its arguments parse. The
/// result is a slice of `json`.
pub fn subagentStreamedAgent(json: []const u8) ?[]const u8 {
    return streamedStringField(json, "agent", 1, 2);
}

/// The `action` a `subagent` call names, read as `subagentStreamedAgent`
/// reads its `agent`, so a streaming row can say what the call does.
pub fn subagentStreamedAction(json: []const u8) ?[]const u8 {
    return streamedStringField(json, "action", 1, 2);
}

/// The value a builtin call's row names, read from its arguments while they
/// still stream in: the top-level string its label kind names, such as a
/// read's `path` or a web search's `query`. Null until that value is a
/// complete string, for one with an escape in it, and for the kinds whose
/// value is not such a string: a shell call's `action` and `command`, and
/// what `toolbox` and `subagent` calls name, which have their own readers.
/// The result is a slice of `json`.
pub fn streamedLabelValue(kind: tool_dispatch.LabelArgKind, json: []const u8) ?[]const u8 {
    return streamedStringField(json, streamedLabelKey(kind) orelse return null, 1, 1);
}

/// The value a toolbox run of a builtin tool's row names, read from the
/// run's `arguments` while they still stream in, as `streamedLabelValue`
/// reads a direct call's: the string `kind` names in that object, such as
/// the `url` a web fetch reads. Null as there, and for arguments written as
/// JSON text, whose quotes are escapes. The result is a slice of `json`.
pub fn streamedRunLabelValue(kind: tool_dispatch.LabelArgKind, json: []const u8) ?[]const u8 {
    return streamedStringFieldIn(json, "arguments", streamedLabelKey(kind) orelse return null, 2, 2);
}

/// The argument whose string value a row of `kind` names, or null for the
/// kinds whose value is not such a string.
fn streamedLabelKey(kind: tool_dispatch.LabelArgKind) ?[]const u8 {
    return switch (kind) {
        .none, .action, .command, .session_id, .open, .run, .search => null,
        .name, .path, .pattern, .url, .description, .source, .resource, .query, .server, .selector => @tagName(kind),
    };
}

/// What a `toolbox` call does, read from its arguments while they still
/// stream in: the first of its own `run`, `search`, and `open` keys whose
/// value is a whole string, with no escape in it, as a JSON object with that
/// one key, so its row can read as the finished call's will. A search with
/// no words yet may list one server's tools, so it waits. Null until then.
/// The caller owns the result.
pub fn toolboxStreamedAction(alloc: std.mem.Allocator, json: []const u8) !?[]const u8 {
    for ([_][]const u8{ "run", "search", "open" }) |key| {
        const value = streamedStringField(json, key, 1, 1) orelse continue;
        if (std.mem.eql(u8, key, "search") and std.mem.trim(u8, value, " \t\r\n").len == 0) continue;
        return try std.mem.concat(alloc, u8, &.{ "{\"", key, "\":\"", value, "\"}" });
    }
    return null;
}

/// The value of `key` in `json` at a depth from `min_depth` to `max_depth`,
/// read while the JSON still streams in and may stop anywhere. Null until
/// that value is a complete string, and for one with an escape in it, which
/// a row would show wrongly. The result is a slice of `json`.
fn streamedStringField(json: []const u8, key: []const u8, min_depth: usize, max_depth: usize) ?[]const u8 {
    return streamedStringFieldIn(json, null, key, min_depth, max_depth);
}

/// `streamedStringField`, with `key` only counted inside the object that is
/// the value of the top-level key `parent` when one is given, so a depth of
/// 2 is that object's own keys.
fn streamedStringFieldIn(json: []const u8, parent: ?[]const u8, key: []const u8, min_depth: usize, max_depth: usize) ?[]const u8 {
    // Each open object or array, so a key is known from a value.
    var containers: [8]u8 = undefined;
    var depth: usize = 0;
    var expect_key = false;
    var after_key = false;
    // Whether the value being read is the top-level `parent`'s, and whether
    // the read is inside that object.
    var after_parent = false;
    var in_parent = parent == null;
    var i: usize = 0;
    while (i < json.len) {
        const byte = json[i];
        switch (byte) {
            '{', '[' => {
                if (depth == containers.len) return null;
                if (after_parent and byte == '{') in_parent = true;
                after_parent = false;
                containers[depth] = byte;
                depth += 1;
                expect_key = byte == '{';
                after_key = false;
                i += 1;
            },
            '}', ']' => {
                if (depth == 0) return null;
                depth -= 1;
                if (parent != null and depth < 2) in_parent = false;
                expect_key = false;
                after_key = false;
                after_parent = false;
                i += 1;
            },
            ',' => {
                expect_key = depth > 0 and containers[depth - 1] == '{';
                after_key = false;
                after_parent = false;
                i += 1;
            },
            '"' => {
                const start = i + 1;
                var end = start;
                var escaped = false;
                while (end < json.len and json[end] != '"') {
                    if (json[end] == '\\') {
                        escaped = true;
                        end += 1;
                    }
                    end += 1;
                }
                // The string is still streaming in.
                if (end >= json.len) return null;
                const text = json[start..end];
                i = end + 1;
                if (expect_key) {
                    expect_key = false;
                    after_key = !escaped and in_parent and depth >= min_depth and depth <= max_depth and std.mem.eql(u8, text, key);
                    after_parent = if (parent) |name| !escaped and depth == 1 and std.mem.eql(u8, text, name) else false;
                } else {
                    if (after_key) return if (escaped or text.len == 0) null else text;
                    after_key = false;
                    after_parent = false;
                }
            },
            ':', ' ', '\t', '\n', '\r' => i += 1,
            else => {
                // A number or literal is no name.
                after_key = false;
                after_parent = false;
                i += 1;
            },
        }
    }
    return null;
}

/// `{"path":"notes.txt","note":...}` with a 32 KiB note, so a parse of the
/// arguments is far larger than any line a row shows. The caller frees it.
fn largeReadArguments(alloc: Allocator) ![]u8 {
    var args: std.Io.Writer.Allocating = .init(alloc);
    errdefer args.deinit();
    try args.writer.writeAll("{\"path\":\"notes.txt\",\"note\":\"");
    for (0..32 * 1024 / "a line\\n".len) |_| try args.writer.writeAll("a line\\n");
    try args.writer.writeAll("\"}");
    return args.toOwnedSlice();
}

test "a row's line leaves only itself in the caller's arena, not the parse of the call" {
    const registry = test_builtin_tools.advertisement_set.registry;
    const arguments = try largeReadArguments(std.testing.allocator);
    defer std.testing.allocator.free(arguments);
    const read: ToolCall = .{ .id = "r", .name = "read_file", .arguments_json = arguments };
    const Helper = enum { plain_action, short_target, source_label, permission_label };
    for (std.enums.values(Helper)) |helper| {
        var turn: testing_allocator.TurnArena = .init();
        defer turn.deinit();
        const line: []const u8 = switch (helper) {
            .plain_action => try formatPlainAction(turn.allocator(), .{ .tool_registry = registry, .call = read }),
            .short_target => try formatShortSafeTarget(turn.allocator(), .{ .tool_registry = registry, .call = read }),
            .source_label => (try savedOutputSourceLabel(turn.allocator(), registry, "", read)).?,
            .permission_label => try formatPermissionLabel(turn.allocator(), registry, read),
        };
        try std.testing.expect(std.mem.find(u8, line, "notes.txt") != null);
        try std.testing.expect(turn.requested_bytes < 4096);
    }

    var message: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer message.deinit();
    try message.writer.writeAll("{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"");
    for (0..32 * 1024 / "a line\\n".len) |_| try message.writer.writeAll("a line\\n");
    try message.writer.writeAll("\"}");
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    const action = (try subagentAction(turn.allocator(), .{ .id = "s", .name = "subagent", .arguments_json = message.written() }, .active)).?;
    try std.testing.expectEqualStrings("reviewer working", action.label);
    try std.testing.expect(std.mem.startsWith(u8, action.detail, "· a line"));
    try std.testing.expect(turn.requested_bytes < 4096);
}

test "a streaming toolbox call names its action once its whole value arrives" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { json: []const u8, action: ?[]const u8 }{
        .{ .json = "", .action = null },
        .{ .json = "{\"run\":\"glob", .action = null },
        .{ .json = "{\"run\":\"glob_files\"", .action = "{\"run\":\"glob_files\"}" },
        .{ .json = "{\"run\":\"mcp_fixture_echo\",\"arguments\":{\"te", .action = "{\"run\":\"mcp_fixture_echo\"}" },
        .{ .json = "{\"search\":\"list fi", .action = null },
        .{ .json = "{\"search\":\"list files\"", .action = "{\"search\":\"list files\"}" },
        // An empty search may list one server's tools, so it waits.
        .{ .json = "{\"search\":\"\",\"ser", .action = null },
        .{ .json = "{\"open\":\"fixture\",\"res", .action = "{\"open\":\"fixture\"}" },
        // Only the call's own keys count, not ones inside its arguments.
        .{ .json = "{\"arguments\":{\"run\":\"x\"},\"run\":\"gl", .action = null },
        .{ .json = "{\"run\":\"a\\u001b[2J\"", .action = null },
    };
    for (cases) |case| {
        const got = try toolboxStreamedAction(alloc, case.json);
        defer if (got) |bytes| alloc.free(bytes);
        if (case.action) |want| {
            try std.testing.expectEqualStrings(want, got orelse return error.TestExpectedEqual);
        } else {
            try std.testing.expect(got == null);
        }
    }
}

test "a streaming toolbox run names its tool's target once that whole value arrives in its arguments" {
    const Kind = tool_dispatch.LabelArgKind;
    const cases = [_]struct { kind: Kind = .url, json: []const u8, value: ?[]const u8 }{
        .{ .json = "{\"run\":\"web_fetch\",", .value = null },
        .{ .json = "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"http://127.0.0.1/pa", .value = null },
        .{ .json = "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"http://127.0.0.1/page\"", .value = "http://127.0.0.1/page" },
        .{ .json = "{\"run\":\"web_fetch\",\"arguments\": {\"max_bytes\":10, \"url\" : \"http://127.0.0.1/page\"}}", .value = "http://127.0.0.1/page" },
        .{ .kind = .query, .json = "{\"arguments\":{\"query\":\"zig release notes\"},\"run\":\"web_sea", .value = "zig release notes" },
        // A value with an escape in it would read wrongly, and arguments
        // written as JSON text are all escapes, so the row waits.
        .{ .kind = .path, .json = "{\"run\":\"read_file\",\"arguments\":{\"path\":\"a\\\"b\"", .value = null },
        .{ .kind = .path, .json = "{\"run\":\"read_file\",\"arguments\":\"{\\\"path\\\":\\\"notes.txt\\\"}\"", .value = null },
        // Only the run's own arguments count: not the call's own keys, not
        // another object, and not one nested in its arguments.
        .{ .json = "{\"url\":\"http://a/top\",\"run\":\"web_fetch\",\"arguments\":{\"u", .value = null },
        .{ .json = "{\"other\":{\"url\":\"http://a/other\"},\"run\":\"web_fetch\"", .value = null },
        .{ .json = "{\"run\":\"web_fetch\",\"arguments\":{\"headers\":{\"url\":\"http://a/deep\"},\"u", .value = null },
        .{ .json = "{\"run\":\"web_fetch\",\"arguments\":{\"headers\":{\"url\":\"http://a/deep\"},\"url\":\"http://a/own\"", .value = "http://a/own" },
        // A kind whose value is not such a string never names one.
        .{ .kind = .command, .json = "{\"run\":\"shell\",\"arguments\":{\"command\":\"ls\"", .value = null },
    };
    for (cases) |case| {
        errdefer std.debug.print("json: {s}\n", .{case.json});
        const got = streamedRunLabelValue(case.kind, case.json);
        if (case.value) |want| {
            try std.testing.expectEqualStrings(want, got orelse return error.TestExpectedEqual);
        } else {
            try std.testing.expect(got == null);
        }
    }
    // A direct call's reader still reads only the call's own keys.
    try std.testing.expect(streamedLabelValue(.url, "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"http://127.0.0.1/page\"") == null);
    try std.testing.expectEqualStrings("http://a/top", streamedLabelValue(.url, "{\"url\":\"http://a/top\",\"arguments\":{\"url\":\"x\"").?);
}

test "a streaming subagent call names its agent once the whole name arrives" {
    const cases = [_]struct { json: []const u8, agent: ?[]const u8 }{
        .{ .json = "", .agent = null },
        .{ .json = "{\"request\":{\"action\":\"message\",\"ag", .agent = null },
        .{ .json = "{\"request\":{\"action\":\"message\",\"agent\":\"revi", .agent = null },
        .{ .json = "{\"request\":{\"action\":\"message\",\"agent\":\"reviewer\"", .agent = "reviewer" },
        .{ .json = "{\"request\": {\"action\": \"message\", \"agent\" : \"reviewer\", \"message\": \"Rev", .agent = "reviewer" },
        .{ .json = "{\"action\":\"close\",\"agent\":\"tester\"}", .agent = "tester" },
        // The message comes first and quotes a key; only the request's own
        // key counts.
        .{ .json = "{\"request\":{\"message\":\"say \\\"agent\\\":\\\"x\\\"\",\"agent\":\"builder\"", .agent = "builder" },
        .{ .json = "{\"request\":{\"message\":\"say \\\"agent\\\":\\\"x\\\"", .agent = null },
        .{ .json = "{\"request\":{\"agent\":\"a\\u001b[2J\"", .agent = null },
        .{ .json = "{\"request\":{\"agent\":7,\"message\":\"x\"", .agent = null },
        .{ .json = "{\"request\":{\"agent\":\"\"", .agent = null },
        .{ .json = "{\"request\":{\"options\":{\"inner\":{\"agent\":\"deep\"}}", .agent = null },
        .{ .json = "{\"agent\"", .agent = null },
    };
    for (cases) |case| {
        const got = subagentStreamedAgent(case.json);
        if (case.agent) |want| {
            try std.testing.expectEqualStrings(want, got orelse return error.TestExpectedAgent);
        } else {
            try std.testing.expect(got == null);
        }
    }
}

test "a streaming subagent call names its action once the whole action arrives" {
    const cases = [_]struct { json: []const u8, action: ?[]const u8 }{
        .{ .json = "{\"request\":{\"agent\":\"reviewer\",\"act", .action = null },
        .{ .json = "{\"request\":{\"action\":\"wai", .action = null },
        .{ .json = "{\"request\":{\"action\":\"wait\"", .action = "wait" },
        .{ .json = "{\"agent\":\"tester\",\"action\":\"close\"", .action = "close" },
        .{ .json = "{\"request\":{\"message\":\"\\\"action\\\":\\\"close\\\"\",\"action\":\"message\"", .action = "message" },
    };
    for (cases) |case| {
        const got = subagentStreamedAction(case.json);
        if (case.action) |want| {
            try std.testing.expectEqualStrings(want, got orelse return error.TestExpectedAction);
        } else {
            try std.testing.expect(got == null);
        }
    }
}

test "subagent rows name the subagents a call concerns when their host listed them" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { args: []const u8, state: SubagentActionState, label: []const u8 }{
        .{ .args = "{\"action\":\"wait\"}", .state = .active, .label = "waiting for reviewer, builder" },
        .{ .args = "{\"request\":{\"action\":\"wait\"}}", .state = .completed, .label = "waited for reviewer, builder" },
        .{ .args = "{\"action\":\"wait\",\"agent\":\"tester\"}", .state = .active, .label = "waiting for reviewer, builder" },
        .{ .args = "{\"action\":\"status\"}", .state = .active, .label = "checking reviewer, builder" },
        .{ .args = "{\"action\":\"status\"}", .state = .completed, .label = "checked reviewer, builder" },
        // A call that names its agent keeps that name.
        .{ .args = "{\"action\":\"status\",\"agent\":\"tester\"}", .state = .completed, .label = "checked tester" },
        .{ .args = "{\"action\":\"close\",\"agent\":\"tester\"}", .state = .completed, .label = "closed tester" },
    };
    for (cases) |case| {
        const call: ToolCall = .{ .id = "child", .name = "subagent", .arguments_json = case.args, .resolved_display_target = "reviewer, builder" };
        const action = (try subagentAction(alloc, call, case.state)).?;
        defer action.deinit(alloc);
        try std.testing.expectEqualStrings(case.label, action.label);
    }
    const unsafe: ToolCall = .{ .id = "child", .name = "subagent", .arguments_json = "{\"action\":\"wait\"}", .resolved_display_target = "a\x1b[2J, b" };
    const action = (try subagentAction(alloc, unsafe, .active)).?;
    defer action.deinit(alloc);
    try std.testing.expect(text_utils.isTerminalSafe(action.label));
}

test "a finished wait or status row names the subagents its saved result lists" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { args: []const u8, output: []const u8, line: ?[]const u8 }{
        .{ .args = "{\"action\":\"wait\"}", .output = "{\"ok\":true,\"result\":\"A report or message arrived.\",\"error_code\":null,\"subagents\":[\"reviewer\",\"builder\"]}", .line = "waited for reviewer, builder" },
        .{ .args = "{\"request\":{\"action\":\"status\"}}", .output = "{\"ok\":true,\"result\":\"reviewer: idle\",\"error_code\":null,\"subagents\":[\"reviewer\"]}", .line = "checked reviewer" },
        // Saved before results listed them, or with none to list.
        .{ .args = "{\"action\":\"wait\"}", .output = "{\"ok\":true,\"result\":\"A report or message arrived.\",\"error_code\":null}", .line = null },
        .{ .args = "{\"action\":\"wait\"}", .output = "{\"ok\":true,\"result\":\"x\",\"subagents\":[]}", .line = null },
        .{ .args = "{\"action\":\"wait\"}", .output = "{\"ok\":false,\"error_code\":\"wait_unavailable\",\"subagents\":[\"reviewer\"]}", .line = null },
        .{ .args = "{\"action\":\"wait\"}", .output = "{\"ok\":true,\"subagents\":[\"reviewer\",7]}", .line = null },
        // A call about one subagent keeps its own row.
        .{ .args = "{\"action\":\"status\",\"agent\":\"tester\"}", .output = "{\"ok\":true,\"result\":\"tester: idle\",\"subagents\":[\"reviewer\"]}", .line = null },
    };
    for (cases) |case| {
        const call: ToolCall = .{ .id = "c", .name = "subagent", .arguments_json = case.args };
        const line = try subagentStatusLine(alloc, call, case.output);
        defer if (line) |value| alloc.free(value);
        if (case.line) |want| {
            try std.testing.expectEqualStrings(want, line orelse return error.TestExpectedLine);
        } else {
            try std.testing.expect(line == null);
        }
    }
    const unsafe = (try subagentStatusLine(alloc, .{ .id = "c", .name = "subagent", .arguments_json = "{\"action\":\"wait\"}" }, "{\"ok\":true,\"subagents\":[\"a\\u001b[2J\"]}")).?;
    defer alloc.free(unsafe);
    try std.testing.expect(text_utils.isTerminalSafe(unsafe));
}

test "only a wait and a status that names no agent concern every subagent" {
    const cases = [_]struct { name: []const u8 = "subagent", args: []const u8, roster: ?SubagentRoster }{
        .{ .args = "{\"action\":\"wait\"}", .roster = .working },
        .{ .args = "{\"request\":{\"action\":\"wait\",\"agent\":\"tester\"}}", .roster = .working },
        .{ .args = "{\"request\":\"{\\\"action\\\":\\\"wait\\\"}\"}", .roster = .working },
        .{ .args = "{\"request\":\"[1]\"}", .roster = null },
        .{ .args = "{\"action\":\"status\"}", .roster = .open },
        .{ .args = "{\"action\":\"status\",\"agent\":\"tester\"}", .roster = null },
        .{ .args = "{\"action\":\"message\",\"agent\":\"tester\",\"message\":\"hi\"}", .roster = null },
        .{ .args = "{\"action\":\"close\",\"agent\":\"tester\"}", .roster = null },
        .{ .args = "{", .roster = null },
        .{ .name = "shell", .args = "{\"action\":\"wait\"}", .roster = null },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.roster, try subagentRoster(.{ .id = "c", .name = case.name, .arguments_json = case.args }));
    }
}

test "an empty field the decoder reads as absent leaves every subagent row as it is without the field" {
    const alloc = std.testing.allocator;
    const all_five = "\"instructions\":\"\",\"report\":\"\",\"model\":\"\",\"effort\":\"\",\"profile\":\"\"";
    // Each pair is one call with and without its empty field, flat and inside
    // the `request` object.
    const pairs = [_]struct { without: []const u8, empty: []const u8 }{
        .{ .without = "{\"action\":\"status\"}", .empty = "{\"action\":\"status\",\"agent\":\"\"}" },
        .{ .without = "{\"request\":{\"action\":\"status\"}}", .empty = "{\"request\":{\"action\":\"status\",\"agent\":\"\"}}" },
        .{ .without = "{\"action\":\"wait\"}", .empty = "{\"action\":\"wait\",\"agent\":\"\"}" },
        .{ .without = "{\"request\":{\"action\":\"wait\"}}", .empty = "{\"request\":{\"action\":\"wait\",\"agent\":\"\"}}" },
        .{
            .without = "{\"action\":\"message\",\"agent\":\"worker\",\"message\":\"go\"}",
            .empty = "{\"action\":\"message\",\"agent\":\"worker\",\"message\":\"go\"," ++ all_five ++ "}",
        },
        .{
            .without = "{\"request\":{\"action\":\"message\",\"agent\":\"worker\",\"message\":\"go\"}}",
            .empty = "{\"request\":{\"action\":\"message\",\"agent\":\"worker\",\"message\":\"go\"," ++ all_five ++ "}}",
        },
    };
    const states = [_]SubagentActionState{ .active, .pending, .identity, .completed, .{ .stopped = "Failed" }, .{ .feedback = .queued } };
    const saved_result = "{\"ok\":true,\"result\":\"r\",\"error_code\":null,\"subagents\":[\"reviewer\",\"builder\"]}";
    for (pairs) |pair| {
        const without: ToolCall = .{ .id = "c", .name = "subagent", .arguments_json = pair.without };
        const empty: ToolCall = .{ .id = "c", .name = "subagent", .arguments_json = pair.empty };
        // The row names no roster, or the one its host listed.
        for ([_]?[]const u8{ null, "reviewer, builder" }) |target| {
            var left = without;
            var right = empty;
            left.resolved_display_target = target;
            right.resolved_display_target = target;
            for (states) |state| {
                const a = (try subagentAction(alloc, left, state)).?;
                defer a.deinit(alloc);
                const b = (try subagentAction(alloc, right, state)).?;
                defer b.deinit(alloc);
                try std.testing.expectEqualStrings(a.label, b.label);
                try std.testing.expectEqualStrings(a.detail, b.detail);
            }
        }
        try std.testing.expectEqual(try subagentRoster(without), try subagentRoster(empty));
        // The line a saved result gives its row after a resume.
        const line_without = try subagentStatusLine(alloc, without, saved_result);
        defer if (line_without) |value| alloc.free(value);
        const line_empty = try subagentStatusLine(alloc, empty, saved_result);
        defer if (line_empty) |value| alloc.free(value);
        if (line_without) |want| {
            try std.testing.expectEqualStrings(want, line_empty orelse return error.TestExpectedLine);
        } else {
            try std.testing.expect(line_empty == null);
        }
    }
    // The row of a status with no agent is the one the empty agent used to lose.
    const status = (try subagentAction(alloc, .{ .id = "c", .name = "subagent", .arguments_json = "{\"action\":\"status\",\"agent\":\"\"}" }, .active)).?;
    defer status.deinit(alloc);
    try std.testing.expectEqualStrings("checking subagents", status.label);
}

/// The preview a subagent row shows for `raw`: runs of whitespace, line
/// breaks included, become one space, made terminal-safe and cut to 120
/// bytes. Caller owns the result.
pub fn subagentPreview(alloc: Allocator, raw: []const u8) Allocator.Error![]u8 {
    var buffer: [124]u8 = undefined;
    var len: usize = 0;
    var pending_space = false;
    // Bound scanning even when a large request contains only whitespace.
    const source = raw[0..text_utils.utf8BackwardBoundary(raw, @min(raw.len, 16 * 1024))];
    for (source) |byte| {
        if (std.ascii.isWhitespace(byte)) {
            pending_space = len > 0;
            continue;
        }
        if (pending_space) {
            buffer[len] = ' ';
            len += 1;
            pending_space = false;
        }
        if (len == buffer.len) break;
        buffer[len] = byte;
        len += 1;
        if (len == buffer.len) break;
    }
    const encoded = try text_utils.encodeTerminalSafe(alloc, buffer[0..len], 120);
    return encoded.bytes;
}

/// The line a finished `subagent` call's row reads from its result, or null
/// when the row keeps its plain wording. Caller owns the result.
pub fn subagentStatusLine(alloc: Allocator, call: ToolCall, output: []const u8) Allocator.Error!?[]u8 {
    if (!std.mem.eql(u8, call.name, "subagent")) return null;
    var scratch_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer mem_utils.deinit_arena(scratch_state);
    return subagentStatusLineFromFacts(alloc, call, try subagentResultFacts(scratch_state.allocator(), output));
}

/// `subagentStatusLine` from what the result says (`subagentResultFacts`),
/// so a front end that has an outcome's facts words the same line: a wait,
/// or a status that names no agent, names the subagents its result lists,
/// so the row reads the same live and after a resume; a message names a
/// delivery fx knows when `ok` agrees with it; and a pending message that
/// went through says its subagent still runs. Caller owns the result.
pub fn subagentStatusLineFromFacts(alloc: Allocator, call: ToolCall, facts: types.SubagentOutcomeFacts) Allocator.Error!?[]u8 {
    if (!std.mem.eql(u8, call.name, "subagent")) return null;
    if (facts.roster) |names| if (names.len > 0 and try subagentRoster(call) != null) {
        const joined = try std.mem.join(alloc, ", ", names);
        defer alloc.free(joined);
        var named = call;
        named.resolved_display_target = joined;
        return formatSubagentPlainAction(alloc, named, .completed);
    };
    if (facts.delivery) |delivery| {
        const ok = facts.ok orelse return null;
        if (ok != (delivery != .not_applied)) return null;
        return formatSubagentPlainAction(alloc, call, .{ .feedback = delivery });
    }
    if (!facts.pending or facts.ok != true) return null;
    return formatSubagentPlainAction(alloc, call, .pending);
}

/// What a `subagent` call's result says, as the facts its row is worded from,
/// read with `subagentStatusLine`'s rules: `ok` when it is a bool; the roster
/// a successful result lists; a delivery fx knows; and `pending` when it is
/// true and no unknown delivery stops the row. Empty for a result that is no
/// JSON object. The roster's strings live in `alloc`.
pub fn subagentResultFacts(alloc: Allocator, output: []const u8) Allocator.Error!types.SubagentOutcomeFacts {
    var scratch_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer mem_utils.deinit_arena(scratch_state);
    const scratch = scratch_state.allocator();
    const result = std.json.parseFromSliceLeaky(std.json.Value, scratch, output, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => .{},
    };
    if (result != .object) return .{};
    var facts: types.SubagentOutcomeFacts = .{};
    if (result.object.get("ok")) |ok| if (ok == .bool) {
        facts.ok = ok.bool;
    };
    if (result.object.get("pending")) |pending| facts.pending = pending == .bool and pending.bool;
    if (tool_args.optionalStringArg(result.object, "delivery")) |value| {
        facts.delivery = std.meta.stringToEnum(types.SteeringDelivery, value);
        if (facts.delivery == null) facts.pending = false;
    }
    if (facts.ok == true) if (result.object.get("subagents")) |listed| if (listed == .array and listed.array.items.len > 0) {
        for (listed.array.items) |name| if (name != .string) return facts;
        const names = try alloc.alloc([]const u8, listed.array.items.len);
        for (listed.array.items, names) |name, *slot| slot.* = try alloc.dupe(u8, name.string);
        facts.roster = names;
    };
    return facts;
}

/// A `subagent` call's result's `error_code`, as the result writes it, or null
/// when it writes none. The code lives in `alloc`.
pub fn subagentErrorCode(alloc: Allocator, output: []const u8) Allocator.Error!?[]const u8 {
    var scratch_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer mem_utils.deinit_arena(scratch_state);
    const result = std.json.parseFromSliceLeaky(std.json.Value, scratch_state.allocator(), output, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    if (result != .object) return null;
    const code = tool_args.optionalStringArg(result.object, "error_code") orelse return null;
    return try alloc.dupe(u8, code);
}

/// Only structured child terminal failures change the failure label.
pub fn subagentFailureLabel(call: ToolCall, output: []const u8) Allocator.Error![]const u8 {
    if (!std.mem.eql(u8, call.name, "subagent")) return "Failed";
    var scratch_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer mem_utils.deinit_arena(scratch_state);
    const result = std.json.parseFromSliceLeaky(std.json.Value, scratch_state.allocator(), output, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => "Failed",
    };
    if (result != .object) return "Failed";
    const ok = result.object.get("ok") orelse return "Failed";
    if (ok != .bool or ok.bool) return "Failed";
    const code = tool_args.optionalStringArg(result.object, "error_code") orelse return "Failed";
    if (std.mem.eql(u8, code, "child_busy")) return "Busy";
    for ([_][]const u8{ "feedback_capacity", "operation_conflict", "override_after_create" }) |rejection| {
        if (std.mem.eql(u8, code, rejection)) return "Message not sent to";
    }
    return if (std.mem.eql(u8, code, "child_cancelled") or std.mem.eql(u8, code, "child_interrupted") or std.mem.eql(u8, code, "child_lost")) "Interrupted" else "Failed";
}

test "subagent pending result does not claim completion" {
    const alloc = std.testing.allocator;
    const call = ToolCall{ .id = "call", .name = "subagent", .arguments_json = "{\"action\":\"message\",\"agent\":\"worker\",\"message\":\"work\"}" };
    const line = (try subagentStatusLine(alloc, call, "{\"ok\":true,\"pending\":true}")).?;
    defer alloc.free(line);
    try std.testing.expectEqualStrings("worker still running · work", line);
    try std.testing.expect((try subagentStatusLine(alloc, call, "{\"ok\":true,\"result\":\"done\"}")) == null);
}

test "subagent rows project request identity state and bounded safe previews" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { args: []const u8, state: SubagentActionState, label: []const u8, detail: []const u8 }{
        .{ .args = "{\"request\":{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\" Check\\n cancellation\\tcleanup \"}}", .state = .active, .label = "reviewer working", .detail = "· Check cancellation cleanup" },
        .{ .args = "{\"request\":{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"Check replay\",\"instructions\":\"Never display this\"}}", .state = .completed, .label = "sent to reviewer", .detail = "· Check replay" },
        .{ .args = "{\"request\":\"{\\\"action\\\":\\\"message\\\",\\\"agent\\\":\\\"reviewer\\\",\\\"message\\\":\\\"Check text\\\"}\"}", .state = .active, .label = "reviewer working", .detail = "· Check text" },
        .{ .args = "{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"Check again\"}", .state = .{ .stopped = "Failed" }, .label = "reviewer failed", .detail = "· Check again" },
        .{ .args = "{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"Check again\"}", .state = .{ .stopped = "Cancelled" }, .label = "reviewer interrupted", .detail = "· Check again" },
        .{ .args = "{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"Check again\"}", .state = .{ .stopped = "Denied" }, .label = "Denied reviewer", .detail = "· Check again" },
        .{ .args = "{\"action\":\"close\",\"agent\":\"tester\"}", .state = .completed, .label = "closed tester", .detail = "" },
        .{ .args = "{\"action\":\"close\",\"agent\":\"tester\"}", .state = .active, .label = "closing tester", .detail = "" },
        .{ .args = "{\"action\":\"close\",\"agent\":\"tester\"}", .state = .{ .stopped = "Failed" }, .label = "couldn't close tester", .detail = "" },
        .{ .args = "{\"action\":\"stop\",\"agent\":\"tester\"}", .state = .active, .label = "stopping tester", .detail = "" },
        .{ .args = "{\"action\":\"stop\",\"agent\":\"tester\"}", .state = .completed, .label = "stopped tester", .detail = "" },
        .{ .args = "{\"action\":\"wait\"}", .state = .active, .label = "waiting for subagents", .detail = "" },
        .{ .args = "{\"action\":\"wait\"}", .state = .completed, .label = "waited for subagents", .detail = "" },
        .{ .args = "{\"action\":\"wait\"}", .state = .{ .stopped = "Cancelled" }, .label = "Cancelled subagents", .detail = "" },
        .{ .args = "{\"action\":\"wait\",\"agent\":\"tester\"}", .state = .active, .label = "waiting for subagents", .detail = "" },
        .{ .args = "{\"action\":\"close\",\"agent\":\"tester\"}", .state = .{ .stopped = "Denied" }, .label = "Denied tester", .detail = "" },
        .{ .args = "{\"action\":\"status\"}", .state = .completed, .label = "checked subagents", .detail = "" },
        .{ .args = "{\"action\":\"status\",\"agent\":\"tester\"}", .state = .{ .stopped = "Failed" }, .label = "couldn't check tester", .detail = "" },
    };
    for (cases) |case| {
        const action = (try subagentAction(alloc, .{ .id = "child", .name = "subagent", .arguments_json = case.args }, case.state)).?;
        defer action.deinit(alloc);
        try std.testing.expectEqualStrings(case.label, action.label);
        try std.testing.expectEqualStrings(case.detail, action.detail);
    }
    for ([_][]const u8{ "{", "[]", "{\"request\":null}", "{\"request\":\"[1]\"}", "{\"action\":\"inspect\"}", "{\"action\":\"message\",\"message\":\"hello\"}", "{\"action\":\"run\",\"task\":\"gone\"}", "{\"action\":\"stop\"}" }) |args| {
        try std.testing.expectEqual(@as(?SubagentAction, null), try subagentAction(alloc, .{ .id = "child", .name = "subagent", .arguments_json = args }, .active));
    }
    const unsafe = (try subagentAction(alloc, .{ .id = "child", .name = "subagent", .arguments_json = "{\"action\":\"message\",\"agent\":\"a\\u001b[2J\",\"message\":\"Check 日本語\\u001b[31m\"}" }, .active)).?;
    defer unsafe.deinit(alloc);
    try std.testing.expect(text_utils.isTerminalSafe(unsafe.label));
    try std.testing.expect(text_utils.isTerminalSafe(unsafe.detail));
    try std.testing.expect(std.mem.find(u8, unsafe.detail, "日本語") != null);
    const long = try subagentPreview(alloc, text_utils.repeat("日本語", 100));
    defer alloc.free(long);
    try std.testing.expect(long.len <= 120);
    try std.testing.expect(text_utils.isTerminalSafe(long));
    try std.testing.expect(std.mem.endsWith(u8, long, "..."));
}

test "subagent failure labels trust structured terminal codes only" {
    const call: ToolCall = .{ .id = "child", .name = "subagent", .arguments_json = "{}" };
    try std.testing.expectEqualStrings("Interrupted", try subagentFailureLabel(call, "{\"ok\":false,\"error_code\":\"child_interrupted\"}"));
    try std.testing.expectEqualStrings("Interrupted", try subagentFailureLabel(call, "{\"ok\":false,\"error_code\":\"child_cancelled\"}"));
    try std.testing.expectEqualStrings("Interrupted", try subagentFailureLabel(call, "{\"ok\":false,\"error_code\":\"child_lost\"}"));
    for ([_][]const u8{ "child_interrupted", "{", "<tool_result_preview>child_interrupted</tool_result_preview>", "{\"ok\":true,\"error_code\":\"child_interrupted\"}", "{\"ok\":false,\"error_code\":\"child_failed\"}" }) |output| {
        try std.testing.expectEqualStrings("Failed", try subagentFailureLabel(call, output));
    }
}

test "subagent receipts describe message delivery rather than child completion" {
    const alloc = std.testing.allocator;
    const call: ToolCall = .{ .id = "feedback", .name = "subagent", .arguments_json = "{\"request\":{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"check this\"}}" };
    for ([_]struct { output: []const u8, label: []const u8 }{
        .{ .output = "{\"ok\":true,\"delivery\":\"queued\"}", .label = "reviewer feedback queued · check this" },
        .{ .output = "{\"ok\":true,\"delivery\":\"applied\"}", .label = "reviewer feedback applied · check this" },
        .{ .output = "{\"ok\":false,\"delivery\":\"not_applied\"}", .label = "reviewer feedback not applied · check this" },
    }) |case| {
        const line = (try subagentStatusLine(alloc, call, case.output)).?;
        defer alloc.free(line);
        try std.testing.expectEqualStrings(case.label, line);
    }
    try std.testing.expect((try subagentStatusLine(alloc, call, "{\"ok\":false,\"delivery\":\"queued\"}")) == null);
    try std.testing.expect((try subagentStatusLine(alloc, call, "{\"ok\":false,\"pending\":true}")) == null);
    try std.testing.expectEqualStrings("Busy", try subagentFailureLabel(call, "{\"ok\":false,\"error_code\":\"child_busy\"}"));
}

test "a front end words a subagent row's line from the outcome's facts alone" {
    const alloc = std.testing.allocator;
    const wait: ToolCall = .{ .id = "w", .name = "subagent", .arguments_json = "{\"action\":\"wait\"}" };
    const message: ToolCall = .{ .id = "m", .name = "subagent", .arguments_json = "{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"check this\"}" };
    const roster = [_][]const u8{ "reviewer", "builder" };
    const cases = [_]struct { call: ToolCall, facts: types.SubagentOutcomeFacts, line: ?[]const u8 }{
        .{ .call = wait, .facts = .{ .ok = true, .roster = &roster }, .line = "waited for reviewer, builder" },
        .{ .call = wait, .facts = .{ .ok = true, .roster = &.{} }, .line = null },
        .{ .call = message, .facts = .{ .ok = true, .roster = &roster }, .line = null },
        .{ .call = message, .facts = .{ .ok = true, .delivery = .queued }, .line = "reviewer feedback queued · check this" },
        .{ .call = message, .facts = .{ .ok = false, .delivery = .not_applied }, .line = "reviewer feedback not applied · check this" },
        .{ .call = message, .facts = .{ .ok = false, .delivery = .queued }, .line = null },
        .{ .call = message, .facts = .{ .delivery = .queued, .pending = true }, .line = null },
        .{ .call = message, .facts = .{ .ok = true, .pending = true }, .line = "reviewer still running · check this" },
        .{ .call = message, .facts = .{ .ok = false, .pending = true }, .line = null },
        .{ .call = message, .facts = .{}, .line = null },
    };
    for (cases) |case| {
        const line = try subagentStatusLineFromFacts(alloc, case.call, case.facts);
        defer if (line) |value| alloc.free(value);
        if (case.line) |want| {
            try std.testing.expectEqualStrings(want, line orelse return error.TestExpectedLine);
        } else {
            try std.testing.expect(line == null);
        }
    }
}

test "a refusal's sentence for the model leaves its row's label as its code made it" {
    const call: ToolCall = .{ .id = "refused", .name = "subagent", .arguments_json = "{\"request\":{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"check this\"}}" };
    for ([_]struct { output: []const u8, label: []const u8 }{
        .{ .output = "{\"ok\":false,\"result\":\"The subagent is busy, and instructions can only be set while it is idle. Send the message again without instructions, or wait for its report and then send it with them.\",\"error_code\":\"child_busy\"}", .label = "Busy" },
        .{ .output = "{\"ok\":false,\"result\":\"model, effort and profile are fixed when a subagent is created, so this one keeps its own: send the message again without them. To change them, close it and start a new one, which loses its conversation.\",\"error_code\":\"override_after_create\"}", .label = "Message not sent to" },
        .{ .output = "{\"ok\":false,\"result\":\"No open subagent is named \\\"ghost\\\". You have no open subagents.\",\"error_code\":\"child_unavailable\"}", .label = "Failed" },
        .{ .output = "{\"ok\":false,\"result\":\"The subagent already has 64 of your messages waiting. Call wait for its report, then send this one again.\",\"error_code\":\"queue_full\"}", .label = "Failed" },
    }) |case| {
        try std.testing.expectEqualStrings(case.label, try subagentFailureLabel(call, case.output));
    }
}

/// The caller owns the returned plain subagent row.
pub fn formatSubagentPlainAction(alloc: Allocator, call: ToolCall, state: SubagentActionState) Allocator.Error!?[]u8 {
    const action = try subagentAction(alloc, call, state) orelse return null;
    defer action.deinit(alloc);
    return try alloc.print("{s}{s}{s}", .{ action.label, if (action.detail.len == 0) "" else " ", action.detail });
}

pub const RunCommandActivity = struct {
    detail: []const u8,
    compatibility_tool: ?*const tool_dispatch.Tool,
};

/// fx's own web search, or a provider's that a row counts as one: OpenAI's
/// `web_search_preview` and Google's `google_search`. A provider's search
/// under its own name, such as `exa_search`, is `isProviderSearchAlias`.
pub fn isWebSearchName(name: []const u8) bool {
    return std.mem.eql(u8, name, "web_search") or std.mem.eql(u8, name, "web_search_preview") or std.mem.eql(u8, name, "google_search");
}

pub fn isProviderSearchAlias(name: []const u8) bool {
    return std.mem.eql(u8, name, "exa_search") or
        std.mem.eql(u8, name, "perplexity_search") or
        std.mem.eql(u8, name, "parallel_search");
}

fn projectRunCommandActivitySource(
    command: []const u8,
    workspace_root_input: []const u8,
    storage: []u8,
) []const u8 {
    const display_command = stripNoopCurrentDirectoryPrefix(command);
    var workspace_root_end = workspace_root_input.len;
    while (workspace_root_end > 1 and workspace_root_input[workspace_root_end - 1] == '/') {
        workspace_root_end -= 1;
    }
    const workspace_root = workspace_root_input[0..workspace_root_end];
    const can_abbreviate_workspace = workspace_root.len > 1 and workspace_root[0] == '/';
    const source_limit = @min(display_command.len, max_run_command_activity_source_bytes);
    var source_index: usize = 0;
    var projected_len: usize = 0;
    var line_boundary_pending = false;

    while (source_index < source_limit) {
        const byte = display_command[source_index];
        if (byte == '\r' or byte == '\n') {
            line_boundary_pending = true;
            source_index += 1;
            continue;
        }
        if (line_boundary_pending and (byte == ' ' or byte == '\t')) {
            source_index += 1;
            continue;
        }
        if (line_boundary_pending) {
            line_boundary_pending = false;
            if (projected_len > 0) {
                storage[projected_len] = ' ';
                projected_len += 1;
                if (projected_len == storage.len) break;
            }
        }

        if (can_abbreviate_workspace and
            workspace_root.len <= source_limit - source_index and
            workspaceRootMatchesAt(display_command, workspace_root, source_index))
        {
            storage[projected_len] = '.';
            projected_len += 1;
            if (projected_len == storage.len) break;
            source_index += workspace_root.len;
            continue;
        }

        storage[projected_len] = byte;
        projected_len += 1;
        if (projected_len == storage.len) break;
        source_index += 1;
    }

    return storage[0..projected_len];
}

fn stripNoopCurrentDirectoryPrefix(command: []const u8) []const u8 {
    const prefix = "cd . &&";
    if (!std.mem.startsWith(u8, command, prefix)) return command;
    if (command.len == prefix.len or !std.ascii.isWhitespace(command[prefix.len])) return command;

    const remainder = std.mem.trimStart(u8, command[prefix.len..], " \t\r\n");
    return if (remainder.len > 0) remainder else command;
}

fn workspaceRootMatchesAt(command: []const u8, workspace_root: []const u8, index: usize) bool {
    if (!std.mem.startsWith(u8, command[index..], workspace_root)) return false;
    if (index > 0 and isPathTokenByte(command[index - 1])) return false;

    const next_index = index + workspace_root.len;
    if (next_index == command.len) return true;
    return command[next_index] == '/' or !isPathTokenByte(command[next_index]);
}

fn containsUnresolvedAbsolutePath(command: []const u8) bool {
    for (command, 0..) |byte, index| {
        if (byte != '/' or (index > 0 and isPathTokenByte(command[index - 1]))) continue;
        const suffix = command[index..];
        if (std.mem.startsWith(u8, suffix, "/dev/null") and
            (suffix.len == "/dev/null".len or !isPathTokenByte(suffix["/dev/null".len])))
        {
            continue;
        }
        return true;
    }
    return false;
}

fn isPathTokenByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or switch (byte) {
        '/', '-', '.', '_', '~' => true,
        else => false,
    };
}

/// The caller owns the returned allocation and must free it with `alloc`.
pub fn formatRunCommandPermissionLabel(
    alloc: Allocator,
    command: []const u8,
) ![]const u8 {
    var scratch_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer mem_utils.deinit_arena(scratch_state);
    const scratch = scratch_state.allocator();
    const encoded = try text_utils.encodeTerminalSafe(
        scratch,
        command,
        max_run_command_activity_bytes,
    );
    const suffix = try commandApprovalLabelSuffix(scratch, "shell", command);
    return alloc.print("shell.run {s}{s}", .{ encoded.bytes, suffix });
}

pub fn isAdvertisedDynamicMcpName(registry: tool_dispatch.Registry, name: []const u8, advertised: []const []const u8) bool {
    if (registry.lookup(name) != null) return false;
    for (advertised) |advertised_name| {
        if (std.mem.eql(u8, advertised_name, name)) return true;
    }
    return false;
}

/// Returns a borrowed static label when the call is a captured command.
pub fn runCommandCompletedActionLabel(
    alloc: Allocator,
    registry: tool_dispatch.Registry,
    call: ToolCall,
) !?[]const u8 {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, call.arguments_json, .{});
    defer parsed.deinit();
    if (parsed.value != .object or !isCapturedCommandCall(registry, call, parsed.value.object)) return null;
    const command = tool_args.optionalStringArg(parsed.value.object, "command") orelse return null;
    return if (try tool_dispatch.matchRunCommandCompatibility(registry, command)) |matched|
        matched.tool.completed_action_label
    else
        "Ran";
}

pub fn formatRunCommandActivity(
    alloc: Allocator,
    registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    call: ToolCall,
) !?RunCommandActivity {
    var scratch_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer mem_utils.deinit_arena(scratch_state);
    const scratch = scratch_state.allocator();

    const args = tool_args.parseToolArgsObject(scratch, call.arguments_json) catch return null;
    if (!isCapturedCommandCall(registry, call, args)) return null;
    const command = tool_args.optionalStringArg(args, "command") orelse return null;
    const detail = (try formatRunCommandDetailBounded(
        alloc,
        command,
        workspace_root,
        max_run_command_activity_bytes,
    )) orelse return null;
    return .{
        .detail = detail,
        .compatibility_tool = if (try tool_dispatch.matchRunCommandCompatibility(registry, command)) |matched| matched.tool else null,
    };
}

/// Formats a session launch command with the live terminal display target
/// projection's 120-byte budget, for replayed history where the live session
/// rows no longer exist. Returns null when `workspace_root` is empty and the
/// command contains an unresolved absolute path, matching the historical
/// command display guard; the caller falls back to the raw session id.
/// The caller owns the returned allocation.
pub fn formatHistoricalTerminalDisplayTarget(
    alloc: Allocator,
    command: []const u8,
    workspace_root: []const u8,
) !?[]u8 {
    return formatRunCommandDetailBounded(alloc, command, workspace_root, max_run_command_activity_bytes);
}

pub fn formatRunCommandDetailBounded(
    alloc: Allocator,
    command: []const u8,
    workspace_root: []const u8,
    max_encoded_bytes: usize,
) !?[]u8 {
    if (max_encoded_bytes == 0) return try alloc.dupe(u8, "");
    if (workspace_root.len == 0 and containsUnresolvedAbsolutePath(command)) return null;

    const effective_max = @min(max_encoded_bytes, max_run_command_activity_source_bytes - 1);
    const projected_storage = try alloc.alloc(u8, effective_max + 1);
    defer alloc.free(projected_storage);
    const projected = projectRunCommandActivitySource(command, workspace_root, projected_storage);
    const encoded = try text_utils.encodeTerminalSafe(alloc, projected, effective_max);
    return encoded.bytes;
}

/// The caller owns the returned allocation and must free it with `alloc`.
fn resolveTerminalDisplayTargetFromRows(
    alloc: Allocator,
    registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    call: ToolCall,
    rows: []const terminal_ui_projection.Row,
    max_encoded_bytes: usize,
) !?[]const u8 {
    var scratch_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer mem_utils.deinit_arena(scratch_state);
    const session_id = terminalDisplayTargetSessionId(
        scratch_state.allocator(),
        registry,
        call,
    ) orelse return null;
    return @as(?[]const u8, try resolveTerminalSessionTargetFromRows(
        alloc,
        workspace_root,
        session_id,
        rows,
        max_encoded_bytes,
    ));
}

fn terminalDisplayTargetSessionId(
    scratch: Allocator,
    registry: tool_dispatch.Registry,
    call: ToolCall,
) ?[]const u8 {
    const spec = registry.lookup(call.name) orelse return null;
    if (spec.executor_kind != .terminal) return null;
    const args = tool_args.parseToolArgsObject(
        scratch,
        call.arguments_json,
    ) catch return null;
    const presentation = tool_dispatch.presentationForArgs(spec.*, args);
    if (presentation.label_arg_kind != .session_id) return null;
    return tool_args.optionalStringArg(args, "session_id");
}

/// The caller owns the returned allocation and must free it with `alloc`.
fn resolveTerminalSessionTargetFromRows(
    alloc: Allocator,
    workspace_root: []const u8,
    session_id: []const u8,
    rows: []const terminal_ui_projection.Row,
    max_encoded_bytes: usize,
) ![]const u8 {
    for (rows) |row| {
        if (!std.mem.eql(u8, row.session_id, session_id)) continue;
        if (row.label.len == 0 or std.mem.eql(u8, row.label, session_id)) break;
        return try formatTerminalDisplayTarget(
            alloc,
            workspace_root,
            row.label,
            max_encoded_bytes,
        );
    }

    var encoded = try text_utils.encodeTerminalSafe(
        alloc,
        session_id,
        max_encoded_bytes -| "session ".len,
    );
    defer encoded.deinit(alloc);
    return try alloc.print("session {s}", .{encoded.bytes});
}

/// The caller owns the returned allocation and must free it with `alloc`.
pub fn resolveTerminalDisplayTarget(
    alloc: Allocator,
    registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    terminal_client: ?*terminal_client_runtime.Runtime,
    managed_executions: ?*managed_execution.Runtime,
    call: ToolCall,
) !?[]const u8 {
    return resolveTerminalDisplayTargetBounded(
        alloc,
        registry,
        workspace_root,
        terminal_client,
        managed_executions,
        call,
        max_run_command_activity_bytes,
    );
}

/// Resolves the session launch command at a caller-chosen storage bound. The
/// status line keeps the compact activity bound; the transcript stores the
/// reflow-bound variant so group projection can reclip to the live width.
/// The caller owns the returned allocation and must free it with `alloc`.
pub fn resolveTerminalDisplayTargetBounded(
    alloc: Allocator,
    registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    terminal_client: ?*terminal_client_runtime.Runtime,
    managed_executions: ?*managed_execution.Runtime,
    call: ToolCall,
    max_encoded_bytes: usize,
) !?[]const u8 {
    var scratch_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer mem_utils.deinit_arena(scratch_state);
    const session_id = terminalDisplayTargetSessionId(
        scratch_state.allocator(),
        registry,
        call,
    ) orelse return null;
    if (managed_executions) |executions| {
        if (try executions.captured_command_alloc(alloc, session_id)) |command| {
            defer alloc.free(command);
            if (command.len != 0) return try formatTerminalDisplayTarget(alloc, workspace_root, command, max_encoded_bytes);
        }
    }
    const runtime = terminal_client orelse return @as(?[]const u8, try resolveTerminalSessionTargetFromRows(
        alloc,
        workspace_root,
        session_id,
        &.{},
        max_encoded_bytes,
    ));
    var snapshot = try runtime.terminalProjection(std.heap.c_allocator);
    defer snapshot.deinit();
    return @as(?[]const u8, try resolveTerminalSessionTargetFromRows(
        alloc,
        workspace_root,
        session_id,
        snapshot.rows,
        max_encoded_bytes,
    ));
}

/// Returns the completed-action label a terminal-session call (interact,
/// stop) will use on its settled status line, or null when the call does not
/// present a session target. Borrows registry storage; no free needed.
pub fn terminalSessionCompletedActionLabel(
    registry: tool_dispatch.Registry,
    call: ToolCall,
) !?[]const u8 {
    const spec = registry.lookup(call.name) orelse return null;
    if (spec.executor_kind != .terminal) return null;
    var scratch_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer mem_utils.deinit_arena(scratch_state);
    const args = tool_args.parseToolArgsObject(scratch_state.allocator(), call.arguments_json) catch return null;
    const presentation = tool_dispatch.presentationForArgs(spec.*, args);
    if (presentation.label_arg_kind != .session_id) return null;
    return presentation.completed_action_label;
}

/// The caller owns the returned allocation and must free it with `alloc`.
fn formatTerminalDisplayTarget(
    alloc: Allocator,
    workspace_root: []const u8,
    raw: []const u8,
    max_encoded_bytes: usize,
) ![]u8 {
    if (max_encoded_bytes == 0) return try alloc.dupe(u8, "");
    const effective_max = @min(max_encoded_bytes, max_run_command_activity_source_bytes - 1);
    const projected_storage = try alloc.alloc(u8, effective_max + 1);
    defer alloc.free(projected_storage);
    const projected = projectRunCommandActivitySource(
        raw,
        workspace_root,
        projected_storage,
    );
    const encoded = try text_utils.encodeTerminalSafe(
        alloc,
        projected,
        effective_max,
    );
    return encoded.bytes;
}

/// The action label of an MCP tool's row while it runs, and once it ran.
pub const mcp_running_label = "Running MCP";
pub const mcp_ran_label = "Ran MCP";

/// A tool row's status line: a bold label, then the value in tool text.
/// The label is fx's own words. The value comes from outside fx, such as a
/// path, a query, or a tool name, so its control bytes are written as
/// visible escapes; text already escaped stays the same.
pub fn formatToolActionValue(alloc: Allocator, label: []const u8, value: []const u8) Allocator.Error![]u8 {
    return alloc.print("● {s}\x1b[0m {s}{f}\x1b[0m", .{ label, shared_theme.current().tool_stdout_style, text_utils.terminalSafe(value) });
}

/// The label of the row a call made through `fx mcp call` ends with.
pub fn bridgeCallRowLabel(outcome: types.BridgeCallOutcome) []const u8 {
    return switch (outcome) {
        .completed => mcp_ran_label,
        .cancelled => "Cancelled",
        .failed => "Failed",
    };
}

/// The status line of a call made through `fx mcp call` once it ended, the
/// same live and when a resume shows the row again.
pub fn bridgeCallRowSummary(alloc: Allocator, tool: []const u8, outcome: types.BridgeCallOutcome) Allocator.Error![]u8 {
    return formatToolActionValue(alloc, bridgeCallRowLabel(outcome), tool);
}

/// The caller owns the returned allocation and must free it with `alloc`.
pub fn formatPlainAction(alloc: Allocator, input: ToolActionInput) ![]const u8 {
    return (try plainAction(alloc, input, .line)).?;
}

/// What the call works on, as `formatPlainAction` names it after its verb,
/// such as a file, a command, or a search, with control bytes written as
/// visible text. Null for a subagent call, whose line names no target. The
/// caller owns the returned allocation and must free it with `alloc`.
pub fn plainActionTarget(alloc: Allocator, input: ToolActionInput) !?[]const u8 {
    return plainAction(alloc, input, .target);
}

const PlainActionPart = enum { line, target };

/// `formatPlainAction`'s line, `label [phrase] value`, or only its value.
fn plainActionPart(alloc: Allocator, part: PlainActionPart, label: []const u8, phrase: ?[]const u8, value: []const u8) ![]const u8 {
    return switch (part) {
        .target => alloc.print("{f}", .{text_utils.terminalSafe(value)}),
        .line => if (phrase) |runner|
            alloc.print("{s} {s} {f}", .{ label, runner, text_utils.terminalSafe(value) })
        else
            alloc.print("{s} {f}", .{ label, text_utils.terminalSafe(value) }),
    };
}

fn plainAction(alloc: Allocator, input: ToolActionInput, part: PlainActionPart) !?[]const u8 {
    var shown_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer shown_state.deinit();
    // A toolbox run of a built-in tool reads as a direct call of that tool.
    const call = try toolbox.shownBuiltinRun(shown_state.allocator(), input.tool_registry, input.call) orelse input.call;
    if (input.tool_registry.lookup(call.name) != null) {
        if (try formatSubagentPlainAction(alloc, call, .active)) |line| {
            if (part == .line) return line;
            alloc.free(line);
            return null;
        }
    }
    if (file_mutation_contract.isToolName(call.name)) {
        const spec = input.tool_registry.lookup(call.name) orelse
            return try plainActionPart(alloc, part, "Working:", null, call.name);
        return try plainActionPart(alloc, part, spec.action_label, null, input.display_target orelse spec.label_arg_default);
    }

    if (try formatRunCommandActivity(alloc, input.tool_registry, input.workspace_root, call)) |activity| {
        defer alloc.free(activity.detail);
        const action_label = if (activity.compatibility_tool) |tool| tool.action_label else "Running";
        const phrase = if (activity.compatibility_tool == null)
            if (input.command_placement) |placement| placement.runnerPhrase() else null
        else
            null;
        return try plainActionPart(alloc, part, action_label, phrase, activity.detail);
    }

    var scratch_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer mem_utils.deinit_arena(scratch_state);
    const scratch = scratch_state.allocator();

    const spec = input.tool_registry.lookup(call.name) orelse {
        if (isProviderSearchAlias(call.name)) {
            const args = tool_args.parseToolArgsObject(scratch, call.arguments_json) catch {
                return try plainActionPart(alloc, part, "Searching", null, "web");
            };
            return try plainActionPart(alloc, part, "Searching", null, try formatWebSearchActionDetail(scratch, args));
        }
        if (input.is_available_dynamic_mcp_tool) return try plainActionPart(alloc, part, "MCP:", null, call.name);
        return try plainActionPart(alloc, part, "Working:", null, call.name);
    };
    const args = tool_args.parseToolArgsObject(scratch, call.arguments_json) catch {
        return try plainActionPart(alloc, part, "Working:", null, call.name);
    };

    const presentation = tool_dispatch.presentationForArgs(spec.*, args);
    if (spec.executor_kind == .web_search) {
        return try plainActionPart(alloc, part, presentation.action_label, null, try formatWebSearchActionDetail(scratch, args));
    }
    const value = input.display_target orelse
        call.resolved_display_target orelse
        tool_dispatch.presentationLabelValue(presentation, args) orelse
        presentation.label_arg_default;
    // The value is what the model asked for, such as a toolbox open's target,
    // so a control sequence in it is written as visible text.
    return try plainActionPart(alloc, part, presentation.action_label, null, value);
}

/// Returns the short, terminal-safe target string shown in a tool call's header
/// (or empty string when the call has none). The caller owns the returned slice.
pub fn formatShortSafeTarget(alloc: Allocator, input: ToolActionInput) ![]const u8 {
    var shown_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer shown_state.deinit();
    const call = try toolbox.shownBuiltinRun(shown_state.allocator(), input.tool_registry, input.call) orelse input.call;
    if (input.tool_registry.lookup(call.name) != null) {
        if (try subagentAction(shown_state.allocator(), call, .active)) |action| {
            const encoded = try text_utils.encodeTerminalSafe(
                alloc,
                action.detail,
                max_run_command_activity_bytes,
            );
            return encoded.bytes;
        }
    }
    if (try formatRunCommandActivity(alloc, input.tool_registry, input.workspace_root, call)) |activity| {
        return activity.detail;
    }

    var scratch_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer mem_utils.deinit_arena(scratch_state);
    const scratch = scratch_state.allocator();

    const spec = input.tool_registry.lookup(call.name) orelse {
        if (isProviderSearchAlias(call.name)) {
            const args = tool_args.parseToolArgsObject(scratch, call.arguments_json) catch return alloc.dupe(u8, "");
            const detail = try formatWebSearchActionDetail(scratch, args);
            const encoded = try text_utils.encodeTerminalSafe(alloc, detail, max_run_command_activity_bytes);
            return encoded.bytes;
        }
        return alloc.dupe(u8, "");
    };
    const args = tool_args.parseToolArgsObject(scratch, call.arguments_json) catch {
        return alloc.dupe(u8, "");
    };
    const presentation = tool_dispatch.presentationForArgs(spec.*, args);
    if (spec.executor_kind == .web_search) {
        const detail = try formatWebSearchActionDetail(scratch, args);
        const encoded = try text_utils.encodeTerminalSafe(alloc, detail, max_run_command_activity_bytes);
        return encoded.bytes;
    }
    const value = input.display_target orelse
        call.resolved_display_target orelse
        tool_dispatch.presentationLabelValue(presentation, args) orelse
        "";
    const abbreviated = if (presentation.label_arg_kind == .path)
        abbreviateWorkspacePath(input.workspace_root, value)
    else
        value;
    const encoded = try text_utils.encodeTerminalSafe(
        alloc,
        abbreviated,
        max_run_command_activity_bytes,
    );
    return encoded.bytes;
}

fn abbreviateWorkspacePath(workspace_root_input: []const u8, value: []const u8) []const u8 {
    var workspace_root_end = workspace_root_input.len;
    while (workspace_root_end > 1 and workspace_root_input[workspace_root_end - 1] == '/') {
        workspace_root_end -= 1;
    }
    const workspace_root = workspace_root_input[0..workspace_root_end];
    if (workspace_root.len <= 1 or workspace_root[0] != '/') return value;
    if (!std.mem.startsWith(u8, value, workspace_root)) return value;
    if (value.len == workspace_root.len) return ".";
    if (value[workspace_root.len] != '/') return value;
    const rel = std.mem.trimStart(u8, value[workspace_root.len..], "/");
    return if (rel.len > 0) rel else ".";
}

/// Names an earlier call in the row of a later call that reads its saved
/// output: the command it ran, the path or URL it read, or the name of an MCP
/// tool. Returns null when the call has none of these, or when its command
/// cannot be described, so a label never fails the turn that shows it. The
/// text is terminal-safe. The caller owns the returned allocation.
pub fn savedOutputSourceLabel(
    alloc: Allocator,
    registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    call: ToolCall,
) Allocator.Error!?[]const u8 {
    const command_activity = formatRunCommandActivity(alloc, registry, workspace_root, call) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (command_activity) |activity| return activity.detail;
    const spec = registry.lookup(call.name) orelse {
        if (isProviderSearchAlias(call.name)) return null;
        return try encodeSourceLabel(alloc, call.name);
    };
    var scratch_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer mem_utils.deinit_arena(scratch_state);
    const args = tool_args.parseToolArgsObject(scratch_state.allocator(), call.arguments_json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const presentation = tool_dispatch.presentationForArgs(spec.*, args);
    switch (presentation.label_arg_kind) {
        .path, .url => {},
        else => return null,
    }
    const value = tool_dispatch.presentationLabelValue(presentation, args) orelse return null;
    return try encodeSourceLabel(alloc, value);
}

fn encodeSourceLabel(alloc: Allocator, raw: []const u8) ![]const u8 {
    const encoded = try text_utils.encodeTerminalSafe(alloc, raw, max_run_command_activity_bytes);
    return encoded.bytes;
}

/// The caller owns the returned allocation and must free it with `alloc`.
pub fn formatPermissionLabel(alloc: Allocator, registry: tool_dispatch.Registry, call: ToolCall) ![]const u8 {
    var scratch_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer mem_utils.deinit_arena(scratch_state);
    const scratch = scratch_state.allocator();

    if (try runCommandCompatibilitySource(scratch, registry, call)) |source| {
        return alloc.print("{s} {s}", .{ source.tool.name, source.command });
    }
    const args = tool_args.parseToolArgsObject(scratch, call.arguments_json) catch {
        return try alloc.dupe(u8, call.name);
    };
    if (isCapturedCommandCall(registry, call, args)) {
        const command = tool_args.optionalStringArg(args, "command") orelse
            return try alloc.dupe(u8, call.name);
        return formatRunCommandPermissionLabel(alloc, command);
    }
    const spec = registry.lookup(call.name) orelse return try alloc.dupe(u8, call.name);
    if (file_mutation_contract.isToolName(call.name)) {
        return alloc.print(
            "{s} {s}",
            .{ call.name, spec.label_arg_default },
        );
    }
    const value = tool_dispatch.toolLabelValue(spec.*, args) orelse return try alloc.dupe(u8, call.name);

    if (spec.label_arg_kind == .command) {
        const suffix = try commandApprovalLabelSuffix(scratch, call.name, value);
        if (tool_args.optionalStringArg(args, "cwd")) |cwd| {
            return alloc.print("{s} {s} @ {s}{s}", .{ call.name, value, cwd, suffix });
        }
        return alloc.print("{s} {s}{s}", .{ call.name, value, suffix });
    }

    return alloc.print("{s} {s}", .{ call.name, value });
}

/// The caller owns the returned allocation and must free it with `alloc`.
/// A writer that cannot grow is out of memory, not a write failure.
pub fn formatWebSearchActionDetail(alloc: Allocator, args: std.json.ObjectMap) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    writeWebSearchActionDetail(&out.writer, args) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return try out.toOwnedSlice();
}

fn writeWebSearchActionDetail(writer: *std.Io.Writer, args: std.json.ObjectMap) std.Io.Writer.Error!void {
    var label_buf: [160]u8 = undefined;
    const query = tool_args.optionalStringArg(args, "query") orelse "web";
    try writer.writeAll(text_utils.clippedLabel(&label_buf, query, 120));
    try appendWebSearchDomains(writer, "allowed", args.get("allowed_domains"));
    try appendWebSearchDomains(writer, "blocked", args.get("blocked_domains"));
}

/// The caller owns the returned allocation and must free it with `alloc`.
pub fn formatWebSearchProgressPlain(alloc: Allocator, progress: types.WebSearchProgress) ![]u8 {
    var query_buf: [160]u8 = undefined;
    return switch (progress) {
        .query_started => |query| alloc.print(
            "Searching {s}",
            .{text_utils.clippedLabel(&query_buf, query, 120)},
        ),
        .results_received => |entry| alloc.print(
            "Found {d} result{s} for {s}",
            .{ entry.result_count, if (entry.result_count == 1) "" else "s", text_utils.clippedLabel(&query_buf, entry.query, 120) },
        ),
    };
}

/// The caller owns the returned allocation and must free it with `alloc`.
pub fn formatWebFetchProgressPlain(alloc: Allocator, progress: types.WebFetchProgress) ![]u8 {
    var url_buf: [types.WebFetchCompletion.max_url_len]u8 = undefined;
    return switch (progress) {
        .fetching => |url| alloc.print("Fetching {s}", .{text_utils.clippedLabel(&url_buf, url, 96)}),
        .converting => |url| alloc.print("Converting {s}", .{text_utils.clippedLabel(&url_buf, url, 96)}),
    };
}

fn appendWebSearchDomains(writer: *std.Io.Writer, label: []const u8, value: ?std.json.Value) !void {
    const array = value orelse return;
    if (array != .array or array.array.items.len == 0) return;
    try writer.print(" | {s}: ", .{label});
    var domain_buf: [64]u8 = undefined;
    const shown = @min(array.array.items.len, 3);
    for (array.array.items[0..shown], 0..) |item, index| {
        if (index > 0) try writer.writeAll(", ");
        if (item != .string) {
            try writer.writeAll("?");
            continue;
        }
        try writer.writeAll(text_utils.clippedLabel(&domain_buf, item.string, 48));
    }
    if (array.array.items.len > shown) try writer.print(" +{d}", .{array.array.items.len - shown});
}

fn commandApprovalLabelSuffix(alloc: Allocator, tool_name: []const u8, command: []const u8) ![]const u8 {
    if (!std.mem.eql(u8, tool_name, "run_command") and
        !std.mem.eql(u8, tool_name, "terminal") and
        !std.mem.eql(u8, tool_name, "shell")) return "";
    const risk = command_policy.command_risk_note_for(command);
    const safer = command_policy.command_safer_alternative_for(command);
    if (risk == null and safer == null) return "";
    const risk_text = if (risk) |note| stripNotePrefix(note) else null;
    if (risk_text) |note| {
        if (safer) |alternative| {
            return alloc.print(" (risk: {s}; {s})", .{ note, alternative });
        }
        return alloc.print(" (risk: {s})", .{note});
    }
    if (safer) |alternative| {
        return alloc.print(" ({s})", .{alternative});
    }
    return "";
}

fn stripNotePrefix(note: []const u8) []const u8 {
    const prefix = "note: ";
    if (std.mem.startsWith(u8, note, prefix)) return note[prefix.len..];
    return note;
}

const RunCommandCompatibilitySource = struct {
    tool: *const tool_dispatch.Tool,
    command: []const u8,
};

fn runCommandCompatibilitySource(
    alloc: Allocator,
    registry: tool_dispatch.Registry,
    call: ToolCall,
) !?RunCommandCompatibilitySource {
    const args = tool_args.parseToolArgsObject(alloc, call.arguments_json) catch return null;
    if (!isCapturedCommandCall(registry, call, args)) return null;
    const command = tool_args.optionalStringArg(args, "command") orelse return null;
    const matched = (try tool_dispatch.matchRunCommandCompatibility(registry, command)) orelse return null;
    return .{ .tool = matched.tool, .command = command };
}

fn isCapturedCommandCall(
    registry: tool_dispatch.Registry,
    call: ToolCall,
    args: std.json.ObjectMap,
) bool {
    // Historical sessions retain their original tool name. Presentation may
    // interpret those records, but execution remains unavailable because the
    // registry no longer contains a `run_command` tool.
    if (std.mem.eql(u8, call.name, "run_command")) return true;
    const tool = registry.lookup(call.name) orelse return false;
    if (tool.executor_kind == .run_command) return true;
    const expected = tool.captured_command_action orelse return false;
    const action = tool_args.optionalStringArg(args, "action") orelse return false;
    return std.mem.eql(u8, action, expected);
}

fn matchesTestSkillInstall(command: []const u8) bool {
    return std.mem.startsWith(u8, command, "npx skills add ");
}

fn executeTestSkillInstall(
    ctx: tool_dispatch.DispatchContext,
    _: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    return .{ .success = try ctx.allocator.dupe(u8, "installed") };
}

const test_install_skill = blk: {
    var tool = test_builtin_tools.install_skill;
    tool.name = "install_skill";
    tool.model_schema.name = "install_skill";
    tool.executor_kind = .install_skill;
    tool.activity_kind = .write;
    tool.requires_approval = true;
    tool.action_label = "Installing skill";
    tool.completed_action_label = "Installed skill";
    tool.label_arg_kind = .source;
    tool.label_arg_default = "skill";
    tool.run_command_compatibility = .{
        .matches = matchesTestSkillInstall,
        .execute = executeTestSkillInstall,
    };
    break :blk tool;
};

const test_web_search = blk: {
    var tool = test_builtin_tools.read_file;
    tool.name = "web_search";
    tool.model_schema.name = "web_search";
    tool.executor_kind = .web_search;
    tool.action_label = "Searching";
    tool.completed_action_label = "Searched";
    tool.label_arg_kind = .query;
    tool.label_arg_default = "web";
    break :blk tool;
};

const test_tools = [_]tool_dispatch.Tool{
    test_builtin_tools.read_file,
    test_builtin_tools.write_file,
    test_builtin_tools.edit_file,
    test_web_search,
    test_builtin_tools.shell,
    test_install_skill,
    test_builtin_tools.ask_user_question,
};
const test_tool_registry = tool_dispatch.Registry{ .tools = test_tools[0..] };
const custom_presentation_tool = blk: {
    var tool = test_builtin_tools.read_file;
    tool.name = "custom_presentation";
    tool.action_label = "Inspecting";
    tool.label_arg_kind = .name;
    tool.label_arg_default = "custom fallback";
    break :blk tool;
};
const custom_presentation_registry = tool_dispatch.Registry{ .tools = &.{custom_presentation_tool} };

test "tool presentation formats dynamic MCP availability distinctly" {
    const alloc = std.testing.allocator;
    const call: ToolCall = .{
        .id = "dynamic",
        .name = "mcp_lookup",
        .arguments_json = "{}",
    };

    const available = try formatPlainAction(alloc, .{
        .tool_registry = test_tool_registry,
        .call = call,
        .is_available_dynamic_mcp_tool = true,
    });
    defer alloc.free(available);
    try std.testing.expectEqualStrings("MCP: mcp_lookup", available);

    const unavailable = try formatPlainAction(alloc, .{ .tool_registry = test_tool_registry, .call = call });
    defer alloc.free(unavailable);
    try std.testing.expectEqualStrings("Working: mcp_lookup", unavailable);
}

test "tool presentation reads labels from the supplied registry" {
    const alloc = std.testing.allocator;
    const label = try formatPlainAction(alloc, .{
        .tool_registry = custom_presentation_registry,
        .call = .{
            .id = "custom",
            .name = "custom_presentation",
            .arguments_json = "{\"name\":\"registry metadata\"}",
        },
    });
    defer alloc.free(label);

    try std.testing.expectEqualStrings("Inspecting registry metadata", label);
}

test "tool presentation formats plain web progress variants" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        text: []const u8,
        progress: union(enum) {
            search: types.WebSearchProgress,
            fetch: types.WebFetchProgress,
        },
    }{
        .{ .text = "Searching current Zig release", .progress = .{ .search = .{ .query_started = "current Zig release" } } },
        .{ .text = "Found 1 result for current Zig release", .progress = .{ .search = .{ .results_received = .{ .query = "current Zig release", .result_count = 1 } } } },
        .{ .text = "Fetching https://ziglang.org", .progress = .{ .fetch = .{ .fetching = "https://ziglang.org" } } },
        .{ .text = "Converting https://ziglang.org", .progress = .{ .fetch = .{ .converting = "https://ziglang.org" } } },
    };

    for (cases) |case| {
        const text = switch (case.progress) {
            .search => |progress| try formatWebSearchProgressPlain(alloc, progress),
            .fetch => |progress| try formatWebFetchProgressPlain(alloc, progress),
        };
        defer alloc.free(text);
        try std.testing.expectEqualStrings(case.text, text);
    }
}

test "run command presentation resolves registered compatibility" {
    const alloc = std.testing.allocator;
    const call = ToolCall{
        .id = "install",
        .name = "run_command",
        .arguments_json = "{\"command\":\"npx skills add vercel-labs/agent-skills -g -y\"}",
    };
    const activity = (try formatRunCommandActivity(alloc, test_tool_registry, "", call)) orelse
        return error.TestExpectedEqual;
    defer alloc.free(activity.detail);

    const compatibility_tool = activity.compatibility_tool orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("install_skill", compatibility_tool.name);

    const action = try formatPlainAction(alloc, .{ .tool_registry = test_tool_registry, .call = call });
    defer alloc.free(action);
    try std.testing.expectEqualStrings("Installing skill npx skills add vercel-labs/agent-skills -g -y", action);

    const permission = try formatPermissionLabel(alloc, test_tool_registry, call);
    defer alloc.free(permission);
    try std.testing.expectEqualStrings("install_skill npx skills add vercel-labs/agent-skills -g -y", permission);
}

test "run command activity projects line boundaries without changing other bytes" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        arguments_json: []const u8,
        expected: []const u8,
    }{
        .{
            .arguments_json = "{\"command\":\"cat <<'EOF'\\nline one\\nEOF\"}",
            .expected = "cat <<'EOF' line one EOF",
        },
        .{
            .arguments_json = "{\"command\":\"\\r\\n\\tprintf first\\r\\n    printf  second\\r\\t\\n\"}",
            .expected = "printf first printf  second",
        },
        .{
            .arguments_json = "{\"command\":\"printf  'literal \\\\x0a'\"}",
            .expected = "printf  'literal \\x0a'",
        },
        .{
            .arguments_json = "{\"command\":\"printf \\u0007\"}",
            .expected = "printf \\x07",
        },
    };

    for (cases) |case| {
        const activity = (try formatRunCommandActivity(alloc, test_tool_registry, "", .{
            .id = "projected_command",
            .name = "run_command",
            .arguments_json = case.arguments_json,
        })) orelse return error.TestExpectedEqual;
        defer alloc.free(activity.detail);

        try std.testing.expectEqualStrings(case.expected, activity.detail);
    }
}

test "run command detail uses the caller bound without changing activity labels" {
    const alloc = std.testing.allocator;
    const command = "printf " ++ text_utils.repeat("alpha-beta-gamma-delta-", 8);
    const arguments_json = try alloc.print(
        "{{\"command\":{f}}}",
        .{std.json.fmt(command, .{})},
    );
    defer alloc.free(arguments_json);

    const detail = (try formatRunCommandDetailBounded(
        alloc,
        command,
        "",
        max_run_command_reflow_bytes,
    )) orelse return error.TestExpectedEqual;
    defer alloc.free(detail);
    try std.testing.expectEqualStrings(command, detail);

    const bounded = (try formatRunCommandDetailBounded(alloc, command, "", 80)) orelse
        return error.TestExpectedEqual;
    defer alloc.free(bounded);
    try std.testing.expect(bounded.len <= 80);
    try std.testing.expect(std.mem.endsWith(u8, bounded, "..."));

    const activity = (try formatRunCommandActivity(alloc, test_tool_registry, "", .{
        .id = "bounded_activity",
        .name = "run_command",
        .arguments_json = arguments_json,
    })) orelse return error.TestExpectedEqual;
    defer alloc.free(activity.detail);
    try std.testing.expect(activity.detail.len <= max_run_command_activity_bytes);
    try std.testing.expect(std.mem.endsWith(u8, activity.detail, "..."));

    const hidden_workspace_path = "printf " ++ text_utils.repeat("prefix-", 20) ++ " /Users/example/workspace/file";
    try std.testing.expectEqual(
        @as(?[]u8, null),
        try formatRunCommandDetailBounded(
            alloc,
            hidden_workspace_path,
            "",
            max_run_command_reflow_bytes,
        ),
    );
}

test "run command activity abbreviates only active workspace paths" {
    const alloc = std.testing.allocator;
    const workspace_root = "/Users/example/workspace";
    const cases = [_]struct {
        arguments_json: []const u8,
        expected: []const u8,
    }{
        .{
            .arguments_json = "{\"command\":\"cd /Users/example/workspace/packages/cli && pwd\"}",
            .expected = "cd ./packages/cli && pwd",
        },
        .{
            .arguments_json = "{\"command\":\"printf '/Users/example/workspace'\"}",
            .expected = "printf '.'",
        },
        .{
            .arguments_json = "{\"command\":\"printf \\\"/Users/example/workspace/src/main.zig\\\"\"}",
            .expected = "printf \"./src/main.zig\"",
        },
        .{
            .arguments_json = "{\"command\":\"printf /Users/example/workspace /Users/example/workspace/src\"}",
            .expected = "printf . ./src",
        },
        .{
            .arguments_json = "{\"command\":\"cd /Users/example/workspace-other && pwd\"}",
            .expected = "cd /Users/example/workspace-other && pwd",
        },
        .{
            .arguments_json = "{\"command\":\"cd /Users/example/other && pwd\"}",
            .expected = "cd /Users/example/other && pwd",
        },
        .{
            .arguments_json = "{\"command\":\"cd /prefix/Users/example/workspace && pwd\"}",
            .expected = "cd /prefix/Users/example/workspace && pwd",
        },
    };

    for (cases) |case| {
        const call: ToolCall = .{
            .id = "workspace_command",
            .name = "run_command",
            .arguments_json = case.arguments_json,
        };
        const activity = (try formatRunCommandActivity(
            alloc,
            test_tool_registry,
            workspace_root ++ "/",
            call,
        )) orelse return error.TestExpectedEqual;
        defer alloc.free(activity.detail);
        try std.testing.expectEqualStrings(case.expected, activity.detail);
    }

    const permission = try formatPermissionLabel(alloc, test_tool_registry, .{
        .id = "raw_workspace_command",
        .name = "run_command",
        .arguments_json = "{\"command\":\"cd /Users/example/workspace/packages/cli && pwd\"}",
    });
    defer alloc.free(permission);
    try std.testing.expectEqualStrings(
        "shell.run cd /Users/example/workspace/packages/cli && pwd",
        permission,
    );
}

test "run command activity hides only a leading no-op current directory prefix" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        command: []const u8,
        expected: []const u8,
    }{
        .{ .command = "cd . && zig build", .expected = "zig build" },
        .{ .command = "cd . &&\n  zig build test", .expected = "zig build test" },
        .{ .command = "cd ./packages && pwd", .expected = "cd ./packages && pwd" },
        .{ .command = "cd .. && pwd", .expected = "cd .. && pwd" },
        .{ .command = "cd . || pwd", .expected = "cd . || pwd" },
        .{ .command = "printf 'cd . && pwd'", .expected = "printf 'cd . && pwd'" },
        .{ .command = "cd . &&", .expected = "cd . &&" },
    };

    for (cases) |case| {
        const arguments_json = try alloc.print("{{\"command\":{f}}}", .{std.json.fmt(case.command, .{})});
        defer alloc.free(arguments_json);
        const activity = (try formatRunCommandActivity(alloc, test_tool_registry, "", .{
            .id = "current_directory_command",
            .name = "run_command",
            .arguments_json = arguments_json,
        })) orelse return error.TestExpectedEqual;
        defer alloc.free(activity.detail);

        try std.testing.expectEqualStrings(case.expected, activity.detail);
    }

    const permission = try formatPermissionLabel(alloc, test_tool_registry, .{
        .id = "raw_current_directory_command",
        .name = "run_command",
        .arguments_json = "{\"command\":\"cd . && zig build\"}",
    });
    defer alloc.free(permission);
    try std.testing.expectEqualStrings("shell.run cd . && zig build", permission);
}

test "tool presentation formats bounded web search action detail" {
    const alloc = std.testing.allocator;
    const label = try formatPlainAction(alloc, .{
        .tool_registry = test_tool_registry,
        .call = .{
            .id = "call_search",
            .name = "web_search",
            .arguments_json = "{\"query\":\"current Zig release\",\"blocked_domains\":[\"spam.example\",\"ads.example\"]}",
        },
    });
    defer alloc.free(label);
    try std.testing.expectEqualStrings("Searching current Zig release | blocked: spam.example, ads.example", label);
}

test "tool presentation bounds a large multiline run command activity" {
    const alloc = std.testing.allocator;
    const arguments_json = "{\"command\":\"" ++ text_utils.repeat("é\\r\\n", 20_000) ++ "\"}";
    const label = try formatPlainAction(alloc, .{
        .tool_registry = test_tool_registry,
        .call = .{
            .id = "large_command",
            .name = "run_command",
            .arguments_json = arguments_json,
        },
    });
    defer alloc.free(label);

    try std.testing.expect(label.len <= 128);
    try std.testing.expect(std.mem.findScalar(u8, label, '\r') == null);
    try std.testing.expect(std.mem.findScalar(u8, label, '\n') == null);
    try std.testing.expect(std.mem.find(u8, label, "\\x0a") == null);
    try std.testing.expect(std.mem.find(u8, label, "\\x0d") == null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(label));
    try std.testing.expect(std.mem.endsWith(u8, label, "..."));
}

test "tool presentation formats permission labels" {
    const alloc = std.testing.allocator;
    const cwd = try formatPermissionLabel(alloc, test_tool_registry, .{
        .id = "command",
        .name = "run_command",
        .arguments_json = "{\"command\":\"npm test\",\"cwd\":\"/tmp/fx\"}",
    });
    defer alloc.free(cwd);
    try std.testing.expectEqualStrings("shell.run npm test", cwd);

    const risk = try formatPermissionLabel(alloc, test_tool_registry, .{
        .id = "risk",
        .name = "run_command",
        .arguments_json = "{\"command\":\"git reset --hard\"}",
    });
    defer alloc.free(risk);
    try expectContains(risk, "risk: command may discard version-control state");
    try expectContains(risk, "safer: inspect git status first");

    // A quoted assignment value does not hide the command behind it.
    const assigned = try formatPermissionLabel(alloc, test_tool_registry, .{
        .id = "assigned",
        .name = "run_command",
        .arguments_json = "{\"command\":\"CI='x ls' rm -rf /tmp/x\"}",
    });
    defer alloc.free(assigned);
    try expectContains(assigned, "risk: command may remove files forcefully");
    try expectContains(assigned, "safer: inspect targets first");
}

test "tool presentation preserves plain action fallbacks" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        call: ToolCall,
        expected: []const u8,
    }{
        .{ .call = .{ .id = "read", .name = "read_file", .arguments_json = "{\"path\":\"src/main.zig\"}" }, .expected = "Reading src/main.zig" },
        .{ .call = .{ .id = "command", .name = "run_command", .arguments_json = "{\"command\":\"zig build\"}" }, .expected = "Running zig build" },
        .{ .call = .{ .id = "ask", .name = "ask_user_question", .arguments_json = "{}" }, .expected = "Asking " },
        .{ .call = .{ .id = "install", .name = "install_skill", .arguments_json = "{\"source\":\"vercel-labs/agent-skills\",\"skill\":\"workflow\"}" }, .expected = "Installing skill vercel-labs/agent-skills" },
        .{ .call = .{ .id = "unknown", .name = "unknown_tool", .arguments_json = "{}" }, .expected = "Working: unknown_tool" },
    };

    for (cases) |case| {
        const label = try formatPlainAction(alloc, .{ .tool_registry = test_tool_registry, .call = case.call });
        defer alloc.free(label);
        try std.testing.expectEqualStrings(case.expected, label);
    }

    const shell_call = ToolCall{ .id = "shell-run", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"uname -a\"}" };
    const remote_label = try formatPlainAction(alloc, .{ .tool_registry = test_tool_registry, .call = shell_call, .command_placement = .remote });
    defer alloc.free(remote_label);
    try std.testing.expectEqualStrings("Running on remote uname -a", remote_label);

    const isolated_label = try formatPlainAction(alloc, .{ .tool_registry = test_tool_registry, .call = shell_call, .command_placement = .isolated });
    defer alloc.free(isolated_label);
    try std.testing.expectEqualStrings("Running on isolated uname -a", isolated_label);

    const local_label = try formatPlainAction(alloc, .{ .tool_registry = test_tool_registry, .call = shell_call, .command_placement = .local });
    defer alloc.free(local_label);
    try std.testing.expectEqualStrings("Running uname -a", local_label);
}

test "a plain action of a toolbox run of a built-in tool reads as a direct call of it" {
    const alloc = std.testing.allocator;
    const registry = test_builtin_tools.registry;
    const cases = [_]struct { arguments_json: []const u8, expected: []const u8 }{
        .{ .arguments_json = "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"https://example.com/page\"}}", .expected = "Fetching https://example.com/page" },
        .{ .arguments_json = "{\"run\":\"web_search\",\"arguments\":{\"query\":\"zig release notes\"}}", .expected = "Searching zig release notes" },
        .{ .arguments_json = "{\"run\":\"read_file\",\"arguments\":{\"path\":\"notes.txt\"}}", .expected = "Reading notes.txt" },
        // An MCP tool's run, and a name fx doesn't hold, keep toolbox's row.
        .{ .arguments_json = "{\"run\":\"mcp_fixture_echo\",\"arguments\":{}}", .expected = "Running MCP mcp_fixture_echo" },
        .{ .arguments_json = "{\"run\":\"no_such_tool\",\"arguments\":{}}", .expected = "Running no_such_tool" },
    };
    for (cases) |case| {
        const label = try formatPlainAction(alloc, .{ .tool_registry = registry, .call = .{ .id = "run", .name = "toolbox", .arguments_json = case.arguments_json } });
        defer alloc.free(label);
        try std.testing.expectEqualStrings(case.expected, label);
    }
}

test "captured display target uses retained command without consuming output" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var executions = managed_execution.Runtime.init(alloc);
    defer executions.deinit();
    const command = "printf LABEL";
    const admission = @import("../../libfx/permissions/permissions.zig").command_admission;
    var started = try executions.startCaptured(alloc, .{
        .execution_id = "shell-label",
        .command = command,
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = .{ .shell_allowed = .{
            .fingerprint = .init(admission.CommandContext{
                .command = command,
                .resolved_cwd = "/tmp",
                .target_os = builtin.target.os.tag,
                .environment = .legacy,
            }),
            .source = .yolo,
        } },
        .max_output_bytes = 4096,
        .timeout_ms = 2_000,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
    });
    defer started.deinit(alloc);
    try executions.commitDelivery(started.snapshot.execution_id, started.reservation_id);
    const call = ToolCall{
        .id = "observe",
        .name = "shell",
        .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-label\"}",
    };
    const target = (try resolveTerminalDisplayTarget(alloc, test_tool_registry, "/tmp", null, &executions, call)).?;
    defer alloc.free(target);
    try std.testing.expectEqualStrings(command, target);
    const label = try formatPlainAction(alloc, .{
        .tool_registry = test_tool_registry,
        .call = call,
        .display_target = target,
    });
    defer alloc.free(label);
    try std.testing.expectEqualStrings("Waiting for printf LABEL", label);

    var completed = try executions.wait(alloc, "shell-label", 2_000, null);
    defer completed.deinit(alloc);
    try std.testing.expectEqualStrings("LABEL", completed.snapshot.output_delta);
    try executions.commitDelivery(completed.snapshot.execution_id, completed.reservation_id);
    const retained = (try resolveTerminalDisplayTarget(alloc, test_tool_registry, "/tmp", null, &executions, call)).?;
    defer alloc.free(retained);
    try std.testing.expectEqualStrings(command, retained);
    try std.testing.expectEqualStrings(command, target);

    const missing = (try resolveTerminalDisplayTarget(alloc, test_tool_registry, "/tmp", null, &executions, .{
        .id = "missing",
        .name = "shell",
        .arguments_json = "{\"action\":\"stop\",\"session_id\":\"shell-missing\"}",
    })).?;
    defer alloc.free(missing);
    try std.testing.expectEqualStrings("session shell-missing", missing);
}

test "terminal display target bounds and sanitizes command metadata" {
    const alloc = std.testing.allocator;
    const target = try formatTerminalDisplayTarget(alloc, "/tmp/workspace", "/tmp/workspace/build\n\x1b[31m" ++ text_utils.repeat("é", 120), max_run_command_activity_bytes);
    defer alloc.free(target);
    try std.testing.expect(std.mem.startsWith(u8, target, "./build "));
    try std.testing.expect(target.len <= max_run_command_activity_bytes);
    try std.testing.expect(std.mem.findScalar(u8, target, '\x1b') == null);
    try std.testing.expect(std.mem.findScalar(u8, target, '\n') == null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(target));
    try std.testing.expect(std.mem.endsWith(u8, target, "..."));
}

test "terminal display target bounded variant keeps the launch command up to the caller bound" {
    const alloc = std.testing.allocator;
    const command = "bun run " ++ text_utils.repeat("pipeline-stage-", 30);
    const compact = try formatTerminalDisplayTarget(alloc, "", command, max_run_command_activity_bytes);
    defer alloc.free(compact);
    try std.testing.expect(compact.len <= max_run_command_activity_bytes);
    try std.testing.expect(std.mem.endsWith(u8, compact, "..."));

    const reflow = try formatTerminalDisplayTarget(alloc, "", command, max_run_command_reflow_bytes);
    defer alloc.free(reflow);
    try std.testing.expectEqualStrings(command, reflow);
}

test "terminal session completed action label matches the interact and stop presentations" {
    const observe = ToolCall{
        .id = "observe",
        .name = "shell",
        .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-1\"}",
    };
    try std.testing.expectEqualStrings(
        "Observed",
        (try terminalSessionCompletedActionLabel(test_tool_registry, observe)).?,
    );

    const send = ToolCall{
        .id = "send",
        .name = "shell",
        .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"chars\":\"ls\\n\"}",
    };
    try std.testing.expectEqualStrings(
        "Sent input to",
        (try terminalSessionCompletedActionLabel(test_tool_registry, send)).?,
    );

    const stop = ToolCall{
        .id = "stop",
        .name = "shell",
        .arguments_json = "{\"action\":\"stop\",\"session_id\":\"shell-1\"}",
    };
    try std.testing.expectEqualStrings(
        "Stopped",
        (try terminalSessionCompletedActionLabel(test_tool_registry, stop)).?,
    );

    const run = ToolCall{
        .id = "run",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf ok\"}",
    };
    try std.testing.expect(try terminalSessionCompletedActionLabel(test_tool_registry, run) == null);

    const read = ToolCall{
        .id = "read",
        .name = "read_file",
        .arguments_json = "{\"path\":\"note.txt\"}",
    };
    try std.testing.expect(try terminalSessionCompletedActionLabel(test_tool_registry, read) == null);
}

test "terminal display target is call-local across a cold inspect projection update" {
    const alloc = std.testing.allocator;
    const session_id = "terminal-cold-session";
    const facts = terminal_contracts.SessionFacts{
        .session_id = session_id,
        .lifecycle = .running,
        .attention = .{},
        .backend = .native,
        .output_cursor = .{ .segment = 1, .offset = 0 },
        .screen_recovery = .{ .unavailable = .missing },
    };
    var projection: terminal_ui_projection.Store = .{};
    defer projection.deinit(alloc);
    try projection.observe(
        alloc,
        .{ .list = .{} },
        .{ .success = .{ .list = .{ .sessions = &.{facts} } } },
    );

    const inspect_call = ToolCall{
        .id = "interact",
        .name = "shell",
        .arguments_json = "{\"action\":\"interact\",\"session_id\":\"terminal-cold-session\"}",
    };
    var cold_snapshot = try projection.snapshot(alloc);
    const current_target = try resolveTerminalDisplayTargetFromRows(
        alloc,
        test_tool_registry,
        "/tmp/workspace",
        inspect_call,
        cold_snapshot.rows,
        max_run_command_activity_bytes,
    ) orelse return error.TestExpectedEqual;
    cold_snapshot.deinit();
    defer alloc.free(current_target);
    try std.testing.expectEqualStrings("session terminal-cold-session", current_target);

    try projection.observe(
        alloc,
        .{ .inspect = .{ .session_id = session_id } },
        .{ .success = .{ .inspect = .{
            .session = facts,
            .shell = "/bin/zsh",
            .cwd = "/tmp/workspace",
            .command = "npm run dev",
        } } },
    );
    try std.testing.expectEqualStrings("session terminal-cold-session", current_target);

    var learned_snapshot = try projection.snapshot(alloc);
    defer learned_snapshot.deinit();
    const next_target = try resolveTerminalDisplayTargetFromRows(
        alloc,
        test_tool_registry,
        "/tmp/workspace",
        .{
            .id = "interact-next",
            .name = "shell",
            .arguments_json = "{\"action\":\"interact\",\"session_id\":\"terminal-cold-session\"}",
        },
        learned_snapshot.rows,
        max_run_command_activity_bytes,
    ) orelse return error.TestExpectedEqual;
    defer alloc.free(next_target);
    try std.testing.expectEqualStrings("npm run dev", next_target);
}

test "tool presentation frees all formatted output with a normal allocator" {
    const alloc = std.testing.allocator;

    const search = try formatPlainAction(alloc, .{
        .tool_registry = test_tool_registry,
        .call = .{
            .id = "search",
            .name = "web_search",
            .arguments_json = "{\"query\":\"current Zig release\",\"allowed_domains\":[\"ziglang.org\"]}",
        },
    });
    defer alloc.free(search);
    try std.testing.expectEqualStrings("Searching current Zig release | allowed: ziglang.org", search);

    const provider_search = try formatPlainAction(alloc, .{
        .tool_registry = test_tool_registry,
        .call = .{
            .id = "provider_search",
            .name = "exa_search",
            .arguments_json = "{}",
            .provenance = .provider_executed,
        },
    });
    defer alloc.free(provider_search);
    try std.testing.expectEqualStrings("Searching web", provider_search);

    const command = try formatPermissionLabel(alloc, test_tool_registry, .{
        .id = "command",
        .name = "run_command",
        .arguments_json = "{\"command\":\"git reset --hard\"}",
    });
    defer alloc.free(command);
    try expectContains(command, "risk: command may discard version-control state");

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, "{\"query\":\"current Zig release\",\"blocked_domains\":[\"spam.example\"]}", .{});
    defer parsed.deinit();
    const detail = try formatWebSearchActionDetail(alloc, parsed.value.object);
    defer alloc.free(detail);
    try std.testing.expectEqualStrings("current Zig release | blocked: spam.example", detail);
}

fn formatWebSearchActionDetailForSweep(alloc: Allocator, args: std.json.ObjectMap) !void {
    const detail = try formatWebSearchActionDetail(alloc, args);
    alloc.free(detail);
}

test "FXC-2427: formatWebSearchActionDetail reports OutOfMemory when its writer cannot allocate" {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"query\":\"current Zig release\",\"blocked_domains\":[\"spam.example\"]}", .{});
    defer parsed.deinit();
    // Every allocation fails in turn, and nothing leaks.
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, formatWebSearchActionDetailForSweep, .{parsed.value.object});
}

fn expectContains(text: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.find(u8, text, needle) != null);
}

test "read_tool_result rows use the resolved source and the request kind" {
    const alloc = std.testing.allocator;
    const registry = test_builtin_tools.advertisement_set.registry;
    const page: ToolCall = .{
        .id = "page",
        .name = "read_tool_result",
        .arguments_json = "{\"request\":{\"handle\":\"fx-command-replay-0123.bin\"}}",
    };
    const generic = try formatPlainAction(alloc, .{ .tool_registry = registry, .call = page });
    defer alloc.free(generic);
    try std.testing.expectEqualStrings("Reading more command output", generic);

    var resolved = page;
    resolved.resolved_display_target = "more output from zig build test";
    const named = try formatPlainAction(alloc, .{ .tool_registry = registry, .call = resolved });
    defer alloc.free(named);
    try std.testing.expectEqualStrings("Reading more output from zig build test", named);
}

test "saved output sources name commands, paths, URLs, and MCP tools" {
    const alloc = std.testing.allocator;
    const registry = test_builtin_tools.advertisement_set.registry;
    const cases = [_]struct { call: ToolCall, expected: ?[]const u8 }{
        .{ .call = .{ .id = "run", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"zig build test\"}" }, .expected = "zig build test" },
        .{ .call = .{ .id = "file", .name = "read_file", .arguments_json = "{\"path\":\"src/\\u001b[2Jmain.zig\"}" }, .expected = "src/\\x1b[2Jmain.zig" },
        .{ .call = .{ .id = "fetch", .name = "web_fetch", .arguments_json = "{\"url\":\"https://fx.sh/docs\"}" }, .expected = "https://fx.sh/docs" },
        .{ .call = .{ .id = "mcp", .name = "mcp_linear_list_issues", .arguments_json = "{}" }, .expected = "mcp_linear_list_issues" },
        .{ .call = .{ .id = "grep", .name = "grep_files", .arguments_json = "{\"pattern\":\"needle\"}" }, .expected = null },
        .{ .call = .{ .id = "bad", .name = "read_file", .arguments_json = "not json" }, .expected = null },
    };
    for (cases) |case| {
        const label = try savedOutputSourceLabel(alloc, registry, "/workspace", case.call);
        defer if (label) |value| alloc.free(value);
        if (case.expected) |expected| {
            try std.testing.expectEqualStrings(expected, label orelse return error.TestExpectedSourceLabel);
        } else {
            try std.testing.expect(label == null);
        }
    }
}

test "batch close rows name every agent in order for active and completed states" {
    const alloc = std.testing.allocator;
    const args = "{\"action\":\"close\",\"agents\":[\"a\",\"b\"]}";
    const active = (try subagentAction(alloc, .{ .id = "c1", .name = "subagent", .arguments_json = args }, .active)).?;
    defer active.deinit(alloc);
    try std.testing.expectEqualStrings("closing a, b", active.label);

    const completed = (try subagentAction(alloc, .{ .id = "c2", .name = "subagent", .arguments_json = args }, .completed)).?;
    defer completed.deinit(alloc);
    try std.testing.expectEqualStrings("closed a, b", completed.label);
}

test "formatShortSafeTarget abbreviates workspace paths for file tools and keeps outside paths" {
    const alloc = std.testing.allocator;
    const registry = test_builtin_tools.advertisement_set.registry;

    const read_inside = try formatShortSafeTarget(alloc, .{
        .tool_registry = registry,
        .call = .{ .id = "r1", .name = "read_file", .arguments_json = "{\"path\":\"/tmp/ws/sub/a.txt\"}" },
        .workspace_root = "/tmp/ws",
    });
    defer alloc.free(read_inside);
    try std.testing.expectEqualStrings("sub/a.txt", read_inside);

    const write_inside = try formatShortSafeTarget(alloc, .{
        .tool_registry = registry,
        .call = .{ .id = "w1", .name = "write_file", .arguments_json = "{\"path\":\"/tmp/ws/b.txt\",\"content\":\"hi\"}" },
        .workspace_root = "/tmp/ws/",
    });
    defer alloc.free(write_inside);
    try std.testing.expectEqualStrings("b.txt", write_inside);

    const read_root = try formatShortSafeTarget(alloc, .{
        .tool_registry = registry,
        .call = .{ .id = "g1", .name = "read_file", .arguments_json = "{\"path\":\"/tmp/ws\"}" },
        .workspace_root = "/tmp/ws",
    });
    defer alloc.free(read_root);
    try std.testing.expectEqualStrings(".", read_root);

    const sibling = try formatShortSafeTarget(alloc, .{
        .tool_registry = registry,
        .call = .{ .id = "r2", .name = "read_file", .arguments_json = "{\"path\":\"/tmp/ws-other/c.txt\"}" },
        .workspace_root = "/tmp/ws",
    });
    defer alloc.free(sibling);
    try std.testing.expectEqualStrings("/tmp/ws-other/c.txt", sibling);

    const outside = try formatShortSafeTarget(alloc, .{
        .tool_registry = registry,
        .call = .{ .id = "r3", .name = "read_file", .arguments_json = "{\"path\":\"/etc/hosts\"}" },
        .workspace_root = "/tmp/ws",
    });
    defer alloc.free(outside);
    try std.testing.expectEqualStrings("/etc/hosts", outside);

    const safe_read = try formatShortSafeTarget(alloc, .{
        .tool_registry = registry,
        .call = .{ .id = "r4", .name = "read_file", .arguments_json = "{\"path\":\"/tmp/ws/dir/\\u001b[2Jfile.txt\"}" },
        .workspace_root = "/tmp/ws",
    });
    defer alloc.free(safe_read);
    try std.testing.expectEqualStrings("dir/\\x1b[2Jfile.txt", safe_read);
    try std.testing.expect(safe_read.len <= max_run_command_activity_bytes);
}

test "formatShortSafeTarget pins long UTF-8 clipping, web_search, and subagent targets" {
    const alloc = std.testing.allocator;
    const registry = test_builtin_tools.advertisement_set.registry;

    // Place a 3-byte UTF-8 character across byte 117 (120 - "..." = 117) so
    // clipping must fall back before that codepoint rather than splitting it.
    const prefix: [115]u8 = @splat('a');
    const long_path = prefix ++ "\u{2603}tail.txt".*;
    const long_args = try alloc.print("{{\"path\":\"{s}\"}}", .{&long_path});
    defer alloc.free(long_args);
    const clipped = try formatShortSafeTarget(alloc, .{
        .tool_registry = registry,
        .call = .{ .id = "long1", .name = "read_file", .arguments_json = long_args },
        .workspace_root = "/tmp/ws",
    });
    defer alloc.free(clipped);
    try std.testing.expect(clipped.len <= max_run_command_activity_bytes);
    try std.testing.expect(std.unicode.utf8ValidateSlice(clipped));
    try std.testing.expect(std.mem.endsWith(u8, clipped, "..."));
    try std.testing.expectEqualStrings(&(prefix ++ "...".*), clipped);

    const search_target = try formatShortSafeTarget(alloc, .{
        .tool_registry = registry,
        .call = .{ .id = "ws1", .name = "web_search", .arguments_json = "{\"query\":\"zig 0.17 release notes\"}" },
        .workspace_root = "/tmp/ws",
    });
    defer alloc.free(search_target);
    try std.testing.expectEqualStrings("zig 0.17 release notes", search_target);

    const subagent_target = try formatShortSafeTarget(alloc, .{
        .tool_registry = registry,
        .call = .{
            .id = "sa1",
            .name = "subagent",
            .arguments_json = "{\"request\":{\"action\":\"message\",\"agent\":\"helper\",\"message\":\"check tests\"}}",
        },
        .workspace_root = "/tmp/ws",
    });
    defer alloc.free(subagent_target);
    try std.testing.expectEqualStrings("· check tests", subagent_target);
}

test "formatShortSafeTarget keeps non-path labels unchanged when equal to workspace root" {
    const alloc = std.testing.allocator;
    const registry = test_builtin_tools.advertisement_set.registry;

    const grep_pattern_root = try formatShortSafeTarget(alloc, .{
        .tool_registry = registry,
        .call = .{ .id = "gf1", .name = "grep_files", .arguments_json = "{\"pattern\":\"/tmp/ws\"}" },
        .workspace_root = "/tmp/ws",
    });
    defer alloc.free(grep_pattern_root);
    try std.testing.expectEqualStrings("/tmp/ws", grep_pattern_root);
}
