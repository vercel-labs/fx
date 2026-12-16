//! Turns a bash program's skill and agent bridge request into the tool call it
//! runs as, and formats the skill list and the failures of a skill read. The
//! functions are pure: they take data and an allocator, and read no context, I/O,
//! clock, or shared state.
const std = @import("std");
const types = @import("../shared/types.zig");
const text_utils = @import("../shared/text_utils.zig");
const json_depth = @import("../shared/json_depth.zig");
const lexical_relevance = @import("../shared/lexical_relevance.zig");
const tool_bridge = @import("../tool_bridge/tool_bridge.zig");
const skill_contract = @import("../skills/skill_contract.zig");
const subagent_reports = @import("../subagent/reports.zig");
const capability_retrieval = @import("capability_retrieval.zig");
const tool_args = @import("tool_args.zig");
const toolbox = @import("toolbox.zig");

const Allocator = std.mem.Allocator;
const capability = tool_bridge.capability;
const ToolCall = types.ToolCall;

// capability.AgentReport mirrors reports.Rule, since the bridge module may not
// import subagent code. This file imports both, so it checks them.
comptime {
    const mirror = @typeInfo(capability.AgentReport).@"enum".field_names;
    const source = @typeInfo(subagent_reports.Rule).@"enum".field_names;
    for (0..@max(mirror.len, source.len)) |index| {
        const mirror_name = if (index < mirror.len) mirror[index] else "(no field)";
        const source_name = if (index < source.len) source[index] else "(no field)";
        if (!std.mem.eql(u8, mirror_name, source_name)) {
            @compileError("capability.AgentReport must mirror reports.Rule field for field: AgentReport has " ++ mirror_name ++ " where reports.Rule has " ++ source_name);
        }
    }
}

