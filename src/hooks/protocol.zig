//! Builds the JSON fx writes to a hook's stdin, and reads what a command hook
//! printed into the answer fx acts on.

const std = @import("std");
const event = @import("event.zig");
const answer = @import("answer.zig");
const limits = @import("limits.zig");

/// Nesting added by the outer `{"hookSpecificOutput": {...}}` wrapper around
/// `updatedInput` and `updatedToolOutput`, so payloads at `limits.max_json_depth`
/// still parse before `nestsBeyond` checks them individually.
const output_envelope_depth: usize = 2;
const max_output_json_depth: usize = limits.max_json_depth + output_envelope_depth;

/// What a command hook left behind when it exited.
const Exit = struct {
    code: u8,
    stdout: []const u8,
    stderr: []const u8,
};

/// Builds the JSON object fx writes to a hook's stdin. The caller owns the result.
pub fn buildInput(alloc: std.mem.Allocator, ev: event.Event) std.mem.Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };

    writeInputObject(&json, ev) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

const always_written_envelope_keys = [_][]const u8{
    "session_id",
    "transcript_path",
    "cwd",
    "permission_mode",
    "hook_event_name",
    "fx_surface",
};

fn isWrittenEnvelopeKey(scope: event.Scope, key: []const u8) bool {
    for (always_written_envelope_keys) |name| {
        if (std.mem.eql(u8, key, name)) return true;
    }
    if (scope.turn_id != null and std.mem.eql(u8, key, "fx_turn_id")) return true;
    if (scope.subagent_id != null and std.mem.eql(u8, key, "agent_id")) return true;
    return false;
}

fn writeInputObject(json: *std.json.Stringify, ev: event.Event) std.Io.Writer.Error!void {
    try json.beginObject();
    try json.objectField("session_id");
    try json.write(ev.scope.session_id);
    try json.objectField("transcript_path");
    try json.write(ev.scope.transcript_path);
    try json.objectField("cwd");
    try json.write(ev.scope.cwd);
    try json.objectField("permission_mode");
    try json.write(ev.scope.permission_mode);
    try json.objectField("hook_event_name");
    try json.write(ev.name.fileName());
    try json.objectField("fx_surface");
    try json.write(@tagName(ev.scope.surface));
    if (ev.scope.turn_id) |turn| {
        try json.objectField("fx_turn_id");
        try json.write(turn);
    }
    if (ev.scope.subagent_id) |subagent| {
        try json.objectField("agent_id");
        var buffer: [20]u8 = undefined;
        const text = std.mem.print(&buffer, "{d}", .{subagent}) catch unreachable;
        try json.write(text);
    }
    for (ev.fields) |field| {
        if (isWrittenEnvelopeKey(ev.scope, field.key)) continue;
        try json.objectField(field.key);
        switch (field.value) {
            .string => |text| try json.write(text),
            .json => |raw| {
                try json.beginWriteRaw();
                try json.writer.writeAll(raw);
                json.endWriteRaw();
            },
            .boolean => |flag| try json.write(flag),
            .integer => |number| try json.write(number),
            .null_value => try json.write(null),
        }
    }
    try json.endObject();
}

/// What a shell prints when `sh <script>` cannot open the script. dash says "No such file",
/// bash says "No such file or directory", and older dash says "Can't open". A Stop hook whose
/// script is missing exits 2 with one of these, and that must stay a failure, not a continue.
const missing_script_texts = [_][]const u8{ "No such file", "Can't open" };

/// The first line of `text`, without the white space around it. Borrows `text`.
pub fn firstLine(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    return trimmed[0..(std.mem.findScalar(u8, trimmed, '\n') orelse trimmed.len)];
}

/// Whether stderr names a script that the shell could not open.
fn namesMissingScript(err: []const u8) bool {
    for (missing_script_texts) |text| {
        if (std.mem.find(u8, err, text) != null) return true;
    }
    return false;
}

/// Reads what a command hook printed, following the strict exit-code and stdout rules for `name`.
/// Slices in the result borrow `exit` or memory from `arena`, which must outlive the result.
pub fn readOutput(
    arena: std.mem.Allocator,
    name: event.EventName,
    updated_input_max_depth: usize,
    exit: Exit,
) std.mem.Allocator.Error!answer.Result {
    // ASCII whitespace only: never strip a UTF-8 BOM or NUL byte.
    const out = std.mem.trim(u8, exit.stdout, " \t\r\n");
    const err = std.mem.trim(u8, exit.stderr, " \t\r\n");
    const first_line = firstLine(err);

    if (exit.code == 2) {
        if ((name == .stop or name == .subagent_stop) and out.len == 0 and namesMissingScript(err)) {
            return exitFailure(2, first_line);
        }
        return exit2Result(name, err, first_line);
    }

    if (exit.code == 0) {
        if (out.len > 0 and out[0] == '{') {
            if (std.mem.findScalar(u8, out, 0) != null) return invalidOutput("stdout contains a NUL byte");
            if (limits.exceedsJsonDepth(out, max_output_json_depth)) return invalidOutput("stdout JSON nests too deeply");
            const value = std.json.parseFromSliceLeaky(std.json.Value, arena, out, .{
                .duplicate_field_behavior = .@"error",
            }) catch |caught| switch (caught) {
                error.OutOfMemory => return error.OutOfMemory,
                error.DuplicateField => return invalidOutput("stdout JSON has duplicate keys"),
                else => return invalidOutput("stdout is not valid JSON"),
            };
            return jsonResult(arena, name, updated_input_max_depth, value);
        }
        if (out.len > 0 and takesPlainText(name)) {
            return .{ .answer = .{ .additional_context = out } };
        }
        return .{ .answer = .{} };
    }

    return exitFailure(exit.code, first_line);
}

