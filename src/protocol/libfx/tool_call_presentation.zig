const std = @import("std");
const toolbox = @import("../../libfx/lib.zig").toolbox;
const acp_types = @import("../acp/types.zig");
const tool_dispatch = @import("../../libfx/lib.zig").tool_dispatch;
const tool_presentation = @import("../../libfx/lib.zig").tool_presentation;
const tool_result_errors = @import("../../libfx/lib.zig").tool_result_errors;
const text_utils = @import("../../libfx/lib.zig").text_utils;
const debug_trace = @import("../../libfx/lib.zig").debug_trace;
const types = @import("../../libfx/lib.zig").types;
const catalog_state = @import("../../libfx/lib.zig").catalog_state;
const json_decode = @import("../../libfx/lib.zig").json_decode;

const Allocator = std.mem.Allocator;
const ToolCall = types.ToolCall;

/// Maps an internal tool name to the public ACP-facing name.
pub fn acpToolName(tool_name: []const u8) []const u8 {
    return if (tool_presentation.isProviderSearchAlias(tool_name)) "web_search" else tool_name;
}

pub fn mapToolKind(tool_name: []const u8) acp_types.ToolCallKind {
    if (tool_presentation.isProviderSearchAlias(tool_name)) return .search;
    if (std.mem.eql(u8, tool_name, "glob_files")) return .read;
    if (std.mem.eql(u8, tool_name, "grep_files")) return .search;
    if (std.mem.eql(u8, tool_name, "read_file")) return .read;
    if (std.mem.eql(u8, tool_name, "web_fetch")) return .fetch;
    if (std.mem.eql(u8, tool_name, "web_search")) return .search;
    if (std.mem.eql(u8, tool_name, "write_file")) return .edit;
    if (std.mem.eql(u8, tool_name, "edit_file")) return .edit;
    if (std.mem.eql(u8, tool_name, "shell")) return .execute;
    if (std.mem.eql(u8, tool_name, "terminal")) return .execute;
    if (std.mem.eql(u8, tool_name, "run_command")) return .execute;
    if (std.mem.eql(u8, tool_name, "install_skill")) return .other;
    return .other;
}

pub fn describeToolTitle(registry: tool_dispatch.Registry, arena: Allocator, call: ToolCall) ![]const u8 {
    if (registry.lookup(call.name)) |tool| {
        if (try tool_presentation.formatSubagentPlainAction(arena, call, .identity)) |title| return title;
        // A read's input is an opaque handle, so its verb alone says nothing
        // about what it reads.
        if (tool.executor_kind == .read_tool_result) {
            return tool_presentation.formatPlainAction(arena, .{ .tool_registry = registry, .call = call });
        }
    }
    if (tool_presentation.isProviderSearchAlias(call.name)) {
        return tool_presentation.formatPlainAction(arena, .{
            .tool_registry = registry,
            .call = call,
        });
    }
    if (tool_dispatch.toolCallPresentation(registry, call)) |presentation| {
        return arena.print("{s}", .{presentation.action_label});
    }
    return arena.print("{f}", .{text_utils.terminalSafe(call.name)});
}

/// The call an editor is shown for `call`: for a toolbox run, the tool it
/// runs with that tool's arguments, under the toolbox call's id; any other
/// call as it is. Opening and searching show as toolbox, an internal tool.
pub fn shownCall(arena: Allocator, call: ToolCall) Allocator.Error!ToolCall {
    const run = (try toolbox.carriedCall(arena, call.name, call.arguments_json)) orelse return call;
    var shown = call;
    shown.name = run.name;
    shown.arguments_json = run.arguments_json;
    return shown;
}

pub const ToolCallPresentation = struct {
    title: []const u8,
    meta: acp_types.ToolCallMeta,
};

/// Title and host metadata for one tool call. `mcp_identity`, resolved from
/// the session's MCP catalog for names outside the tool registry, gives MCP
/// calls the server's display title or the tool's own name. Out of memory
/// reaches the caller; other title failures show the generic "Tool call".
pub fn describeToolCall(
    registry: tool_dispatch.Registry,
    arena: Allocator,
    call: ToolCall,
    mcp_identity: ?catalog_state.ToolIdentity,
) Allocator.Error!ToolCallPresentation {
    if (registry.lookup(call.name)) |tool| {
        const title = try describeTitleOrGeneric(registry, arena, call);
        // A run outside this machine says where after the verb, as fx ask's row does.
        const phrase = if (call.command_placement) |placement| placement.runnerPhrase() else null;
        return .{
            .title = if (phrase) |runner| try arena.print("{s} {s}", .{ title, runner }) else title,
            .meta = .{ .internal = tool.internal },
        };
    }
    if (mcp_identity) |identity| {
        // The MCP server chose this text; a plain one is shown as it is.
        const shown = identity.title orelse identity.tool;
        return .{
            .title = if (text_utils.isTerminalSafe(shown)) shown else try arena.print("{f}", .{text_utils.terminalSafe(shown)}),
            .meta = .{ .mcp = .{ .server = identity.server, .tool = identity.tool } },
        };
    }
    return .{ .title = try describeTitleOrGeneric(registry, arena, call), .meta = .{} };
}