/// The tool call a bash program's skill or agent request runs as. `skill_target`
/// is the permission target of a skill open, which the caller resolves from the
/// session's skill locations. Other requests do not read it.
pub fn toolCall(
    arena: Allocator,
    request_id: []const u8,
    operation: capability.BashToolRequest,
    skill_target: []const u8,
) !ToolCall {
    var out: std.Io.Writer.Allocating = .init(arena);
    switch (operation) {
        .skill_list => return .{
            .id = request_id,
            .name = "toolbox",
            .arguments_json = "{\"search\":\"\"}",
            .toolbox_lookup = .{ .permission = "capability_search", .target = "*" },
        },
        .skill_open => |req| {
            try out.writer.writeAll("{\"open\":");
            try std.json.Stringify.value(req.name, .{}, &out.writer);
            try out.writer.writeAll(",\"kind\":\"skill\"");
            if (req.resource) |resource| {
                try out.writer.writeAll(",\"resource\":");
                try std.json.Stringify.value(resource, .{}, &out.writer);
            }
            try out.writer.writeByte('}');
            return .{
                .id = request_id,
                .name = "toolbox",
                .arguments_json = out.written(),
                .toolbox_lookup = .{ .permission = "skill", .target = skill_target },
            };
        },
        .agent_message => |req| {
            try out.writer.writeAll("{\"action\":\"message\",\"agent\":");
            try std.json.Stringify.value(req.agent, .{}, &out.writer);
            try out.writer.writeAll(",\"message\":");
            try std.json.Stringify.value(req.message, .{}, &out.writer);
            if (req.instructions) |instructions| {
                try out.writer.writeAll(",\"instructions\":");
                try std.json.Stringify.value(instructions, .{}, &out.writer);
            }
            if (req.model) |model| {
                try out.writer.writeAll(",\"model\":");
                try std.json.Stringify.value(model, .{}, &out.writer);
            }
            if (req.effort) |effort| {
                try out.writer.writeAll(",\"effort\":");
                try std.json.Stringify.value(effort, .{}, &out.writer);
            }
            if (req.profile) |profile| {
                try out.writer.writeAll(",\"profile\":");
                try std.json.Stringify.value(profile, .{}, &out.writer);
            }
            if (req.report) |report| {
                try out.writer.writeAll(",\"report\":");
                try std.json.Stringify.value(report.name(), .{}, &out.writer);
            }
            try out.writer.writeByte('}');
            return .{ .id = request_id, .name = "subagent", .arguments_json = out.written() };
        },
        .agent_wait => return .{ .id = request_id, .name = "subagent", .arguments_json = "{\"action\":\"wait\"}" },
        .agent_status => |maybe_agent| {
            try out.writer.writeAll("{\"action\":\"status\"");
            if (maybe_agent) |agent| {
                try out.writer.writeAll(",\"agent\":");
                try std.json.Stringify.value(agent, .{}, &out.writer);
            }
            try out.writer.writeByte('}');
            return .{ .id = request_id, .name = "subagent", .arguments_json = out.written() };
        },
        .agent_stop => |agent| {
            try out.writer.writeAll("{\"action\":\"stop\",\"agent\":");
            try std.json.Stringify.value(agent, .{}, &out.writer);
            try out.writer.writeByte('}');
            return .{ .id = request_id, .name = "subagent", .arguments_json = out.written() };
        },
        .agent_close => |agent| {
            try out.writer.writeAll("{\"action\":\"close\",\"agent\":");
            try std.json.Stringify.value(agent, .{}, &out.writer);
            try out.writer.writeByte('}');
            return .{ .id = request_id, .name = "subagent", .arguments_json = out.written() };
        },
        .ask => |req| {
            // One question, whose options are the labels, as the ask_user_question tool takes them.
            try out.writer.writeAll("{\"questions\":[{\"question\":");
            try std.json.Stringify.value(req.question, .{}, &out.writer);
            try out.writer.writeAll(",\"options\":[");
            for (req.options, 0..) |option, index| {
                if (index > 0) try out.writer.writeByte(',');
                try out.writer.writeAll("{\"label\":");
                try std.json.Stringify.value(option, .{}, &out.writer);
                try out.writer.writeByte('}');
            }
            try out.writer.writeAll("]}]}");
            return .{ .id = request_id, .name = "ask_user_question", .arguments_json = out.written() };
        },
        .tty_start => |req| {
            try out.writer.writeAll("{\"action\":\"run\",\"command\":");
            try std.json.Stringify.value(req.command, .{}, &out.writer);
            try out.writer.writeAll(",\"cwd\":");
            try std.json.Stringify.value(req.cwd, .{}, &out.writer);
            try out.writer.writeAll(",\"tty\":true}");
            return .{ .id = request_id, .name = "shell", .arguments_json = out.written() };
        },
        .tty_send => |req| {
            try out.writer.writeAll("{\"action\":\"interact\",\"session_id\":");
            try std.json.Stringify.value(req.session_id, .{}, &out.writer);
            try out.writer.writeAll(",\"chars\":");
            try std.json.Stringify.value(req.keys, .{}, &out.writer);
            try out.writer.writeByte('}');
            return .{ .id = request_id, .name = "shell", .arguments_json = out.written() };
        },
        .tty_stop => |req| {
            try out.writer.writeAll("{\"action\":\"stop\",\"session_id\":");
            try std.json.Stringify.value(req.session_id, .{}, &out.writer);
            try out.writer.writeByte('}');
            return .{ .id = request_id, .name = "shell", .arguments_json = out.written() };
        },
        .view => |req| {
            try out.writer.writeAll("{\"path\":");
            try std.json.Stringify.value(req.path, .{}, &out.writer);
            try out.writer.writeByte('}');
            return .{ .id = request_id, .name = "read_file", .arguments_json = out.written() };
        },
        .web_fetch => |req| {
            try out.writer.writeAll("{\"url\":");
            try std.json.Stringify.value(req.url, .{}, &out.writer);
            try out.writer.writeByte('}');
            return .{ .id = request_id, .name = "web_fetch", .arguments_json = out.written() };
        },
        .web_search => |req| {
            try out.writer.writeAll("{\"query\":");
            try std.json.Stringify.value(req.query, .{}, &out.writer);
            if (req.allowed_domains.len > 0) {
                try out.writer.writeAll(",\"allowed_domains\":");
                try std.json.Stringify.value(req.allowed_domains, .{}, &out.writer);
            }
            if (req.blocked_domains.len > 0) {
                try out.writer.writeAll(",\"blocked_domains\":");
                try std.json.Stringify.value(req.blocked_domains, .{}, &out.writer);
            }
            try out.writer.writeByte('}');
            return .{ .id = request_id, .name = "web_search", .arguments_json = out.written() };
        },
    }
}