/// The result an exit code of 2 stands for on this event.
fn exit2Result(name: event.EventName, err: []const u8, first_line: []const u8) answer.Result {
    return switch (name) {
        .pre_tool_use, .permission_request, .user_prompt_submit, .instructions_loaded, .pre_compact, .config_change, .pre_model_switch => .{
            .answer = .{ .decision = .deny, .reason = if (err.len > 0) err else "blocked by a hook" },
        },
        .stop, .subagent_stop => .{
            .answer = .{ .continue_reason = if (err.len > 0) err else "A Stop hook asked fx to keep going." },
        },
        .post_tool_use, .post_tool_use_failure => .{
            .answer = .{ .additional_context = if (err.len > 0) err else null },
        },
        .post_tool_batch => .{
            .answer = .{ .stop_reason = if (err.len > 0) err else "A hook stopped the turn." },
        },
        else => exitFailure(2, first_line),
    };
}

/// Whether plain stdout text becomes added context for this event.
fn takesPlainText(name: event.EventName) bool {
    return switch (name) {
        .user_prompt_submit, .session_start, .post_model_switch, .pre_compact => true,
        else => false,
    };
}

fn invalidOutput(detail: []const u8) answer.Result {
    return .{ .failure = .{ .kind = .invalid_output, .detail = detail } };
}

fn exitFailure(code: u8, detail: []const u8) answer.Result {
    return .{ .failure = .{ .kind = .exit_code, .exit_code = code, .detail = detail } };
}

/// Turns one parsed JSON object on stdout into an answer.
fn jsonResult(
    arena: std.mem.Allocator,
    name: event.EventName,
    updated_input_max_depth: usize,
    value: std.json.Value,
) std.mem.Allocator.Error!answer.Result {
    if (value != .object) return invalidOutput("stdout must be one JSON object");
    const object = value.object;
    var a = answer.Answer{};

    if (object.get("systemMessage")) |field| {
        if (field != .string) return invalidOutput("systemMessage must be a string");
        a.system_message = field.string;
    }

    if (object.get("continue")) |field| {
        if (field != .bool) return invalidOutput("continue must be a boolean");
        if (!field.bool and name != .stop and name != .subagent_stop) {
            if (object.get("stopReason")) |reason_field| {
                if (reason_field != .string) return invalidOutput("stopReason must be a string");
                a.stop_reason = reason_field.string;
            } else {
                a.stop_reason = "A hook stopped the turn.";
            }
        }
    }

    // "suppressOutput" is accepted and ignored.

    var has_top_decision = false;
    if (object.get("decision")) |field| {
        if (field != .string) return invalidOutput("decision must be a string");
        if (name == .permission_request) {
            return invalidOutput("PermissionRequest must use hookSpecificOutput.decision, not top-level decision");
        }
        var reason: ?[]const u8 = null;
        if (object.get("reason")) |reason_field| {
            if (reason_field != .string) return invalidOutput("reason must be a string");
            reason = reason_field.string;
        }
        if (std.mem.eql(u8, field.string, "block")) {
            has_top_decision = true;
            switch (name) {
                .user_prompt_submit, .instructions_loaded, .config_change, .pre_compact, .pre_model_switch, .pre_tool_use => {
                    a.decision = .deny;
                    a.reason = reason;
                },
                .post_tool_use, .post_tool_use_failure => {
                    if (reason) |text| a.additional_context = text;
                },
                .post_tool_batch => a.stop_reason = reason orelse "A hook stopped the turn.",
                .stop, .subagent_stop => a.continue_reason = reason orelse "A Stop hook asked fx to keep going.",
                // Any other event that cannot deny gets the deny here, and the merge drops it
                // with a notice, as it does for every answer the event does not accept.
                else => {
                    a.decision = .deny;
                    a.reason = reason;
                },
            }
        } else if (std.mem.eql(u8, field.string, "approve")) {
            has_top_decision = true;
            a.decision = .allow;
            a.reason = reason;
        } else {
            return invalidOutput("decision must be block or approve");
        }
    }

    if (object.get("hookSpecificOutput")) |specific| {
        if (specific != .object) return invalidOutput("hookSpecificOutput must be an object");
        const inner = specific.object;

        if (inner.get("hookEventName")) |event_field| {
            if (event_field != .string) return invalidOutput("hookEventName must be a string");
            if (!std.mem.eql(u8, event_field.string, name.fileName())) {
                const detail = try arena.print("hookEventName is \"{s}\", not \"{s}\"", .{
                    event_field.string,
                    name.fileName(),
                });
                return invalidOutput(detail);
            }
        }

        if (name == .pre_tool_use or name == .pre_model_switch) {
            if (inner.get("permissionDecision")) |field| {
                if (field != .string) return invalidOutput("permissionDecision must be a string");
                const permission_decision: answer.Decision = if (std.mem.eql(u8, field.string, "allow"))
                    .allow
                else if (std.mem.eql(u8, field.string, "deny"))
                    .deny
                else if (std.mem.eql(u8, field.string, "ask"))
                    .ask
                else if (std.mem.eql(u8, field.string, "defer"))
                    .proceed
                else
                    return invalidOutput("permissionDecision must be allow, deny, ask, or defer");
                if (has_top_decision and a.decision != permission_decision) {
                    return invalidOutput("decision and hookSpecificOutput.permissionDecision conflict");
                }
                a.decision = permission_decision;
            }
            if (inner.get("permissionDecisionReason")) |field| {
                if (field != .string) return invalidOutput("permissionDecisionReason must be a string");
                a.reason = field.string;
            }
        }

        if (name == .pre_tool_use) {
            if (inner.get("updatedInput")) |field| {
                if (field != .object) return invalidOutput("updatedInput must be an object");
                if (nestsBeyond(field, @min(updated_input_max_depth, limits.max_json_depth))) return invalidOutput("updatedInput nests too deeply");
                a.updated_input = try writeJson(arena, field);
            }
            if (inner.get("additionalContext")) |field| {
                if (field != .string) return invalidOutput("additionalContext must be a string");
                a.additional_context = field.string;
            }
        }

        if (name == .permission_request) {
            if (inner.get("decision")) |field| {
                if (field != .object) return invalidOutput("decision must be an object");
                const behavior = field.object.get("behavior") orelse
                    return invalidOutput("decision.behavior must be allow or deny");
                if (behavior != .string) return invalidOutput("decision.behavior must be allow or deny");
                if (std.mem.eql(u8, behavior.string, "allow")) {
                    a.decision = .allow;
                } else if (std.mem.eql(u8, behavior.string, "deny")) {
                    a.decision = .deny;
                } else {
                    return invalidOutput("decision.behavior must be allow or deny");
                }
                if (field.object.get("message")) |message| {
                    if (message != .string) return invalidOutput("decision.message must be a string");
                    a.reason = message.string;
                }
            }
        }

        if (name == .permission_denied) {
            if (inner.get("retry")) |field| {
                if (field != .bool) return invalidOutput("retry must be a boolean");
                a.retry = field.bool;
            }
        }

        if (name == .post_tool_use) {
            if (inner.get("additionalContext")) |field| {
                if (field != .string) return invalidOutput("additionalContext must be a string");
                a.additional_context = field.string;
            }
            const tool_output = inner.get("updatedToolOutput");
            const mcp_output = inner.get("updatedMCPToolOutput");
            if (tool_output != null and mcp_output != null and !jsonValuesEqual(tool_output.?, mcp_output.?)) {
                return invalidOutput("updatedToolOutput and updatedMCPToolOutput conflict");
            }
            if (tool_output orelse mcp_output) |output| {
                if (output == .string) {
                    a.updated_output = output.string;
                } else {
                    if (nestsBeyond(output, limits.max_json_depth)) return invalidOutput("updatedToolOutput nests too deeply");
                    a.updated_output = try writeJson(arena, output);
                }
            }
        }

        if (name == .user_prompt_submit) {
            if (inner.get("additionalContext")) |field| {
                if (field != .string) return invalidOutput("additionalContext must be a string");
                a.additional_context = field.string;
            }
            if (inner.get("updatedPrompt")) |field| {
                if (field != .string) return invalidOutput("updatedPrompt must be a string");
                a.updated_input = field.string;
            }
        }

        if ((name == .stop or name == .subagent_stop) and a.continue_reason == null) {
            if (inner.get("additionalContext")) |field| {
                if (field != .string) return invalidOutput("additionalContext must be a string");
                a.continue_reason = field.string;
            }
        }

        switch (name) {
            .post_tool_use_failure, .post_tool_batch, .subagent_start, .post_model_switch, .session_start, .pre_compact => {
                if (inner.get("additionalContext")) |field| {
                    if (field != .string) return invalidOutput("additionalContext must be a string");
                    a.additional_context = field.string;
                }
            },
            else => {},
        }
    }

    return .{ .answer = a };
}

