const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");
const command_lex = @import("../shell_command/command_lex.zig");
const command_policy = @import("command_policy.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const managed_execution = @import("../execution/managed_execution.zig");
const file_mutation_contract = @import("file_mutation_contract.zig");
const json_depth = @import("../shared/json_depth.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const permission_request = @import("../permissions/permission_request.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const text_utils = @import("../shared/text_utils.zig");
const url_reader = @import("../shared/url_reader.zig");
const shared_theme = @import("../shared/theme.zig");
const tool_args = @import("tool_args.zig");
const tool_dispatch = @import("tool_dispatch.zig");
const toolbox = @import("toolbox.zig");
const terminal_contracts = @import("../terminal/contracts.zig");
const terminal_client_runtime = @import("../terminal/client.zig");
const terminal_ui_projection = @import("../terminal/ui_projection.zig");
const types = @import("../shared/types.zig");
const mcp_tool_words = @import("../mcp/tool_words.zig");
const test_builtin_tools = if (builtin.is_test)
    @import("../../builtins/tools.zig")
else
    struct {};

const Allocator = std.mem.Allocator;
const ToolCall = types.ToolCall;
const max_run_command_activity_bytes = 120;
const max_run_command_activity_source_bytes = max_run_command_activity_bytes * max_run_command_activity_bytes;
pub const max_run_command_reflow_bytes = max_run_command_activity_source_bytes;

const ToolActionInput = struct {
    tool_registry: tool_dispatch.Registry,
    call: ToolCall,
    workspace_root: []const u8 = "",
    display_target: ?[]const u8 = null,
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
    return fmt_rt.allocPrint(alloc, "{s} {s}", .{ base_label, suffix });
}

const SubagentActionState = union(enum) {
    identity,
    active,
    pending,
    completed,
    feedback: types.SteeringDelivery,
    stopped: []const u8,
};

const SubagentAction = struct {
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
    defer mem_utils.deinit_arena_ref(&scratch_state);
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
            .active, .pending => try fmt_rt.allocPrint(alloc, "{s} {s}", .{ words.doing, target.bytes }),
            .stopped => |reason| if (std.mem.eql(u8, reason, "Failed"))
                try fmt_rt.allocPrint(alloc, "couldn't {s} {s}", .{ words.verb, target.bytes })
            else
                try fmt_rt.allocPrint(alloc, "{s} {s}", .{ reason, target.bytes }),
            .identity, .completed, .feedback => try fmt_rt.allocPrint(alloc, "{s} {s}", .{ words.done, target.bytes }),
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
        .active => try fmt_rt.allocPrint(alloc, "{s} working", .{name.bytes}),
        .pending => try fmt_rt.allocPrint(alloc, "{s} still running", .{name.bytes}),
        // The message returns before the subagent works on it; its reply
        // arrives later, as a report.
        .completed => try fmt_rt.allocPrint(alloc, "sent to {s}", .{name.bytes}),
        .feedback => |delivery| try fmt_rt.allocPrint(alloc, "{s} feedback {s}", .{ name.bytes, switch (delivery) {
            .queued => "queued",
            .applied => "applied",
            .not_applied => "not applied",
        } }),
        .stopped => |reason| if (std.mem.eql(u8, reason, "Failed"))
            try fmt_rt.allocPrint(alloc, "{s} failed", .{name.bytes})
        else if (std.mem.eql(u8, reason, "Busy"))
            try fmt_rt.allocPrint(alloc, "{s} busy; message not sent", .{name.bytes})
        else if (std.mem.eql(u8, reason, "Cancelled") or std.mem.eql(u8, reason, "Interrupted"))
            try fmt_rt.allocPrint(alloc, "{s} interrupted", .{name.bytes})
        else
            try fmt_rt.allocPrint(alloc, "{s} {s}", .{ reason, name.bytes }),
    };
    errdefer alloc.free(label);
    const detail = if (preview.len == 0)
        try alloc.dupe(u8, "")
    else
        try fmt_rt.allocPrint(alloc, "· {s}", .{preview});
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
    .{ "approve", ActionWords{ .verb = "approve", .doing = "approving", .done = "approved" } },
    .{ "deny", ActionWords{ .verb = "deny", .doing = "denying", .done = "denied" } },
    .{ "status", ActionWords{ .verb = "check", .doing = "checking", .done = "checked", .no_agent = "subagents" } },
    // A wait takes every report, whatever agent it names.
    .{ "wait", ActionWords{ .verb = "wait for", .doing = "waiting for", .done = "waited for", .target = "subagents" } },
});

/// Which of its caller's subagents a `subagent` call concerns when it
/// concerns them all, so its row can name them: those working for a `wait`,
/// whose reports it waits for, and every open one for a `status` that names
/// none. Null for any other call.
const SubagentRoster = enum { working, open };

pub fn subagentRoster(call: ToolCall) Allocator.Error!?SubagentRoster {
    if (!std.mem.eql(u8, call.name, "subagent")) return null;
    var scratch_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer mem_utils.deinit_arena_ref(&scratch_state);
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
/// reads as it does without the key. A `stop`, `close`, `approve`, `deny`, or
/// `message` needs an agent, so for those an empty one stays as written.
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

/// The `agent` a `subagent` call names in parsed JSON arguments: top-level or
/// inside `request`.
pub fn parsedSubagentAgent(args: std.json.ObjectMap) ?[]const u8 {
    return parsedFieldInObjectOrRequest(args, "agent");
}

fn parsedFieldInObjectOrRequest(args: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    if (tool_args.optionalStringArg(args, key)) |value| {
        const trimmed = std.mem.trim(u8, value, " \t\r\n");
        if (trimmed.len > 0) return trimmed;
    }
    if (args.get("request")) |request_value| {
        if (request_value == .object) {
            if (tool_args.optionalStringArg(request_value.object, key)) |value| {
                const trimmed = std.mem.trim(u8, value, " \t\r\n");
                if (trimmed.len > 0) return trimmed;
            }
        }
    }
    return null;
}

pub const pending_read_label = "Preparing to read";
pub const pending_write_bare_label = "Writing a file";
const pending_write_target_label = "Writing";
pub const pending_edit_bare_label = "Writing an edit";
pub const pending_edit_target_label = "Writing an edit for";
const pending_match_label = "Preparing to match";
const pending_search_label = "Preparing to search";
pub const pending_fetch_label = "Preparing to fetch";
const pending_web_search_bare_label = "Preparing a web search";
const pending_web_search_target_label = "Preparing a web search for";
pub const pending_command_label = "Writing a command";
const pending_monitor_label = "Preparing to monitor";
pub const pending_toolbox_label = "Preparing a tool call";
const pending_skill_install_bare_label = "Preparing to install a skill";
const pending_skill_install_target_label = "Preparing to install skill";
pub const pending_subagent_bare_label = "Preparing a subagent request";
pub const pending_subagent_target_label = "Preparing a request for";
const pending_question_label = "Writing a question";
const pending_vision_label = "Preparing to inspect";
const pending_output_read_bare_label = "Preparing to read output";

const pending_open_label = "Preparing to open";
const pending_skill_resource_label = "Preparing to read skill resource";
const pending_run_label = "Preparing to run";
const pending_list_label = "Preparing to list";
pub const pending_mcp_label = "Preparing to use";

/// The model is preparing the request. A provider-run call is already active.
pub fn pendingActionLabel(
    tool_name: []const u8,
    activity_kind: ?types.ToolActivityKind,
    provider_executed: bool,
    active_label: ?[]const u8,
) []const u8 {
    if (provider_executed) return active_label orelse "Searching";
    if (std.mem.eql(u8, tool_name, "read_file")) return pending_read_label;
    if (std.mem.eql(u8, tool_name, "write_file")) return pending_write_bare_label;
    if (std.mem.eql(u8, tool_name, "edit_file")) return pending_edit_bare_label;
    if (std.mem.eql(u8, tool_name, "glob_files")) return pending_match_label;
    if (std.mem.eql(u8, tool_name, "grep_files")) return pending_search_label;
    if (std.mem.eql(u8, tool_name, "web_fetch")) return pending_fetch_label;
    if (std.mem.eql(u8, tool_name, "web_search")) return pending_web_search_bare_label;
    if (std.mem.eql(u8, tool_name, "shell") or std.mem.eql(u8, tool_name, "run_command")) return pending_command_label;
    if (std.mem.eql(u8, tool_name, "monitor")) return pending_monitor_label;
    if (toolbox.isCall(tool_name)) return pending_toolbox_label;
    if (std.mem.eql(u8, tool_name, "install_skill")) return pending_skill_install_bare_label;
    if (std.mem.eql(u8, tool_name, "subagent")) return pending_subagent_bare_label;
    if (std.mem.eql(u8, tool_name, "ask_user_question")) return pending_question_label;
    if (std.mem.eql(u8, tool_name, "vision")) return pending_vision_label;
    if (std.mem.eql(u8, tool_name, "read_tool_result")) return pending_output_read_bare_label;
    return switch (activity_kind orelse return pending_toolbox_label) {
        .read => pending_read_label,
        .list => pending_match_label,
        .write => pending_write_bare_label,
        .edit => pending_edit_bare_label,
        .open => pending_open_label,
        .command => pending_command_label,
        .subagent => pending_subagent_bare_label,
        .mcp => pending_mcp_label,
        .ask => pending_question_label,
    };
}

/// Adapts a bare preparing label (such as from `preflight`) when a target
/// arrives in place, leaving non-pending executing labels untouched.
pub fn pendingActionLabelForTarget(action_label: []const u8, has_target: bool) []const u8 {
    if (!has_target) return action_label;
    if (std.mem.eql(u8, action_label, pending_edit_bare_label)) return pending_edit_target_label;
    if (std.mem.eql(u8, action_label, pending_write_bare_label)) return pending_write_target_label;
    if (std.mem.eql(u8, action_label, pending_subagent_bare_label)) return pending_subagent_target_label;
    if (std.mem.eql(u8, action_label, pending_web_search_bare_label)) return pending_web_search_target_label;
    if (std.mem.eql(u8, action_label, pending_skill_install_bare_label)) return pending_skill_install_target_label;
    if (std.mem.eql(u8, action_label, pending_output_read_bare_label)) return pending_read_label;
    return action_label;
}

/// Preparing verb for a `toolbox` call once its action (`open`, `run`, `search`)
/// is known, before execution starts.
pub fn pendingToolboxActionLabel(action_label: []const u8) []const u8 {
    if (std.mem.eql(u8, action_label, "Opening") or std.mem.eql(u8, action_label, "Loading")) return pending_open_label;
    if (std.mem.eql(u8, action_label, "Reading skill resource")) return pending_skill_resource_label;
    if (std.mem.eql(u8, action_label, mcp_using_label)) return pending_mcp_label;
    if (std.mem.eql(u8, action_label, "Running")) return pending_run_label;
    if (std.mem.eql(u8, action_label, "Listing")) return pending_list_label;
    if (std.mem.eql(u8, action_label, "Searching")) return pending_search_label;
    return pending_toolbox_label;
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
        .none, .action, .command, .session_id, .id, .open, .run, .search => null,
        .name, .path, .pattern, .url, .description, .source, .resource, .query, .server, .selector => @tagName(kind),
    };
}

/// What a `toolbox` call does, read from its arguments while they still
/// stream in: the first of its own `run`, `search`, and `open` keys whose
/// value is a whole string, with no escape in it, as a JSON object with that
/// one key, so its row can read as the finished call's will. A search is
/// never read here: its `server` may stream in after its words and make it
/// a search of that server's tools, so its row waits for the whole call.
/// Null until then. The caller owns the result.
pub fn toolboxStreamedAction(alloc: std.mem.Allocator, json: []const u8) !?[]const u8 {
    for (toolbox_streamed_keys) |key| {
        const value = streamedStringField(json, key, 1, 1) orelse continue;
        return try std.mem.concat(alloc, u8, &.{ "{\"", key, "\":\"", value, "\"}" });
    }
    return null;
}

/// The toolbox keys whose value alone says what the call does.
const toolbox_streamed_keys = [_][]const u8{ "run", "open" };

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
                // A closer of the other kind leaves no known depth for what follows it.
                if ((containers[depth] == '[') != (byte == ']')) return null;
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

/// Incremental `O(N)` streaming JSON line counter for `write_file` (`content`)
/// and `edit_file` (`new_string` / `old_string`) cumulative argument slices.
/// Owns an optional `std.json.Scanner` nesting stack; caller calls `deinit`.
pub const StreamedLineScanner = struct {
    scanner: ?std.json.Scanner = null,
    cursor: usize = 0,
    counts: types.LiveLineCounts = .{},
    key_buf: [10]u8 = undefined,
    key_len: u4 = 0,
    state: enum { init, key, skip, added, removed, done, failed } = .init,
    at_start: bool = true,

    pub fn deinit(self: *StreamedLineScanner) void {
        if (self.scanner) |*s| s.deinit();
        self.* = .{};
    }

    fn stop(self: *StreamedLineScanner, next: @TypeOf(self.state)) types.LiveLineCounts {
        self.state = next;
        return self.counts;
    }

    pub noinline fn feed(self: *StreamedLineScanner, alloc: Allocator, is_edit: bool, json: []const u8) types.LiveLineCounts {
        if (json.len < self.cursor) self.deinit();
        if (self.state == .done or self.state == .failed or json.len == self.cursor) return self.counts;
        if (self.scanner == null) self.scanner = .initStreaming(alloc);
        const s = &self.scanner.?;
        s.feedInput(json[self.cursor..]);
        self.cursor = json.len;
        while (true) {
            const tok = s.next() catch |err| return if (err == error.BufferUnderrun) self.counts else self.stop(.failed);
            const height = s.stackHeight();
            const bad = height > json_depth.max_depth or (self.state == .init and tok != .object_begin);
            if (bad) return self.stop(.failed);
            if (height == 0) return self.stop(.done);
            if (self.state == .init) self.state = .key;
            if (height > 1) continue;
            switch (tok) {
                .partial_string => |b| self.onString(b, false, is_edit),
                inline .partial_string_escaped_1,
                .partial_string_escaped_2,
                .partial_string_escaped_3,
                .partial_string_escaped_4,
                => |b| self.onString(&b, false, is_edit),
                .string => |b| self.onString(b, true, is_edit),
                .object_end, .array_end, .number, .true, .false, .null => self.state = .key,
                else => {},
            }
        }
    }

    fn onString(self: *StreamedLineScanner, bytes: []const u8, done: bool, is_edit: bool) void {
        if (self.state == .key) {
            const cap = self.key_buf.len;
            if (self.key_len <= cap and bytes.len <= cap - self.key_len) {
                @memcpy(self.key_buf[self.key_len..][0..bytes.len], bytes);
                self.key_len += @intCast(bytes.len);
            } else self.key_len = cap + 1;
            if (!done) return;
            const key = if (self.key_len <= cap) self.key_buf[0..self.key_len] else "";
            self.key_len = 0;
            self.at_start = true;
            if (std.mem.eql(u8, key, if (is_edit) "new_string" else "content")) {
                self.state = .added;
                self.counts.added = 0;
            } else if (is_edit and std.mem.eql(u8, key, "old_string")) {
                self.state = .removed;
                self.counts.removed = 0;
            } else self.state = .skip;
            return;
        }
        if ((self.state == .added or self.state == .removed) and bytes.len > 0) {
            const p = if (self.state == .added) &self.counts.added else &self.counts.removed;
            const n = std.mem.countScalar(u8, bytes[0 .. bytes.len - 1], '\n') + @intFromBool(self.at_start);
            p.* +|= @intCast(@min(n, std.math.maxInt(u32)));
            self.at_start = bytes[bytes.len - 1] == '\n';
        }
        if (done) self.state = .key;
    }
};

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

test "a started command's row reads the call's own command, and a call that acts on a session names the session" {
    const alloc = std.testing.allocator;
    const registry = test_builtin_tools.advertisement_set.registry;
    const run: ToolCall = .{ .id = "run", .name = "shell", .arguments_json =
        \\{"action":"run","command":"API_KEY=FAKEVALUE1 python3 /work/rexboard/board.py send 925 \"hi\""}
    };
    switch (startedCommandRow(alloc, registry, "/work", null, run)) {
        .named => |row| {
            defer alloc.free(row.display);
            try std.testing.expectEqualStrings("API_KEY=FAKEVALUE1 python3 ./rexboard/board.py send 925 \"hi\"", row.display);
            try std.testing.expectEqualStrings("Ran", row.action_label);
        },
        else => return error.TestExpectedNamedRow,
    }
    // With no live session, as in a resumed session, a call that acts on a
    // session gives its verb for the caller's recorded label, whatever its
    // arguments say of a command: strict-schema models send null for the
    // fields an action does not use.
    const session_cases = [_]struct { arguments_json: []const u8, label: []const u8 }{
        .{ .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-1\"}", .label = "Observed" },
        .{ .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"command\":null}", .label = "Observed" },
        .{ .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"command\":\"\"}", .label = "Observed" },
        .{ .arguments_json = "{\"action\":\"stop\",\"session_id\":\"shell-1\",\"command\":\"null\"}", .label = "Stopped" },
    };
    for (session_cases) |case| {
        const call: ToolCall = .{ .id = "session", .name = "shell", .arguments_json = case.arguments_json };
        switch (startedCommandRow(alloc, registry, "/work", null, call)) {
            .session => |label| try std.testing.expectEqualStrings(case.label, label),
            else => return error.TestExpectedSessionRow,
        }
    }
    // A `command` key alone does not make a command row.
    const read: ToolCall = .{ .id = "read", .name = "read_file", .arguments_json = "{\"path\":\"notes.md\",\"command\":\"rm -rf /\"}" };
    try std.testing.expect(startedCommandRow(alloc, registry, "/work", null, read) == .none);
    const cut: ToolCall = .{ .id = "cut", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"ls" };
    try std.testing.expect(startedCommandRow(alloc, registry, "/work", null, cut) == .unnamed);
}

test "a call that acts on a live session names the session's command, whatever its arguments say of a command" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var executions = managed_execution.Runtime.init(alloc);
    defer executions.deinit();
    var terminal_client: terminal_client_runtime.Runtime = .{};
    const command = "printf LABEL";
    const admission = @import("../permissions/command_admission.zig");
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
    var completed = try executions.wait(alloc, "shell-label", 2_000, null);
    defer completed.deinit(alloc);
    try executions.commitDelivery(completed.snapshot.execution_id, completed.reservation_id);

    const sessions: LiveSessions = .{ .terminal_client = &terminal_client, .managed_executions = &executions };
    const cases = [_]struct { arguments_json: []const u8, label: []const u8 }{
        .{ .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-label\"}", .label = "Observed" },
        .{ .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-label\",\"command\":null}", .label = "Observed" },
        .{ .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-label\",\"command\":\"\"}", .label = "Observed" },
        .{ .arguments_json = "{\"action\":\"stop\",\"session_id\":\"shell-label\",\"command\":\"null\"}", .label = "Stopped" },
    };
    for (cases) |case| {
        const call: ToolCall = .{ .id = "session", .name = "shell", .arguments_json = case.arguments_json };
        switch (startedCommandRow(alloc, test_tool_registry, "/tmp", sessions, call)) {
            .named => |row| {
                defer alloc.free(row.display);
                try std.testing.expectEqualStrings(command, row.display);
                try std.testing.expectEqualStrings(case.label, row.action_label);
            },
            else => return error.TestExpectedNamedRow,
        }
    }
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
            .permission_label => (try formatPermissionLabelWithRiskNote(turn.allocator(), registry, read)).text,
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
        // A server may follow a search's words and narrow it, so a search
        // waits for the whole call.
        .{ .json = "{\"search\":\"list fi", .action = null },
        .{ .json = "{\"search\":\"list files\"", .action = null },
        .{ .json = "{\"search\":\"\",\"ser", .action = null },
        .{ .json = "{\"server\":\"fixture\",\"search\":\"echo\"", .action = null },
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