pub const UpdatedRequestResult = union(enum) {
    ok: capability.BashToolRequest,
    invalid: []const u8,
};

/// Validates hook-rewritten `PreToolUse` `updatedInput` JSON against the native
/// `toolbox` or `subagent` contract and returns the updated `BashToolRequest` or
/// the direct tool's refusal text.
pub fn parseUpdatedRequest(
    arena: Allocator,
    original: capability.BashToolRequest,
    updated_args_json: []const u8,
) Allocator.Error!UpdatedRequestResult {
    return switch (original) {
        .skill_list, .skill_open => parseUpdatedToolboxRequest(arena, original, updated_args_json),
        .agent_message, .agent_wait, .agent_status, .agent_stop, .agent_close => parseUpdatedSubagentRequest(arena, original, updated_args_json),
        .web_fetch, .web_search, .view, .ask, .tty_start, .tty_send, .tty_stop => unreachable,
    };
}

const ToolboxAction = enum { open, run, search };

fn parseUpdatedToolboxRequest(
    arena: Allocator,
    original: capability.BashToolRequest,
    updated_args_json: []const u8,
) Allocator.Error!UpdatedRequestResult {
    if (json_depth.exceedsDepth(updated_args_json, json_depth.stringify_max_depth)) {
        return .{ .invalid = "toolbox arguments must be valid JSON" };
    }
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, updated_args_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .invalid = "toolbox arguments must be valid JSON" },
    };
    if (parsed != .object) return .{ .invalid = "toolbox arguments must be an object" };
    const args = parsed.object;
    var decoder: tool_args.ArgsDecoder = .{ .alloc = arena, .scratch = arena, .tool = "toolbox" };
    decoder.onlyFields(args, &toolbox.fields) catch |err| {
        return .{ .invalid = try decoder.takeFailure(err) };
    };

    var action: ?ToolboxAction = null;
    var target: []const u8 = "";
    for ([_]ToolboxAction{ .open, .run, .search }) |candidate| {
        const value = args.get(@tagName(candidate)) orelse continue;
        if (value != .string) return .{ .invalid = "toolbox open, run, and search take a string" };
        if (candidate != .search and std.mem.trim(u8, value.string, " \t\r\n").len == 0) {
            return .{ .invalid = "toolbox open and run must not be empty" };
        }
        if (action != null) return .{ .invalid = "toolbox takes exactly one of open, run, or search" };
        action = candidate;
        target = value.string;
    }
    const chosen = action orelse return .{ .invalid = "toolbox needs one of open, run, or search" };

    const resource_value = args.get("resource");
    if (resource_value) |value| {
        if (chosen != .open) return .{ .invalid = "toolbox resource goes with open" };
        if (value != .string or value.string.len == 0) return .{ .invalid = "toolbox resource must be a file name inside the skill" };
    }
    const server_value = args.get("server");
    if (server_value) |value| {
        if (chosen != .search) return .{ .invalid = "toolbox server goes with search" };
        if (value != .string or value.string.len == 0) return .{ .invalid = "toolbox server must be an MCP server's name" };
    }
    if (args.get("offset")) |value| {
        if (chosen != .open) return .{ .invalid = "toolbox offset goes with open" };
        if (value != .integer or value.integer < 0) return .{ .invalid = "toolbox offset must be a non-negative integer" };
        return .{ .invalid = "toolbox offset is not supported for bridged skill open" };
    }
    if (args.get("arguments")) |value| {
        if (chosen != .run) return .{ .invalid = "toolbox arguments go with run" };
        if ((try toolbox.runArguments(arena, value)) == null) {
            return .{ .invalid = "toolbox arguments must be an object" };
        }
    }
    if (args.get("kind")) |value| {
        if (chosen != .open) return .{ .invalid = "toolbox kind goes with open" };
        if (value != .string) return .{ .invalid = "toolbox kind must be skill, mcp_server, or tool" };
        const kind = std.meta.stringToEnum(toolbox.Kind, value.string) orelse
            return .{ .invalid = "toolbox kind must be skill, mcp_server, or tool" };
        if (kind != .skill) return .{ .invalid = "toolbox kind must be skill" };
    }
    if (args.get("limit")) |value| {
        if (chosen != .search) return .{ .invalid = "toolbox limit goes with search" };
        if (value != .integer or value.integer < 1 or value.integer > capability_retrieval.max_limit) {
            return .{ .invalid = std.fmt.comptimePrint("toolbox limit must be a whole number from 1 to {d}", .{capability_retrieval.max_limit}) };
        }
    }
    if (args.get("cursor")) |value| {
        if (chosen != .search) return .{ .invalid = "toolbox cursor goes with search" };
        if (value != .string or value.string.len == 0) return .{ .invalid = "toolbox cursor must be an earlier search's next_cursor" };
        if (server_value == null) return .{ .invalid = "toolbox cursor goes with a search of one server: pass the same server again" };
    }
    if (chosen == .search) {
        if (std.mem.trim(u8, target, " \t\r\n").len == 0) {
            if (server_value == null and original != .skill_list) {
                return .{ .invalid = "toolbox search needs what you are looking for. To list one MCP server's tools, give its name as server and leave search empty." };
            }
            target = "";
        }
        _ = lexical_relevance.prepare(target) catch return .{ .invalid = "toolbox search is too long" };
    }

    return switch (original) {
        .skill_open => {
            if (chosen != .open) return .{ .invalid = "toolbox open, run, and search: bridged skill open requires open" };
            return .{ .ok = .{ .skill_open = .{
                .name = target,
                .resource = if (resource_value) |v| v.string else null,
            } } };
        },
        .skill_list => {
            if (chosen != .search) return .{ .invalid = "toolbox open, run, and search: bridged skill list requires search" };
            if (target.len > 0 or server_value != null) {
                return .{ .invalid = "toolbox search: bridged skill list only lists all skills" };
            }
            return .{ .ok = .skill_list };
        },
        else => unreachable,
    };
}

