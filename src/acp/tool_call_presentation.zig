const std = @import("std");
const toolbox = @import("../core/tooling/toolbox.zig");
const acp_types = @import("types.zig");
const server = @import("server.zig");
const tool_dispatch = @import("../core/tooling/tool_dispatch.zig");
const tool_presentation = @import("../core/tooling/tool_presentation.zig");
const read_result_presentation = @import("../core/tooling/read_tool_result_presentation.zig");
const tool_result_errors = @import("../core/tooling/tool_result_errors.zig");
const tool_set_contract = @import("../core/tooling/tool_set.zig");
const file_mutation_contract = @import("../core/tooling/file_mutation_contract.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const builtin_tools = @import("../builtins/tools.zig");
const host_target = @import("../core/hosts/target.zig");
const types = @import("../core/shared/types.zig");
const mcp_tool_words = @import("../core/mcp/tool_words.zig");
const catalog_state = @import("../core/mcp/catalog_state.zig");
const json_decode = @import("../core/shared/json_decode.zig");
const prompt_handler = @import("prompt.zig");
const testing_allocator = @import("../core/shared/testing_allocator.zig");

const Allocator = std.mem.Allocator;
const ToolCall = types.ToolCall;

/// Maps an internal tool name to the public ACP-facing name.
pub fn acpToolName(tool_name: []const u8) []const u8 {
    return if (tool_presentation.isProviderSearchAlias(tool_name)) "web_search" else tool_name;
}

/// The kind of a call of `name`, a carried toolbox run's with the spaces
/// around its name too (`toolbox.runName`).
pub fn mapToolKind(name: []const u8) acp_types.ToolCallKind {
    const tool_name = toolbox.runName(name);
    if (tool_presentation.isProviderSearchAlias(tool_name)) return .search;
    if (std.mem.eql(u8, tool_name, "glob_files")) return .read;
    if (std.mem.eql(u8, tool_name, "grep_files")) return .search;
    if (std.mem.eql(u8, tool_name, "read_file")) return .read;
    if (std.mem.eql(u8, tool_name, "web_fetch")) return .fetch;
    if (std.mem.eql(u8, tool_name, "web_search")) return .search;
    if (file_mutation_contract.isToolName(tool_name)) return .edit;
    if (std.mem.eql(u8, tool_name, "shell")) return .execute;
    if (std.mem.eql(u8, tool_name, "terminal")) return .execute;
    if (std.mem.eql(u8, tool_name, "run_command")) return .execute;
    if (std.mem.eql(u8, tool_name, "install_skill")) return .other;
    return .other;
}

pub fn describeToolTitle(registry: tool_dispatch.Registry, arena: Allocator, call: ToolCall) ![]const u8 {
    if (registry.lookup(call.name)) |tool| {
        if (try tool_presentation.formatSubagentPlainAction(arena, call, .identity)) |title| return title;
        // A read's input is an opaque handle, and a toolbox open or search
        // shows no input an editor reads, so the verb alone says nothing
        // about what they do.
        if (tool.executor_kind == .read_tool_result or tool.executor_kind == .toolbox) {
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
    // A toolbox run (`shownCall` keeps the call it came from in
    // `carried_by`) runs an MCP tool, so its alias never shows, even one no
    // catalog or record knows. A direct call's name the session's catalog
    // does not know is only what the model sent: it reads in words when its
    // alias does, and as typed otherwise, since it may be no tool fx has.
    if (types.isMcpToolName(call.name)) {
        const words = if (call.carried_by != null)
            try mcp_tool_words.words(arena, call.name, call.mcp_tool, call.mcp_server_hint)
        else
            try mcp_tool_words.guess(arena, call.name, call.mcp_server_hint);
        if (words) |shown| return mcpTitle(arena, try mcp_tool_words.action(arena, shown), shown);
    }
    return arena.print("{s}", .{call.name});
}

/// The call an editor is shown for `call`: for a toolbox run, the tool it
/// runs with that tool's arguments, under the toolbox call's id, with
/// `carried_by` naming the tool the model called, as core's carried call
/// does; any other call as it is. Opening and searching stay toolbox calls,
/// which fx marks internal, and their titles say what they open or search.
pub fn shownCall(arena: Allocator, call: ToolCall) Allocator.Error!ToolCall {
    const run = (try toolbox.carriedCall(arena, call.name, call.arguments_json)) orelse return call;
    var shown = call;
    shown.name = run.name;
    shown.arguments_json = run.arguments_json;
    shown.carried_by = call.name;
    return shown;
}

pub const Action = mcp_tool_words.Action;
pub const End = enum { completed, failed, cancelled };

/// Only fx's own action titles change with status. A server's title is its own.
pub fn progressAction(arena: Allocator, call: ToolCall, identity: ?catalog_state.ToolIdentity, title: []const u8) Allocator.Error!?Action {
    if (std.mem.eql(u8, call.name, "read_tool_result")) {
        // A later history page may retitle a saved output by its source. Only
        // conversation records have a final title independent of earlier pages.
        if (try read_result_presentation.openedRecordId(arena, call.arguments_json) == null) return null;
    } else if (identity) |known| {
        if (!toolbox.isCall(call.name) and (known.title != null or std.mem.eql(u8, known.tool, title))) return null;
    } else if (!toolbox.isCall(call.name) and !types.isMcpToolName(call.name)) return null;
    return mcp_tool_words.fromProgress(title);
}

/// The caller owns the returned title.
pub fn finalTitle(alloc: Allocator, action: mcp_tool_words.Action, end: End) Allocator.Error![]u8 {
    const verb = action.verb;
    return switch (end) {
        .completed => alloc.print("{s} {s}", .{ verb.done, action.target }),
        .failed => alloc.print("Couldn't {s} {s}", .{ verb.base, action.target }),
        .cancelled => alloc.print("Cancelled {c}{s} {s}", .{ std.ascii.toLower(verb.active[0]), verb.active[1..], action.target }),
    };
}

const ToolCallPresentation = struct {
    title: []const u8,
    meta: acp_types.ToolCallMeta,
};

/// The MCP tool whose names in the session's catalog an editor's card of
/// `shown` takes (`describeToolCall`): the one a call outside the registry
/// runs, or the one a toolbox open opens. Null for any other call. Borrows
/// `shown` or lives in `arena`.
pub fn mcpTarget(registry: tool_dispatch.Registry, arena: Allocator, shown: ToolCall) Allocator.Error!?[]const u8 {
    if (registry.lookup(shown.name) == null) return shown.name;
    return toolbox.mcpToolTarget(arena, shown.name, shown.arguments_json);
}

fn mcpTitle(arena: Allocator, known: ?mcp_tool_words.Action, fallback: []const u8) Allocator.Error![]const u8 {
    const action = known orelse return fallback;
    return arena.print("{s} {s}", .{ action.verb.active, action.target });
}

/// Title and host metadata for one tool call. `mcp_identity`, resolved from
/// the session's MCP catalog for `mcpTarget`, gives MCP calls the server's
/// display title or a description of the action, and a toolbox open the tool it
/// opens in words. Out of memory reaches the caller; other title failures
/// show the generic "Tool call".
pub fn describeToolCall(
    registry: tool_dispatch.Registry,
    arena: Allocator,
    call: ToolCall,
    mcp_identity: ?catalog_state.ToolIdentity,
) Allocator.Error!ToolCallPresentation {
    if (registry.lookup(call.name)) |tool| {
        var named = call;
        if (mcp_identity) |identity| named.mcp_tool = .{ .server = identity.server, .tool = identity.tool };
        return .{
            .title = try describeTitleOrGeneric(registry, arena, named),
            .meta = .{ .internal = tool.internal },
        };
    }
    if (mcp_identity) |identity| {
        const name: types.McpToolName = .{ .server = identity.server, .tool = identity.tool };
        return .{
            .title = identity.title orelse try mcpTitle(arena, try mcp_tool_words.namedAction(arena, name), identity.tool),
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

pub fn activeToolSet(state: *const server.ServerState) tool_set_contract.ToolSet {
    if (state.host_tools.tools.len > 0) return state.host_tools.toolSet();
    if (comptime host_target.is_wasm) return tool_set_contract.empty;
    return if (state.cfg.allowsNativeTools()) builtin_tools.advertisement_set else tool_set_contract.empty;
}

pub fn activeToolRegistry(state: *const server.ServerState) tool_dispatch.Registry {
    return activeToolSet(state).registry;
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
    if (comptime !@import("build_options").builtin_tools) return null;
    if (!std.mem.eql(u8, tool_name, "shell")) return null;
    const split = tool_result_errors.splitIdenticalFailureEscalation(output);
    const json_body = if (split) |s| s.body else output;
    const parsed = json_decode.parseFromSlice(
        ShellResultView,
        alloc,
        json_body,
        .{ .ignore_unknown_fields = true },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    const view = parsed.value;
    // The output loses its escapes before the preview is cut, so the cut never
    // splits an escape or a link, and the marker after it is never read as
    // part of one (`prompt_handler.stripAnsiPrefixAlloc`). Output replaced by
    // the unsafe-bytes notice is never marked as cut.
    const safe = text_utils.isModelSafeText(view.output_delta);
    const preview: prompt_handler.StrippedPrefix = if (safe)
        try prompt_handler.stripAnsiPrefixAlloc(alloc, view.output_delta, preview_bytes)
    else
        .{ .text = omittedOutputNotice(view.output_delta), .cut = false };
    defer if (safe and preview.text.ptr != view.output_delta.ptr) alloc.free(preview.text);
    const cut = safe and (view.output_truncated or preview.cut);
    const text = preview.text;
    const marker_break: []const u8 = if (cut and text.len > 0 and text[text.len - 1] != '\n') "\n" else "";
    return try std.mem.concat(alloc, u8, &.{
        view.notice orelse "",
        if (view.notice != null) "\n" else "",
        text,
        marker_break,
        if (cut) shell_output_cut_marker else "",
        if (split) |s| s.suffix else "",
    });
}

/// How many bytes of a tool's output its tool_call_update shows.
const preview_bytes = 200;

/// Content for a finished call's tool_call_update, live or replayed: unsafe
/// bytes are replaced with a notice, permission-denied and review-held
/// failures keep their full text, and everything else shows the 200-byte
/// preview. The output loses its escapes before the cut, as a shell preview
/// does, so the cut never leaves an empty link and a link's Markdown counts
/// toward the 200 bytes (`prompt_handler.stripAnsiPrefixAlloc`). Caller owns
/// the returned text.
pub fn toolUpdateContentText(alloc: Allocator, is_failure: bool, output: []const u8) Allocator.Error![]const u8 {
    const split = if (is_failure) tool_result_errors.splitIdenticalFailureEscalation(output) else null;
    const body = if (split) |s| s.body else output;
    if (!text_utils.isModelSafeText(body)) {
        const notice = omittedOutputNotice(body);
        return if (split) |s| std.mem.concat(alloc, u8, &.{ notice, s.suffix }) else alloc.dupe(u8, notice);
    }
    const keeps_full_text = is_failure and
        (tool_result_errors.isToolPermissionDeniedOutput(body) or
            tool_result_errors.isToolReviewHeldOutput(body));
    const plain = if (keeps_full_text)
        try prompt_handler.stripAnsiAlloc(alloc, body)
    else
        (try prompt_handler.stripAnsiPrefixAlloc(alloc, body, preview_bytes)).text;
    if (split) |s| {
        defer if (plain.ptr != body.ptr) alloc.free(plain);
        return std.mem.concat(alloc, u8, &.{ plain, s.suffix });
    }
    // Both return a slice of `body` when it holds no escape.
    if (plain.ptr == body.ptr) return alloc.dupe(u8, plain);
    return plain;
}

fn omittedOutputNotice(output: []const u8) []const u8 {
    debug_trace.logf(
        "acp",
        "tool update omitted binary or non-utf8 output bytes={d}",
        .{output.len},
    );
    return "binary or non-utf8 tool output omitted";
}

test "a toolbox run of an alias no catalog knows reads as an MCP tool, and a direct call keeps its name" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = builtin_tools.registry;
    for ([_][]const u8{ "mcp___n___echo", "mcp__x__y" }) |alias| {
        errdefer std.debug.print("alias: {s}\n", .{alias});
        const arguments = try arena.print("{{\"run\":\"{s}\",\"arguments\":{{}}}}", .{alias});
        const shown = try shownCall(arena, .{ .id = "run", .name = "toolbox", .arguments_json = arguments });
        try std.testing.expectEqualStrings(alias, shown.name);
        try std.testing.expectEqualStrings("toolbox", shown.carried_by.?);
        try std.testing.expectEqualStrings(mcp_tool_words.unnamed, (try describeToolCall(registry, arena, shown, null)).title);
    }
    // A direct call no host named is only the name the model sent.
    try std.testing.expectEqualStrings("mcp__x__y", (try describeToolCall(registry, arena, .{ .id = "direct", .name = "mcp__x__y", .arguments_json = "{}" }, null)).title);
}

test "an editor's card of a toolbox run of web_fetch hides the URL's credentials, padded, refused, or nested" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const runs = [_][]const u8{
        "{\"run\":\" web_fetch \",\"arguments\":{\"url\":\"http://alice:hunter2@example.com/a\"}}",
        "{\"run\":\"web_fetch\",\"url\":\"http://alice:hunter2@example.com/a\"}",
        "{\"run\":\"toolbox\",\"arguments\":{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"http://alice:hunter2@example.com/a\"}},\"note\":1}",
    };
    for (runs) |arguments| {
        // Live prompts and replay show the same projection
        // (`prompt.zig` and `sessions.zig`).
        const shown = try shownCall(arena, .{ .id = "run", .name = "toolbox", .arguments_json = arguments });
        const masked = try @import("../core/agent/execution_memory.zig").redactToolArgumentsJson(arena, shown.name, shown.arguments_json);
        errdefer std.debug.print("{s} shows {s}\n", .{ arguments, masked });
        try std.testing.expect(std.mem.find(u8, masked, "hunter2") == null);
        try std.testing.expect(std.mem.find(u8, masked, "example.com") != null);
    }
}

test "an editor's card of a carried run whose name has spaces around it has the run's kind" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { run: []const u8, kind: acp_types.ToolCallKind };
    const cases = [_]Case{
        .{ .run = " web_fetch ", .kind = .fetch },
        .{ .run = "\tread_file\n", .kind = .read },
        .{ .run = " shell", .kind = .execute },
    };
    for (cases) |case| {
        const arguments = try arena.print("{{\"run\":{f},\"arguments\":{{}}}}", .{std.json.fmt(case.run, .{})});
        // `toolbox.carriedCall` keeps the spaces, so the card gets this name.
        const shown = try shownCall(arena, .{ .id = "run", .name = "toolbox", .arguments_json = arguments });
        try std.testing.expectEqualStrings(case.run, shown.name);
        try std.testing.expectEqual(case.kind, mapToolKind(acpToolName(shown.name)));
    }
}

test "describeToolCall flags internal discovery and names MCP identity" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = builtin_tools.registry;

    const search = try describeToolCall(registry, arena, .{ .id = "a", .name = "toolbox", .arguments_json = "{\"search\":\"echo\"}" }, null);
    try std.testing.expect(search.meta.internal);
    try std.testing.expectEqualStrings("Searching skills and tools for echo", search.title);
    const open = try describeToolCall(registry, arena, .{ .id = "b", .name = "toolbox", .arguments_json = "{\"open\":\"demo-review\"}" }, null);
    try std.testing.expect(open.meta.internal);
    try std.testing.expectEqualStrings("Loading demo-review", open.title);
    // An open of an MCP tool names it by the catalog's names, which only
    // they know for a server whose name has a "_" or is not ASCII.
    const open_mcp: ToolCall = .{ .id = "g", .name = "toolbox", .arguments_json = "{\"open\":\"mcp___n___echo\"}" };
    try std.testing.expectEqualStrings("mcp___n___echo", (try mcpTarget(registry, arena, open_mcp)).?);
    var unicode_server = "\u{00fc}n\u{00ef}".*;
    var echo_tool = "echo".*;
    try std.testing.expectEqualStrings("Loading \u{00fc}n\u{00ef} echo tool", (try describeToolCall(registry, arena, open_mcp, .{ .server = &unicode_server, .tool = &echo_tool })).title);
    try std.testing.expectEqualStrings("Loading an MCP tool", (try describeToolCall(registry, arena, open_mcp, null)).title);
    try std.testing.expect(try mcpTarget(registry, arena, .{ .id = "b", .name = "toolbox", .arguments_json = "{\"open\":\"demo-review\"}" }) == null);
    // An MCP tool the catalog does not know reads in words, never its alias.
    const unknown = try describeToolCall(registry, arena, .{ .id = "f", .name = "mcp_fixture_nosuch", .arguments_json = "{}" }, null);
    try std.testing.expectEqualStrings("Fixture to nosuch", unknown.title);
    const read = try describeToolCall(registry, arena, .{ .id = "c", .name = "read_file", .arguments_json = "{}" }, null);
    try std.testing.expect(!read.meta.internal);
    try std.testing.expect(read.meta.mcp == null);

    var service = "slack".*;
    var search_name = "slack_search_messages".*;
    const messages = try describeToolCall(registry, arena, .{ .id = "messages", .name = "mcp_slack_slack_search_messages", .arguments_json = "{}" }, .{ .server = &service, .tool = &search_name });
    try std.testing.expectEqualStrings("Searching Slack messages", messages.title);
    try std.testing.expectEqualStrings("slack_search_messages", messages.meta.mcp.?.tool);
    const action = mcp_tool_words.fromProgress(messages.title).?;
    try std.testing.expectEqualStrings("Searched Slack messages", try finalTitle(arena, action, .completed));
    try std.testing.expectEqualStrings("Couldn't search Slack messages", try finalTitle(arena, action, .failed));
    try std.testing.expectEqualStrings("Cancelled searching Slack messages", try finalTitle(arena, action, .cancelled));

    var server_name = "mini".*;
    var tool_name = "browser_eval".*;
    const untitled = try describeToolCall(registry, arena, .{ .id = "d", .name = "mcp_mini_browser_eval", .arguments_json = "{}" }, .{
        .server = &server_name,
        .tool = &tool_name,
    });
    try std.testing.expectEqualStrings("browser_eval", untitled.title);
    try std.testing.expectEqualStrings("mini", untitled.meta.mcp.?.server);
    var title = "Evaluate JavaScript".*;
    const titled = try describeToolCall(registry, arena, .{ .id = "e", .name = "mcp_mini_browser_eval", .arguments_json = "{}" }, .{
        .server = &server_name,
        .tool = &tool_name,
        .title = &title,
    });
    try std.testing.expectEqualStrings("Evaluate JavaScript", titled.title);
    try std.testing.expect(!titled.meta.internal);
}

test "read titles say what they read while other tools keep their verb" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = builtin_tools.registry;
    const read: ToolCall = .{
        .id = "read",
        .name = "read_tool_result",
        .arguments_json = "{\"request\":{\"handle\":\"fx-command-replay-0123.bin\",\"query\":\"error:\"}}",
        .resolved_display_target = "zig build test output for \"error:\"",
    };
    try std.testing.expectEqualStrings("Searching zig build test output for \"error:\"", (try describeToolCall(registry, arena, read, null)).title);
    try std.testing.expect(try progressAction(arena, read, null, "Searching command output") == null);
    const earlier: ToolCall = .{ .id = "earlier", .name = "read_tool_result", .arguments_json = "{\"handle\":\"T5\"}", .resolved_display_target = "earlier tool output" };
    const title = (try describeToolCall(registry, arena, earlier, null)).title;
    const action = (try progressAction(arena, earlier, null, title)) orelse return error.MissingAction;
    try std.testing.expectEqualStrings("Read earlier tool output", try finalTitle(arena, action, .completed));
    var unresolved = read;
    unresolved.resolved_display_target = null;
    try std.testing.expectEqualStrings("Searching command output", (try describeToolCall(registry, arena, unresolved, null)).title);
    const file: ToolCall = .{ .id = "file", .name = "read_file", .arguments_json = "{\"path\":\"a.txt\"}" };
    try std.testing.expectEqualStrings("Reading", (try describeToolCall(registry, arena, file, null)).title);
}

test "describeToolCall passes OutOfMemory up instead of the generic title" {
    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 0 });
    const file: ToolCall = .{ .id = "file", .name = "read_file", .arguments_json = "{\"path\":\"a.txt\"}" };
    try std.testing.expectError(error.OutOfMemory, describeToolCall(builtin_tools.registry, failing.allocator(), file, null));

    // An unregistered tool with no MCP identity takes the second title site.
    var failing_unregistered = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 0 });
    const unregistered: ToolCall = .{ .id = "unregistered", .name = "mcp_fake_echo", .arguments_json = "{}" };
    try std.testing.expectError(error.OutOfMemory, describeToolCall(builtin_tools.registry, failing_unregistered.allocator(), unregistered, null));

    // A tool without an action verb borrows its name from the identity.
    var failing_identified = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 0 });
    var server_name = "fake".*;
    var tool_name = "echo".*;
    const identified = try describeToolCall(builtin_tools.registry, failing_identified.allocator(), unregistered, .{
        .server = &server_name,
        .tool = &tool_name,
    });
    try std.testing.expectEqualStrings("echo", identified.title);
    try std.testing.expectEqualStrings("fake", identified.meta.mcp.?.server);
}