fn describeTitleOrGeneric(registry: tool_dispatch.Registry, arena: Allocator, call: ToolCall) Allocator.Error![]const u8 {
    return describeToolTitle(registry, arena, call) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => "Tool call",
    };
}

/// The fields of a shell result (`formatSnapshotRaw` in
/// src/tools/shell/shell.zig) that a finished call's update shows.
const ShellResultView = struct {
    state: []const u8,
    output_delta: []const u8,
    output_truncated: bool = false,
    notice: ?[]const u8 = null,
};

const shell_output_cut_marker = "... output truncated ...";

/// Content for a finished `shell` call's tool_call_update, live or replayed.
/// The model receives a JSON result, but the client is shown what the command
/// printed: the snapshot fallback notice on its own line when the result
/// carries one, then the output under the same preview contract as other
/// tools, marked when the preview or the shell cut it. Returns null unless
/// `tool_name` is `shell` and `output` is a shell result, so the caller keeps
/// the generic preview. Caller owns the returned text.
pub fn shellUpdateContentText(
    alloc: Allocator,
    tool_name: []const u8,
    output: []const u8,
) Allocator.Error!?[]u8 {
    if (!std.mem.eql(u8, tool_name, "shell")) return null;
    const parsed = json_decode.parseFromSlice(
        ShellResultView,
        alloc,
        output,
        .{ .ignore_unknown_fields = true },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    const view = parsed.value;
    const preview = toolUpdateContentText(false, view.output_delta);
    // The preview is a prefix of the output unless the output was replaced by
    // the unsafe-bytes notice, which is never marked as cut.
    const cut = preview.ptr == view.output_delta.ptr and
        (view.output_truncated or preview.len < view.output_delta.len);
    const marker_break: []const u8 = if (cut and preview.len > 0 and preview[preview.len - 1] != '\n') "\n" else "";
    return try std.mem.concat(alloc, u8, &.{
        view.notice orelse "",
        if (view.notice != null) "\n" else "",
        preview,
        marker_break,
        if (cut) shell_output_cut_marker else "",
    });
}

/// Applies the live path's tool_call_update content contract: unsafe bytes are
/// replaced with a notice, permission-denied and review-held failures keep
/// their full text, and everything else is clipped to the 200-byte preview.
pub fn toolUpdateContentText(is_failure: bool, output: []const u8) []const u8 {
    if (!text_utils.isModelSafeText(output)) {
        debug_trace.logf(
            "acp",
            "tool update omitted binary or non-utf8 output bytes={d}",
            .{output.len},
        );
        return "binary or non-utf8 tool output omitted";
    }
    if (is_failure and
        (tool_result_errors.isToolPermissionDeniedOutput(output) or
            tool_result_errors.isToolReviewHeldOutput(output)))
    {
        return output;
    }
    return text_utils.utf8PrefixByBytes(output, 200);
}

test "toolUpdateContentText clips long output and guards unsafe bytes" {
    const long = text_utils.repeat("x", 500);
    const clipped = toolUpdateContentText(false, long);
    try std.testing.expectEqual(@as(usize, 200), clipped.len);

    const unsafe = toolUpdateContentText(false, "ok\xFF\xFEbinary");
    try std.testing.expectEqualStrings("binary or non-utf8 tool output omitted", unsafe);

    const denied_json = "{\"error\":{\"type\":\"tool_permission_denied\",\"tool_name\":\"run_command\",\"message\":\"Permission denied by user\",\"reason\":\"user_denied\"}}";
    const denied = toolUpdateContentText(true, denied_json);
    try std.testing.expectEqualStrings(denied_json, denied);
}

fn expectNoControlBytes(text: []const u8) !void {
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    for (text, 0..) |byte, index| {
        try std.testing.expect(byte >= 0x20 and byte != 0x7f);
        if (byte == 0xc2 and index + 1 < text.len) try std.testing.expect(text[index + 1] < 0x80 or text[index + 1] > 0x9f);
    }
}

// A title is text fx writes for the client to show (`title` in the ACP tool
// call), so a name or MCP title from outside fx shows its control bytes as
// visible escapes; `name` and `rawInput` stay as the call sent them.
test "an ACP tool call title escapes a tool name and an MCP title from outside fx" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = tool_dispatch.Registry{ .tools = &.{} };
    const hostile = "evil\x1b]2;T\x07\x1b[31m\x1b]52;c;QQ==\x07\u{9b}\x7f\xff";

    const unknown = try describeToolCall(registry, arena, .{ .id = "unknown", .name = hostile, .arguments_json = "{}" }, null);
    try expectNoControlBytes(unknown.title);
    try std.testing.expect(std.mem.find(u8, unknown.title, "\\x1b]2;T\\x07") != null);

    const titled = try describeToolCall(registry, arena, .{ .id = "mcp", .name = "mcp_srv_tool", .arguments_json = "{}" }, .{
        .server = try arena.dupe(u8, "srv"),
        .tool = try arena.dupe(u8, "tool"),
        .title = try arena.dupe(u8, hostile),
    });
    try expectNoControlBytes(titled.title);
    try std.testing.expect(std.mem.find(u8, titled.title, "\\x1b]2;T\\x07") != null);

    const untitled = try describeToolCall(registry, arena, .{ .id = "mcp", .name = "mcp_srv_tool", .arguments_json = "{}" }, .{
        .server = try arena.dupe(u8, "srv"),
        .tool = try arena.dupe(u8, hostile),
    });
    try expectNoControlBytes(untitled.title);
    try std.testing.expect(std.mem.find(u8, untitled.title, "\\x1b]2;T\\x07") != null);

    // Plain text reads as before.
    try std.testing.expectEqualStrings("plain_tool", (try describeToolCall(registry, arena, .{ .id = "plain", .name = "plain_tool", .arguments_json = "{}" }, null)).title);
    try std.testing.expectEqualStrings("Plain Title", (try describeToolCall(registry, arena, .{ .id = "mcp", .name = "mcp_srv_tool", .arguments_json = "{}" }, .{
        .server = try arena.dupe(u8, "srv"),
        .tool = try arena.dupe(u8, "tool"),
        .title = try arena.dupe(u8, "Plain Title"),
    })).title);
}