fn parseUpdatedSubagentRequest(
    arena: Allocator,
    original: capability.BashToolRequest,
    updated_args_json: []const u8,
) Allocator.Error!UpdatedRequestResult {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, updated_args_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .invalid = "subagent arguments must be valid JSON." },
    };
    if (parsed != .object) return .{ .invalid = "subagent arguments must be a JSON object." };
    const args = parsed.object;
    const action_val = args.get("action") orelse return .{ .invalid = "action is required: \"message\" with agent and message, \"wait\", \"status\", or \"stop\" or \"close\" or \"approve\" or \"deny\" with agent." };
    if (action_val != .string) return .{ .invalid = "action must be a string." };
    const expected_action: []const u8 = switch (original) {
        .agent_message => "message",
        .agent_wait => "wait",
        .agent_status => "status",
        .agent_stop => "stop",
        .agent_close => "close",
        else => unreachable,
    };
    if (!std.mem.eql(u8, action_val.string, expected_action)) {
        if (!tool_args.isOneOf(action_val.string, &.{ "message", "wait", "status", "stop", "close", "approve", "deny" })) {
            return .{ .invalid = "action must be \"message\", \"wait\", \"status\", \"stop\", \"close\", \"approve\", or \"deny\"." };
        }
        return .{ .invalid = "A PreToolUse hook cannot change a bridged agent action." };
    }

    const allowed_fields: []const []const u8 = switch (original) {
        .agent_message => &.{ "action", "agent", "instructions", "message", "report", "model", "effort", "profile" },
        .agent_wait, .agent_status, .agent_stop, .agent_close => &.{ "action", "agent" },
        else => unreachable,
    };
    var it = args.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* == .null) continue;
        if (!tool_args.isOneOf(entry.key_ptr.*, allowed_fields)) {
            return .{ .invalid = try arena.print("{s} does not apply to {s}.", .{ entry.key_ptr.*, expected_action }) };
        }
    }

    switch (original) {
        .agent_message => {
            const agent_val = args.get("agent") orelse return .{ .invalid = "message needs agent and message." };
            if (agent_val != .string) return .{ .invalid = "agent must be a string." };
            const msg_val = args.get("message") orelse return .{ .invalid = "message needs agent and message." };
            if (msg_val != .string) return .{ .invalid = "message must be a string." };
            const instructions = optionalSubagentString(args, "instructions") catch return .{ .invalid = "instructions must be a string." };
            const model = optionalSubagentString(args, "model") catch return .{ .invalid = "model must be a string." };
            const effort = optionalSubagentString(args, "effort") catch return .{ .invalid = "effort must be a string." };
            const profile = optionalSubagentString(args, "profile") catch return .{ .invalid = "profile must be a string." };
            const report_raw = optionalSubagentString(args, "report") catch return .{ .invalid = "report must be a string." };
            const report: ?capability.AgentReport = if (report_raw) |raw|
                capability.AgentReport.parse(raw) orelse return .{ .invalid = "report must be \"final\", \"every_turn\", or \"never\"." }
            else
                null;
            return .{ .ok = .{ .agent_message = .{
                .agent = agent_val.string,
                .message = msg_val.string,
                .instructions = instructions,
                .model = model,
                .effort = effort,
                .profile = profile,
                .report = report,
            } } };
        },
        .agent_wait => return .{ .ok = .agent_wait },
        .agent_status => {
            const agent = optionalSubagentString(args, "agent") catch return .{ .invalid = "agent must be a string." };
            return .{ .ok = .{ .agent_status = agent } };
        },
        .agent_stop => {
            const agent_val = args.get("agent") orelse return .{ .invalid = "stop needs agent." };
            if (agent_val != .string) return .{ .invalid = "agent must be a string." };
            return .{ .ok = .{ .agent_stop = agent_val.string } };
        },
        .agent_close => {
            const agent_val = args.get("agent") orelse return .{ .invalid = "close needs agent or agents." };
            if (agent_val != .string) return .{ .invalid = "agent must be a string." };
            return .{ .ok = .{ .agent_close = agent_val.string } };
        },
        else => unreachable,
    }
}