/// Whether two parsed JSON values are equal regardless of source whitespace or object key order.
/// Depth is already bounded by `max_output_json_depth` before parsing.
fn jsonValuesEqual(lhs: std.json.Value, rhs: std.json.Value) bool {
    return switch (lhs) {
        .null => rhs == .null,
        .bool => |v| rhs == .bool and v == rhs.bool,
        .integer => |v| rhs == .integer and v == rhs.integer,
        .float => |v| rhs == .float and v == rhs.float,
        .number_string => |v| rhs == .number_string and std.mem.eql(u8, v, rhs.number_string),
        .string => |v| rhs == .string and std.mem.eql(u8, v, rhs.string),
        .array => |arr| blk: {
            if (rhs != .array or arr.items.len != rhs.array.items.len) break :blk false;
            for (arr.items, rhs.array.items) |left, right| {
                if (!jsonValuesEqual(left, right)) break :blk false;
            }
            break :blk true;
        },
        .object => |obj| blk: {
            if (rhs != .object or obj.count() != rhs.object.count()) break :blk false;
            for (obj.keys(), obj.values()) |key, val| {
                const other_val = rhs.object.get(key) orelse break :blk false;
                if (!jsonValuesEqual(val, other_val)) break :blk false;
            }
            break :blk true;
        },
    };
}

/// Whether `value` nests more than `levels` further arrays or objects. The walk
/// stops at the limit, so a deeper value is never followed past it.
fn nestsBeyond(value: std.json.Value, levels: usize) bool {
    switch (value) {
        .array => |array| {
            if (levels == 0) return true;
            for (array.items) |item| {
                if (nestsBeyond(item, levels - 1)) return true;
            }
            return false;
        },
        .object => |object| {
            if (levels == 0) return true;
            for (object.values()) |item| {
                if (nestsBeyond(item, levels - 1)) return true;
            }
            return false;
        },
        else => return false,
    }
}

/// Writes a JSON value back as text in the arena.
fn writeJson(arena: std.mem.Allocator, value: std.json.Value) std.mem.Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    json.write(value) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

fn answerOf(result: answer.Result) !answer.Answer {
    return switch (result) {
        .answer => |value| value,
        .failure, .changed => error.ExpectedAnswer,
    };
}

fn failureOf(result: answer.Result) !answer.Failure {
    return switch (result) {
        .answer, .changed => error.ExpectedFailure,
        .failure => |value| value,
    };
}

test "hook input holds the scope and the fields in order" {
    const alloc = std.testing.allocator;
    const fields = [_]event.Field{
        .{ .key = "tool_name", .value = .{ .string = "shell" } },
        .{ .key = "tool_input", .value = .{ .json = "{\"command\":\"ls\"}" } },
        .{ .key = "tool_use_id", .value = .{ .string = "c1" } },
    };
    const ev = event.Event{
        .name = .pre_tool_use,
        .scope = .{
            .surface = .interactive,
            .session_id = "s1",
            .turn_id = 7,
            .cwd = "/Users/example/p",
            .project_dir = "/Users/example/p",
            .permission_mode = "auto",
        },
        .fields = &fields,
    };

    const text = try buildInput(alloc, ev);
    defer alloc.free(text);

    try std.testing.expectEqualStrings(
        "{\"session_id\":\"s1\",\"transcript_path\":null,\"cwd\":\"/Users/example/p\",\"permission_mode\":\"auto\"," ++
            "\"hook_event_name\":\"PreToolUse\",\"fx_surface\":\"interactive\",\"fx_turn_id\":7," ++
            "\"tool_name\":\"shell\",\"tool_input\":{\"command\":\"ls\"},\"tool_use_id\":\"c1\"}",
        text,
    );

    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, text, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqualStrings("PreToolUse", object.get("hook_event_name").?.string);
    try std.testing.expectEqual(@as(i64, 7), object.get("fx_turn_id").?.integer);
    try std.testing.expectEqualStrings("ls", object.get("tool_input").?.object.get("command").?.string);
}