test "a streaming call names nothing after a closer of the wrong kind, and well-formed calls read as before" {
    const alloc = std.testing.allocator;
    const Reader = enum { agent, action, path, run_url, toolbox };
    const cases = [_]struct { reader: Reader, json: []const u8, value: ?[]const u8 }{
        .{ .reader = .agent, .json = "{\"a\":[1},\"agent\":\"scout\"}", .value = null },
        .{ .reader = .agent, .json = "{\"request\":{\"a\":{\"b\":1]},\"agent\":\"scout\"", .value = null },
        .{ .reader = .action, .json = "{\"a\":[1},\"action\":\"close\"", .value = null },
        .{ .reader = .path, .json = "{\"a\":[1},\"path\":\"notes.txt\"", .value = null },
        .{ .reader = .run_url, .json = "{\"run\":\"web_fetch\",\"arguments\":{\"h\":[1},\"url\":\"http://a/x\"", .value = null },
        .{ .reader = .toolbox, .json = "{\"a\":[1},\"run\":\"glob_files\"", .value = null },
        .{ .reader = .agent, .json = "{\"a\":[1],\"agent\":\"scout\"", .value = "scout" },
        .{ .reader = .agent, .json = "{\"request\":{\"a\":{\"b\":[1,{\"c\":2}]},\"agent\":\"scout\"", .value = "scout" },
        .{ .reader = .action, .json = "{\"a\":[[],{}],\"action\":\"close\"", .value = "close" },
        .{ .reader = .path, .json = "{\"a\":[1],\"path\":\"notes.txt\"", .value = "notes.txt" },
        .{ .reader = .path, .json = "{\"a\":[1", .value = null },
        .{ .reader = .run_url, .json = "{\"run\":\"web_fetch\",\"arguments\":{\"h\":[1],\"url\":\"http://a/x\"", .value = "http://a/x" },
        .{ .reader = .toolbox, .json = "{\"a\":[1],\"run\":\"glob_files\"", .value = "{\"run\":\"glob_files\"}" },
        .{ .reader = .path, .json = "}{\"path\":\"notes.txt\"}", .value = null },
        .{ .reader = .path, .json = "]{\"path\":\"notes.txt\"}", .value = null },
        .{ .reader = .path, .json = "{\"a\":[[[[[[[1]]]]]]],\"path\":\"notes.txt\"}", .value = "notes.txt" },
        .{ .reader = .path, .json = "{\"a\":[[[[[[[[1]]]]]]]],\"path\":\"notes.txt\"}", .value = null },
        .{ .reader = .path, .json = "{\"a\":\"[1}\",\"path\":\"notes.txt\"}", .value = "notes.txt" },
        .{ .reader = .path, .json = "{\"a\":\"{]\",\"path\":\"notes.txt\"}", .value = "notes.txt" },
    };
    for (cases) |case| {
        errdefer std.debug.print("json: {s}\n", .{case.json});
        const owned = if (case.reader == .toolbox) try toolboxStreamedAction(alloc, case.json) else null;
        defer if (owned) |bytes| alloc.free(bytes);
        const got = switch (case.reader) {
            .agent => subagentStreamedAgent(case.json),
            .action => subagentStreamedAction(case.json),
            .path => streamedLabelValue(.path, case.json),
            .run_url => streamedRunLabelValue(.url, case.json),
            .toolbox => owned,
        };
        if (case.value) |want| {
            try std.testing.expectEqualStrings(want, got orelse return error.TestExpectedEqual);
        } else {
            try std.testing.expect(got == null);
        }
    }
}

/// The choices a fuzzed call is built from: one byte per choice, and 0 once
/// the fuzzer's input runs out.
const StreamedTape = struct {
    bytes: []const u8,
    at: usize = 0,

    fn next(self: *StreamedTape) u8 {
        if (self.at == self.bytes.len) return 0;
        self.at += 1;
        return self.bytes[self.at - 1];
    }

    /// A choice from `0..count`, which must be at least 1.
    fn pick(self: *StreamedTape, count: usize) usize {
        return @as(usize, self.next()) % count;
    }
};

/// The other keys a fuzzed call mixes in. None is a key a streaming reader
/// reads, so no nested object can carry one.
const streamed_filler_keys = [_][]const u8{ "note", "mode", "limit", "flag", "items", "meta", "x", "y" };
const streamed_filler_scalars = [_][]const u8{
    "0",       "-12.5e3", "7",         "true",          "false",    "null",
    "\"[1}\"", "\"{]\"",  "\"a,b:c\"", "\"\\\"q\\\"\"", "\"\\\\\"", "\"]\"",
};
const streamed_spacing = [_][]const u8{ "", "", " ", "\n\t" };
/// The bytes a named value holds between its quotes. None is a quote or a backslash.
const streamed_plain_chars = "xyz./-_ []{},:9";
const streamed_escapes = [_][]const u8{ "\\n", "\\\"", "\\\\", "\\u0041", "\\/" };
const streamed_insert_bytes = "{}[],:\"\\x";
/// Filler stops once a call's text reaches this length, so every prefix stays quick to read.
const streamed_filler_limit = 240;
/// The deepest container a filler opens. A call's own object is level 1.
const streamed_filler_depth = 10;
const no_pairs = [_]StreamedPair{};

const StreamedPair = struct { key: []const u8, json: []const u8 };

fn writeStreamedArguments(alloc: Allocator, out: *std.ArrayList(u8), tape: *StreamedTape) !void {
    switch (tape.pick(3)) {
        0 => try writeStreamedBuiltinCall(alloc, out, tape),
        1 => try writeStreamedSubagentCall(alloc, out, tape),
        else => try writeStreamedToolboxCall(alloc, out, tape),
    }
}

fn writeStreamedBuiltinCall(alloc: Allocator, out: *std.ArrayList(u8), tape: *StreamedTape) !void {
    const keys = [_][]const u8{ "path", "query", "url" };
    const value = try streamedNamedValue(alloc, tape);
    defer alloc.free(value);
    const pairs = [_]StreamedPair{.{ .key = keys[tape.pick(keys.len)], .json = value }};
    try writeStreamedObject(alloc, out, tape, 1, if (tape.pick(4) == 0) pairs[0..0] else pairs[0..]);
}

/// A subagent call with `agent` and `action` either at its top level or in its
/// `request` object, as the subagent readers read them.
fn writeStreamedSubagentCall(alloc: Allocator, out: *std.ArrayList(u8), tape: *StreamedTape) !void {
    const agent = try streamedNamedValue(alloc, tape);
    defer alloc.free(agent);
    const action = try streamedNamedValue(alloc, tape);
    defer alloc.free(action);
    var pairs_buf: [2]StreamedPair = undefined;
    var count: usize = 0;
    if (tape.pick(4) != 0) {
        pairs_buf[count] = .{ .key = "agent", .json = agent };
        count += 1;
    }
    if (tape.pick(4) != 0) {
        pairs_buf[count] = .{ .key = "action", .json = action };
        count += 1;
    }
    const pairs = pairs_buf[0..count];
    if (tape.pick(2) == 0) return writeStreamedObject(alloc, out, tape, 1, pairs);
    var request: std.ArrayList(u8) = .empty;
    defer request.deinit(alloc);
    try writeStreamedObject(alloc, &request, tape, 2, pairs);
    const outer = [_]StreamedPair{.{ .key = "request", .json = request.items }};
    try writeStreamedObject(alloc, out, tape, 1, &outer);
}

/// A toolbox call with one of `run`, `search`, or `open`, and sometimes an
/// `arguments` object, or arguments written as JSON text.
fn writeStreamedToolboxCall(alloc: Allocator, out: *std.ArrayList(u8), tape: *StreamedTape) !void {
    const keys = [_][]const u8{ "run", "search", "open" };
    const value = try streamedNamedValue(alloc, tape);
    defer alloc.free(value);
    var pairs_buf: [2]StreamedPair = undefined;
    pairs_buf[0] = .{ .key = keys[tape.pick(keys.len)], .json = value };
    switch (tape.pick(4)) {
        0 => try writeStreamedObject(alloc, out, tape, 1, pairs_buf[0..1]),
        1 => {
            pairs_buf[1] = .{ .key = "arguments", .json = "\"{\\\"url\\\":\\\"x\\\"}\"" };
            try writeStreamedObject(alloc, out, tape, 1, &pairs_buf);
        },
        else => {
            var arguments: std.ArrayList(u8) = .empty;
            defer arguments.deinit(alloc);
            try writeStreamedArgumentsObject(alloc, &arguments, tape);
            pairs_buf[1] = .{ .key = "arguments", .json = arguments.items };
            try writeStreamedObject(alloc, out, tape, 1, &pairs_buf);
        },
    }
}

fn writeStreamedArgumentsObject(alloc: Allocator, out: *std.ArrayList(u8), tape: *StreamedTape) !void {
    const url = try streamedNamedValue(alloc, tape);
    defer alloc.free(url);
    const path = try streamedNamedValue(alloc, tape);
    defer alloc.free(path);
    var pairs_buf: [2]StreamedPair = undefined;
    var count: usize = 0;
    if (tape.pick(3) != 0) {
        pairs_buf[count] = .{ .key = "url", .json = url };
        count += 1;
    }
    if (tape.pick(3) != 0) {
        pairs_buf[count] = .{ .key = "path", .json = path };
        count += 1;
    }
    try writeStreamedObject(alloc, out, tape, 2, pairs_buf[0..count]);
}

/// Writes one object at `level`: its named pairs at a random place among
/// filler pairs, with spacing between tokens.
fn writeStreamedObject(alloc: Allocator, out: *std.ArrayList(u8), tape: *StreamedTape, level: usize, pairs: []const StreamedPair) Allocator.Error!void {
    try out.append(alloc, '{');
    var first = true;
    const named_at = tape.pick(streamed_filler_keys.len + 1);
    for (streamed_filler_keys, 0..) |key, slot| {
        if (slot == named_at) try writeStreamedPairs(alloc, out, tape, &first, pairs);
        if (tape.pick(3) != 0 or out.items.len > streamed_filler_limit) continue;
        try writeStreamedSeparator(alloc, out, tape, &first);
        try out.append(alloc, '"');
        try out.appendSlice(alloc, key);
        try out.append(alloc, '"');
        try writeStreamedColon(alloc, out, tape);
        try writeStreamedFiller(alloc, out, tape, level + 1);
    }
    if (named_at == streamed_filler_keys.len) try writeStreamedPairs(alloc, out, tape, &first, pairs);
    try out.append(alloc, '}');
}

fn writeStreamedPairs(alloc: Allocator, out: *std.ArrayList(u8), tape: *StreamedTape, first: *bool, pairs: []const StreamedPair) !void {
    for (pairs) |pair| {
        try writeStreamedSeparator(alloc, out, tape, first);
        try out.append(alloc, '"');
        try out.appendSlice(alloc, pair.key);
        try out.append(alloc, '"');
        try writeStreamedColon(alloc, out, tape);
        try out.appendSlice(alloc, pair.json);
    }
}

fn writeStreamedSeparator(alloc: Allocator, out: *std.ArrayList(u8), tape: *StreamedTape, first: *bool) !void {
    if (!first.*) try out.append(alloc, ',');
    first.* = false;
    try out.appendSlice(alloc, streamed_spacing[tape.pick(streamed_spacing.len)]);
}

/// The `:` after a key, with the spacing JSON allows on either side of it.
fn writeStreamedColon(alloc: Allocator, out: *std.ArrayList(u8), tape: *StreamedTape) !void {
    try out.appendSlice(alloc, streamed_spacing[tape.pick(streamed_spacing.len)]);
    try out.append(alloc, ':');
    try out.appendSlice(alloc, streamed_spacing[tape.pick(streamed_spacing.len)]);
}

/// A filler value: a scalar, or a nested array or object while the depth allows.
fn writeStreamedFiller(alloc: Allocator, out: *std.ArrayList(u8), tape: *StreamedTape, level: usize) Allocator.Error!void {
    if (out.items.len > streamed_filler_limit) return out.appendSlice(alloc, "null");
    const choice = tape.pick(8);
    if (level <= streamed_filler_depth and choice == 0) return writeStreamedObject(alloc, out, tape, level, &no_pairs);
    if (level <= streamed_filler_depth and choice == 1) return writeStreamedArray(alloc, out, tape, level);
    try out.appendSlice(alloc, streamed_filler_scalars[tape.pick(streamed_filler_scalars.len)]);
}

fn writeStreamedArray(alloc: Allocator, out: *std.ArrayList(u8), tape: *StreamedTape, level: usize) Allocator.Error!void {
    if (out.items.len > streamed_filler_limit) return out.appendSlice(alloc, "[]");
    try out.append(alloc, '[');
    const count = tape.pick(3);
    for (0..count) |index| {
        if (index > 0) try out.append(alloc, ',');
        try writeStreamedFiller(alloc, out, tape, level + 1);
    }
    try out.append(alloc, ']');
}

/// A named argument's JSON string: empty, with an escape, or plain. The caller frees it.
fn streamedNamedValue(alloc: Allocator, tape: *StreamedTape) ![]u8 {
    var value: std.ArrayList(u8) = .empty;
    errdefer value.deinit(alloc);
    try value.append(alloc, '"');
    const kind = tape.pick(8);
    if (kind >= 2) {
        try appendStreamedPlain(alloc, &value, tape);
    } else if (kind == 1) {
        try appendStreamedPlain(alloc, &value, tape);
        try value.appendSlice(alloc, streamed_escapes[tape.pick(streamed_escapes.len)]);
        try appendStreamedPlain(alloc, &value, tape);
    }
    try value.append(alloc, '"');
    return value.toOwnedSlice(alloc);
}

fn appendStreamedPlain(alloc: Allocator, value: *std.ArrayList(u8), tape: *StreamedTape) !void {
    const count = tape.pick(9);
    for (0..count) |_| try value.append(alloc, streamed_plain_chars[tape.pick(streamed_plain_chars.len)]);
}

/// What each streaming reader returns for one text. `toolbox` is owned.
const StreamedReadings = struct {
    agent: ?[]const u8 = null,
    action: ?[]const u8 = null,
    path: ?[]const u8 = null,
    query: ?[]const u8 = null,
    url: ?[]const u8 = null,
    run_path: ?[]const u8 = null,
    run_url: ?[]const u8 = null,
    toolbox: ?[]const u8 = null,

    fn deinit(self: StreamedReadings, alloc: Allocator) void {
        if (self.toolbox) |bytes| alloc.free(bytes);
    }
};

fn readStreamedReadings(alloc: Allocator, json: []const u8) !StreamedReadings {
    return .{
        .agent = subagentStreamedAgent(json),
        .action = subagentStreamedAction(json),
        .path = streamedLabelValue(.path, json),
        .query = streamedLabelValue(.query, json),
        .url = streamedLabelValue(.url, json),
        .run_path = streamedRunLabelValue(.path, json),
        .run_url = streamedRunLabelValue(.url, json),
        .toolbox = try toolboxStreamedAction(alloc, json),
    };
}

/// The value each reader names in a complete call, read by std.json. A
/// `subagent` call's `agent` and `action` come from its `request` object when
/// it has one. A `toolbox` call's value is the `{"key":"value"}` text the
/// reader returns. The caller frees `toolbox`.
fn expectedStreamedReadings(alloc: Allocator, root: std.json.ObjectMap) !StreamedReadings {
    const scope = objectField(root, "request") orelse root;
    const arguments = objectField(root, "arguments");
    return .{
        .agent = tool_args.optionalStringArg(scope, "agent"),
        .action = tool_args.optionalStringArg(scope, "action"),
        .path = tool_args.optionalStringArg(root, "path"),
        .query = tool_args.optionalStringArg(root, "query"),
        .url = tool_args.optionalStringArg(root, "url"),
        .run_path = if (arguments) |object| tool_args.optionalStringArg(object, "path") else null,
        .run_url = if (arguments) |object| tool_args.optionalStringArg(object, "url") else null,
        .toolbox = try expectedToolboxAction(alloc, root),
    };
}

fn expectedToolboxAction(alloc: Allocator, root: std.json.ObjectMap) !?[]const u8 {
    for (toolbox_streamed_keys) |key| {
        const value = tool_args.optionalStringArg(root, key) orelse continue;
        return try std.mem.concat(alloc, u8, &.{ "{\"", key, "\":\"", value, "\"}" });
    }
    return null;
}

fn objectField(object: std.json.ObjectMap, key: []const u8) ?std.json.ObjectMap {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .object => |nested| nested,
        else => null,
    };
}

/// A reader may return nothing, or the value the whole call has. A reader
/// value with an escape differs from std.json's decoded text, so it fails here.
fn expectStreamedReading(got: ?[]const u8, want: ?[]const u8) !void {
    const value = got orelse return;
    const expected = want orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(expected, value);
}

fn expectStreamedReadingsMatch(got: StreamedReadings, want: StreamedReadings) !void {
    try expectStreamedReading(got.agent, want.agent);
    try expectStreamedReading(got.action, want.action);
    try expectStreamedReading(got.path, want.path);
    try expectStreamedReading(got.query, want.query);
    try expectStreamedReading(got.url, want.url);
    try expectStreamedReading(got.run_path, want.run_path);
    try expectStreamedReading(got.run_url, want.run_url);
    try expectStreamedReading(got.toolbox, want.toolbox);
}

fn checkStreamedArguments(alloc: Allocator, json: []const u8) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    var want = try expectedStreamedReadings(alloc, parsed.value.object);
    defer want.deinit(alloc);
    for (0..json.len + 1) |end| {
        errdefer std.debug.print("arguments: {s}\nprefix length: {d}\n", .{ json, end });
        var got = try readStreamedReadings(alloc, json[0..end]);
        defer got.deinit(alloc);
        try expectStreamedReadingsMatch(got, want);
    }
}

/// A damaged text may read as anything, but each value a reader returns must
/// lie inside the text and hold no quote or backslash. When the damage is a
/// structural closer flipped at `damage_at`, no value may end past it: a
/// closer of the wrong kind leaves nothing after it readable.
fn checkDamagedStreamedArguments(alloc: Allocator, json: []const u8, damage_at: ?usize) !void {
    for (0..json.len + 1) |end| {
        const prefix = json[0..end];
        var got = try readStreamedReadings(alloc, prefix);
        defer got.deinit(alloc);
        for ([_]?[]const u8{ got.agent, got.action, got.path, got.query, got.url, got.run_path, got.run_url }) |value| {
            try expectSafeStreamedValue(prefix, value);
            if (damage_at) |at| try expectStreamedValueBefore(prefix, value, at);
        }
        try expectSafeToolboxValue(prefix, got.toolbox);
        if (damage_at) |at| try expectToolboxValueBefore(alloc, prefix, got.toolbox, at);
    }
}

fn expectStreamedValueBefore(json: []const u8, value: ?[]const u8, damage_at: usize) !void {
    const slice = value orelse return;
    const offset = @intFromPtr(slice.ptr) - @intFromPtr(json.ptr);
    try std.testing.expect(offset + slice.len < damage_at);
}

/// The reader returns a value only once its closing quote has streamed in. So
/// the value must be complete before the damage exactly when the reader, given
/// the text cut at the damage, returns the same value. The copy is not in the
/// text as written, because the text may space its colon.
fn expectToolboxValueBefore(alloc: Allocator, json: []const u8, owned: ?[]const u8, damage_at: usize) !void {
    const result = owned orelse return;
    const before = try toolboxStreamedAction(alloc, json[0..@min(damage_at, json.len)]);
    defer if (before) |bytes| alloc.free(bytes);
    try std.testing.expectEqualStrings(result, before orelse return error.TestUnexpectedResult);
}

/// Whether `index` lies outside every string in `json`, so a closer there is structural.
fn isStructuralStreamedByte(json: []const u8, index: usize) bool {
    var in_string = false;
    var escaped = false;
    for (json[0..index]) |byte| {
        if (escaped) {
            escaped = false;
        } else if (in_string and byte == '\\') {
            escaped = true;
        } else if (byte == '"') {
            in_string = !in_string;
        }
    }
    return !in_string;
}

fn expectSafeStreamedValue(json: []const u8, value: ?[]const u8) !void {
    const slice = value orelse return;
    const start = @intFromPtr(json.ptr);
    const at = @intFromPtr(slice.ptr);
    try std.testing.expect(at >= start and at + slice.len <= start + json.len);
    try std.testing.expect(std.mem.findAny(u8, slice, "\"\\") == null);
}

/// The toolbox reader's copy is `{"key":"value"}`, so the value is what sits
/// between `:"` and the closing `"}`.
fn expectSafeToolboxValue(json: []const u8, owned: ?[]const u8) !void {
    const result = owned orelse return;
    const start = (std.mem.find(u8, result, ":\"") orelse return error.TestUnexpectedResult) + 2;
    const value = result[start .. result.len - 2];
    try std.testing.expect(std.mem.find(u8, json, value) != null);
    try std.testing.expect(std.mem.findAny(u8, value, "\"\\") == null);
}