fn optionalSubagentString(args: std.json.ObjectMap, key: []const u8) error{InvalidSubagentField}!?[]const u8 {
    const value = args.get(key) orelse return null;
    return switch (value) {
        .null => null,
        .string => |s| s,
        else => error.InvalidSubagentField,
    };
}

const truncated_fmt = "[skill list truncated at {d}-byte limit; {d} more omitted]\n";

/// The skill list a bash program reads: one `NAME<TAB>DESCRIPTION` line per skill,
/// kept within `cap` bytes. A description longer than `description_bytes` is cut.
/// Skills that do not fit are left out, and the last line counts them.
pub fn skillListText(arena: Allocator, skills: []const skill_contract.Skill, cap: usize, description_bytes: usize) ![]const u8 {
    // Reserve room for the worst-case truncation line so total bytes never exceed `cap`.
    const max_notice = std.fmt.comptimePrint(truncated_fmt, .{ std.math.maxInt(usize), std.math.maxInt(usize) });
    var out: std.Io.Writer.Allocating = .init(arena);
    var written_count: usize = 0;
    var truncated = false;
    for (skills) |skill| {
        var line: std.Io.Writer.Allocating = .init(arena);
        try line.writer.writeAll((try text_utils.encodeTerminalSafeInline(arena, skill.name, skill_contract.max_name_bytes)).bytes);
        try line.writer.writeByte('\t');
        try line.writer.writeAll((try text_utils.encodeTerminalSafeInline(arena, skill.description, description_bytes)).bytes);
        try line.writer.writeByte('\n');
        const line_bytes = line.written();
        if (out.written().len + line_bytes.len + max_notice.len > cap) {
            truncated = true;
            break;
        }
        try out.writer.writeAll(line_bytes);
        written_count += 1;
    }
    if (truncated) {
        const omitted = skills.len - written_count;
        try out.writer.print(truncated_fmt, .{ cap, omitted });
    }
    return out.written();
}