test "hook input carries a subagent id and leaves a missing turn out" {
    const alloc = std.testing.allocator;
    const ev = event.Event{
        .name = .pre_tool_use,
        .scope = .{
            .surface = .subagent,
            .subagent_id = 3,
            .cwd = "/Users/example/p",
            .project_dir = "/Users/example/p",
            .permission_mode = "ask",
        },
    };

    const text = try buildInput(alloc, ev);
    defer alloc.free(text);

    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, text, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expect(object.get("session_id").? == .null);
    try std.testing.expectEqualStrings("3", object.get("agent_id").?.string);
    try std.testing.expect(object.get("fx_turn_id") == null);
}

test "a SubagentStart input carries the subagent id once" {
    const alloc = std.testing.allocator;
    const ev = event.Event{
        .name = .subagent_start,
        .scope = .{
            .surface = .subagent,
            .session_id = "child-1",
            .subagent_id = 3,
            .cwd = "/Users/example/p",
            .project_dir = "/Users/example/p",
            .permission_mode = "auto",
        },
    };

    const text = try buildInput(alloc, ev);
    defer alloc.free(text);

    var count: usize = 0;
    var rest: []const u8 = text;
    while (std.mem.find(u8, rest, "\"agent_id\"")) |at| {
        count += 1;
        rest = rest[at + "\"agent_id\"".len ..];
    }
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expect(std.mem.find(u8, text, "\"agent_id\":\"3\"") != null);
}

test "hook input skips extra fields that collide with already-written envelope keys" {
    const alloc = std.testing.allocator;
    const fields = [_]event.Field{
        .{ .key = "session_id", .value = .{ .string = "spoof" } },
        .{ .key = "transcript_path", .value = .{ .string = "spoof" } },
        .{ .key = "cwd", .value = .{ .string = "/spoof" } },
        .{ .key = "permission_mode", .value = .{ .string = "spoof" } },
        .{ .key = "hook_event_name", .value = .{ .string = "Spoof" } },
        .{ .key = "fx_surface", .value = .{ .string = "spoof" } },
        .{ .key = "fx_turn_id", .value = .{ .integer = 99 } },
        .{ .key = "agent_id", .value = .{ .string = "99" } },
        .{ .key = "tool_name", .value = .{ .string = "shell" } },
    };
    {
        const text = try buildInput(alloc, .{
            .name = .pre_tool_use,
            .scope = .{
                .surface = .subagent,
                .session_id = "real",
                .turn_id = 4,
                .subagent_id = 7,
                .cwd = "/Users/example/p",
                .project_dir = "/Users/example/p",
                .permission_mode = "auto",
            },
            .fields = &fields,
        });
        defer alloc.free(text);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, text, .{
            .duplicate_field_behavior = .@"error",
        });
        defer parsed.deinit();
        const obj = parsed.value.object;
        try std.testing.expectEqualStrings("real", obj.get("session_id").?.string);
        try std.testing.expect(obj.get("transcript_path").? == .null);
        try std.testing.expectEqualStrings("/Users/example/p", obj.get("cwd").?.string);
        try std.testing.expectEqualStrings("auto", obj.get("permission_mode").?.string);
        try std.testing.expectEqualStrings("PreToolUse", obj.get("hook_event_name").?.string);
        try std.testing.expectEqualStrings("subagent", obj.get("fx_surface").?.string);
        try std.testing.expectEqual(@as(i64, 4), obj.get("fx_turn_id").?.integer);
        try std.testing.expectEqualStrings("7", obj.get("agent_id").?.string);
        try std.testing.expectEqualStrings("shell", obj.get("tool_name").?.string);
    }
    // Optional envelope keys that were not written are still allowed from fields.
    {
        const text = try buildInput(alloc, .{
            .name = .pre_tool_use,
            .scope = .{
                .surface = .interactive,
                .cwd = "/Users/example/p",
                .project_dir = "/Users/example/p",
                .permission_mode = "auto",
            },
            .fields = &fields,
        });
        defer alloc.free(text);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, text, .{
            .duplicate_field_behavior = .@"error",
        });
        defer parsed.deinit();
        const obj = parsed.value.object;
        try std.testing.expectEqual(@as(i64, 99), obj.get("fx_turn_id").?.integer);
        try std.testing.expectEqualStrings("99", obj.get("agent_id").?.string);
        try std.testing.expectEqualStrings("PreToolUse", obj.get("hook_event_name").?.string);
    }
}

test "hook input escapes strings and writes other values as JSON" {
    const alloc = std.testing.allocator;
    const text_with_escapes = "a \"q\" \\ b\nc";
    const fields = [_]event.Field{
        .{ .key = "text", .value = .{ .string = text_with_escapes } },
        .{ .key = "flag", .value = .{ .boolean = true } },
        .{ .key = "count", .value = .{ .integer = -3 } },
        .{ .key = "none", .value = .null_value },
    };
    const ev = event.Event{
        .name = .notification,
        .scope = .{
            .surface = .acp,
            .cwd = "/tmp",
            .project_dir = "/tmp",
            .permission_mode = "auto",
        },
        .fields = &fields,
    };

    const text = try buildInput(alloc, ev);
    defer alloc.free(text);

    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, text, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqualStrings(text_with_escapes, object.get("text").?.string);
    try std.testing.expect(object.get("flag").?.bool);
    try std.testing.expectEqual(@as(i64, -3), object.get("count").?.integer);
    try std.testing.expect(object.get("none").? == .null);
    try std.testing.expectEqualStrings("acp", object.get("fx_surface").?.string);
}

test "an empty successful run answers nothing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = try answerOf(try readOutput(arena_state.allocator(), .pre_tool_use, 256, .{
        .code = 0,
        .stdout = "",
        .stderr = "",
    }));

    try std.testing.expectEqual(answer.Decision.proceed, a.decision);
    try std.testing.expect(a.reason == null);
    try std.testing.expect(a.additional_context == null);
}