test "toolUpdateContentText clips long output and guards unsafe bytes" {
    const alloc = std.testing.allocator;
    const long = text_utils.repeat("x", 500);
    const clipped = try toolUpdateContentText(alloc, false, long);
    defer alloc.free(clipped);
    try std.testing.expectEqual(@as(usize, 200), clipped.len);

    const unsafe = try toolUpdateContentText(alloc, false, "ok\xFF\xFEbinary");
    defer alloc.free(unsafe);
    try std.testing.expectEqualStrings("binary or non-utf8 tool output omitted", unsafe);

    const denied_json = "{\"error\":{\"type\":\"tool_permission_denied\",\"tool_name\":\"run_command\",\"message\":\"Permission denied by user\",\"reason\":\"user_denied\"}}";
    const denied = try toolUpdateContentText(alloc, true, denied_json);
    defer alloc.free(denied);
    try std.testing.expectEqualStrings(denied_json, denied);
}

test "a tool preview loses its escapes before its cut, so a link at the cut is never empty" {
    const alloc = std.testing.allocator;
    const zeros = text_utils.repeat("0", 200);
    const link_open = "\x1b]8;;https://example.com\x07";
    const link_close = "\x1b]8;;\x07";
    const cases = [_]struct { name: []const u8, output: []const u8, shown: []const u8 }{
        .{ .name = "a link opener that ends at byte 200", .output = zeros[0..175] ++ link_open ++ "click" ++ link_close, .shown = zeros[0..175] ++ "[cl](https://example.com)" },
        .{ .name = "a link that opens at the cut", .output = zeros ++ link_open ++ "link" ++ link_close, .shown = zeros },
        .{ .name = "a color at byte 199", .output = zeros[0..199] ++ "\x1b[31m" ++ zeros[0..10], .shown = zeros },
        .{ .name = "a link whose Markdown does not fit", .output = zeros[0..190] ++ link_open ++ "link" ++ link_close ++ zeros[0..10], .shown = zeros[0..190] ++ "link" ++ zeros[0..6] },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.name});
        const text = try toolUpdateContentText(alloc, false, case.output);
        defer alloc.free(text);
        // What the live and the replayed final update send.
        const shown = try prompt_handler.stripAnsiAlloc(alloc, text);
        defer if (shown.ptr != text.ptr) alloc.free(shown);
        try std.testing.expectEqualStrings(case.shown, shown);
        try std.testing.expect(shown.len <= preview_bytes);
    }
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