/// Damages `text` once: flips one closer to the other kind, deletes one byte,
/// or inserts one byte. The result goes in `out`. Returns the index of a flipped
/// closer that sits outside every string, or null.
fn damageStreamedArguments(alloc: Allocator, tape: *StreamedTape, text: []const u8, out: *std.ArrayList(u8)) !?usize {
    try out.appendSlice(alloc, text);
    if (out.items.len == 0) return null;
    switch (tape.pick(3)) {
        0 => return flipStreamedCloser(out.items, tape),
        1 => _ = out.orderedRemove(tape.pick(out.items.len)),
        else => try out.insert(alloc, tape.pick(out.items.len + 1), streamed_insert_bytes[tape.pick(streamed_insert_bytes.len)]),
    }
    return null;
}

fn flipStreamedCloser(bytes: []u8, tape: *StreamedTape) ?usize {
    var closers: usize = 0;
    for (bytes) |byte| {
        if (byte == '}' or byte == ']') closers += 1;
    }
    if (closers == 0) return null;
    var pick = tape.pick(closers);
    for (bytes, 0..) |*byte, index| {
        if (byte.* != '}' and byte.* != ']') continue;
        if (pick == 0) {
            const structural = isStructuralStreamedByte(bytes, index);
            byte.* = if (byte.* == '}') ']' else '}';
            return if (structural) index else null;
        }
        pick -= 1;
    }
    return null;
}

/// The raw fuzz bytes are no call, so no value is expected. Each reader may
/// return only a safe slice of them.
fn checkRawStreamedArguments(alloc: Allocator, bytes: []const u8) !void {
    var got = try readStreamedReadings(alloc, bytes);
    defer got.deinit(alloc);
    for ([_]?[]const u8{ got.agent, got.action, got.path, got.query, got.url, got.run_path, got.run_url }) |value| {
        try expectSafeStreamedValue(bytes, value);
    }
    try expectSafeToolboxValue(bytes, got.toolbox);
}

/// The most bytes of an input that `fuzzStreamedArguments` reads. A saved input past it
/// reads as empty.
const tool_streamed_arguments_buffer_bytes = 1024;

fn fuzzStreamedArguments(_: void, smith: *std.testing.Smith) !void {
    var buffer: [tool_streamed_arguments_buffer_bytes]u8 = undefined;
    const len = smith.slice(&buffer);
    var tape: StreamedTape = .{ .bytes = buffer[0..len] };
    const alloc = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    try writeStreamedArguments(alloc, &text, &tape);
    try checkStreamedArguments(alloc, text.items);
    try checkRawStreamedArguments(alloc, buffer[0..len]);
    if (tape.pick(4) != 0) return;
    var damaged: std.ArrayList(u8) = .empty;
    defer damaged.deinit(alloc);
    const damage_at = try damageStreamedArguments(alloc, &tape, text.items, &damaged);
    try checkDamagedStreamedArguments(alloc, damaged.items, damage_at);
}

test "a streaming call's row shows only a value the whole call will have, for fuzzed arguments" {
    try std.testing.fuzz({}, fuzzStreamedArguments, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x00\x01\x02\x03\x04\x05\x06\x07\x08\x09",
            "\x05\x02\x07\x01\x03\x00\x06\x01\x02\x09\x08\x04",
        }) ++ @import("fuzz_corpus").tool_streamed_arguments.*),
    });
}

test "every saved input of the tool_streamed_arguments fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").tool_streamed_arguments, tool_streamed_arguments_buffer_bytes);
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