test "exit code 2 denies with the stderr text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const a = try answerOf(try readOutput(arena, .pre_tool_use, 256, .{
        .code = 2,
        .stdout = "",
        .stderr = "  no rm here\n",
    }));
    try std.testing.expectEqual(answer.Decision.deny, a.decision);
    try std.testing.expectEqualStrings("no rm here", a.reason.?);

    const b = try answerOf(try readOutput(arena, .pre_tool_use, 256, .{
        .code = 2,
        .stdout = "{\"hookSpecificOutput\":{\"permissionDecision\":\"allow\"}}",
        .stderr = "no rm here",
    }));
    try std.testing.expectEqual(answer.Decision.deny, b.decision);
}

test "exit code 2 on a prompt submit has a default reason" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = try answerOf(try readOutput(arena_state.allocator(), .user_prompt_submit, 256, .{
        .code = 2,
        .stdout = "",
        .stderr = "",
    }));

    try std.testing.expectEqual(answer.Decision.deny, a.decision);
    try std.testing.expectEqualStrings("blocked by a hook", a.reason.?);
}

test "exit code 2 on Stop asks fx to keep going" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = try answerOf(try readOutput(arena_state.allocator(), .stop, 256, .{
        .code = 2,
        .stdout = "",
        .stderr = "check the tests",
    }));

    try std.testing.expectEqualStrings("check the tests", a.continue_reason.?);
}

test "a missing Stop script is a failure, not a continue" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const dash = try failureOf(try readOutput(arena, .stop, 256, .{
        .code = 2,
        .stdout = "",
        .stderr = "sh: 0: cannot open ./x.sh: No such file",
    }));
    try std.testing.expectEqual(answer.FailureKind.exit_code, dash.kind);
    try std.testing.expectEqual(@as(?u8, 2), dash.exit_code);

    const bash = try failureOf(try readOutput(arena, .subagent_stop, 256, .{
        .code = 2,
        .stdout = "",
        .stderr = "bash: ./x.sh: No such file or directory",
    }));
    try std.testing.expectEqual(answer.FailureKind.exit_code, bash.kind);

    const older = try failureOf(try readOutput(arena, .stop, 256, .{
        .code = 2,
        .stdout = "",
        .stderr = "sh: 0: Can't open ./x.sh",
    }));
    try std.testing.expectEqual(answer.FailureKind.exit_code, older.kind);

    const denied = try answerOf(try readOutput(arena, .pre_tool_use, 256, .{
        .code = 2,
        .stdout = "",
        .stderr = "sh: 0: cannot open ./x.sh: No such file",
    }));
    try std.testing.expectEqual(answer.Decision.deny, denied.decision);
}

test "exit code 2 feeds the events that only listen" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const tool = try answerOf(try readOutput(arena, .post_tool_use, 256, .{
        .code = 2,
        .stdout = "",
        .stderr = "lint failed",
    }));
    try std.testing.expectEqualStrings("lint failed", tool.additional_context.?);

    const batch = try answerOf(try readOutput(arena, .post_tool_batch, 256, .{
        .code = 2,
        .stdout = "",
        .stderr = "",
    }));
    try std.testing.expectEqualStrings("A hook stopped the turn.", batch.stop_reason.?);

    const note = try failureOf(try readOutput(arena, .notification, 256, .{
        .code = 2,
        .stdout = "",
        .stderr = "hey\nsecond line",
    }));
    try std.testing.expectEqual(answer.FailureKind.exit_code, note.kind);
    try std.testing.expectEqual(@as(?u8, 2), note.exit_code);
    try std.testing.expectEqualStrings("hey", note.detail);
}

test "a permission decision in the output is read" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = try answerOf(try readOutput(arena_state.allocator(), .pre_tool_use, 256, .{
        .code = 0,
        .stdout = "{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"nope\"}}",
        .stderr = "",
    }));

    try std.testing.expectEqual(answer.Decision.deny, a.decision);
    try std.testing.expectEqualStrings("nope", a.reason.?);
}

test "a pre tool use hook may allow with new input and context" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const a = try answerOf(try readOutput(arena, .pre_tool_use, 256, .{
        .code = 0,
        .stdout = "{\"hookSpecificOutput\":{\"permissionDecision\":\"allow\",\"updatedInput\":{\"command\":\"ls -la\"},\"additionalContext\":\"ctx\"}}",
        .stderr = "",
    }));

    try std.testing.expectEqual(answer.Decision.allow, a.decision);
    try std.testing.expectEqualStrings("ctx", a.additional_context.?);

    const parsed = try std.json.parseFromSlice(std.json.Value, arena, a.updated_input.?, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("ls -la", parsed.value.object.get("command").?.string);
}

test "a hook event name that does not match is a failure" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const failure = try failureOf(try readOutput(arena_state.allocator(), .pre_tool_use, 256, .{
        .code = 0,
        .stdout = "{\"hookSpecificOutput\":{\"hookEventName\":\"Stop\"}}",
        .stderr = "",
    }));

    try std.testing.expectEqual(answer.FailureKind.invalid_output, failure.kind);
    try std.testing.expectEqualStrings("hookEventName is \"Stop\", not \"PreToolUse\"", failure.detail);
}