fn expectShellUpdateContent(expected: ?[]const u8, tool_name: []const u8, output: []const u8) !void {
    const actual = try shellUpdateContentText(std.testing.allocator, tool_name, output);
    defer if (actual) |text| std.testing.allocator.free(text);
    if (expected) |text| {
        try std.testing.expectEqualStrings(text, actual orelse return error.TestExpectedShellContent);
    } else {
        try std.testing.expect(actual == null);
    }
}

test "shell update content shows the command output instead of the result JSON" {
    try expectShellUpdateContent(
        "hello-42\n",
        "shell",
        "{\"session_id\":null,\"state\":\"completed\",\"output_truncated\":false,\"full_output_handle\":\"fx-command-replay-1.bin\",\"exit_code\":0,\"error\":null,\"output_delta\":\"hello-42\\n\"}",
    );
    try expectShellUpdateContent(
        "",
        "shell",
        "{\"state\":\"completed\",\"output_truncated\":false,\"exit_code\":4,\"output_delta\":\"\"}",
    );
    try expectShellUpdateContent(
        "shell snapshot unavailable (x); startup files run for every command\nhello\n",
        "shell",
        "{\"state\":\"completed\",\"output_delta\":\"hello\\n\",\"notice\":\"shell snapshot unavailable (x); startup files run for every command\"}",
    );
    // Output that merely prints the notice key is output, not a notice.
    try expectShellUpdateContent(
        ",\"notice\":\"x\"",
        "shell",
        "{\"state\":\"completed\",\"output_delta\":\",\\\"notice\\\":\\\"x\\\"\"}",
    );
}

test "shell update content keeps the preview bound and marks cut output" {
    const long = text_utils.repeat("x", 500);
    try expectShellUpdateContent(
        text_utils.repeat("x", 200) ++ "\n" ++ shell_output_cut_marker,
        "shell",
        "{\"state\":\"completed\",\"output_truncated\":false,\"output_delta\":\"" ++ long ++ "\"}",
    );
    // The shell already cut the output before the model saw it.
    try expectShellUpdateContent(
        "tail\n" ++ shell_output_cut_marker,
        "shell",
        "{\"state\":\"completed\",\"output_truncated\":true,\"output_delta\":\"tail\\n\"}",
    );
    try expectShellUpdateContent(
        "binary or non-utf8 tool output omitted",
        "shell",
        "{\"state\":\"completed\",\"output_truncated\":true,\"output_delta\":\"ok\\u0000binary\"}",
    );
}

test "shell update content leaves other results to the generic preview" {
    const result = "{\"state\":\"completed\",\"output_delta\":\"hello\\n\"}";
    try expectShellUpdateContent(null, "read_file", result);
    try expectShellUpdateContent(null, "shell", "{\"exit_code\":0}");
    try expectShellUpdateContent(
        null,
        "shell",
        "{\"error\":{\"type\":\"tool_permission_denied\",\"tool_name\":\"shell\",\"message\":\"Permission denied by user\"}}",
    );
    try expectShellUpdateContent(null, "shell", "{\"state\":\"completed\",\"output_delta\":\"cut mid-str");
    try expectShellUpdateContent(null, "shell", "shell result is unavailable");
}