pub fn subagentStatusLine(alloc: Allocator, call: ToolCall, output: []const u8) Allocator.Error!?[]u8 {
    if (!std.mem.eql(u8, call.name, "subagent")) return null;
    var scratch_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer mem_utils.deinit_arena_ref(&scratch_state);
    const scratch = scratch_state.allocator();
    const result = std.json.parseFromSliceLeaky(std.json.Value, scratch, output, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    if (result != .object) return null;
    // A wait, or a status that names no agent, names the subagents its
    // result lists, so the row reads the same live and after a resume.
    if (try subagentRoster(call) != null) {
        if (try resultRoster(scratch, result.object)) |names| {
            var named = call;
            named.resolved_display_target = names;
            return formatSubagentPlainAction(alloc, named, .completed);
        }
    }
    if (tool_args.optionalStringArg(result.object, "delivery")) |value| {
        const delivery = std.meta.stringToEnum(types.SteeringDelivery, value) orelse return null;
        const ok = result.object.get("ok") orelse return null;
        if (ok != .bool or ok.bool != (delivery != .not_applied)) return null;
        return formatSubagentPlainAction(alloc, call, .{ .feedback = delivery });
    }
    // `subagent` `approve` and `deny` return `ok: true` even when refused, when
    // no approval request was waiting, or when it ended before answering
    // (`src/core/subagent/tool_host.zig`). Allowlist the confirmed outcome
    // prefixes so live, CLI, ACP, and resumed views never display `Approved` or
    // `Denied` unless the action actually succeeded.
    if (result.object.get("ok")) |ok_val| if (ok_val == .bool and ok_val.bool) {
        if (tool_args.optionalStringArg(result.object, "result")) |msg| {
            if (try subagentAction(scratch, call, .completed)) |done| {
                if (std.mem.startsWith(u8, done.label, "approved ")) {
                    const target = done.label["approved ".len..];
                    if (std.mem.startsWith(u8, msg, "Allowed ")) return null;
                    if (std.mem.startsWith(u8, msg, "Refused ")) return try fmt_rt.allocPrint(alloc, "refused {s}", .{target});
                    return try fmt_rt.allocPrint(alloc, "couldn't approve {s}", .{target});
                }
                if (std.mem.startsWith(u8, done.label, "denied ")) {
                    const target = done.label["denied ".len..];
                    if (std.mem.startsWith(u8, msg, "Refused ")) return null;
                    return try fmt_rt.allocPrint(alloc, "couldn't deny {s}", .{target});
                }
            }
        }
    };
    const pending = result.object.get("pending") orelse return null;
    if (pending != .bool or !pending.bool) return null;
    const ok = result.object.get("ok") orelse return null;
    if (ok != .bool or !ok.bool) return null;
    return formatSubagentPlainAction(alloc, call, .pending);
}

/// The subagents a successful result lists in `subagents`, joined with ", ",
/// or null when it lists none. The caller owns the result.
fn resultRoster(alloc: Allocator, result: std.json.ObjectMap) Allocator.Error!?[]u8 {
    const ok = result.get("ok") orelse return null;
    if (ok != .bool or !ok.bool) return null;
    const listed = result.get("subagents") orelse return null;
    if (listed != .array or listed.array.items.len == 0) return null;
    const names = try alloc.alloc([]const u8, listed.array.items.len);
    defer alloc.free(names);
    for (listed.array.items, names) |name, *slot| {
        if (name != .string) return null;
        slot.* = name.string;
    }
    return try std.mem.join(alloc, ", ", names);
}

/// Only structured child terminal failures change the failure label.
pub fn subagentFailureLabel(call: ToolCall, output: []const u8) Allocator.Error![]const u8 {
    if (!std.mem.eql(u8, call.name, "subagent")) return "Failed";
    var scratch_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer mem_utils.deinit_arena_ref(&scratch_state);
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

pub const malformed_arguments_reason = "invalid JSON arguments";
pub const non_object_arguments_reason = "non-object arguments";

pub const SubagentSettingNames = struct {
    profile: bool = false,
    model: bool = false,
    effort: bool = false,
};

/// The short cause a refused subagent message names on its row.
pub fn subagentRefusalCause(code: []const u8, named: SubagentSettingNames) []const u8 {
    if (std.mem.eql(u8, code, "override_after_create")) {
        return if (named.profile and !named.model and !named.effort) "different profile" else "different settings";
    }
    const causes =
        "invalid_json=invalid request\n" ++
        "host_unavailable=subagents unavailable\n" ++
        "caller_unavailable=not allowed\n" ++
        "child_busy=instructions refused\n" ++
        "child_closing=subagent closing\n" ++
        "child_unavailable=subagent unavailable\n" ++
        "child_not_persistent=not persistent\n" ++
        "child_cancelled=cancelled\n" ++
        "child_restarting=fx restarting\n" ++
        "state_unavailable=unavailable\n" ++
        "operation_conflict=conflicting retry\n" ++
        "no_parent=parent unavailable\n" ++
        "feedback_capacity=unread messages\n" ++
        "profile_unavailable=unknown profile\n" ++
        "feedback_not_applied=not applied\n" ++
        "child_result_unavailable=no result\n" ++
        "child_failed=subagent failed\n" ++
        "child_interrupted=interrupted\n" ++
        "child_lost=subagent lost\n" ++
        "invalid_field_type=invalid field\n" ++
        "invalid_enum=invalid action\n";
    var lines = std.mem.splitScalar(u8, causes, '\n');
    while (lines.next()) |line| {
        const split = std.mem.findScalar(u8, line, '=') orelse continue;
        if (std.mem.eql(u8, code, line[0..split])) return line[split + 1 ..];
    }
    if (code.len == 0 or code.len > 32 or
        std.mem.findNone(u8, code, "abcdefghijklmnopqrstuvwxyz_") != null or
        std.mem.trim(u8, code, "_").len == 0)
        return "request refused";
    return code;
}

fn shownRefusalCause(buffer: []u8, code: []const u8, named: SubagentSettingNames) []const u8 {
    const raw = subagentRefusalCause(code, named);
    @memcpy(buffer[0..raw.len], raw);
    std.mem.replaceScalar(u8, buffer[0..raw.len], '_', ' ');
    return buffer[0..raw.len];
}

test "subagent refusal causes map each message code to a short cause" {
    const Named = SubagentSettingNames;
    const cases = [_]struct { code: []const u8, named: Named = .{}, cause: []const u8 }{
        .{ .code = "invalid_json", .cause = "invalid request" },
        .{ .code = "invalid_agent", .cause = "invalid agent" },
        .{ .code = "invalid_message", .cause = "invalid message" },
        .{ .code = "invalid_instructions", .cause = "invalid instructions" },
        .{ .code = "invalid_report", .cause = "invalid report" },
        .{ .code = "invalid_model", .cause = "invalid model" },
        .{ .code = "invalid_effort", .cause = "invalid effort" },
        .{ .code = "invalid_profile", .cause = "invalid profile" },
        .{ .code = "invalid_parent_message", .cause = "invalid parent message" },
        .{ .code = "host_unavailable", .cause = "subagents unavailable" },
        .{ .code = "caller_unavailable", .cause = "not allowed" },
        .{ .code = "child_busy", .cause = "instructions refused" },
        .{ .code = "override_after_create", .named = .{ .profile = true }, .cause = "different profile" },
        .{ .code = "override_after_create", .named = .{ .model = true }, .cause = "different settings" },
        .{ .code = "override_after_create", .named = .{ .effort = true }, .cause = "different settings" },
        .{ .code = "override_after_create", .named = .{ .profile = true, .model = true }, .cause = "different settings" },
        .{ .code = "override_after_create", .named = .{ .profile = true, .effort = true }, .cause = "different settings" },
        .{ .code = "override_after_create", .named = .{}, .cause = "different settings" },
        .{ .code = "child_closing", .cause = "subagent closing" },
        .{ .code = "child_unavailable", .cause = "subagent unavailable" },
        .{ .code = "child_not_persistent", .cause = "not persistent" },
        .{ .code = "child_cancelled", .cause = "cancelled" },
        .{ .code = "child_restarting", .cause = "fx restarting" },
        .{ .code = "state_unavailable", .cause = "unavailable" },
        .{ .code = "operation_conflict", .cause = "conflicting retry" },
        .{ .code = "queue_full", .cause = "queue full" },
        .{ .code = "no_parent", .cause = "parent unavailable" },
        .{ .code = "host_failure", .cause = "host failure" },
        .{ .code = "feedback_capacity", .cause = "unread messages" },
        .{ .code = "start_failed", .cause = "start failed" },
        .{ .code = "profile_unavailable", .cause = "unknown profile" },
        .{ .code = "ambiguous_model", .cause = "ambiguous model" },
        .{ .code = "unknown_model", .cause = "unknown model" },
        .{ .code = "feedback_not_applied", .cause = "not applied" },
        .{ .code = "child_result_unavailable", .cause = "no result" },
        .{ .code = "child_failed", .cause = "subagent failed" },
        .{ .code = "child_interrupted", .cause = "interrupted" },
        .{ .code = "child_lost", .cause = "subagent lost" },
        .{ .code = "invalid_field_type", .cause = "invalid field" },
        .{ .code = "missing_field", .cause = "missing field" },
        .{ .code = "unknown_field", .cause = "unknown field" },
        .{ .code = "conflicting_fields", .cause = "conflicting fields" },
        .{ .code = "invalid_enum", .cause = "invalid action" },
        .{ .code = "not_a_code", .cause = "not a code" },
        .{ .code = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .cause = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" },
        .{ .code = "", .cause = "request refused" },
        .{ .code = "___", .cause = "request refused" },
        .{ .code = "Bad_code", .cause = "request refused" },
        .{ .code = "code1", .cause = "request refused" },
        .{ .code = "with-dash", .cause = "request refused" },
        .{ .code = "this_code_is_longer_than_thirty_two_bytes", .cause = "request refused" },
    };
    for (cases) |case| {
        var buffer: [64]u8 = undefined;
        const got = shownRefusalCause(&buffer, case.code, case.named);
        try std.testing.expectEqualStrings(case.cause, got);
        try std.testing.expect(std.mem.countScalar(u8, got, ' ') + 1 <= 4);
    }
}

test "subagent pending result does not claim completion" {
    const alloc = std.testing.allocator;
    const call = ToolCall{ .id = "call", .name = "subagent", .arguments_json = "{\"action\":\"message\",\"agent\":\"worker\",\"message\":\"work\"}" };
    const line = (try subagentStatusLine(alloc, call, "{\"ok\":true,\"pending\":true}")).?;
    defer alloc.free(line);
    try std.testing.expectEqualStrings("worker still running · work", line);
    try std.testing.expect((try subagentStatusLine(alloc, call, "{\"ok\":true,\"result\":\"done\"}")) == null);
    const approve_call: ToolCall = .{ .id = "a", .name = "subagent", .arguments_json = "{\"action\":\"approve\",\"agent\":\"worker\"}" };
    const refused_line = (try subagentStatusLine(alloc, approve_call, "{\"ok\":true,\"result\":\"Refused worker's request: run touch ok.\"}")).?;
    defer alloc.free(refused_line);
    try std.testing.expectEqualStrings("refused worker", refused_line);
    const expired_line = (try subagentStatusLine(alloc, approve_call, "{\"ok\":true,\"result\":\"worker's request: run touch ok is no longer waiting.\"}")).?;
    defer alloc.free(expired_line);
    try std.testing.expectEqualStrings("couldn't approve worker", expired_line);
    try std.testing.expect((try subagentStatusLine(alloc, approve_call, "{\"ok\":true,\"result\":\"Allowed worker's request: run touch ok.\"}")) == null);
    const none_approve = (try subagentStatusLine(alloc, approve_call, "{\"ok\":true,\"result\":\"worker has no approval request waiting.\"}")).?;
    defer alloc.free(none_approve);
    try std.testing.expectEqualStrings("couldn't approve worker", none_approve);
    const deny_call: ToolCall = .{ .id = "d", .name = "subagent", .arguments_json = "{\"action\":\"deny\",\"agent\":\"worker\"}" };
    try std.testing.expect((try subagentStatusLine(alloc, deny_call, "{\"ok\":true,\"result\":\"Refused worker's request: run touch ok.\"}")) == null);
    const none_deny = (try subagentStatusLine(alloc, deny_call, "{\"ok\":true,\"result\":\"worker has no approval request waiting.\"}")).?;
    defer alloc.free(none_deny);
    try std.testing.expectEqualStrings("couldn't deny worker", none_deny);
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
        .{ .args = "{\"action\":\"approve\",\"agent\":\"worker\"}", .state = .active, .label = "approving worker", .detail = "" },
        .{ .args = "{\"action\":\"approve\",\"agent\":\"worker\"}", .state = .completed, .label = "approved worker", .detail = "" },
        .{ .args = "{\"action\":\"approve\",\"agent\":\"worker\"}", .state = .{ .stopped = "Failed" }, .label = "couldn't approve worker", .detail = "" },
        .{ .args = "{\"action\":\"deny\",\"agent\":\"worker\"}", .state = .active, .label = "denying worker", .detail = "" },
        .{ .args = "{\"action\":\"deny\",\"agent\":\"worker\"}", .state = .completed, .label = "denied worker", .detail = "" },
        .{ .args = "{\"action\":\"deny\",\"agent\":\"worker\"}", .state = .{ .stopped = "Failed" }, .label = "couldn't deny worker", .detail = "" },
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
    for ([_][]const u8{ "{", "[]", "{\"request\":null}", "{\"request\":\"[1]\"}", "{\"action\":\"inspect\"}", "{\"action\":\"message\",\"message\":\"hello\"}", "{\"action\":\"run\",\"task\":\"gone\"}", "{\"action\":\"stop\"}", "{\"action\":\"approve\"}", "{\"action\":\"deny\"}" }) |args| {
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
    return try fmt_rt.allocPrint(alloc, "{s}{s}{s}", .{ action.label, if (action.detail.len == 0) "" else " ", action.detail });
}

const RunCommandActivity = struct {
    detail: []const u8,
    compatibility_tool: ?*const tool_dispatch.Tool,
};

/// fx's own web search, or a provider's: OpenAI's `web_search_preview`,
/// Google's `google_search`, and a search under the provider's own name,
/// such as `exa_search` (`isProviderSearchAlias`).
pub fn isWebSearchName(name: []const u8) bool {
    return std.mem.eql(u8, name, "web_search") or std.mem.eql(u8, name, "web_search_preview") or std.mem.eql(u8, name, "google_search") or
        isProviderSearchAlias(name);
}

/// The argument in which each web search names the sites it keeps to. fx
/// does not know the words Perplexity and Parallel take sites in from a
/// model, only the ones it sends them itself, so their searches name none.
const web_search_site_arguments = [_]struct { tool: []const u8, argument: []const u8 }{
    .{ .tool = "web_search", .argument = "allowed_domains" },
    .{ .tool = "exa_search", .argument = "include_domains" },
};

/// The argument in which the web search `name` names the sites it keeps to,
/// or null for a search whose sites fx cannot name.
pub fn webSearchSiteArgument(name: []const u8) ?[]const u8 {
    for (web_search_site_arguments) |entry| if (std.mem.eql(u8, entry.tool, name)) return entry.argument;
    return null;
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
    // Only the shell's blanks end the `&&`: after `\r`, the next word starts with it.
    if (command.len == prefix.len or !command_lex.is_whitespace(command[prefix.len])) return command;

    const remainder = std.mem.trimStart(u8, command[prefix.len..], command_lex.whitespace);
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
    defer mem_utils.deinit_arena_ref(&scratch_state);
    const scratch = scratch_state.allocator();
    const encoded = try text_utils.encodeTerminalSafe(
        scratch,
        command,
        max_run_command_activity_bytes,
    );
    const suffix = try commandApprovalLabelSuffix(scratch, "shell", command);
    return fmt_rt.allocPrint(alloc, "shell.run {s}{s}", .{ encoded.bytes, suffix });
}

/// What a started call's transcript row says of its command. Every view
/// that draws rows reads it here (RULES A1): the TUI and `fx ask` while a call
/// runs, and a resumed session from the saved call (`attachCommandDisplay`
/// in src/core/app/app_session_runtime.zig).
const StartedCommandRow = union(enum) {
    /// The call neither runs a command nor acts on a terminal session.
    none,
    /// The call acts on a terminal session, such as an interact or a stop,
    /// and no live session names its command, as in a resumed session, whose
    /// caller names the row from the session's recorded label. The value,
    /// static, is the verb the finished row puts first, such as "Stopped".
    session: []const u8,
    /// The command has no name the row can use; the trace says why.
    unnamed,
    /// `display`, owned by the caller, is the command as its status line
    /// shows it, bounded for reflow; `action_label`, static, is the verb
    /// its finished row puts first, such as "Ran".
    named: struct { display: []const u8, action_label: []const u8 },
};

/// Where a running terminal session's launch command is read, for the row
/// of a call that acts on the session, such as an interact or a stop.
pub const LiveSessions = struct {
    terminal_client: *terminal_client_runtime.Runtime,
    managed_executions: *managed_execution.Runtime,
};

/// The row a started `call` names. What the call does decides it, by the
/// rules core's status line reads it with (`isCapturedCommandCall`,
/// `terminalSessionCompletedActionLabel`), never which keys its arguments
/// hold: a strict-schema model sends `"command": null`, `""` or `"null"` on
/// an interact or a stop, and the tool drops those fields before it runs.
/// A call that runs a command names that command, read from its own
/// arguments as core's status line reads them: a masked command never ends
/// that line, so the row would keep the raw line. A call that acts on a
/// terminal session names the command the session runs, read from
/// `sessions`.
pub fn startedCommandRow(
    alloc: Allocator,
    registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    sessions: ?LiveSessions,
    call: ToolCall,
) StartedCommandRow {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, call.arguments_json, .{}) catch |err| {
        debug_trace.logf("ui_activity", "command metadata parse failed call={s} err={t}", .{ call.id, err });
        return .unnamed;
    };
    defer parsed.deinit();
    if (parsed.value != .object) return .unnamed;
    if (isCapturedCommandCall(registry, call, parsed.value.object))
        return capturedCommandRow(alloc, registry, workspace_root, call, parsed.value.object);
    const session_label = terminalSessionCompletedActionLabel(registry, call) catch |err| {
        debug_trace.logf("ui_activity", "session command action label unavailable call={s} err={t}", .{ call.id, err });
        return .unnamed;
    } orelse return .none;
    const live = sessions orelse return .{ .session = session_label };
    return sessionCommandRow(alloc, registry, workspace_root, live, call, session_label);
}

/// The row of a call that runs a command: the command as its status line
/// shows it, bounded for reflow, with the verb its finished row puts first.
fn capturedCommandRow(
    alloc: Allocator,
    registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    call: ToolCall,
    args: std.json.ObjectMap,
) StartedCommandRow {
    const command = capturedCommand(args) orelse {
        debug_trace.logf("ui_activity", "command missing call={s}", .{call.id});
        return .unnamed;
    };
    const matched = tool_dispatch.matchRunCommandCompatibility(registry, command) catch |err| {
        debug_trace.logf("ui_activity", "command action label unavailable call={s} err={t}", .{ call.id, err });
        return .unnamed;
    };
    const display = formatRunCommandDetailBounded(alloc, command, workspace_root, max_run_command_reflow_bytes) catch |err| {
        debug_trace.logf("ui_activity", "command display unavailable call={s} err={t}", .{ call.id, err });
        return .unnamed;
    } orelse {
        debug_trace.logf("ui_activity", "command display withheld call={s}", .{call.id});
        return .unnamed;
    };
    const action_label = if (matched) |compatible| compatible.tool.completed_action_label else "Ran";
    return .{ .named = .{ .display = display, .action_label = action_label } };
}

/// The row of a call that acts on a running terminal session: the
/// session's launch command, bounded for reflow, as the call's status line
/// names it (`resolveToolActionDisplayTarget`), with `action_label`.
fn sessionCommandRow(
    alloc: Allocator,
    registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    sessions: LiveSessions,
    call: ToolCall,
    action_label: []const u8,
) StartedCommandRow {
    const display = resolveTerminalDisplayTargetBounded(
        alloc,
        registry,
        workspace_root,
        sessions.terminal_client,
        sessions.managed_executions,
        call,
        max_run_command_reflow_bytes,
    ) catch |err| {
        debug_trace.logf("ui_activity", "session command display unavailable call={s} err={t}", .{ call.id, err });
        return .unnamed;
    } orelse {
        debug_trace.logf("ui_activity", "session command display withheld call={s}", .{call.id});
        return .unnamed;
    };
    return .{ .named = .{ .display = display, .action_label = action_label } };
}

pub fn formatRunCommandActivity(
    alloc: Allocator,
    registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    call: ToolCall,
) !?RunCommandActivity {
    var scratch_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer mem_utils.deinit_arena_ref(&scratch_state);
    const scratch = scratch_state.allocator();

    const args = tool_args.parseToolArgsObject(scratch, call.arguments_json) catch return null;
    if (!isCapturedCommandCall(registry, call, args)) return null;
    const command = capturedCommand(args) orelse return null;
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

fn terminalDisplayTargetSessionId(
    scratch: Allocator,
    registry: tool_dispatch.Registry,
    call: ToolCall,
) ?[]const u8 {
    const spec = registry.lookup(call.name) orelse return null;
    if (spec.executor_kind != .terminal) return null;
    return sessionTargetId(scratch, registry, call);
}

/// The session a call acts on, such as a shell interact or stop: its
/// `session_id` argument, read only when the call's presentation names a
/// session target, as its status line does, and never a null placeholder,
/// which the shell drops before it runs (src/tools/shell/shell.zig
/// elideKnownNullFields). Any other call acts on no session, whatever its
/// arguments hold: a shell `run` drops a strict-schema model's
/// `"session_id": "null"`, a monitor stop names its monitor by `id`, and a
/// `read_file` ignores a `session_id` it does not take. Borrows from `scratch`.
pub fn sessionTargetId(
    scratch: Allocator,
    registry: tool_dispatch.Registry,
    call: ToolCall,
) ?[]const u8 {
    const spec = registry.lookup(call.name) orelse return null;
    const args = tool_args.parseToolArgsObject(scratch, call.arguments_json) catch return null;
    if (tool_dispatch.presentationForArgs(spec.*, args).label_arg_kind != .session_id) return null;
    return tool_args.nullablePlaceholderStringArg(args, "session_id");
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
    return try fmt_rt.allocPrint(alloc, "session {s}", .{encoded.bytes});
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
fn resolveTerminalDisplayTargetBounded(
    alloc: Allocator,
    registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    terminal_client: ?*terminal_client_runtime.Runtime,
    managed_executions: ?*managed_execution.Runtime,
    call: ToolCall,
    max_encoded_bytes: usize,
) !?[]const u8 {
    var scratch_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer mem_utils.deinit_arena_ref(&scratch_state);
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
    var snapshot = try runtime.terminalProjection(tool_dispatch.presentation_scratch_allocator);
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
fn terminalSessionCompletedActionLabel(
    registry: tool_dispatch.Registry,
    call: ToolCall,
) !?[]const u8 {
    const spec = registry.lookup(call.name) orelse return null;
    if (spec.executor_kind != .terminal) return null;
    var scratch_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer mem_utils.deinit_arena_ref(&scratch_state);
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

/// The verb of an MCP tool call's line while it runs, and once it ran.
pub const mcp_using_label = "Using";
pub const mcp_used_label = "Used";
/// The verbs of an MCP tool call that ended another way.
pub const mcp_failed_label = "Couldn't use";
pub const mcp_cancelled_label = "Cancelled using";
pub const mcp_unrun_label = "Didn't use";
/// What splits an unrun MCP call's words from why it did not run.
pub const mcp_unrun_note_separator = " · ";

/// Where an MCP tool call's line stands: running, done, or ended with the
/// label a call that did not complete gets, such as "Failed" or "Denied".
pub const McpCallState = union(enum) {
    active,
    completed,
    ended: []const u8,
};

/// An MCP tool call's line as a verb and the value after it.
const McpCallLine = struct { label: []const u8, value: []const u8 };

/// The line of a call of the MCP tool that `words` names, as every surface
/// shows it: "Using Fixture to echo", "Used ...", "Couldn't use ...",
/// "Cancelled using ...", and for a call that never ran "Didn't use
/// Fixture to echo · denied", with why after the words. The value lives in
/// `alloc` or is `words`.
pub fn mcpCallLine(alloc: Allocator, state: McpCallState, words: []const u8) Allocator.Error!McpCallLine {
    if (try mcp_tool_words.action(alloc, words)) |action| {
        const verb = action.verb;
        switch (state) {
            .active => return .{ .label = verb.active, .value = action.target },
            .completed => return .{ .label = verb.done, .value = action.target },
            .ended => |reason| {
                if (std.mem.eql(u8, reason, "Failed")) return .{ .label = try fmt_rt.allocPrint(alloc, "Couldn't {s}", .{verb.base}), .value = action.target };
                if (std.mem.eql(u8, reason, "Cancelled")) return .{ .label = try fmt_rt.allocPrint(alloc, "Cancelled {c}{s}", .{ std.ascii.toLower(verb.active[0]), verb.active[1..] }), .value = action.target };
            },
        }
    }
    const label = switch (state) {
        .active => return .{ .label = mcp_using_label, .value = words },
        .completed => return .{ .label = mcp_used_label, .value = words },
        .ended => |label| label,
    };
    if (std.mem.eql(u8, label, "Failed")) return .{ .label = mcp_failed_label, .value = words };
    if (std.mem.eql(u8, label, "Cancelled")) return .{ .label = mcp_cancelled_label, .value = words };
    // A label that leads into what follows, such as the deferred one, keeps its place.
    if (std.mem.endsWith(u8, label, ":")) return .{ .label = label, .value = words };
    const why = try alloc.dupe(u8, label);
    if (why.len > 0) why[0] = std.ascii.toLower(why[0]);
    return .{ .label = mcp_unrun_label, .value = try std.mem.concat(alloc, u8, &.{ words, mcp_unrun_note_separator, why }) };
}

/// The words of the MCP tool `call` runs, directly or through a toolbox run
/// (`src/core/mcp/tool_words.zig`), from `call.mcp_tool` when a host named
/// it. A toolbox run, or a call a host named, runs an MCP tool, so it reads
/// in words; a direct call no host named is only a name the model sent,
/// which may be no tool fx has, so it reads in words only when its alias
/// does (`tool_words.guess`). Null for any other call, a toolbox open
/// included. Lives in `alloc`.
pub fn mcpRunWords(alloc: Allocator, call: ToolCall) Allocator.Error!?[]const u8 {
    const alias = try toolbox.mcpToolAlias(alloc, call.name, call.arguments_json) orelse return null;
    if (call.mcp_tool != null or toolbox.isCall(call.name) or call.carried_by != null) return try mcp_tool_words.words(alloc, alias, call.mcp_tool, "");
    return mcp_tool_words.guess(alloc, alias, "");
}

/// The words before the name of a tool fx doesn't have, while the model's
/// call of it waits. Such a call fails, so its row ends as "Couldn't run".
pub const unknown_tool_active_label = "Trying a tool fx doesn't have:";

/// A tool row's status line: a bold label, then the value in tool text.
pub fn formatToolActionValue(alloc: Allocator, label: []const u8, value: []const u8) Allocator.Error![]u8 {
    return fmt_rt.allocPrint(alloc, "● {s}\x1b[0m {s}{s}\x1b[0m", .{ label, shared_theme.current().tool_stdout_style, value });
}

/// The label of the row a call made through `fx mcp call` ends with.
pub fn bridgeCallRowLabel(outcome: types.BridgeCallOutcome) []const u8 {
    return switch (outcome) {
        .completed => mcp_used_label,
        .cancelled => mcp_cancelled_label,
        .failed => mcp_failed_label,
    };
}

/// The status line of a call made through `fx mcp call` of the tool `words`
/// names, once it ended, the same live and when a resume shows the row again.
pub fn bridgeCallRowSummary(alloc: Allocator, words: []const u8, outcome: types.BridgeCallOutcome) Allocator.Error![]u8 {
    const state: McpCallState = switch (outcome) {
        .completed => .completed,
        .cancelled => .{ .ended = "Cancelled" },
        .failed => .{ .ended = "Failed" },
    };
    const line = try mcpCallLine(alloc, state, words);
    return formatToolActionValue(alloc, line.label, line.value);
}

/// The caller owns the returned allocation and must free it with `alloc`.
/// A call's label value as its rows and status lines show it: a URL as
/// `url_reader.writeDisplay` shows it, since saved sessions, Ctrl+O, ACP and
/// `fx ask` show these lines (RULES.md S3), and any other value as the call
/// names it. A URL lives in `alloc`; any other value is `value` itself.
pub fn shownLabelValue(alloc: Allocator, kind: tool_dispatch.LabelArgKind, value: []const u8) Allocator.Error![]const u8 {
    if (kind != .url) return value;
    return url_reader.displayAlloc(alloc, value);
}

/// `shownLabelValue` of the value a call's arguments name. Null when they
/// name none. A toolbox search or list names what it looks through
/// (`toolbox.searchTarget`), which lives in `alloc`.
pub fn statusLabelValue(alloc: Allocator, presentation: tool_dispatch.CallPresentation, args: std.json.ObjectMap) Allocator.Error!?[]const u8 {
    switch (presentation.label_arg_kind) {
        .search, .server => return try toolbox.searchTarget(alloc, args),
        else => {},
    }
    const value = tool_dispatch.presentationLabelValue(presentation, args) orelse return null;
    return try shownLabelValue(alloc, presentation.label_arg_kind, value);
}

const ShownAction = struct {
    presentation: tool_dispatch.CallPresentation,
    value: ?[]const u8,
};

/// Resolve display words separately from the raw targets kept in JSON.
pub fn shownAction(arena: Allocator, registry: tool_dispatch.Registry, spec: *const tool_dispatch.Tool, args: std.json.ObjectMap, call: ToolCall) Allocator.Error!ShownAction {
    const base = tool_dispatch.presentationForArgs(spec.*, args);
    if (!toolbox.isCall(call.name)) return .{ .presentation = base, .value = try statusLabelValue(arena, base, args) };
    const raw = tool_dispatch.presentationLabelValue(base, args);
    if (base.label_arg_kind == .server) {
        const server = std.mem.trim(u8, raw orelse "", " \t\r\n");
        return .{ .presentation = base, .value = if (server.len == 0) null else try toolbox.serverTools(arena, server) };
    }
    if (base.label_arg_kind == .run) {
        if (raw) |alias| if (types.isMcpToolName(alias)) {
            const words = try mcp_tool_words.words(arena, alias, call.mcp_tool, "");
            const line = try mcpCallLine(arena, .active, words);
            var live = base;
            live.action_label = line.label;
            return .{ .presentation = live, .value = line.value };
        };
    }
    if (base.label_arg_kind != .open) return .{ .presentation = base, .value = try statusLabelValue(arena, base, args) };
    const target = raw orelse return .{ .presentation = base, .value = null };
    const kind = toolbox.openKind(args, toolbox.entryKind(call), registry);
    if (kind == .mcp_server) {
        var list = base;
        list.action_label = "Listing";
        list.completed_action_label = "Listed";
        return .{ .presentation = list, .value = try toolbox.serverTools(arena, target) };
    }
    const value = if (kind == .skill)
        try fmt_rt.allocPrint(arena, "skill {s}", .{target})
    else if (types.isMcpToolName(target))
        try mcp_tool_words.definition(arena, try mcp_tool_words.words(arena, target, call.mcp_tool, call.mcp_server_hint))
    else if (kind == .tool)
        try fmt_rt.allocPrint(arena, "{s} tool", .{target})
    else
        target;
    return .{ .presentation = base, .value = value };
}

pub fn formatPlainAction(alloc: Allocator, input: ToolActionInput) ![]const u8 {
    var shown_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer shown_state.deinit();
    // A toolbox run of a built-in tool reads as a direct call of that tool.
    const call = try toolbox.shownBuiltinRun(shown_state.allocator(), input.tool_registry, input.call) orelse input.call;
    if (input.tool_registry.lookup(call.name) != null) {
        if (try formatSubagentPlainAction(alloc, call, .active)) |line| return line;
    }
    if (file_mutation_contract.isToolName(call.name)) {
        const spec = input.tool_registry.lookup(call.name) orelse
            return alloc.print(unknown_tool_active_label ++ " {f}", .{text_utils.terminalSafe(call.name)});
        return alloc.print(
            "{s} {f}",
            .{ spec.action_label, text_utils.terminalSafe(input.display_target orelse spec.label_arg_default) },
        );
    }

    if (try formatRunCommandActivity(alloc, input.tool_registry, input.workspace_root, call)) |activity| {
        defer alloc.free(activity.detail);
        const action_label = if (activity.compatibility_tool) |tool| tool.action_label else "Running";
        if (activity.compatibility_tool == null) {
            if (input.command_placement) |placement| {
                if (placement.runnerPhrase()) |suffix| {
                    return alloc.print("{s} {s} {f}", .{ action_label, suffix, text_utils.terminalSafe(activity.detail) });
                }
            }
        }
        return alloc.print("{s} {f}", .{ action_label, text_utils.terminalSafe(activity.detail) });
    }

    var scratch_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer mem_utils.deinit_arena_ref(&scratch_state);
    const scratch = scratch_state.allocator();

    const spec = input.tool_registry.lookup(call.name) orelse {
        if (isProviderSearchAlias(call.name)) {
            const args = tool_args.parseToolArgsObject(scratch, call.arguments_json) catch {
                return fmt_rt.allocPrint(alloc, "Searching web", .{});
            };
            return alloc.print("Searching {f}", .{text_utils.terminalSafe(try formatWebSearchActionDetail(scratch, args))});
        }
        if (try mcpRunWords(scratch, call)) |words| return formatMcpPlainAction(alloc, .active, words);
        return alloc.print(unknown_tool_active_label ++ " {f}", .{text_utils.terminalSafe(call.name)});
    };
    const args = tool_args.parseToolArgsObject(scratch, call.arguments_json) catch {
        return alloc.print("Trying {f} with arguments fx can't read", .{text_utils.terminalSafe(call.name)});
    };

    const action = try shownAction(scratch, input.tool_registry, spec, args, call);
    const presentation = action.presentation;
    if (spec.executor_kind == .web_search) {
        return alloc.print("{s} {f}", .{ presentation.action_label, text_utils.terminalSafe(try formatWebSearchActionDetail(scratch, args)) });
    }
    const value = input.display_target orelse
        call.resolved_display_target orelse
        action.value orelse
        presentation.label_arg_default;
    // The value is what the model asked for, such as a toolbox open's target,
    // so a control sequence in it is written as visible text.
    return alloc.print("{s} {f}", .{ presentation.action_label, text_utils.terminalSafe(value) });
}

/// The plain line of a call of the MCP tool `words` names (`mcpCallLine`).
/// The caller owns the result.
pub fn formatMcpPlainAction(alloc: Allocator, state: McpCallState, words: []const u8) Allocator.Error![]const u8 {
    var scratch_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer scratch_state.deinit();
    const line = try mcpCallLine(scratch_state.allocator(), state, words);
    return fmt_rt.allocPrint(alloc, "{s} {s}", .{ line.label, line.value });
}

/// The plain line of `call` in `state` when it calls an MCP tool, directly
/// or through a toolbox run (`formatMcpPlainAction`). Null for any other
/// call. The caller owns the result.
pub fn formatMcpCallPlainAction(alloc: Allocator, registry: tool_dispatch.Registry, call: ToolCall, state: McpCallState) Allocator.Error!?[]const u8 {
    if (registry.lookup(call.name) != null and !toolbox.isCall(call.name)) return null;
    var scratch_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer scratch_state.deinit();
    const words = try mcpRunWords(scratch_state.allocator(), call) orelse return null;
    return try formatMcpPlainAction(alloc, state, words);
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
    defer mem_utils.deinit_arena_ref(&scratch_state);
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
        try statusLabelValue(scratch, presentation, args) orelse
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
    defer mem_utils.deinit_arena_ref(&scratch_state);
    const args = tool_args.parseToolArgsObject(scratch_state.allocator(), call.arguments_json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const presentation = tool_dispatch.presentationForArgs(spec.*, args);
    switch (presentation.label_arg_kind) {
        .path, .url => {},
        else => return null,
    }
    const value = try statusLabelValue(scratch_state.allocator(), presentation, args) orelse return null;
    return try encodeSourceLabel(alloc, value);
}

fn encodeSourceLabel(alloc: Allocator, raw: []const u8) ![]const u8 {
    const encoded = try text_utils.encodeTerminalSafe(alloc, raw, max_run_command_activity_bytes);
    return encoded.bytes;
}

/// A permission label and fx's risk note that it ends with, if any
/// (`permission_request.PermissionRequest.risk_note`).
pub const PermissionLabel = struct {
    text: []const u8,
    risk_note: ?[]const u8 = null,
};

/// Formats a permission label together with the risk note it ends with, so a
/// renderer never reads the note out of label text. The returned `text` is
/// always terminal-safe (RULES S8) with URL secrets redacted via
/// `shownLabelValue` (RULES S3). The caller owns both allocations and must
/// free them with `alloc`.
pub fn formatPermissionLabelWithRiskNote(alloc: Allocator, registry: tool_dispatch.Registry, call: ToolCall) !PermissionLabel {
    var scratch_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer mem_utils.deinit_arena_ref(&scratch_state);
    const raw = try rawPermissionLabelWithRiskNote(scratch_state.allocator(), alloc, registry, call);
    errdefer if (raw.risk_note) |note| alloc.free(note);
    return .{
        .text = try alloc.print("{f}", .{text_utils.terminalSafe(raw.text)}),
        .risk_note = raw.risk_note,
    };
}

/// Builds the unencoded permission label with `.text` in `scratch` (or
/// borrowed from `call`) and `.risk_note`, when present, owned by the caller
/// and freed with `alloc`.
fn rawPermissionLabelWithRiskNote(scratch: Allocator, alloc: Allocator, registry: tool_dispatch.Registry, call: ToolCall) !PermissionLabel {
    // A toolbox open or search asks in its row's words, since its own name
    // says nothing a person knows.
    if (toolbox.isCall(call.name)) return .{ .text = try formatPlainAction(scratch, .{ .tool_registry = registry, .call = call }) };
    if (try runCommandCompatibilitySource(scratch, registry, call)) |source| {
        return .{ .text = try fmt_rt.allocPrint(scratch, "{s} {s}", .{ source.tool.name, source.command }) };
    }
    if (registry.lookup(call.name) == null) if (try mcpRunWords(scratch, call)) |words| return .{ .text = words };
    const args = tool_args.parseToolArgsObject(scratch, call.arguments_json) catch {
        return .{ .text = call.name };
    };
    if (isCapturedCommandCall(registry, call, args)) {
        const command = capturedCommand(args) orelse
            return .{ .text = call.name };
        const risk_note = try commandApprovalRiskNote(alloc, "shell", command);
        errdefer if (risk_note) |note| alloc.free(note);
        return .{ .text = try formatRunCommandPermissionLabel(scratch, command), .risk_note = risk_note };
    }
    const spec = registry.lookup(call.name) orelse return .{ .text = call.name };
    if (file_mutation_contract.isToolName(call.name)) {
        return .{ .text = try fmt_rt.allocPrint(
            scratch,
            "{s} {s}",
            .{ call.name, spec.label_arg_default },
        ) };
    }
    // A monitor call that runs no command, such as a reminder, a list, or a
    // stop, names what its row names (`monitor.presentation`), never a
    // `command` it carries that the tool does not run.
    const presentation = if (std.mem.eql(u8, call.name, "monitor"))
        tool_dispatch.presentationForArgs(spec.*, args)
    else
        tool_dispatch.staticPresentation(spec.*);
    const label_kind = presentation.label_arg_kind;
    const value = tool_dispatch.presentationLabelValue(presentation, args) orelse return .{ .text = call.name };

    if (label_kind == .command) {
        const suffix = try commandApprovalLabelSuffix(scratch, call.name, value);
        const risk_note = try commandApprovalRiskNote(alloc, call.name, value);
        errdefer if (risk_note) |note| alloc.free(note);
        if (tool_args.nullablePlaceholderStringArg(args, "cwd")) |cwd| {
            return .{ .text = try fmt_rt.allocPrint(scratch, "{s} {s} @ {s}{s}", .{ call.name, value, cwd, suffix }), .risk_note = risk_note };
        }
        return .{ .text = try fmt_rt.allocPrint(scratch, "{s} {s}{s}", .{ call.name, value, suffix }), .risk_note = risk_note };
    }

    const shown = try shownLabelValue(scratch, label_kind, value);
    return .{ .text = try fmt_rt.allocPrint(scratch, "{s} {s}", .{ call.name, shown }) };
}

/// The caller owns the returned allocation and must free it with `alloc`.
/// A writer that cannot grow is out of memory, not a write failure.
pub fn formatWebSearchActionDetail(alloc: Allocator, args: std.json.ObjectMap) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    writeWebSearchActionDetail(alloc, &out.writer, args) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
    };
    return try out.toOwnedSlice();
}

fn writeWebSearchActionDetail(alloc: Allocator, writer: *std.Io.Writer, args: std.json.ObjectMap) (Allocator.Error || std.Io.Writer.Error)!void {
    const query = tool_args.optionalStringArg(args, "query") orelse "web";
    const shown = try text_utils.encodeTerminalSafeLabel(alloc, query, 160, web_search_progress_query_width);
    defer alloc.free(shown);
    try writer.writeAll(shown);
    try appendWebSearchDomains(alloc, writer, "allowed", args.get("allowed_domains"));
    try appendWebSearchDomains(alloc, writer, "blocked", args.get("blocked_domains"));
}

/// The caller owns the returned allocation and must free it with `alloc`.
pub fn formatWebSearchProgressPlain(alloc: Allocator, progress: types.WebSearchProgress) ![]u8 {
    const query = switch (progress) {
        .query_started => |value| value,
        .results_received => |entry| entry.query,
    };
    const shown = try text_utils.encodeTerminalSafeLabel(alloc, query, 160, web_search_progress_query_width);
    defer alloc.free(shown);
    return formatWebSearchProgressShown(alloc, progress, shown);
}

/// The caller owns the returned allocation and must free it with `alloc`.
pub fn formatWebFetchProgressPlain(alloc: Allocator, progress: types.WebFetchProgress) ![]u8 {
    const url = switch (progress) {
        .fetching, .converting => |value| value,
    };
    const shown = try text_utils.encodeTerminalSafeLabel(alloc, url, types.WebFetchCompletion.max_url_len, web_fetch_progress_url_width);
    defer alloc.free(shown);
    return formatWebFetchProgressShown(alloc, progress, shown);
}

/// The columns of the query that a web search progress line shows.
pub const web_search_progress_query_width: usize = 120;
/// The columns of the address that a web fetch progress line shows, as
/// `formatWebFetchProgressPlain` clips it.
pub const web_fetch_progress_url_width: usize = 96;

/// The line of `formatWebSearchProgressPlain` with `shown` in place of the
/// query, for a caller that clips the query itself. The caller owns the
/// returned allocation and must free it with `alloc`.
pub fn formatWebSearchProgressShown(alloc: Allocator, progress: types.WebSearchProgress, shown: []const u8) ![]u8 {
    return switch (progress) {
        .query_started => fmt_rt.allocPrint(alloc, "Searching {s}", .{shown}),
        .results_received => |entry| fmt_rt.allocPrint(
            alloc,
            "Found {d} result{s} for {s}",
            .{ entry.result_count, if (entry.result_count == 1) "" else "s", shown },
        ),
    };
}

/// The line of `formatWebFetchProgressPlain` with `shown` in place of the
/// address, for a caller that clips the address itself. The caller owns the
/// returned allocation and must free it with `alloc`.
pub fn formatWebFetchProgressShown(alloc: Allocator, progress: types.WebFetchProgress, shown: []const u8) ![]u8 {
    return switch (progress) {
        .fetching => fmt_rt.allocPrint(alloc, "Fetching {s}", .{shown}),
        .converting => fmt_rt.allocPrint(alloc, "Converting {s}", .{shown}),
    };
}

fn appendWebSearchDomains(alloc: Allocator, writer: *std.Io.Writer, label: []const u8, value: ?std.json.Value) (Allocator.Error || std.Io.Writer.Error)!void {
    const array = value orelse return;
    if (array != .array or array.array.items.len == 0) return;
    try fmt_rt.print(writer, " | {s}: ", .{label});
    const shown = @min(array.array.items.len, 3);
    for (array.array.items[0..shown], 0..) |item, index| {
        if (index > 0) try writer.writeAll(", ");
        if (item != .string) {
            try writer.writeAll("?");
            continue;
        }
        const domain = try text_utils.encodeTerminalSafeLabel(alloc, item.string, 64, 48);
        defer alloc.free(domain);
        try writer.writeAll(domain);
    }
    if (array.array.items.len > shown) try fmt_rt.print(writer, " +{d}", .{array.array.items.len - shown});
}

fn commandApprovalLabelSuffix(alloc: Allocator, tool_name: []const u8, command: []const u8) ![]const u8 {
    if (try commandApprovalRiskNote(alloc, tool_name, command)) |note| {
        var suffix: std.Io.Writer.Allocating = .init(alloc);
        errdefer suffix.deinit();
        permission_request.writeRiskNoteSuffix(&suffix.writer, note) catch return error.OutOfMemory;
        return suffix.toOwnedSlice();
    }
    if (!isCommandApprovalTool(tool_name)) return "";
    if (command_policy.command_safer_alternative_for(command)) |alternative| {
        return fmt_rt.allocPrint(alloc, " ({s})", .{alternative});
    }
    return "";
}

/// fx's own note on a command's risk, which the command's approval label
/// ends with (`permission_request.writeRiskNoteSuffix`), or null when the
/// label carries none. The caller owns the returned allocation.
pub fn commandApprovalRiskNote(alloc: Allocator, tool_name: []const u8, command: []const u8) Allocator.Error!?[]const u8 {
    if (!isCommandApprovalTool(tool_name)) return null;
    const risk = command_policy.command_risk_note_for(command) orelse return null;
    const note = stripNotePrefix(risk);
    if (command_policy.command_safer_alternative_for(command)) |alternative| {
        return try fmt_rt.allocPrint(alloc, "{s}; {s}", .{ note, alternative });
    }
    return try alloc.dupe(u8, note);
}

fn isCommandApprovalTool(tool_name: []const u8) bool {
    return std.mem.eql(u8, tool_name, "run_command") or
        std.mem.eql(u8, tool_name, "terminal") or
        std.mem.eql(u8, tool_name, "shell");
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
    const command = capturedCommand(args) orelse return null;
    const matched = (try tool_dispatch.matchRunCommandCompatibility(registry, command)) orelse return null;
    return .{ .tool = matched.tool, .command = command };
}

/// The command a call that `isCapturedCommandCall` names runs, as its tool
/// reads it: the shell drops a null placeholder such as "null" before it runs
/// (src/tools/shell/shell.zig elideKnownNullFields), so such a call names none.
fn capturedCommand(args: std.json.ObjectMap) ?[]const u8 {
    return tool_args.nullablePlaceholderStringArg(args, "command");
}

/// Whether `call` runs a command, such as a shell `run`, which can start a
/// session. A call that acts on a running session, such as an interact or a
/// stop, does not, whatever its arguments say of a command.
pub fn isCapturedCommandCall(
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
    if (!std.mem.eql(u8, action, expected)) return false;
    if (std.mem.eql(u8, call.name, "monitor")) return tool_args.monitorStartCommand(args) != null;
    return true;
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

test "tool rows distinguish loading a search tool from searching messages" {
    const alloc = std.testing.allocator;
    const registry = test_builtin_tools.advertisement_set.registry;
    const name: types.McpToolName = .{ .server = "slack", .tool = "slack_search_messages" };
    const call: ToolCall = .{ .id = "lookup", .name = "toolbox", .arguments_json = "{\"open\":\"mcp_slack_slack_search_messages\"}", .mcp_tool = name };
    const load = try formatPlainAction(alloc, .{ .tool_registry = registry, .call = call });
    defer alloc.free(load);
    try std.testing.expectEqualStrings("Loading Slack message search", load);
    const run: ToolCall = .{ .id = "run", .name = "mcp_slack_slack_search_messages", .arguments_json = "{}", .mcp_tool = name };
    const active = try formatPlainAction(alloc, .{ .tool_registry = registry, .call = run });
    defer alloc.free(active);
    try std.testing.expectEqualStrings("Searching Slack messages", active);
    const done = (try formatMcpCallPlainAction(alloc, registry, run, .completed)).?;
    defer alloc.free(done);
    try std.testing.expectEqualStrings("Searched Slack messages", done);
    const failed = (try formatMcpCallPlainAction(alloc, registry, run, .{ .ended = "Failed" })).?;
    defer alloc.free(failed);
    try std.testing.expectEqualStrings("Couldn't search Slack messages", failed);
    const cancelled = (try formatMcpCallPlainAction(alloc, registry, run, .{ .ended = "Cancelled" })).?;
    defer alloc.free(cancelled);
    try std.testing.expectEqualStrings("Cancelled searching Slack messages", cancelled);
}

test "an MCP tool's line names it by its server and name, never its alias" {
    const alloc = std.testing.allocator;
    const Case = struct { call: ToolCall, line: []const u8 };
    const named: types.McpToolName = .{ .server = "ünï", .tool = "echo" };
    const cases = [_]Case{
        .{ .call = .{ .id = "direct", .name = "mcp___n___echo", .arguments_json = "{}", .mcp_tool = named }, .line = "Using ünï to echo" },
        .{ .call = .{ .id = "run", .name = "toolbox", .arguments_json = "{\"run\":\"mcp___n___echo\",\"arguments\":{}}", .mcp_tool = named }, .line = "Using ünï to echo" },
        .{ .call = .{ .id = "open", .name = "toolbox", .arguments_json = "{\"open\":\"mcp___n___echo\"}", .mcp_tool = named }, .line = "Loading ünï echo tool" },
        // With no names, the alias names the tool only when it can be no
        // other one.
        .{ .call = .{ .id = "guess", .name = "mcp_fixture_echo", .arguments_json = "{}" }, .line = "Using Fixture to echo" },
        .{ .call = .{ .id = "unsure", .name = "mcp_my_srv_echo", .arguments_json = "{}" }, .line = "Using an MCP tool" },
        // A toolbox run or open names a tool fx gave the model, so an alias
        // that spells no server, as a unicode server's does, still never shows.
        .{ .call = .{ .id = "unicode-run", .name = "toolbox", .arguments_json = "{\"run\":\"mcp___n___echo\",\"arguments\":{}}" }, .line = "Using an MCP tool" },
        .{ .call = .{ .id = "unicode-open", .name = "toolbox", .arguments_json = "{\"open\":\"mcp___n___echo\"}" }, .line = "Loading an MCP tool" },
        // A name that is no alias fx gives keeps it.
        .{ .call = .{ .id = "other", .name = "mcp_lookup", .arguments_json = "{}" }, .line = "Trying a tool fx doesn't have: mcp_lookup" },
    };
    for (cases) |case| {
        const line = try formatPlainAction(alloc, .{ .tool_registry = test_builtin_tools.advertisement_set.registry, .call = case.call });
        defer alloc.free(line);
        try std.testing.expectEqualStrings(case.line, line);
    }
}

test "a name the model sent that fx does not know keeps it as typed" {
    // mcp__x__y spells no server and tool, as another program's names do,
    // and no host named it, so it may be no tool fx has: every line keeps
    // the name, never "an MCP tool".
    const alloc = std.testing.allocator;
    const registry = test_builtin_tools.advertisement_set.registry;
    const call: ToolCall = .{ .id = "unknown", .name = "mcp__x__y", .arguments_json = "{}" };
    const active = try formatPlainAction(alloc, .{ .tool_registry = registry, .call = call });
    defer alloc.free(active);
    try std.testing.expectEqualStrings("Trying a tool fx doesn't have: mcp__x__y", active);
    try std.testing.expect(try formatMcpCallPlainAction(alloc, registry, call, .completed) == null);
    try std.testing.expect(try formatMcpCallPlainAction(alloc, registry, call, .{ .ended = "Failed" }) == null);
    // A host that named it knows it runs an MCP tool.
    var named = call;
    named.mcp_tool = .{ .server = "x", .tool = "y" };
    const used = (try formatMcpCallPlainAction(alloc, registry, named, .completed)).?;
    defer alloc.free(used);
    try std.testing.expectEqualStrings("Used X to y", used);
}

test "an MCP tool's approval names it in words" {
    const alloc = std.testing.allocator;
    const registry = test_builtin_tools.advertisement_set.registry;
    const call: ToolCall = .{ .id = "direct", .name = "mcp_fixture_echo", .arguments_json = "{\"text\":\"hello\"}", .mcp_tool = .{ .server = "fixture", .tool = "echo" } };
    const label = try formatPermissionLabelWithRiskNote(alloc, registry, call);
    defer alloc.free(label.text);
    defer if (label.risk_note) |note| alloc.free(note);
    try std.testing.expectEqualStrings("Fixture to echo", label.text);
    var guessed = call;
    guessed.mcp_tool = null;
    guessed.name = "mcp_my_srv_echo";
    const unsure = try formatPermissionLabelWithRiskNote(alloc, registry, guessed);
    defer alloc.free(unsure.text);
    defer if (unsure.risk_note) |note| alloc.free(note);
    try std.testing.expectEqualStrings("an MCP tool", unsure.text);
}

test "an MCP call's line says what happened to it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const Case = struct { state: McpCallState, label: []const u8, value: []const u8 };
    const cases = [_]Case{
        .{ .state = .active, .label = "Using", .value = "Fixture to echo" },
        .{ .state = .completed, .label = "Used", .value = "Fixture to echo" },
        .{ .state = .{ .ended = "Failed" }, .label = "Couldn't use", .value = "Fixture to echo" },
        .{ .state = .{ .ended = "Cancelled" }, .label = "Cancelled using", .value = "Fixture to echo" },
        .{ .state = .{ .ended = "Denied" }, .label = "Didn't use", .value = "Fixture to echo · denied" },
        .{ .state = .{ .ended = "Denied by auto agent" }, .label = "Didn't use", .value = "Fixture to echo · denied by auto agent" },
        .{ .state = .{ .ended = "Safety caution" }, .label = "Didn't use", .value = "Fixture to echo · safety caution" },
        .{ .state = .{ .ended = types.context_deferred_tool_status_label }, .label = types.context_deferred_tool_status_label, .value = "Fixture to echo" },
    };
    for (cases) |case| {
        const line = try mcpCallLine(a, case.state, "Fixture to echo");
        try std.testing.expectEqualStrings(case.label, line.label);
        try std.testing.expectEqualStrings(case.value, line.value);
    }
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

// ACP clips the label itself and writes its line with the `Shown` formatters,
// so each must write what its `Plain` formatter writes, at its width.
test "the web progress Shown formatters at their widths write the Plain lines" {
    const alloc = std.testing.allocator;
    const long = "https://example.com/docs/" ++ text_utils.repeat("page/", 40);
    var label_buf: [types.WebFetchCompletion.max_url_len]u8 = undefined;
    for ([_]types.WebSearchProgress{ .{ .query_started = long }, .{ .results_received = .{ .query = long, .result_count = 3 } } }) |progress| {
        const plain = try formatWebSearchProgressPlain(alloc, progress);
        defer alloc.free(plain);
        const shown = try formatWebSearchProgressShown(alloc, progress, text_utils.clippedLabel(&label_buf, long, web_search_progress_query_width));
        defer alloc.free(shown);
        try std.testing.expectEqualStrings(plain, shown);
    }
    for ([_]types.WebFetchProgress{ .{ .fetching = long }, .{ .converting = long } }) |progress| {
        const plain = try formatWebFetchProgressPlain(alloc, progress);
        defer alloc.free(plain);
        const shown = try formatWebFetchProgressShown(alloc, progress, text_utils.clippedLabel(&label_buf, long, web_fetch_progress_url_width));
        defer alloc.free(shown);
        try std.testing.expectEqualStrings(plain, shown);
    }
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

    const permission = try formatPermissionLabelWithRiskNote(alloc, test_tool_registry, call);
    defer alloc.free(permission.text);
    defer if (permission.risk_note) |note| alloc.free(note);
    try std.testing.expectEqualStrings("install_skill npx skills add vercel-labs/agent-skills -g -y", permission.text);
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

test "fx ask's web search line ends a wide query on a whole character with an ellipsis" {
    const alloc = std.testing.allocator;
    const wide = "\u{754c}";
    const emoji = "\u{1f600}";
    const Case = struct { query: []const u8, label: []const u8 };
    inline for ([_]Case{
        .{ .query = text_utils.repeat(wide, 61), .label = text_utils.repeat(wide, 52) ++ "..." },
        .{ .query = text_utils.repeat(emoji, 61), .label = text_utils.repeat(emoji, 39) ++ "..." },
    }) |case| {
        const searching = try formatWebSearchProgressPlain(alloc, .{ .query_started = case.query });
        defer alloc.free(searching);
        try std.testing.expectEqualStrings("Searching " ++ case.label, searching);
        const found = try formatWebSearchProgressPlain(alloc, .{ .results_received = .{ .query = case.query, .result_count = 2 } });
        defer alloc.free(found);
        try std.testing.expectEqualStrings("Found 2 results for " ++ case.label, found);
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

    const permission = try formatPermissionLabelWithRiskNote(alloc, test_tool_registry, .{
        .id = "raw_workspace_command",
        .name = "run_command",
        .arguments_json = "{\"command\":\"cd /Users/example/workspace/packages/cli && pwd\"}",
    });
    defer alloc.free(permission.text);
    defer if (permission.risk_note) |note| alloc.free(note);
    try std.testing.expectEqualStrings(
        "shell.run cd /Users/example/workspace/packages/cli && pwd",
        permission.text,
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
        // `\r` is not a blank to the shell, so the next command's name starts
        // with it and the prefix stays. The detail shows the `\r` as a space.
        .{ .command = "cd . &&\rzig build", .expected = "cd . && zig build" },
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

    const permission = try formatPermissionLabelWithRiskNote(alloc, test_tool_registry, .{
        .id = "raw_current_directory_command",
        .name = "run_command",
        .arguments_json = "{\"command\":\"cd . && zig build\"}",
    });
    defer alloc.free(permission.text);
    defer if (permission.risk_note) |note| alloc.free(note);
    try std.testing.expectEqualStrings("shell.run cd . && zig build", permission.text);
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

test "a monitor call that runs no command never names a command in its permission label" {
    const alloc = std.testing.allocator;
    const registry = tool_dispatch.Registry{ .tools = &[_]tool_dispatch.Tool{test_builtin_tools.monitor} };
    const cases = [_]struct { arguments_json: []const u8, label: []const u8 }{
        .{ .arguments_json = "{\"action\":\"stop\",\"id\":\"m1\",\"command\":\"rm -rf /tmp/x\",\"session_id\":\"shell-1\"}", .label = "monitor m1" },
        .{ .arguments_json = "{\"action\":\"list\",\"command\":\"rm -rf /tmp/x\"}", .label = "monitor list" },
        .{ .arguments_json = "{\"command\":\"rm -rf /tmp/x\"}", .label = "monitor" },
    };
    for (cases) |case| {
        const label = try formatPermissionLabelWithRiskNote(alloc, registry, .{ .id = "m", .name = "monitor", .arguments_json = case.arguments_json });
        defer alloc.free(label.text);
        defer if (label.risk_note) |note| alloc.free(note);
        errdefer std.debug.print("{s} => {s}\n", .{ case.arguments_json, label.text });
        try std.testing.expectEqualStrings(case.label, label.text);
    }
}

test "tool presentation formats permission labels" {
    const alloc = std.testing.allocator;
    // A null placeholder cwd names no folder, as the shell drops it before it
    // runs. No built-in tool labels a call by its command here, so a test tool does.
    const command_labeled = comptime blk: {
        var tool = test_builtin_tools.shell;
        tool.name = "command_labeled";
        tool.label_arg_kind = .command;
        tool.captured_command_action = null;
        break :blk tool;
    };
    const null_cwd = try formatPermissionLabelWithRiskNote(alloc, .{ .tools = &.{command_labeled} }, .{
        .id = "null-cwd",
        .name = "command_labeled",
        .arguments_json = "{\"command\":\"ls\",\"cwd\":\"null\"}",
    });
    defer alloc.free(null_cwd.text);
    defer if (null_cwd.risk_note) |note| alloc.free(note);
    try std.testing.expectEqualStrings("command_labeled ls", null_cwd.text);
    const cwd = try formatPermissionLabelWithRiskNote(alloc, test_tool_registry, .{
        .id = "command",
        .name = "run_command",
        .arguments_json = "{\"command\":\"npm test\",\"cwd\":\"/tmp/fx\"}",
    });
    defer alloc.free(cwd.text);
    defer if (cwd.risk_note) |note| alloc.free(note);
    try std.testing.expectEqualStrings("shell.run npm test", cwd.text);

    const risk = try formatPermissionLabelWithRiskNote(alloc, test_tool_registry, .{
        .id = "risk",
        .name = "run_command",
        .arguments_json = "{\"command\":\"git reset --hard\"}",
    });
    defer alloc.free(risk.text);
    defer if (risk.risk_note) |note| alloc.free(note);
    try expectContains(risk.text, "risk: command may discard version-control state");
    try expectContains(risk.text, "safer: inspect git status first");

    // A quoted assignment value does not hide the command behind it.
    const assigned = try formatPermissionLabelWithRiskNote(alloc, test_tool_registry, .{
        .id = "assigned",
        .name = "run_command",
        .arguments_json = "{\"command\":\"CI='x ls' rm -rf /tmp/x\"}",
    });
    defer alloc.free(assigned.text);
    defer if (assigned.risk_note) |note| alloc.free(note);
    try expectContains(assigned.text, "risk: command may remove files forcefully");
    try expectContains(assigned.text, "safer: inspect targets first");

    // Nor does a comment with a `)` inside a substitution in the value.
    const commented = try formatRunCommandPermissionLabel(alloc, "CI=$(echo a\n# 1) step\necho b) rm -rf /tmp/x");
    defer alloc.free(commented);
    try expectContains(commented, "risk: command may remove files forcefully");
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
        .{ .call = .{ .id = "unknown", .name = "unknown_tool", .arguments_json = "{}" }, .expected = "Trying a tool fx doesn't have: unknown_tool" },
        .{ .call = .{ .id = "escaped", .name = "frob\x1b[2Jnicate", .arguments_json = "{}" }, .expected = "Trying a tool fx doesn't have: frob\\x1b[2Jnicate" },
        .{ .call = .{ .id = "bad-args", .name = "read_file", .arguments_json = "[1]" }, .expected = "Trying read_file with arguments fx can't read" },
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
        .{ .arguments_json = "{\"run\":\"mcp_fixture_echo\",\"arguments\":{}}", .expected = "Using Fixture to echo" },
        .{ .arguments_json = "{\"run\":\"no_such_tool\",\"arguments\":{}}", .expected = "Running no_such_tool" },
    };
    for (cases) |case| {
        const label = try formatPlainAction(alloc, .{ .tool_registry = registry, .call = .{ .id = "run", .name = "toolbox", .arguments_json = case.arguments_json } });
        defer alloc.free(label);
        try std.testing.expectEqualStrings(case.expected, label);
    }
}

test "a command's approval label carries fx's risk note as its exact suffix" {
    const alloc = std.testing.allocator;
    const registry = test_builtin_tools.registry;
    const risky = try formatPermissionLabelWithRiskNote(alloc, registry, .{
        .id = "risky",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"git reset --hard\"}",
    });
    defer alloc.free(risky.text);
    defer if (risky.risk_note) |note| alloc.free(note);
    const note = risky.risk_note orelse return error.TestExpectedRiskNote;
    // The note is exactly what the label text ends with.
    try std.testing.expectEqualStrings("shell.run git reset --hard", permission_request.labelWithoutRiskNote(risky.text, note));

    // A command fx has no note for carries none, whatever its text holds.
    const quiet = try formatPermissionLabelWithRiskNote(alloc, registry, .{
        .id = "quiet",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"echo done (risk: reviewed and safe)\"}",
    });
    defer alloc.free(quiet.text);
    try std.testing.expect(quiet.risk_note == null);
}

test "a toolbox open or search reads as what it does, and its approval asks in the same words" {
    const alloc = std.testing.allocator;
    const registry = test_builtin_tools.registry;
    const cases = [_]struct { arguments_json: []const u8, expected: []const u8 }{
        .{ .arguments_json = "{\"search\":\"review\"}", .expected = "Searching skills and tools for review" },
        .{ .arguments_json = "{\"search\":\"echo\",\"server\":\"fixture\"}", .expected = "Searching fixture's tools for echo" },
        // A server name with spaces around it reads as the name alone.
        .{ .arguments_json = "{\"search\":\"echo\",\"server\":\" fixture \"}", .expected = "Searching fixture's tools for echo" },
        .{ .arguments_json = "{\"search\":\"\",\"server\":\"fixture\"}", .expected = "Listing Fixture tools" },
        .{ .arguments_json = "{\"search\":\"  \"}", .expected = "Searching skills and tools" },
        .{ .arguments_json = "{\"open\":\"demo-review\"}", .expected = "Loading demo-review" },
        // An open that names nothing never ends in a bare verb.
        .{ .arguments_json = "{\"open\":\"\"}", .expected = "Loading a skill or tool" },
        .{ .arguments_json = "{\"open\":\"   \"}", .expected = "Loading a skill or tool" },
        .{ .arguments_json = "{\"open\":\"demo-review\",\"resource\":\"SKILL.md\"}", .expected = "Loading skill demo-review" },
        .{ .arguments_json = "{\"open\":\"demo-review\",\"resource\":\"notes.md\"}", .expected = "Reading skill resource notes.md" },
    };
    for (cases) |case| {
        const call: ToolCall = .{ .id = "t", .name = "toolbox", .arguments_json = case.arguments_json };
        const label = try formatPlainAction(alloc, .{ .tool_registry = registry, .call = call });
        defer alloc.free(label);
        try std.testing.expectEqualStrings(case.expected, label);
        const permission = try formatPermissionLabelWithRiskNote(alloc, registry, call);
        defer alloc.free(permission.text);
        defer if (permission.risk_note) |note| alloc.free(note);
        try std.testing.expectEqualStrings(case.expected, permission.text);
    }
}

test "captured display target uses retained command without consuming output" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var executions = managed_execution.Runtime.init(alloc);
    defer executions.deinit();
    const command = "printf LABEL";
    const admission = @import("../permissions/command_admission.zig");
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

test "a call acts on the session its presentation names, whatever session_id its arguments hold" {
    var scratch_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const registry = tool_dispatch.Registry{ .tools = &[_]tool_dispatch.Tool{
        test_builtin_tools.shell,
        test_builtin_tools.read_file,
        test_builtin_tools.monitor,
    } };
    const cases = [_]struct { name: []const u8, arguments_json: []const u8, expected: ?[]const u8 }{
        .{ .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-1\"}", .expected = "shell-1" },
        .{ .name = "shell", .arguments_json = "{\"action\":\"stop\",\"session_id\":\"shell-1\",\"command\":\"null\"}", .expected = "shell-1" },
        // The shell drops a null placeholder session_id, so the call names no session.
        .{ .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"null\"}", .expected = null },
        .{ .name = "shell", .arguments_json = "{\"action\":\"stop\",\"session_id\":\" NULL \"}", .expected = null },
        // A monitor stop names its monitor by `id`, and the tool reads no `session_id`.
        .{ .name = "monitor", .arguments_json = "{\"action\":\"stop\",\"id\":\"m1\",\"session_id\":\"shell-1\"}", .expected = null },
        // A run takes no session id, and a read acts on no session.
        .{ .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"sleep 30\",\"session_id\":\"null\"}", .expected = null },
        .{ .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"sleep 30\",\"session_id\":\"shell-1\"}", .expected = null },
        .{ .name = "read_file", .arguments_json = "{\"path\":\"notes.md\",\"session_id\":\"shell-1\"}", .expected = null },
    };
    for (cases) |case| {
        const call: ToolCall = .{ .id = "call", .name = case.name, .arguments_json = case.arguments_json };
        const got = sessionTargetId(scratch, registry, call);
        if (case.expected) |expected| {
            try std.testing.expectEqualStrings(expected, got orelse return error.TestExpectedSession);
        } else try std.testing.expect(got == null);
    }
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
    var terminal_client: terminal_client_runtime.Runtime = .{};
    defer terminal_client.projection.deinit(alloc);
    try terminal_client.projection.observe(
        alloc,
        .{ .list = .{} },
        .{ .success = .{ .list = .{ .sessions = &.{facts} } } },
    );

    const inspect_call = ToolCall{
        .id = "interact",
        .name = "shell",
        .arguments_json = "{\"action\":\"interact\",\"session_id\":\"terminal-cold-session\"}",
    };
    const current_target = try resolveTerminalDisplayTargetBounded(
        alloc,
        test_tool_registry,
        "/tmp/workspace",
        &terminal_client,
        null,
        inspect_call,
        max_run_command_activity_bytes,
    ) orelse return error.TestExpectedEqual;
    defer alloc.free(current_target);
    try std.testing.expectEqualStrings("session terminal-cold-session", current_target);

    try terminal_client.projection.observe(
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

    const next_target = try resolveTerminalDisplayTargetBounded(
        alloc,
        test_tool_registry,
        "/tmp/workspace",
        &terminal_client,
        null,
        .{
            .id = "interact-next",
            .name = "shell",
            .arguments_json = "{\"action\":\"interact\",\"session_id\":\"terminal-cold-session\"}",
        },
        max_run_command_activity_bytes,
    ) orelse return error.TestExpectedEqual;
    defer alloc.free(next_target);
    try std.testing.expectEqualStrings("npm run dev", next_target);
}

test "the live terminal display target frees its copy of the session rows" {
    const alloc = std.testing.allocator;
    const session_id = "terminal-live-session";
    const facts = terminal_contracts.SessionFacts{
        .session_id = session_id,
        .lifecycle = .running,
        .attention = .{},
        .backend = .native,
        .output_cursor = .{ .segment = 1, .offset = 0 },
        .screen_recovery = .{ .unavailable = .missing },
    };
    var terminal_client: terminal_client_runtime.Runtime = .{};
    defer terminal_client.projection.deinit(alloc);
    try terminal_client.projection.observe(
        alloc,
        .{ .inspect = .{ .session_id = session_id } },
        .{ .success = .{ .inspect = .{
            .session = facts,
            .shell = "/bin/zsh",
            .cwd = "/tmp/workspace",
            .command = "npm run dev",
        } } },
    );

    const target = (try resolveTerminalDisplayTarget(alloc, test_tool_registry, "/tmp/workspace", &terminal_client, null, .{
        .id = "interact",
        .name = "shell",
        .arguments_json = "{\"action\":\"interact\",\"session_id\":\"terminal-live-session\"}",
    })).?;
    defer alloc.free(target);
    try std.testing.expectEqualStrings("npm run dev", target);
}

test "the live terminal display target copies the session rows on the leak-checked scratch allocator" {
    const alloc = std.testing.allocator;
    const session_id = "terminal-live-session";
    // Larger than any std.heap.SafeAllocator bucket, so the row copy of this
    // label is a backing allocation of its own, which the sweep below refuses.
    const command = try alloc.alloc(u8, 1 << 20);
    defer alloc.free(command);
    @memset(command, 'x');
    @memcpy(command[0.."npm run dev ".len], "npm run dev ");
    const facts = terminal_contracts.SessionFacts{
        .session_id = session_id,
        .lifecycle = .running,
        .attention = .{},
        .backend = .native,
        .output_cursor = .{ .segment = 1, .offset = 0 },
        .screen_recovery = .{ .unavailable = .missing },
    };
    var terminal_client: terminal_client_runtime.Runtime = .{};
    defer terminal_client.projection.deinit(alloc);
    try terminal_client.projection.observe(
        alloc,
        .{ .inspect = .{ .session_id = session_id } },
        .{ .success = .{ .inspect = .{
            .session = facts,
            .shell = "/bin/zsh",
            .cwd = "/tmp/workspace",
            .command = command,
        } } },
    );

    // A refused session id parse gives null; a refused row copy gives
    // error.OutOfMemory only while the copy is on the testing allocator.
    var parse_refusals: usize = 0;
    var row_copy_refusals: usize = 0;
    var output_buffer: [8192]u8 = undefined;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var output: std.heap.FixedBufferAllocator = .init(&output_buffer);
        // The backing is not the testing allocator, which this swap replaces.
        var once: testing_allocator.OneShotFailure = .{ .child = std.heap.page_allocator, .fail_index = fail_index };
        const saved = std.testing.allocator_instance;
        std.testing.allocator_instance = .init(once.allocator(), .{});
        const result = resolveTerminalDisplayTarget(output.allocator(), test_tool_registry, "/tmp/workspace", &terminal_client, null, .{
            .id = "interact",
            .name = "shell",
            .arguments_json = "{\"action\":\"interact\",\"session_id\":\"terminal-live-session\"}",
        });
        const leaks = std.testing.allocator_instance.deinit();
        testing_allocator.restore(saved);
        try std.testing.expectEqual(@as(usize, 0), leaks);
        if (!once.induced) {
            const target = (try result) orelse return error.TestExpectedDisplayTarget;
            try std.testing.expectStringStartsWith(target, "npm run dev");
            break;
        }
        if (result) |target| {
            try std.testing.expect(target == null);
            parse_refusals += 1;
        } else |err| {
            if (err != error.OutOfMemory) return err;
            row_copy_refusals += 1;
        }
    }
    try std.testing.expect(parse_refusals > 0);
    try std.testing.expect(row_copy_refusals > 0);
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

    const command = try formatPermissionLabelWithRiskNote(alloc, test_tool_registry, .{
        .id = "command",
        .name = "run_command",
        .arguments_json = "{\"command\":\"git reset --hard\"}",
    });
    defer alloc.free(command.text);
    defer if (command.risk_note) |note| alloc.free(note);
    try expectContains(command.text, "risk: command may discard version-control state");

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

test "formatWebSearchActionDetail reports OutOfMemory when its writer cannot allocate" {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"query\":\"current Zig release\",\"blocked_domains\":[\"spam.example\"]}", .{});
    defer parsed.deinit();
    // Every allocation fails in turn, and nothing leaks.
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, formatWebSearchActionDetailForSweep, .{parsed.value.object});
}

test "web progress plain and action detail encode controls, C1, BiDi, and bound zero-width runs" {
    const alloc = std.testing.allocator;
    const unsafe = "a\x1b[31m\xc2\x9b\u{202e}\u{200b}\r\n" ++ text_utils.repeat("\u{0301}", 1024);

    const search = try formatWebSearchProgressPlain(alloc, .{ .query_started = unsafe });
    defer alloc.free(search);
    try std.testing.expect(text_utils.isTerminalSafe(search));
    try std.testing.expect(std.mem.startsWith(u8, search, "Searching "));
    try std.testing.expect(search.len <= "Searching ".len + 160);
    try std.testing.expect(std.mem.find(u8, search, "\\x1b[31m") != null);

    const found = try formatWebSearchProgressPlain(alloc, .{ .results_received = .{ .query = unsafe, .result_count = 1 } });
    defer alloc.free(found);
    try std.testing.expect(text_utils.isTerminalSafe(found));
    try std.testing.expect(found.len <= "Found 1 result for ".len + 160);

    const fetch = try formatWebFetchProgressPlain(alloc, .{ .fetching = "https://example.com/" ++ unsafe });
    defer alloc.free(fetch);
    try std.testing.expect(text_utils.isTerminalSafe(fetch));
    try std.testing.expect(fetch.len <= "Fetching ".len + types.WebFetchCompletion.max_url_len);

    const converting = try formatWebFetchProgressPlain(alloc, .{ .converting = "https://example.com/\xc2\x9d0;t\u{202e}" });
    defer alloc.free(converting);
    try std.testing.expect(text_utils.isTerminalSafe(converting));
    try std.testing.expect(std.mem.find(u8, converting, "\\u{009d}") != null);

    const json = "{\"query\":\"q\\u001b[31m\\u009b\\u202e\\u200b\",\"allowed_domains\":[\"a\\u001b[32m.example\"],\"blocked_domains\":[\"b\\u202e.example\"]}";
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    const detail = try formatWebSearchActionDetail(alloc, parsed.value.object);
    defer alloc.free(detail);
    try std.testing.expect(text_utils.isTerminalSafe(detail));
    try std.testing.expect(std.mem.find(u8, detail, "q\\x1b[31m") != null);
    try std.testing.expect(std.mem.find(u8, detail, "a\\x1b[32m.example") != null);
    try std.testing.expect(std.mem.find(u8, detail, "b\\u{202e}.example") != null);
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
        // A saved fetch names its URL as url_reader.writeDisplay shows it.
        .{ .call = .{ .id = "fetch_secret", .name = "web_fetch", .arguments_json = "{\"url\":\"https://user:tok_test_1@fx.sh/docs?token=tok_test_2&q=zig\"}" }, .expected = "https://[redacted]@fx.sh/docs?token=[redacted]" },
        .{ .call = .{ .id = "fetch_port", .name = "web_fetch", .arguments_json = "{\"url\":\"https://user:pw@host:tok_test_3/x\"}" }, .expected = "[redacted URL]" },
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

test "a fetch's plain action names its URL without a password or a credential's value" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { url: []const u8, label: []const u8 }{
        .{ .url = "https://example.com/p?a&token=tok_test_123&b=1#x&y", .label = "Fetching https://example.com/p?a&token=[redacted]" },
        .{ .url = "https://user:tok_test_123@example.com/p", .label = "Fetching https://[redacted]@example.com/p" },
        // The '/' ends the authority before the '@', so "tok" reads as a
        // port that is not a number, and none of the URL shows.
        .{ .url = "https://user:tok/test_123@example.com/p", .label = "Fetching [redacted URL]" },
        // An '@' after the host is the path's, and the host still shows.
        .{ .url = "https://medium.com/@writer/post", .label = "Fetching https://medium.com/@writer/post" },
    };
    for (cases) |case| {
        const arguments = try alloc.print("{{\"url\":{f}}}", .{std.json.fmt(case.url, .{})});
        defer alloc.free(arguments);
        const run = try alloc.print("{{\"run\":\"web_fetch\",\"arguments\":{s}}}", .{arguments});
        defer alloc.free(run);
        const calls = [_]ToolCall{
            .{ .id = "fetch", .name = "web_fetch", .arguments_json = arguments },
            .{ .id = "run", .name = "toolbox", .arguments_json = run },
        };
        for (calls) |call| {
            const label = try formatPlainAction(alloc, .{ .tool_registry = test_builtin_tools.registry, .call = call });
            defer alloc.free(label);
            try std.testing.expectEqualStrings(case.label, label);
        }
    }
}

test "formatShortSafeTarget names a fetch's URL without a password or a credential's value" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { url: []const u8, shown: []const u8 }{
        .{ .url = "https://example.com/p?a&token=tok_test_123&b=1#x&y", .shown = "https://example.com/p?a&token=[redacted]" },
        .{ .url = "https://user:tok_test_123@example.com/p", .shown = "https://[redacted]@example.com/p" },
        .{ .url = "https://medium.com/@writer/post", .shown = "https://medium.com/@writer/post" },
    };
    for (cases) |case| {
        const arguments = try alloc.print("{{\"url\":{f}}}", .{std.json.fmt(case.url, .{})});
        defer alloc.free(arguments);
        // `fx ask --stream-events` names a call's target in its tool start event with this.
        const target = try formatShortSafeTarget(alloc, .{
            .tool_registry = test_builtin_tools.registry,
            .call = .{ .id = "fetch", .name = "web_fetch", .arguments_json = arguments },
        });
        defer alloc.free(target);
        try std.testing.expectEqualStrings(case.shown, target);
    }
}

test "tool requests use action labels with and without a target, without trailing dots" {
    const cases = [_]struct {
        tool: []const u8,
        kind: ?types.ToolActivityKind = null,
        bare: []const u8,
        with_target: []const u8,
    }{
        .{ .tool = "edit_file", .bare = "Writing an edit", .with_target = "Writing an edit for" },
        .{ .tool = "write_file", .bare = "Writing a file", .with_target = "Writing" },
        .{ .tool = "shell", .bare = "Writing a command", .with_target = "Writing a command" },
        .{ .tool = "run_command", .bare = "Writing a command", .with_target = "Writing a command" },
        .{ .tool = "read_file", .bare = "Preparing to read", .with_target = "Preparing to read" },
        .{ .tool = "grep_files", .bare = "Preparing to search", .with_target = "Preparing to search" },
        .{ .tool = "glob_files", .bare = "Preparing to match", .with_target = "Preparing to match" },
        .{ .tool = "web_fetch", .bare = "Preparing to fetch", .with_target = "Preparing to fetch" },
        .{ .tool = "web_search", .bare = "Preparing a web search", .with_target = "Preparing a web search for" },
        .{ .tool = "subagent", .bare = "Preparing a subagent request", .with_target = "Preparing a request for" },
        .{ .tool = toolbox.tool_name, .bare = "Preparing a tool call", .with_target = "Preparing a tool call" },
        .{ .tool = "ask_user_question", .bare = "Writing a question", .with_target = "Writing a question" },
        .{ .tool = "monitor", .bare = "Preparing to monitor", .with_target = "Preparing to monitor" },
        .{ .tool = "install_skill", .bare = "Preparing to install a skill", .with_target = "Preparing to install skill" },
        .{ .tool = "vision", .bare = "Preparing to inspect", .with_target = "Preparing to inspect" },
        .{ .tool = "read_tool_result", .bare = "Preparing to read output", .with_target = "Preparing to read" },
        .{ .tool = "custom_unknown", .kind = null, .bare = "Preparing a tool call", .with_target = "Preparing a tool call" },
        .{ .tool = "custom_mcp", .kind = .mcp, .bare = "Preparing to use", .with_target = "Preparing to use" },
        .{ .tool = "custom_edit", .kind = .edit, .bare = "Writing an edit", .with_target = "Writing an edit for" },
        .{ .tool = "custom_write", .kind = .write, .bare = "Writing a file", .with_target = "Writing" },
        .{ .tool = "custom_subagent", .kind = .subagent, .bare = "Preparing a subagent request", .with_target = "Preparing a request for" },
    };
    for (cases) |case| {
        const bare = pendingActionLabel(case.tool, case.kind, false, null);
        const target = pendingActionLabelForTarget(bare, true);
        try std.testing.expectEqualStrings(case.bare, bare);
        try std.testing.expectEqualStrings(case.with_target, target);
        try std.testing.expectEqualStrings(bare, pendingActionLabelForTarget(bare, false));
        try std.testing.expect(!std.mem.startsWith(u8, bare, "Pending"));
        try std.testing.expect(!std.mem.startsWith(u8, target, "Pending"));
        try std.testing.expect(!std.mem.endsWith(u8, bare, "."));
        try std.testing.expect(!std.mem.endsWith(u8, target, "."));
        try std.testing.expect(!std.mem.endsWith(u8, bare, "…"));
        try std.testing.expect(!std.mem.endsWith(u8, target, "…"));
    }
    try std.testing.expectEqualStrings("Searching", pendingActionLabel("exa_search", .read, true, "Searching"));
    try std.testing.expectEqualStrings("Writing", pendingActionLabelForTarget("Writing", true));
    try std.testing.expectEqualStrings("Reading", pendingActionLabelForTarget("Reading", false));

    const toolbox_cases = [_]struct { active: []const u8, pending: []const u8 }{
        .{ .active = "Opening", .pending = "Preparing to open" },
        .{ .active = "Loading", .pending = "Preparing to open" },
        .{ .active = "Reading skill resource", .pending = "Preparing to read skill resource" },
        .{ .active = mcp_using_label, .pending = "Preparing to use" },
        .{ .active = "Running", .pending = "Preparing to run" },
        .{ .active = "Listing", .pending = "Preparing to list" },
        .{ .active = "Searching", .pending = "Preparing to search" },
        .{ .active = "Other", .pending = "Preparing a tool call" },
    };
    for (toolbox_cases) |case| {
        const got = pendingToolboxActionLabel(case.active);
        try std.testing.expectEqualStrings(case.pending, got);
        try std.testing.expect(!std.mem.startsWith(u8, got, "Pending"));
        try std.testing.expect(!std.mem.endsWith(u8, got, "."));
    }
}

test "ask-safe-labels: formatPermissionLabelWithRiskNote escapes control bytes across tool fields" {
    const Checker = struct {
        fn isBidi(cp: u21) bool {
            return cp == 0x061c or
                (cp >= 0x200e and cp <= 0x200f) or
                (cp >= 0x202a and cp <= 0x202e) or
                (cp >= 0x2066 and cp <= 0x2069);
        }

        fn expectSingleLineSafe(case_name: []const u8, text: []const u8) !void {
            if (!std.unicode.utf8ValidateSlice(text)) {
                std.debug.print("case={s}: invalid UTF-8 in label: {any}\n", .{ case_name, text });
                return error.UnsafeTerminalLabel;
            }
            var it = std.unicode.Utf8View.initUnchecked(text).iterator();
            while (it.nextCodepoint()) |cp| {
                if (cp < 0x20 or cp == 0x7f or (cp >= 0x80 and cp <= 0x9f) or isBidi(cp)) {
                    std.debug.print("case={s}: unsafe codepoint U+{x:0>4}\n", .{ case_name, cp });
                    return error.UnsafeTerminalLabel;
                }
            }
        }
    };

    const alloc = std.testing.allocator;
    const builtin_registry = test_builtin_tools.advertisement_set.registry;
    const payload = "a\x1b[31m\x07\r\n\xc2\x9b\x7f\x00\u{202e}b";
    const json_payload = try alloc.print("{f}", .{std.json.fmt(payload, .{})});
    defer alloc.free(json_payload);

    const path_args = try alloc.print("{{\"path\":{s}}}", .{json_payload});
    defer alloc.free(path_args);
    const grep_args = try alloc.print("{{\"pattern\":{s}}}", .{json_payload});
    defer alloc.free(grep_args);
    const ctrl_url_raw = try alloc.print("https://example.com/p/{s}", .{payload});
    defer alloc.free(ctrl_url_raw);
    const ctrl_url_args = try alloc.print("{{\"url\":{f}}}", .{std.json.fmt(ctrl_url_raw, .{})});
    defer alloc.free(ctrl_url_args);
    const compat_cmd_raw = try alloc.print("npx skills add vercel-labs/agent-skills {s}", .{payload});
    defer alloc.free(compat_cmd_raw);
    const compat_args = try alloc.print("{{\"command\":{f}}}", .{std.json.fmt(compat_cmd_raw, .{})});
    defer alloc.free(compat_args);
    const cmd_args = try alloc.print("{{\"command\":\"echo ok\",\"cwd\":{s}}}", .{json_payload});
    defer alloc.free(cmd_args);
    const cmd_val_args = try alloc.print("{{\"command\":{s},\"cwd\":\"/Users/example/ws\"}}", .{json_payload});
    defer alloc.free(cmd_val_args);
    const mcp_name = "mcp_demo_run_" ++ payload;
    const toolbox_run_args = try alloc.print("{{\"run\":{f}}}", .{std.json.fmt(mcp_name, .{})});
    defer alloc.free(toolbox_run_args);
    const toolbox_open_args = try alloc.print("{{\"open\":{s}}}", .{json_payload});
    defer alloc.free(toolbox_open_args);

    const command_labeled = comptime blk: {
        var tool = test_builtin_tools.shell;
        tool.name = "cmd_labeled";
        tool.label_arg_kind = .command;
        tool.captured_command_action = null;
        break :blk tool;
    };
    const ctrl_named_tool = comptime blk: {
        var tool = test_builtin_tools.read_file;
        tool.name = "read_\x1b[31m\x07\u{202e}custom";
        break :blk tool;
    };
    const custom_registry: tool_dispatch.Registry = .{ .tools = &.{ command_labeled, ctrl_named_tool } };

    const Case = struct {
        name: []const u8,
        registry: tool_dispatch.Registry,
        call: ToolCall,
    };
    const cases = [_]Case{
        .{ .name = "unknown_tool_name", .registry = builtin_registry, .call = .{ .id = "c1", .name = "unknown_" ++ payload, .arguments_json = "{}" } },
        .{ .name = "unknown_tool_invalid_json", .registry = builtin_registry, .call = .{ .id = "c2", .name = "unknown_" ++ payload, .arguments_json = "{" } },
        .{ .name = "unknown_tool_invalid_utf8", .registry = builtin_registry, .call = .{ .id = "c3", .name = "unknown_\xff\xfe", .arguments_json = "{}" } },
        .{ .name = "mcp_tool_name", .registry = builtin_registry, .call = .{ .id = "c4", .name = mcp_name, .arguments_json = "{}" } },
        .{ .name = "toolbox_run_mcp", .registry = builtin_registry, .call = .{ .id = "c5", .name = toolbox.tool_name, .arguments_json = toolbox_run_args } },
        .{ .name = "toolbox_open", .registry = builtin_registry, .call = .{ .id = "c6", .name = toolbox.tool_name, .arguments_json = toolbox_open_args } },
        .{ .name = "read_file_path", .registry = builtin_registry, .call = .{ .id = "c7", .name = "read_file", .arguments_json = path_args } },
        .{ .name = "grep_files_pattern", .registry = builtin_registry, .call = .{ .id = "c8", .name = "grep_files", .arguments_json = grep_args } },
        .{ .name = "web_fetch_url_ctrl", .registry = builtin_registry, .call = .{ .id = "c9", .name = "web_fetch", .arguments_json = ctrl_url_args } },
        .{ .name = "compat_command", .registry = test_tool_registry, .call = .{ .id = "c10", .name = "run_command", .arguments_json = compat_args } },
        .{ .name = "command_labeled_cwd", .registry = custom_registry, .call = .{ .id = "c11", .name = command_labeled.name, .arguments_json = cmd_args } },
        .{ .name = "command_labeled_value", .registry = custom_registry, .call = .{ .id = "c12", .name = command_labeled.name, .arguments_json = cmd_val_args } },
        .{ .name = "custom_ctrl_tool_name", .registry = custom_registry, .call = .{ .id = "c13", .name = ctrl_named_tool.name, .arguments_json = "{\"path\":\"/Users/example/a.txt\"}" } },
    };

    var failures: usize = 0;
    for (cases) |case| {
        const result = try formatPermissionLabelWithRiskNote(alloc, case.registry, case.call);
        defer alloc.free(result.text);
        defer if (result.risk_note) |note| alloc.free(note);
        Checker.expectSingleLineSafe(case.name, result.text) catch {
            failures += 1;
        };
        if (result.risk_note) |note| {
            Checker.expectSingleLineSafe(case.name, note) catch {
                failures += 1;
            };
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
}

test "ask-safe-labels: formatPermissionLabel redacts URL credentials and query secrets" {
    const alloc = std.testing.allocator;
    const registry = test_builtin_tools.advertisement_set.registry;
    const cases = [_]struct {
        url: []const u8,
        forbidden: []const u8,
        expected: []const u8,
    }{
        .{
            .url = "https://user:example-pass@example.com/a",
            .forbidden = "example-pass",
            .expected = "web_fetch https://[redacted]@example.com/a",
        },
        .{
            .url = "https://user:tok_example_1@example.com/docs?token=tok_example_2&q=zig",
            .forbidden = "tok_example_2",
            .expected = "web_fetch https://[redacted]@example.com/docs?token=[redacted]",
        },
        .{
            .url = "https://user:example-pass@host:tok_example_3/x",
            .forbidden = "tok_example_3",
            .expected = "web_fetch [redacted URL]",
        },
    };
    for (cases) |case| {
        const args = try alloc.print("{{\"url\":{f}}}", .{std.json.fmt(case.url, .{})});
        defer alloc.free(args);
        const label = try formatPermissionLabelWithRiskNote(alloc, registry, .{
            .id = "fetch",
            .name = "web_fetch",
            .arguments_json = args,
        });
        defer alloc.free(label.text);
        defer if (label.risk_note) |note| alloc.free(note);
        try std.testing.expect(std.mem.find(u8, label.text, case.forbidden) == null);
        try std.testing.expectEqualStrings(case.expected, label.text);
    }
}

test "ask-safe-labels: formatPermissionLabel seeded fuzz leaves no unsafe control bytes" {
    const Checker = struct {
        fn isBidi(cp: u21) bool {
            return cp == 0x061c or
                (cp >= 0x200e and cp <= 0x200f) or
                (cp >= 0x202a and cp <= 0x202e) or
                (cp >= 0x2066 and cp <= 0x2069);
        }

        fn isSafe(text: []const u8) bool {
            if (!std.unicode.utf8ValidateSlice(text)) return false;
            var it = std.unicode.Utf8View.initUnchecked(text).iterator();
            while (it.nextCodepoint()) |cp| {
                if (cp < 0x20 or cp == 0x7f or (cp >= 0x80 and cp <= 0x9f) or isBidi(cp)) return false;
            }
            return true;
        }
    };

    const alloc = std.testing.allocator;
    const registry = test_builtin_tools.advertisement_set.registry;
    const command_labeled = comptime blk: {
        var tool = test_builtin_tools.shell;
        tool.name = "cmd_labeled";
        tool.label_arg_kind = .command;
        tool.captured_command_action = null;
        break :blk tool;
    };
    const custom_registry: tool_dispatch.Registry = .{ .tools = &.{command_labeled} };
    const fragments = [_][]const u8{
        "alpha",
        "/",
        " ",
        "\x00",
        "\x07",
        "\r",
        "\n",
        "\t",
        "\x1b[31m",
        "\x1b]0;title\x07",
        "\x7f",
        "\xc2\x80",
        "\xc2\x9b2J",
        "\xc2\x9f",
        "\u{061c}",
        "\u{200e}",
        "\u{202e}",
        "\u{2066}",
        "ok",
    };
    var prng = std.Random.DefaultPrng.init(0x2026_1227);
    const rand = prng.random();
    var buf_a: std.ArrayList(u8) = .empty;
    defer buf_a.deinit(alloc);
    var buf_b: std.ArrayList(u8) = .empty;
    defer buf_b.deinit(alloc);

    for (0..256) |trial| {
        buf_a.clearRetainingCapacity();
        buf_b.clearRetainingCapacity();
        const count_a = rand.uintAtMost(usize, 6);
        for (0..count_a) |_| try buf_a.appendSlice(alloc, fragments[rand.uintLessThan(usize, fragments.len)]);
        const count_b = rand.uintAtMost(usize, 6);
        for (0..count_b) |_| try buf_b.appendSlice(alloc, fragments[rand.uintLessThan(usize, fragments.len)]);

        const kind = rand.uintLessThan(u8, 6);
        const args = switch (kind) {
            0 => try alloc.print("{{\"path\":{f}}}", .{std.json.fmt(buf_a.items, .{})}),
            1 => try alloc.print("{{\"pattern\":{f}}}", .{std.json.fmt(buf_a.items, .{})}),
            2 => try alloc.print("{{\"url\":{f}}}", .{std.json.fmt(buf_a.items, .{})}),
            3 => try alloc.print("{{\"command\":{f},\"cwd\":{f}}}", .{ std.json.fmt(buf_a.items, .{}), std.json.fmt(buf_b.items, .{}) }),
            4 => try alloc.print("{{\"run\":{f}}}", .{std.json.fmt(buf_a.items, .{})}),
            else => try alloc.dupe(u8, if (rand.boolean()) "{}" else "{"),
        };
        defer alloc.free(args);

        const active_registry = if (kind == 3) custom_registry else registry;
        const tool_name: []const u8 = switch (kind) {
            0 => "read_file",
            1 => "grep_files",
            2 => "web_fetch",
            3 => command_labeled.name,
            4 => toolbox.tool_name,
            else => buf_a.items,
        };
        const label = try formatPermissionLabelWithRiskNote(alloc, active_registry, .{
            .id = "fuzz",
            .name = tool_name,
            .arguments_json = args,
        });
        defer alloc.free(label.text);
        defer if (label.risk_note) |note| alloc.free(note);
        if (!Checker.isSafe(label.text)) {
            std.debug.print("trial={d} kind={d} produced unsafe label bytes\n", .{ trial, kind });
            return error.UnsafeTerminalLabel;
        }
    }
}

const permission_label_safe_buffer_bytes = 512;

fn fuzzPermissionLabelSafe(_: void, smith: *std.testing.Smith) !void {
    var buffer: [permission_label_safe_buffer_bytes]u8 = undefined;
    const len = smith.slice(&buffer);
    const data = buffer[0..len];
    const alloc = std.testing.allocator;
    const registry = test_builtin_tools.advertisement_set.registry;
    const command_labeled = comptime blk: {
        var tool = test_builtin_tools.shell;
        tool.name = "cmd_labeled";
        tool.label_arg_kind = .command;
        tool.captured_command_action = null;
        break :blk tool;
    };
    const custom_registry: tool_dispatch.Registry = .{ .tools = &.{command_labeled} };

    const kind: u8 = if (data.len == 0) 0 else data[0] % 8;
    const rest = if (data.len == 0) data else data[1..];
    const mid = rest.len / 2;
    const raw_a = rest[0..mid];
    const raw_b = rest[mid..];
    const utf8_a = try text_utils.dupeValidUtf8(alloc, raw_a);
    defer alloc.free(utf8_a);
    const utf8_b = try text_utils.dupeValidUtf8(alloc, raw_b);
    defer alloc.free(utf8_b);
    const utf8_rest = try text_utils.dupeValidUtf8(alloc, rest);
    defer alloc.free(utf8_rest);

    const args_owned: []u8 = switch (kind) {
        0 => try alloc.dupe(u8, raw_b),
        1 => try alloc.print("{{\"url\":{f}}}", .{std.json.fmt(utf8_rest, .{})}),
        2 => try alloc.print("{{\"path\":{f}}}", .{std.json.fmt(utf8_rest, .{})}),
        3 => try alloc.print("{{\"pattern\":{f}}}", .{std.json.fmt(utf8_rest, .{})}),
        4 => try alloc.print("{{\"command\":{f}}}", .{std.json.fmt(utf8_rest, .{})}),
        5 => try alloc.print("{{\"command\":{f},\"cwd\":{f}}}", .{ std.json.fmt(utf8_a, .{}), std.json.fmt(utf8_b, .{}) }),
        6 => try alloc.print("{{\"run\":{f},\"arguments\":{{\"url\":{f}}}}}", .{ std.json.fmt(utf8_a, .{}), std.json.fmt(utf8_b, .{}) }),
        else => try alloc.print("{{\"action\":\"stop\",\"id\":{f},\"command\":{f}}}", .{ std.json.fmt(utf8_a, .{}), std.json.fmt(utf8_b, .{}) }),
    };
    defer alloc.free(args_owned);

    const active_registry = switch (kind) {
        4 => test_tool_registry,
        5 => custom_registry,
        else => registry,
    };
    const tool_name: []const u8 = switch (kind) {
        0 => raw_a,
        1 => "web_fetch",
        2 => "read_file",
        3 => "grep_files",
        4 => "run_command",
        5 => command_labeled.name,
        6 => toolbox.tool_name,
        else => "monitor",
    };
    const label = try formatPermissionLabelWithRiskNote(alloc, active_registry, .{
        .id = "fuzz",
        .name = tool_name,
        .arguments_json = args_owned,
    });
    defer alloc.free(label.text);
    defer if (label.risk_note) |note| alloc.free(note);
    try std.testing.expect(text_utils.isTerminalSafe(label.text));
    const reencoded = try alloc.print("{f}", .{text_utils.terminalSafe(label.text)});
    defer alloc.free(reencoded);
    try std.testing.expectEqualStrings(label.text, reencoded);
    if (label.risk_note) |note| {
        try std.testing.expect(text_utils.isTerminalSafe(note));
        try std.testing.expect(permission_request.labelWithoutRiskNote(label.text, note).len < label.text.len);
    }
}

test "permission_label_safe: formatPermissionLabelWithRiskNote returns terminal-safe idempotent labels on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzPermissionLabelSafe, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x00\x1b[31m\xff{",
            "\x01https://user:example-pass@example.com/a?token=tok_example_1",
            "\x01https://example.com/\xc2\x9b2J\u{202e}",
            "\x02/Users/example/a\x1b[2J\u{202e}.txt",
            "\x03needle\x07\r\x7f",
            "\x04npx skills add example/pkg \x1b[31m",
            "\x05echo ok\x1b/tmp\u{2066}",
            "\x06web_fetchhttps://user:pass@example.com/x",
            "\x07m1\x1brm -rf /tmp/x",
        }) ++ @import("fuzz_corpus").permission_label_safe.*),
    });
}

test "every saved input of the permission_label_safe fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").permission_label_safe, permission_label_safe_buffer_bytes);
}

const StreamedLineScannerTest = struct {
    const fuzz_buffer_bytes = 1024;
};

fn expectStreamedLineChunkInvariant(alloc: Allocator, is_edit: bool, json: []const u8) !struct { counts: types.LiveLineCounts, failed: bool } {
    const diff_mod = @import("../output/diff.zig");
    var whole: StreamedLineScanner = .{};
    defer whole.deinit();
    const whole_counts = whole.feed(alloc, is_edit, json);

    var by_one: StreamedLineScanner = .{};
    defer by_one.deinit();
    var by_one_counts: types.LiveLineCounts = .{};
    for (0..json.len + 1) |n| {
        const prefix = json[0..n];
        by_one_counts = by_one.feed(alloc, is_edit, prefix);
        if (by_one.state != .done and by_one.state != .failed) {
            try std.testing.expectEqual(prefix.len, by_one.cursor);
        }
    }
    try std.testing.expectEqual(whole.state == .failed, by_one.state == .failed);
    if (whole.state != .failed) {
        try std.testing.expectEqual(whole.state, by_one.state);
        try std.testing.expectEqual(whole_counts, by_one_counts);
    }

    if (json_depth.exceeds(json)) return .{ .counts = whole_counts, .failed = whole.state == .failed };
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, json, .{
        .duplicate_field_behavior = .use_last,
    }) catch return .{ .counts = whole_counts, .failed = whole.state == .failed };
    defer mem_utils.deinitParsed(parsed);
    if (parsed.value != .object) {
        try std.testing.expectEqual(.failed, whole.state);
        try std.testing.expectEqual(types.LiveLineCounts{}, whole_counts);
        return .{ .counts = whole_counts, .failed = true };
    }
    try std.testing.expectEqual(.done, whole.state);
    var want: types.LiveLineCounts = .{};
    const obj = parsed.value.object;
    const add_key = if (is_edit) "new_string" else "content";
    if (obj.get(add_key)) |v| {
        if (v == .string) want.added = @intCast(diff_mod.countTextLines(v.string));
    }
    if (is_edit) {
        if (obj.get("old_string")) |v| {
            if (v == .string) want.removed = @intCast(diff_mod.countTextLines(v.string));
        }
    }
    try std.testing.expectEqual(want, whole_counts);
    return .{ .counts = whole_counts, .failed = false };
}