test "a block decision follows the event" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "{\"decision\":\"block\",\"reason\":\"r\"}";

    const prompt = try answerOf(try readOutput(arena, .user_prompt_submit, 256, .{
        .code = 0,
        .stdout = text,
        .stderr = "",
    }));
    try std.testing.expectEqual(answer.Decision.deny, prompt.decision);
    try std.testing.expectEqualStrings("r", prompt.reason.?);

    const stop = try answerOf(try readOutput(arena, .stop, 256, .{
        .code = 0,
        .stdout = text,
        .stderr = "",
    }));
    try std.testing.expectEqualStrings("r", stop.continue_reason.?);

    const tool = try answerOf(try readOutput(arena, .post_tool_use, 256, .{
        .code = 0,
        .stdout = text,
        .stderr = "",
    }));
    try std.testing.expectEqualStrings("r", tool.additional_context.?);

    const batch = try answerOf(try readOutput(arena, .post_tool_batch, 256, .{
        .code = 0,
        .stdout = text,
        .stderr = "",
    }));
    try std.testing.expectEqualStrings("r", batch.stop_reason.?);

    const session = try answerOf(try readOutput(arena, .session_start, 256, .{
        .code = 0,
        .stdout = text,
        .stderr = "",
    }));
    // SessionStart cannot deny. The answer still arrives as a deny, and the merge drops it with a notice.
    try std.testing.expectEqual(answer.Decision.deny, session.decision);
    try std.testing.expectEqualStrings("r", session.reason.?);
    try std.testing.expect(session.additional_context == null);
    try std.testing.expect(session.continue_reason == null);
    try std.testing.expect(session.stop_reason == null);

    // A permission request reads only hookSpecificOutput.decision, so a top-level decision is rejected.
    const permission = try failureOf(try readOutput(arena, .permission_request, 256, .{
        .code = 0,
        .stdout = text,
        .stderr = "",
    }));
    try std.testing.expectEqual(answer.FailureKind.invalid_output, permission.kind);

    const approve = try answerOf(try readOutput(arena, .session_start, 256, .{
        .code = 0,
        .stdout = "{\"decision\":\"approve\",\"reason\":\"fine\"}",
        .stderr = "",
    }));
    try std.testing.expectEqual(answer.Decision.allow, approve.decision);
}

test "an approve decision is read on pre tool use" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = try answerOf(try readOutput(arena_state.allocator(), .pre_tool_use, 256, .{
        .code = 0,
        .stdout = "{\"decision\":\"approve\",\"reason\":\"fine\"}",
        .stderr = "",
    }));

    try std.testing.expectEqual(answer.Decision.allow, a.decision);
    try std.testing.expectEqualStrings("fine", a.reason.?);
}

test "continue false stops the turn where the event takes a stop" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "{\"continue\":false,\"stopReason\":\"enough\"}";

    const tool = try answerOf(try readOutput(arena, .post_tool_use, 256, .{
        .code = 0,
        .stdout = text,
        .stderr = "",
    }));
    try std.testing.expectEqualStrings("enough", tool.stop_reason.?);

    const stop = try answerOf(try readOutput(arena, .stop, 256, .{
        .code = 0,
        .stdout = text,
        .stderr = "",
    }));
    try std.testing.expect(stop.stop_reason == null);
}

test "a system message reaches the user" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const a = try answerOf(try readOutput(arena, .notification, 256, .{
        .code = 0,
        .stdout = "{\"systemMessage\":\"hello\"}",
        .stderr = "",
    }));
    try std.testing.expectEqualStrings("hello", a.system_message.?);

    const failure = try failureOf(try readOutput(arena, .notification, 256, .{
        .code = 0,
        .stdout = "{\"systemMessage\":5}",
        .stderr = "",
    }));
    try std.testing.expectEqualStrings("systemMessage must be a string", failure.detail);
}

test "stdout that is not JSON is a failure" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const failure = try failureOf(try readOutput(arena_state.allocator(), .pre_tool_use, 256, .{
        .code = 0,
        .stdout = "{not json}",
        .stderr = "",
    }));

    try std.testing.expectEqual(answer.FailureKind.invalid_output, failure.kind);
    try std.testing.expectEqualStrings("stdout is not valid JSON", failure.detail);
}

test "plain stdout text is context only where the event takes it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const prompt = try answerOf(try readOutput(arena, .user_prompt_submit, 256, .{
        .code = 0,
        .stdout = "remember the style guide",
        .stderr = "",
    }));
    try std.testing.expectEqualStrings("remember the style guide", prompt.additional_context.?);

    const tool = try answerOf(try readOutput(arena, .pre_tool_use, 256, .{
        .code = 0,
        .stdout = "remember the style guide",
        .stderr = "",
    }));
    try std.testing.expect(tool.additional_context == null);
    try std.testing.expectEqual(answer.Decision.proceed, tool.decision);
}

test "a permission request reads its own decision object" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const a = try answerOf(try readOutput(arena, .permission_request, 256, .{
        .code = 0,
        .stdout = "{\"hookSpecificOutput\":{\"decision\":{\"behavior\":\"deny\",\"message\":\"no\"}}}",
        .stderr = "",
    }));
    try std.testing.expectEqual(answer.Decision.deny, a.decision);
    try std.testing.expectEqualStrings("no", a.reason.?);

    const failure = try failureOf(try readOutput(arena, .permission_request, 256, .{
        .code = 0,
        .stdout = "{\"hookSpecificOutput\":{\"decision\":{\"behavior\":\"maybe\"}}}",
        .stderr = "",
    }));
    try std.testing.expectEqual(answer.FailureKind.invalid_output, failure.kind);
}

test "a post tool use hook may replace the tool output" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const object = try answerOf(try readOutput(arena, .post_tool_use, 256, .{
        .code = 0,
        .stdout = "{\"hookSpecificOutput\":{\"updatedToolOutput\":{\"ok\":true}}}",
        .stderr = "",
    }));
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, object.updated_output.?, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("ok").?.bool);

    const text = try answerOf(try readOutput(arena, .post_tool_use, 256, .{
        .code = 0,
        .stdout = "{\"hookSpecificOutput\":{\"updatedToolOutput\":\"plain\"}}",
        .stderr = "",
    }));
    try std.testing.expectEqualStrings("plain", text.updated_output.?);
}

fn nestedArraysText(arena: std.mem.Allocator, levels: usize) ![]u8 {
    const text = try arena.alloc(u8, 2 * levels);
    @memset(text[0..levels], '[');
    @memset(text[levels..], ']');
    return text;
}