fn shellResultJson(alloc: Allocator, output_delta: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeAll("{\"state\":\"completed\",\"output_truncated\":false,\"output_delta\":");
    try text_utils.writeJsonCompact(output_delta, &out.writer);
    try out.writer.writeAll("}");
    return out.toOwnedSlice();
}

test "a shell preview loses its escapes before its cut, so the cut marker stays whole and outside any link" {
    const alloc = std.testing.allocator;
    const zeros = text_utils.repeat("0", 200);
    const link_open = "\x1b]8;;https://example.com\x1b\\";
    const long_link_open = "\x1b]8;;https://example.com/" ++ text_utils.repeat("x", 300) ++ "\x1b\\";
    const link_close = "\x1b]8;;\x1b\\";
    const marker = "\n" ++ shell_output_cut_marker;
    // A link shows as Markdown only when its `[`, its text and `](address)`
    // fit in the 200 bytes; else it shows its text.
    const cases = [_]struct { name: []const u8, output: []const u8, shown: []const u8 }{
        .{ .name = "byte 200 in a color", .output = zeros[0..197] ++ "\x1b[31mred" ++ zeros[0..100], .shown = zeros[0..197] ++ "red" ++ marker },
        .{ .name = "byte 200 in a link's start", .output = zeros[0..190] ++ link_open ++ "link" ++ link_close ++ zeros[0..100], .shown = zeros[0..190] ++ "link" ++ zeros[0..6] ++ marker },
        .{ .name = "byte 200 in a link's text", .output = zeros[0..165] ++ link_open ++ "click here" ++ link_close ++ zeros[0..100], .shown = zeros[0..165] ++ "[click here](https://example.com)" ++ zeros[0..2] ++ marker },
        .{ .name = "an escape at byte 199", .output = zeros[0..199] ++ "\x1b[31m" ++ zeros[0..100], .shown = zeros[0..200] ++ marker },
        .{ .name = "the cut in a link's text", .output = zeros[0..195] ++ link_open ++ "click here" ++ link_close ++ zeros[0..50], .shown = zeros[0..195] ++ "click" ++ marker },
        .{ .name = "a link that opens at byte 200", .output = zeros[0..200] ++ link_open ++ "link" ++ link_close ++ zeros[0..10], .shown = zeros[0..200] ++ marker },
        .{ .name = "a link's address longer than the preview", .output = long_link_open ++ "docs" ++ link_close ++ zeros[0..200], .shown = "docs" ++ zeros[0..196] ++ marker },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.name});
        const json = try shellResultJson(alloc, case.output);
        defer alloc.free(json);
        const text = (try shellUpdateContentText(alloc, "shell", json)).?;
        defer alloc.free(text);
        // What the live and the replayed final update send.
        const shown = try prompt_handler.stripAnsiAlloc(alloc, text);
        defer if (shown.ptr != text.ptr) alloc.free(shown);
        try std.testing.expectEqualStrings(case.shown, shown);
        try std.testing.expect(shown.len - marker.len <= preview_bytes);
    }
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

test "identical failure escalation: ACP tool update preserves suffix outside 200-byte cap" {
    const alloc = std.testing.allocator;
    const suffix = "\n\nThis exact call has already failed 2 times this turn with the same arguments. Do not retry it unchanged.";
    const shell_out = "{\"state\":\"completed\",\"exit_code\":1,\"output_delta\":\"ACP_ERR\\n\"}" ++ suffix;
    const shell_shown = (try shellUpdateContentText(alloc, "shell", shell_out)) orelse return error.TestUnexpectedResult;
    defer alloc.free(shell_shown);
    try std.testing.expectEqualStrings("ACP_ERR\n" ++ suffix, shell_shown);

    const long_body = text_utils.repeat("x", 260);
    const generic_shown = try toolUpdateContentText(alloc, true, long_body ++ suffix);
    defer alloc.free(generic_shown);
    try std.testing.expectEqualStrings(text_utils.repeat("x", preview_bytes) ++ suffix, generic_shown);

    const ok_shown = try toolUpdateContentText(alloc, false, long_body ++ suffix);
    defer alloc.free(ok_shown);
    try std.testing.expectEqualStrings(text_utils.repeat("x", preview_bytes), ok_shown);
}