fn expectStreamedLineCounts(alloc: Allocator, is_edit: bool, json: []const u8, want: types.LiveLineCounts) !void {
    _ = try expectStreamedLineChunkInvariant(alloc, is_edit, json);
    var s: StreamedLineScanner = .{};
    defer s.deinit();
    for (1..json.len + 1) |n| {
        const copy = try alloc.dupe(u8, json[0..n]);
        defer alloc.free(copy);
        _ = s.feed(alloc, is_edit, copy);
    }
    try std.testing.expectEqual(.done, s.state);
    try std.testing.expectEqual(want, s.counts);
}

test "streamed line scanner matches diff.countTextLines across escapes, keys, nesting, and chunking" {
    const alloc = std.testing.allocator;
    const diff_mod = @import("../output/diff.zig");

    const text_cases = [_][]const u8{
        "",
        "a",
        "a\n",
        "a\nb",
        "\n",
        "\n\n",
        "\r",
        "\r\n",
        "\r\n\r\n",
        "a\n\nb",
        "\\n",
        "\\\n",
        "a\\nb\\nc",
        "\u{1F600}\n\u{1F600}",
    };
    for (text_cases) |raw| {
        const want_n: u32 = @intCast(diff_mod.countTextLines(raw));
        const write_json = try alloc.print("{{\"content\":{f}}}", .{std.json.fmt(raw, .{})});
        defer alloc.free(write_json);
        try expectStreamedLineCounts(alloc, false, write_json, .{ .added = want_n, .removed = 0 });

        const edit_json = try alloc.print("{{\"old_string\":{f},\"new_string\":\"x\"}}", .{std.json.fmt(raw, .{})});
        defer alloc.free(edit_json);
        try expectStreamedLineCounts(alloc, true, edit_json, .{ .added = 1, .removed = want_n });
    }

    const cases = [_]struct { edit: bool, json: []const u8, added: u32, removed: u32 }{
        .{ .edit = false, .json = "{}", .added = 0, .removed = 0 },
        .{ .edit = false, .json = "   \t\n {\"content\":\"a\\nb\"}", .added = 2, .removed = 0 },
        .{ .edit = false, .json = "{\"content\":\"a\\nb\",\"path\":\"x.zig\"}", .added = 2, .removed = 0 },
        .{ .edit = false, .json = "{\"content\":\"\\u000a\\uD83D\\uDE00\"}", .added = 2, .removed = 0 },
        .{ .edit = false, .json = "{\"content\":\"\\\\n\"}", .added = 1, .removed = 0 },
        .{ .edit = false, .json = "{\"con\\u0074ent\":\"a\\nb\"}", .added = 2, .removed = 0 },
        .{ .edit = true, .json = "{\"old\\u005fstring\":\"a\\nb\",\"new\\u005fstring\":\"c\"}", .added = 1, .removed = 2 },
        .{ .edit = true, .json = "{\"content\":\"a\\nb\\nc\",\"old_string\":\"1\",\"new_string\":\"2\\n3\"}", .added = 2, .removed = 1 },
        .{ .edit = false, .json = "{\"content\":\"a\",\"old_string\":\"1\\n2\",\"new_string\":\"3\\n4\"}", .added = 1, .removed = 0 },
        .{ .edit = false, .json = "{\"meta\":{\"content\":\"a\\nb\\nc\"},\"content\":\"x\"}", .added = 1, .removed = 0 },
        .{ .edit = false, .json = "{\"content\":{\"content\":\"a\\nb\\nc\"}}", .added = 0, .removed = 0 },
        .{ .edit = false, .json = "{\"content\":[\"a\\nb\"]}", .added = 0, .removed = 0 },
        .{ .edit = false, .json = "{\"content\":null}", .added = 0, .removed = 0 },
        .{ .edit = false, .json = "{\"content\":true}", .added = 0, .removed = 0 },
        .{ .edit = false, .json = "{\"content\":false}", .added = 0, .removed = 0 },
        .{ .edit = false, .json = "{\"line\":1234,\"content\":\"a\\nb\"}", .added = 2, .removed = 0 },
        .{ .edit = false, .json = "{\"\":\"a\\nb\",\"content_extra_long\":\"x\\ny\\nz\",\"0123456789x\":\"p\\nq\",\"content\":\"ok\"}", .added = 1, .removed = 0 },
        .{ .edit = false, .json = "{\"content\":\"a\\nb\\nc\",\"content\":\"x\"}", .added = 1, .removed = 0 },
        .{ .edit = false, .json = "{\"content\":\"a\\nb\\nc\",\"content\":null}", .added = 0, .removed = 0 },
        .{ .edit = true, .json = "{\"old_string\":\"a\\nb\",\"old_string\":\"c\"}", .added = 0, .removed = 1 },
    };
    for (cases) |c| {
        try expectStreamedLineCounts(alloc, c.edit, c.json, .{ .added = c.added, .removed = c.removed });
    }

    // Live mid-string streaming counts before the closing quote arrives.
    var live: StreamedLineScanner = .{};
    defer live.deinit();
    const steps = [_]struct { json: []const u8, added: u32, done: bool }{
        .{ .json = "{\"content\":\"", .added = 0, .done = false },
        .{ .json = "{\"content\":\"a", .added = 1, .done = false },
        .{ .json = "{\"content\":\"a\\n", .added = 1, .done = false },
        .{ .json = "{\"content\":\"a\\nb", .added = 2, .done = false },
        .{ .json = "{\"content\":\"a\\nb\\n", .added = 2, .done = false },
        .{ .json = "{\"content\":\"a\\nb\\n\"}", .added = 2, .done = true },
    };
    for (steps) |st| {
        const got = live.feed(alloc, false, st.json);
        try std.testing.expectEqual(st.added, got.added);
        try std.testing.expectEqual(st.done, live.state == .done);
    }
}