test "a pre tool use hook's updated input nested past the json depth limit is an invalid output" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const nested = try nestedArraysText(arena, 300);
    const stdout = try arena.print("{{\"hookSpecificOutput\":{{\"permissionDecision\":\"allow\",\"updatedInput\":{{\"a\":{s}}}}}}}", .{nested});
    const failure = try failureOf(try readOutput(arena, .pre_tool_use, limits.max_json_depth, .{
        .code = 0,
        .stdout = stdout,
        .stderr = "",
    }));

    try std.testing.expectEqual(answer.FailureKind.invalid_output, failure.kind);
    try std.testing.expectEqualStrings("stdout JSON nests too deeply", failure.detail);

    // The object adds one level: 63 arrays in it nest 64 levels, and 64 arrays nest one more.
    const at_limit = try arena.print("{{\"hookSpecificOutput\":{{\"permissionDecision\":\"allow\",\"updatedInput\":{{\"a\":{s}}}}}}}", .{try nestedArraysText(arena, limits.max_json_depth - 1)});
    const kept = try answerOf(try readOutput(arena, .pre_tool_use, limits.max_json_depth, .{ .code = 0, .stdout = at_limit, .stderr = "" }));
    try std.testing.expect(kept.updated_input != null);
    const past_limit = try arena.print("{{\"hookSpecificOutput\":{{\"permissionDecision\":\"allow\",\"updatedInput\":{{\"a\":{s}}}}}}}", .{try nestedArraysText(arena, limits.max_json_depth)});
    const refused = try failureOf(try readOutput(arena, .pre_tool_use, limits.max_json_depth, .{ .code = 0, .stdout = past_limit, .stderr = "" }));
    try std.testing.expectEqual(answer.FailureKind.invalid_output, refused.kind);
}

test "a post tool use hook's updated output nested past the json depth limit is an invalid output" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const nested = try nestedArraysText(arena, 300);
    const stdout = try arena.print("{{\"hookSpecificOutput\":{{\"updatedToolOutput\":{{\"a\":{s}}}}}}}", .{nested});
    const failure = try failureOf(try readOutput(arena, .post_tool_use, limits.max_json_depth, .{
        .code = 0,
        .stdout = stdout,
        .stderr = "",
    }));

    try std.testing.expectEqual(answer.FailureKind.invalid_output, failure.kind);
    try std.testing.expectEqualStrings("stdout JSON nests too deeply", failure.detail);

    const at_limit = try arena.print("{{\"hookSpecificOutput\":{{\"updatedToolOutput\":{{\"a\":{s}}}}}}}", .{try nestedArraysText(arena, limits.max_json_depth - 1)});
    const kept = try answerOf(try readOutput(arena, .post_tool_use, limits.max_json_depth, .{ .code = 0, .stdout = at_limit, .stderr = "" }));
    try std.testing.expect(kept.updated_output != null);
    const past_limit = try arena.print("{{\"hookSpecificOutput\":{{\"updatedToolOutput\":{{\"a\":{s}}}}}}}", .{try nestedArraysText(arena, limits.max_json_depth)});
    const refused = try failureOf(try readOutput(arena, .post_tool_use, limits.max_json_depth, .{ .code = 0, .stdout = past_limit, .stderr = "" }));
    try std.testing.expectEqual(answer.FailureKind.invalid_output, refused.kind);
}

test "a hook's updated input for a carried tool use stays within the json depth limit" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The object is one level, so 62 arrays in it make the 63 levels a carried call takes.
    const carried_limit = limits.max_json_depth - 1;
    const at_limit = try arena.print("{{\"hookSpecificOutput\":{{\"permissionDecision\":\"allow\",\"updatedInput\":{{\"a\":{s}}}}}}}", .{try nestedArraysText(arena, carried_limit - 1)});
    const kept = try answerOf(try readOutput(arena, .pre_tool_use, carried_limit, .{ .code = 0, .stdout = at_limit, .stderr = "" }));
    try std.testing.expect(kept.updated_input != null);

    // 63 arrays make 64 levels, one past what a carried call takes.
    const past_limit = try arena.print("{{\"hookSpecificOutput\":{{\"permissionDecision\":\"allow\",\"updatedInput\":{{\"a\":{s}}}}}}}", .{try nestedArraysText(arena, carried_limit)});
    const refused = try failureOf(try readOutput(arena, .pre_tool_use, carried_limit, .{ .code = 0, .stdout = past_limit, .stderr = "" }));
    try std.testing.expectEqual(answer.FailureKind.invalid_output, refused.kind);
    try std.testing.expectEqualStrings("updatedInput nests too deeply", refused.detail);
}

test "a hook's updated input stays within the json depth limit when a caller passes a larger limit" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Even when a caller passes 300, the limit is clamped to max_json_depth (64).
    const at_limit = try arena.print("{{\"hookSpecificOutput\":{{\"permissionDecision\":\"allow\",\"updatedInput\":{{\"a\":{s}}}}}}}", .{try nestedArraysText(arena, limits.max_json_depth - 1)});
    const kept = try answerOf(try readOutput(arena, .pre_tool_use, 300, .{ .code = 0, .stdout = at_limit, .stderr = "" }));
    try std.testing.expect(kept.updated_input != null);

    const past_limit = try arena.print("{{\"hookSpecificOutput\":{{\"permissionDecision\":\"allow\",\"updatedInput\":{{\"a\":{s}}}}}}}", .{try nestedArraysText(arena, limits.max_json_depth)});
    const refused = try failureOf(try readOutput(arena, .pre_tool_use, 300, .{ .code = 0, .stdout = past_limit, .stderr = "" }));
    try std.testing.expectEqual(answer.FailureKind.invalid_output, refused.kind);
}

test "a prompt submit hook may replace the prompt" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = try answerOf(try readOutput(arena_state.allocator(), .user_prompt_submit, 256, .{
        .code = 0,
        .stdout = "{\"hookSpecificOutput\":{\"updatedPrompt\":\"new text\"}}",
        .stderr = "",
    }));

    try std.testing.expectEqualStrings("new text", a.updated_input.?);
}

test "Stop continues with the first continue request it finds" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const context = try answerOf(try readOutput(arena, .stop, 256, .{
        .code = 0,
        .stdout = "{\"hookSpecificOutput\":{\"additionalContext\":\"keep going\"}}",
        .stderr = "",
    }));
    try std.testing.expectEqualStrings("keep going", context.continue_reason.?);

    const first = try answerOf(try readOutput(arena, .stop, 256, .{
        .code = 0,
        .stdout = "{\"decision\":\"block\",\"reason\":\"first\",\"hookSpecificOutput\":{\"additionalContext\":\"second\"}}",
        .stderr = "",
    }));
    try std.testing.expectEqualStrings("first", first.continue_reason.?);
}