/// The longest encoded skill name or resource that a failure text shows. A
/// longer one is cut on a token boundary and ends with "...".
const skill_open_field_bytes: usize = 200;

/// A skill name or resource from a program, as text fit to draw and to send
/// to the model: terminal-safe, and at most `skill_open_field_bytes` bytes.
fn skillOpenField(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    return (try text_utils.encodeTerminalSafe(arena, raw, skill_open_field_bytes)).bytes;
}

/// The text for a skill read that failed after the skill was chosen. Each named
/// error says what is wrong and what to do next. The last arm names an
/// unexpected error, so no failure is shown as a bare error name. The text has
/// no command name: `fx tool` writes `fx tool skill open:` before it.
pub fn skillOpenFailureText(arena: Allocator, raw_name: []const u8, raw_resource: ?[]const u8, err: anyerror) Allocator.Error![]const u8 {
    const name = try skillOpenField(arena, raw_name);
    const resource = if (raw_resource) |raw| try skillOpenField(arena, raw) else null;
    const shown = resource orelse "SKILL.md";
    return switch (err) {
        error.FileNotFound => if (resource) |path|
            arena.print("resource {s} was not found in skill {s}; check the path, which is relative to the skill folder.", .{ path, name })
        else
            arena.print("no skill named {s}; run skill list to see the names.", .{name}),
        error.InvalidSkillResourcePath => arena.print("resource {s} is not a valid path in skill {s}; use a relative path inside the skill folder with no .. parts.", .{ shown, name }),
        error.IsDir, error.SymLinkLoop, error.InvalidSkillResource, error.SkillResourceNotRegularFile => arena.print("resource {s} in skill {s} is not a regular file (a folder, a link, a pipe, or a device); name a regular file inside the skill folder.", .{ shown, name }),
        error.InvalidSkillLocation, error.StaleSkillLocation => arena.print("{s} is not a skill location fx can read; use a name from skill list.", .{name}),
        error.AccessDenied => arena.print("resource {s} in skill {s} cannot be read: permission denied; check the file's permissions.", .{ shown, name }),
        error.SkillFileLimitExceeded => arena.print("resource {s} in skill {s} is larger than the skill_file_bytes limit; raise skill_file_bytes to read it.", .{ shown, name }),
        error.SkillResourceChanged, error.ChangedSkillWasLoaded => arena.print("resource {s} in skill {s} changed while fx read it; open it again.", .{ shown, name }),
        else => arena.print("could not read {s} in skill {s} ({s}); open it again, and report it if this repeats.", .{ shown, name, @errorName(err) }),
    };
}

test "a web request runs as the web tool's own call, with its url, query, and domain filters" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fetched = try toolCall(arena, "req-1", .{ .web_fetch = .{ .url = "https://example.com/a?b=\"c\"" } }, "");
    try std.testing.expectEqualStrings("web_fetch", fetched.name);
    try std.testing.expectEqualStrings("{\"url\":\"https://example.com/a?b=\\\"c\\\"\"}", fetched.arguments_json);
    const plain = try toolCall(arena, "req-2", .{ .web_search = .{ .query = "zig allocators" } }, "");
    try std.testing.expectEqualStrings("web_search", plain.name);
    try std.testing.expectEqualStrings("{\"query\":\"zig allocators\"}", plain.arguments_json);
    const allowed = [_][]const u8{ "ziglang.org", "example.com" };
    const filtered = try toolCall(arena, "req-3", .{ .web_search = .{ .query = "zig", .allowed_domains = &allowed } }, "");
    try std.testing.expectEqualStrings("{\"query\":\"zig\",\"allowed_domains\":[\"ziglang.org\",\"example.com\"]}", filtered.arguments_json);
    const blocked = [_][]const u8{"spam.example"};
    const blocked_call = try toolCall(arena, "req-4", .{ .web_search = .{ .query = "zig", .blocked_domains = &blocked } }, "");
    try std.testing.expectEqualStrings("{\"query\":\"zig\",\"blocked_domains\":[\"spam.example\"]}", blocked_call.arguments_json);
}