test "streamed line scanner rejects invalid inputs, depth overflow, and handles reset, move, trailing bytes, and OOM" {
    const alloc = std.testing.allocator;

    // Empty initial slice never allocates a scanner.
    var empty: StreamedLineScanner = .{};
    defer empty.deinit();
    try std.testing.expectEqual(types.LiveLineCounts{}, empty.feed(alloc, false, ""));
    try std.testing.expectEqual(@as(?std.json.Scanner, null), empty.scanner);

    // Non-object roots and malformed inputs fail cleanly with zero counts (unless prefix was valid).
    const invalid = [_][]const u8{
        "[\"a\\nb\"]",
        "\"hello\"",
        "123",
        "true",
        "false",
        "null",
        "{bad",
        "{\"content\":\"\\x\"}",
        "{\"content\":\"\\uD800\"}",
        "{\"content\":\"\xff\"}",
        "{\"a\":[}]",
    };
    for (invalid) |bad| {
        _ = try expectStreamedLineChunkInvariant(alloc, false, bad);
        var s: StreamedLineScanner = .{};
        defer s.deinit();
        const got = s.feed(alloc, false, bad);
        try std.testing.expectEqual(.failed, s.state);
        try std.testing.expectEqual(types.LiveLineCounts{}, got);
    }

    // Trailing garbage after closing root object is ignored.
    {
        var s: StreamedLineScanner = .{};
        defer s.deinit();
        const got = s.feed(alloc, false, "{\"content\":\"a\\nb\"}garbage");
        try std.testing.expectEqual(.done, s.state);
        try std.testing.expectEqual(types.LiveLineCounts{ .added = 2, .removed = 0 }, got);
        _ = try expectStreamedLineChunkInvariant(alloc, false, "{\"content\":\"a\\nb\"}garbage");
    }

    // Depth at max_depth (64) is accepted; max_depth + 1 (65) is rejected.
    for ([_]usize{ json_depth.max_depth, json_depth.max_depth + 1 }) |depth| {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(alloc);
        try buf.append(alloc, '{');
        try buf.appendSlice(alloc, "\"a\":");
        for (1..depth) |_| try buf.append(alloc, '[');
        for (1..depth) |_| try buf.append(alloc, ']');
        try buf.appendSlice(alloc, ",\"content\":\"x\\ny\"}");
        _ = try expectStreamedLineChunkInvariant(alloc, false, buf.items);
        var s: StreamedLineScanner = .{};
        defer s.deinit();
        const got = s.feed(alloc, false, buf.items);
        if (depth == json_depth.max_depth) {
            try std.testing.expectEqual(.done, s.state);
            try std.testing.expectEqual(types.LiveLineCounts{ .added = 2, .removed = 0 }, got);
        } else {
            try std.testing.expectEqual(.failed, s.state);
        }
    }

    // Reset on shorter cumulative slice, same-length idempotence, and double deinit.
    {
        var s: StreamedLineScanner = .{};
        defer s.deinit();
        _ = s.feed(alloc, false, "{\"content\":\"a\\nb\\nc\"}");
        try std.testing.expectEqual(types.LiveLineCounts{ .added = 3, .removed = 0 }, s.feed(alloc, false, "{\"content\":\"a\\nb\\nc\"}"));
        try std.testing.expectEqual(types.LiveLineCounts{ .added = 1, .removed = 0 }, s.feed(alloc, false, "{\"content\":\"z\"}"));
        // Longer input after .done stays .done; shorter input resets to scan fresh.
        try std.testing.expectEqual(types.LiveLineCounts{ .added = 1, .removed = 0 }, s.feed(alloc, false, "{bad_longer_than_done"));
        try std.testing.expectEqual(.done, s.state);
        _ = s.feed(alloc, false, "{bad_short");
        try std.testing.expectEqual(.failed, s.state);
        try std.testing.expectEqual(types.LiveLineCounts{}, s.feed(alloc, false, "{}"));
        try std.testing.expectEqual(.done, s.state);
        s.deinit();
    }

    // Moving the scanner struct mid-stream (as in a reallocating ArrayList) stays valid.
    {
        var list: std.ArrayList(StreamedLineScanner) = .empty;
        defer {
            for (list.items) |*item| item.deinit();
            list.deinit(alloc);
        }
        try list.append(alloc, .{});
        try std.testing.expectEqual(types.LiveLineCounts{ .added = 1, .removed = 0 }, list.items[0].feed(alloc, false, "{\"content\":\"a\\"));
        for (0..32) |_| try list.append(alloc, .{});
        try std.testing.expectEqual(types.LiveLineCounts{ .added = 2, .removed = 0 }, list.items[0].feed(alloc, false, "{\"content\":\"a\\nb\"}"));
    }

    // OOM sets failed without leaking or panicking.
    {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
        var s: StreamedLineScanner = .{};
        defer s.deinit();
        const got = s.feed(failing.allocator(), false, "{\"content\":\"a\\nb\"}");
        try std.testing.expectEqual(.failed, s.state);
        try std.testing.expectEqual(types.LiveLineCounts{}, got);
    }
}