test "a denied permission may ask for a retry" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = try answerOf(try readOutput(arena_state.allocator(), .permission_denied, 256, .{
        .code = 0,
        .stdout = "{\"hookSpecificOutput\":{\"retry\":true}}",
        .stderr = "",
    }));

    try std.testing.expect(a.retry);
}

test "non-zero exit codes other than 2 fail and ignore stdout JSON" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const failure = try failureOf(try readOutput(arena, .pre_tool_use, 256, .{
        .code = 1,
        .stdout = "",
        .stderr = "boom\nmore",
    }));
    try std.testing.expectEqual(answer.FailureKind.exit_code, failure.kind);
    try std.testing.expectEqual(@as(?u8, 1), failure.exit_code);
    try std.testing.expectEqualStrings("boom", failure.detail);

    const ignored_msg = try failureOf(try readOutput(arena, .pre_tool_use, 256, .{
        .code = 1,
        .stdout = "{\"systemMessage\":\"m\"}",
        .stderr = "",
    }));
    try std.testing.expectEqual(answer.FailureKind.exit_code, ignored_msg.kind);
    try std.testing.expectEqual(@as(?u8, 1), ignored_msg.exit_code);

    const ignored_allow = try failureOf(try readOutput(arena, .pre_tool_use, 256, .{
        .code = 3,
        .stdout = "{\"hookSpecificOutput\":{\"permissionDecision\":\"allow\"}}",
        .stderr = "err",
    }));
    try std.testing.expectEqual(answer.FailureKind.exit_code, ignored_allow.kind);
    try std.testing.expectEqual(@as(?u8, 3), ignored_allow.exit_code);
    try std.testing.expectEqualStrings("err", ignored_allow.detail);
}

test "strict exit-0 JSON rejects truncation, trailing bytes, NUL, and duplicate keys without stripping BOM" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{
        "{",
        "{\"a\":1",
        "{note} hello",
        "{} trailing",
        "{}{}",
        "{}\x00",
        "{\"a\":\"x\x00y\"}",
        "{\"decision\":\"approve\",\"decision\":\"block\"}",
        "{\"decision\":\"maybe\"}",
    }) |bad| {
        const failure = try failureOf(try readOutput(arena, .pre_tool_use, limits.max_json_depth, .{
            .code = 0,
            .stdout = bad,
            .stderr = "",
        }));
        try std.testing.expectEqual(answer.FailureKind.invalid_output, failure.kind);
    }

    // UTF-8 BOM is not stripped, so BOM-prefixed stdout is not treated as JSON.
    const bom = "\xef\xbb\xbf{\"decision\":\"block\"}";
    const plain = try answerOf(try readOutput(arena, .user_prompt_submit, limits.max_json_depth, .{
        .code = 0,
        .stdout = bom,
        .stderr = "",
    }));
    try std.testing.expectEqualStrings(bom, plain.additional_context.?);
}

test "conflicting top-level decision and permissionDecision are rejected, matching pairs succeed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const conflicts = [_][]const u8{
        "{\"decision\":\"block\",\"hookSpecificOutput\":{\"permissionDecision\":\"allow\"}}",
        "{\"decision\":\"block\",\"hookSpecificOutput\":{\"permissionDecision\":\"ask\"}}",
        "{\"decision\":\"block\",\"hookSpecificOutput\":{\"permissionDecision\":\"defer\"}}",
        "{\"decision\":\"approve\",\"hookSpecificOutput\":{\"permissionDecision\":\"deny\"}}",
        "{\"decision\":\"approve\",\"hookSpecificOutput\":{\"permissionDecision\":\"ask\"}}",
        "{\"decision\":\"approve\",\"hookSpecificOutput\":{\"permissionDecision\":\"defer\"}}",
    };
    for (conflicts) |text| {
        for ([_]event.EventName{ .pre_tool_use, .pre_model_switch }) |ev_name| {
            const failure = try failureOf(try readOutput(arena, ev_name, limits.max_json_depth, .{
                .code = 0,
                .stdout = text,
                .stderr = "",
            }));
            try std.testing.expectEqual(answer.FailureKind.invalid_output, failure.kind);
        }
    }

    const deny_pair = try answerOf(try readOutput(arena, .pre_tool_use, limits.max_json_depth, .{
        .code = 0,
        .stdout = "{\"decision\":\"block\",\"hookSpecificOutput\":{\"permissionDecision\":\"deny\"}}",
        .stderr = "",
    }));
    try std.testing.expectEqual(answer.Decision.deny, deny_pair.decision);

    const allow_pair = try answerOf(try readOutput(arena, .pre_tool_use, limits.max_json_depth, .{
        .code = 0,
        .stdout = "{\"decision\":\"approve\",\"hookSpecificOutput\":{\"permissionDecision\":\"allow\"}}",
        .stderr = "",
    }));
    try std.testing.expectEqual(answer.Decision.allow, allow_pair.decision);
}

test "updatedToolOutput and updatedMCPToolOutput must match when both are present" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const same = try answerOf(try readOutput(arena, .post_tool_use, limits.max_json_depth, .{
        .code = 0,
        .stdout = "{\"hookSpecificOutput\":{\"updatedToolOutput\":{\"a\":1,\"b\":[2,3]},\"updatedMCPToolOutput\":{ \"b\": [2, 3], \"a\": 1 }}}",
        .stderr = "",
    }));
    try std.testing.expect(same.updated_output != null);

    const different = try failureOf(try readOutput(arena, .post_tool_use, limits.max_json_depth, .{
        .code = 0,
        .stdout = "{\"hookSpecificOutput\":{\"updatedToolOutput\":{\"a\":1},\"updatedMCPToolOutput\":{\"a\":2}}}",
        .stderr = "",
    }));
    try std.testing.expectEqual(answer.FailureKind.invalid_output, different.kind);
    try std.testing.expectEqualStrings("updatedToolOutput and updatedMCPToolOutput conflict", different.detail);
}