test "an ask request runs as ask_user_question with one question and its options as labels" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const options = [_][]const u8{ "A", "B" };
    const asked = try toolCall(arena, "req-7", .{ .ask = .{ .question = "Pick?", .options = &options } }, "");
    try std.testing.expectEqualStrings("ask_user_question", asked.name);
    try std.testing.expectEqualStrings(
        "{\"questions\":[{\"question\":\"Pick?\",\"options\":[{\"label\":\"A\"},{\"label\":\"B\"}]}]}",
        asked.arguments_json,
    );
}

test "a tty start, send, and stop run the shell tool's run, interact, and stop with the fields its contract names" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const start = try toolCall(arena, "req-10", .{ .tty_start = .{ .command = "sh -c 'read x'", .cwd = "/w" } }, "");
    try std.testing.expectEqualStrings("shell", start.name);
    try std.testing.expectEqualStrings("{\"action\":\"run\",\"command\":\"sh -c 'read x'\",\"cwd\":\"/w\",\"tty\":true}", start.arguments_json);
    const sent = try toolCall(arena, "req-11", .{ .tty_send = .{ .session_id = "shell-abc", .keys = "hi\n" } }, "");
    try std.testing.expectEqualStrings("shell", sent.name);
    try std.testing.expectEqualStrings("{\"action\":\"interact\",\"session_id\":\"shell-abc\",\"chars\":\"hi\\n\"}", sent.arguments_json);
    const stop = try toolCall(arena, "req-12", .{ .tty_stop = .{ .session_id = "shell-abc" } }, "");
    try std.testing.expectEqualStrings("shell", stop.name);
    try std.testing.expectEqualStrings("{\"action\":\"stop\",\"session_id\":\"shell-abc\"}", stop.arguments_json);
}

test "a view request runs as the read_file call with its path" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const viewed = try toolCall(arena, "req-5", .{ .view = .{ .path = "/w/img.png" } }, "");
    try std.testing.expectEqualStrings("read_file", viewed.name);
    try std.testing.expectEqualStrings("{\"path\":\"/w/img.png\"}", viewed.arguments_json);
}

test "bridged skill open names a missing skill and the command that lists names" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const text = try skillOpenFailureText(arena_state.allocator(), "alpha", null, error.FileNotFound);
    try std.testing.expectEqualStrings("no skill named alpha; run skill list to see the names.", text);
}

test "bridged skill open read failures name the file, what is wrong, and the next step" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { err: anyerror, resource: ?[]const u8, expected: []const u8 }{
        .{
            .err = error.AccessDenied,
            .resource = null,
            .expected = "resource SKILL.md in skill alpha cannot be read: permission denied; check the file's permissions.",
        },
        .{
            .err = error.SkillFileLimitExceeded,
            .resource = "big.txt",
            .expected = "resource big.txt in skill alpha is larger than the skill_file_bytes limit; raise skill_file_bytes to read it.",
        },
        .{
            .err = error.SkillResourceChanged,
            .resource = "big.txt",
            .expected = "resource big.txt in skill alpha changed while fx read it; open it again.",
        },
        .{
            .err = error.NoSpaceLeft,
            .resource = null,
            .expected = "could not read SKILL.md in skill alpha (NoSpaceLeft); open it again, and report it if this repeats.",
        },
    };
    for (cases) |case| {
        const text = try skillOpenFailureText(arena, "alpha", case.resource, case.err);
        try std.testing.expectEqualStrings(case.expected, text);
    }
}