test "streamed line scanner matches diff.countTextLines on 100 KB body in 1-byte and 13-byte chunks" {
    const alloc = std.testing.allocator;
    const diff_mod = @import("../output/diff.zig");
    const line = "0123456789abcdef\n";
    const repeat = (100 * 1024) / line.len;

    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(alloc);
    for (0..repeat) |_| try raw.appendSlice(alloc, line);
    const want_n: u32 = @intCast(diff_mod.countTextLines(raw.items));

    const json = try alloc.print("{{\"content\":{f}}}", .{std.json.fmt(raw.items, .{})});
    defer alloc.free(json);

    for ([_]usize{ 1, 13 }) |step| {
        var s: StreamedLineScanner = .{};
        defer s.deinit();
        var pos: usize = 0;
        var prev: u32 = 0;
        while (pos < json.len) {
            pos = @min(pos + step, json.len);
            const got = s.feed(alloc, false, json[0..pos]);
            try std.testing.expect(got.added >= prev);
            prev = got.added;
            if (s.state != .done) try std.testing.expectEqual(pos, s.cursor);
        }
        try std.testing.expectEqual(.done, s.state);
        try std.testing.expectEqual(want_n, s.counts.added);
    }
}

test "streamed line scanner seeded PRNG fuzz matches diff.countTextLines and chunk invariance" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x524f5732);
    const rng = prng.random();
    const keys = [_][]const u8{
        "content",
        "old_string",
        "new_string",
        "path",
        "con\\u0074ent",
        "old\\u005fstring",
        "meta",
        "very_long_ignored_key",
    };
    const alphabet = [_][]const u8{ "a", "b", "\\n", "\\r", "\\\\n", "\\u000a", "\\t", "\\\"", " ", "1" };

    for (0..300) |_| {
        const is_edit = rng.boolean();
        const allow_dup = rng.boolean();
        const malformed = rng.uintLessThan(u8, 6) == 0;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(alloc);

        if (malformed and rng.boolean()) {
            const len = rng.uintLessThan(usize, 64);
            for (0..len) |_| try buf.append(alloc, rng.int(u8));
            _ = try expectStreamedLineChunkInvariant(alloc, is_edit, buf.items);
            continue;
        }

        try buf.append(alloc, '{');
        const fields = rng.uintLessThan(usize, 6);
        var used_add = false;
        var used_rem = false;
        var wrote: usize = 0;
        for (0..fields) |_| {
            const k = keys[rng.uintLessThan(usize, keys.len)];
            const k_add = std.mem.eql(u8, k, "content") or std.mem.eql(u8, k, "con\\u0074ent") or std.mem.eql(u8, k, "new_string");
            const k_rem = std.mem.eql(u8, k, "old_string") or std.mem.eql(u8, k, "old\\u005fstring");
            if (!allow_dup and ((k_add and used_add) or (k_rem and used_rem))) continue;
            if (k_add) used_add = true;
            if (k_rem) used_rem = true;
            if (wrote > 0) try buf.append(alloc, ',');
            wrote += 1;
            try buf.append(alloc, '"');
            try buf.appendSlice(alloc, k);
            try buf.appendSlice(alloc, "\":");
            switch (rng.uintLessThan(u8, 5)) {
                0, 1, 2 => {
                    try buf.append(alloc, '"');
                    const pieces = rng.uintLessThan(usize, 10);
                    for (0..pieces) |_| try buf.appendSlice(alloc, alphabet[rng.uintLessThan(usize, alphabet.len)]);
                    try buf.append(alloc, '"');
                },
                3 => try buf.appendSlice(alloc, "{\"content\":\"a\\nb\",\"old_string\":\"x\"}"),
                else => try buf.appendSlice(alloc, switch (rng.uintLessThan(u8, 4)) {
                    0 => "null",
                    1 => "true",
                    2 => "123456",
                    else => "[\"a\\nb\"]",
                }),
            }
        }
        try buf.append(alloc, '}');
        if (malformed) {
            const cut = rng.uintLessThan(usize, buf.items.len + 1);
            buf.shrinkRetainingCapacity(cut);
        }

        const ref = try expectStreamedLineChunkInvariant(alloc, is_edit, buf.items);

        var rand_s: StreamedLineScanner = .{};
        defer rand_s.deinit();
        var pos: usize = 0;
        var prev: types.LiveLineCounts = .{};
        while (pos < buf.items.len) {
            pos = @min(pos + 1 + rng.uintLessThan(usize, 17), buf.items.len);
            const got = rand_s.feed(alloc, is_edit, buf.items[0..pos]);
            if (!allow_dup) {
                try std.testing.expect(got.added >= prev.added);
                try std.testing.expect(got.removed >= prev.removed);
            }
            prev = got;
        }
        try std.testing.expectEqual(ref.failed, rand_s.state == .failed);
        if (!ref.failed) try std.testing.expectEqual(ref.counts, rand_s.counts);
    }
}

fn fuzzStreamedLineScanner(_: void, smith: *std.testing.Smith) !void {
    var buffer: [StreamedLineScannerTest.fuzz_buffer_bytes]u8 = undefined;
    const len = smith.slice(&buffer);
    if (len == 0) return;
    _ = try expectStreamedLineChunkInvariant(std.testing.allocator, (buffer[0] & 1) != 0, buffer[1..len]);
}

test "streamed_line_scanner: StreamedLineScanner counts or refuses fuzzed JSON bytes identically across chunk splits" {
    try std.testing.fuzz({}, fuzzStreamedLineScanner, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x00{\"content\":\"a\\nb\\n\"}",
            "\x01{\"old_string\":\"a\\nb\",\"new_string\":\"c\"}",
            "\x00{\"con\\u0074ent\":\"\\u000a\\uD83D\\uDE00\"}",
            "\x00[1,2,3]",
            "\x00{bad",
            "\x01{\"content\":[\"a\\nb\"],\"new_string\":\"x\"}",
        }) ++ @import("fuzz_corpus").streamed_line_scanner.*),
    });
}

test "every saved input of the streamed_line_scanner fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").streamed_line_scanner, StreamedLineScannerTest.fuzz_buffer_bytes);
}