test "bridged skill open shows a program's name and resource terminal-safe and cut to 200 bytes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var hostile_buf: [5 + 300]u8 = undefined;
    @memcpy(hostile_buf[0..5], "\x1b[31m");
    @memset(hostile_buf[5..], 'a');
    const hostile: []const u8 = &hostile_buf;

    const missing = try skillOpenFailureText(arena, hostile, null, error.FileNotFound);
    const missing_prefix = "no skill named ";
    const missing_suffix = "; run skill list to see the names.";
    try std.testing.expect(std.mem.startsWith(u8, missing, missing_prefix));
    try std.testing.expect(std.mem.endsWith(u8, missing, missing_suffix));
    const shown_name = missing[missing_prefix.len .. missing.len - missing_suffix.len];
    try std.testing.expect(shown_name.len <= 200);
    try std.testing.expect(std.mem.endsWith(u8, shown_name, "..."));
    try std.testing.expect(std.mem.findScalar(u8, shown_name, 0x1b) == null);

    const resource_text = try skillOpenFailureText(arena, "alpha", hostile, error.FileNotFound);
    const resource_prefix = "resource ";
    const resource_end = " was not found in skill alpha";
    try std.testing.expect(std.mem.startsWith(u8, resource_text, resource_prefix));
    const end = std.mem.find(u8, resource_text, resource_end) orelse return error.TestUnexpectedResult;
    const shown_resource = resource_text[resource_prefix.len..end];
    try std.testing.expect(shown_resource.len <= 200);
    try std.testing.expect(std.mem.findScalar(u8, shown_resource, 0x1b) == null);
}

test "bridged skill open names a skill location fx cannot read, with the next step" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const expected = "skill:x is not a skill location fx can read; use a name from skill list.";
    try std.testing.expectEqualStrings(expected, try skillOpenFailureText(arena, "skill:x", null, error.InvalidSkillLocation));
    try std.testing.expectEqualStrings(expected, try skillOpenFailureText(arena, "skill:x", null, error.StaleSkillLocation));
}

test "bridged skill list cuts a description longer than the context limit, with an ellipsis" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var long_buf: [300]u8 = undefined;
    @memset(&long_buf, 'd');
    const skills = [_]skill_contract.Skill{.{ .name = "alpha", .description = &long_buf, .path = "/workspace/.fx/skills/alpha/SKILL.md", .source = .workspace_fx }};
    const out = try skillListText(arena, &skills, 32 * 1024, 64);
    const tab = std.mem.findScalar(u8, out, '\t') orelse return error.TestUnexpectedResult;
    const description = out[tab + 1 .. out.len - 1];
    try std.testing.expect(description.len <= 64);
    try std.testing.expect(std.mem.endsWith(u8, description, "..."));
}

test "bridged skill open names a resource that is not a regular file, with the next step" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const text = try skillOpenFailureText(arena_state.allocator(), "demo", "pipe", error.SkillResourceNotRegularFile);
    try std.testing.expectEqualStrings(
        "resource pipe in skill demo is not a regular file (a folder, a link, a pipe, or a device); name a regular file inside the skill folder.",
        text,
    );
}

test "parseUpdatedRequest validates rewritten skill opens and rejects malformed inputs" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ok = try parseUpdatedRequest(arena, .{ .skill_open = .{ .name = "demo" } }, "{\"open\":\"hidden\",\"kind\":\"skill\",\"resource\":\"guide.md\"}");
    switch (ok) {
        .ok => |req| {
            try std.testing.expectEqualStrings("hidden", req.skill_open.name);
            try std.testing.expectEqualStrings("guide.md", req.skill_open.resource.?);
        },
        .invalid => return error.TestUnexpectedResult,
    }

    const bad_type = try parseUpdatedRequest(arena, .{ .skill_open = .{ .name = "demo" } }, "{\"open\":5}");
    try std.testing.expectEqualStrings("toolbox open, run, and search take a string", bad_type.invalid);

    const bad_field = try parseUpdatedRequest(arena, .{ .skill_open = .{ .name = "demo" } }, "{\"name\":\"other\"}");
    try std.testing.expect(std.mem.startsWith(u8, bad_field.invalid, "toolbox has no field \"name\""));
}
