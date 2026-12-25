const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const core_types = @import("../shared/types.zig");
const tool_dispatch = @import("tool_dispatch.zig");
const tool_mcp_runtime = @import("tool_mcp_runtime.zig");
const result_store = @import("../session/result_store.zig");
const model_context_encoding = @import("../shared/model_context_encoding.zig");
const mcp_tool_words = @import("../mcp/tool_words.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;

pub const Resolution = union(enum) {
    registered: tool_dispatch.Tool,
    not_selected,
    unsupported,
};

pub fn resolve(
    advertised_dynamic_tool_names: []const []const u8,
    runtime: tool_mcp_runtime.RuntimeCapabilities,
    name: []const u8,
) Resolution {
    if (runtime.context == null) return .unsupported;
    if (!tool_mcp_runtime.isAdvertisedDynamicToolName(
        advertised_dynamic_tool_names,
        name,
    )) {
        return if (core_types.isMcpToolName(name)) .not_selected else .unsupported;
    }
    if (runtime.call_tool == null) return .unsupported;
    return .{ .registered = dynamicTool(name) };
}

const DynamicInput = struct {
    arguments_json: []u8,
};

fn dynamicTool(name: []const u8) tool_dispatch.Tool {
    return .{
        .name = name,
        .description = "Selected dynamic MCP tool.",
        .model_schema = .{
            .name = name,
            .description = "Selected dynamic MCP tool.",
        },
        .executor_kind = .mcp_tool,
        .activity_kind = .mcp,
        .decode = decode,
        .call = call,
        .reads_only_fn = readsOnly,
        .irreversible_fn = isIrreversible,
    };
}

fn decode(
    ctx: tool_dispatch.DispatchContext,
    arguments_json: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    const input = try ctx.allocator.create(DynamicInput);
    errdefer ctx.allocator.destroy(input);
    input.* = .{
        .arguments_json = try ctx.allocator.dupe(u8, arguments_json),
    };
    return .{ .input = .{
        .ptr = input,
        .deinit_fn = deinitInput,
    } };
}

fn deinitInput(raw_input: *anyopaque, alloc: Allocator) void {
    const input: *DynamicInput = @ptrCast(@alignCast(raw_input));
    alloc.free(input.arguments_json);
    alloc.destroy(input);
}

fn call(
    ctx: tool_dispatch.DispatchContext,
    erased: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const runtime_context = ctx.mcp_ctx orelse return unsupported(ctx);
    const call_tool = ctx.mcp_call_tool orelse return unsupported(ctx);
    const input = erased.as(DynamicInput);
    var options = ctx.mcp_call_options;
    options.view = .model;
    var output = call_tool(
        runtime_context,
        ctx.allocator,
        ctx.tool_call_name,
        input.arguments_json,
        resultBytes(ctx),
        options,
    ) catch |err| {
        if (ctx.mcp_execution_error_sink) |sink| sink.* = err;
        return .{ .failure = try ctx.allocator.dupe(u8, "") };
    } orelse return unsupported(ctx);
    const status = output.status;
    const images = output.takeImages();
    tool_dispatch.recordFailureStatusDetail(ctx, output.takeStatusDetail());
    const body = @constCast(output.takeModelOutput(ctx.allocator));
    if (images.len > 0) return .{ .rich = .{ .text = body, .images = images, .is_error = status != .success } };
    return switch (status) {
        .success => .{ .success = body },
        .tool_failure, .protocol_failure, .too_large => .{ .failure = body },
    };
}

/// How large an MCP result may come back before the model-view layer formats
/// it. Both saved and `--no-save` runs receive the same full serialized
/// envelope (up to `result_store.stored_text_max_bytes`), so `execution_memory`
/// cuts both with the exact same formatter and budget.
fn resultBytes(_: tool_dispatch.DispatchContext) usize {
    return result_store.stored_text_max_bytes;
}

/// What a call of an MCP tool fx can't run says. A toolbox run (`carried_by`
/// is set) was admitted, so its tool went away since, and its result tells
/// the model so in toolbox's words, while the person reads the tool in
/// words, from `mcp_tool` when a host named it, never its alias or the
/// toolbox. A direct call gets the generic text. Either way the name is the
/// model's, so the result writes it as visible text.
pub fn unsupportedOutputTexts(
    alloc: Allocator,
    name: []const u8,
    carried_by: ?[]const u8,
    mcp_tool: ?core_types.McpToolName,
) Allocator.Error!model_context_encoding.ModelAndDisplay {
    if (carried_by == null) return tool_dispatch.unsupportedToolOutputTexts(alloc, .{}, .{}, name);
    const texts = try model_context_encoding.formatModelAndDisplay(
        alloc,
        "{f} is no longer available. Use toolbox search to find current tools.",
        .{model_context_encoding.scalar(name)},
    );
    errdefer texts.deinit(alloc);
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const shown = if (core_types.isMcpToolName(name) or mcp_tool != null)
        try mcp_tool_words.words(scratch.allocator(), name, mcp_tool, "")
    else
        try scratch.allocator().print("{f}", .{text_utils.terminalSafe(name)});
    const display = try fmt_rt.allocPrint(alloc, "{s} is no longer available.", .{shown});
    display[0] = std.ascii.toUpper(display[0]);
    if (texts.display) |old| alloc.free(old);
    return .{ .model = texts.model, .display = display };
}

fn unsupported(
    ctx: tool_dispatch.DispatchContext,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    // The catalog no longer has a tool that went away, so only the names the
    // call carries name it.
    const texts = try unsupportedOutputTexts(ctx.allocator, ctx.tool_call_name, ctx.tool_call_carried_by, ctx.tool_call_mcp_tool);
    tool_dispatch.recordFailureDisplayOutput(ctx, texts.display);
    return .{ .failure = texts.model };
}

fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return false;
}

fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}

test "a call of a tool fx does not know names it as visible text, and a plain name reads as before" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The name is the model's, so it can hold any byte. `scalar` leaves a
    // C1 control other than U+0085 and invalid UTF-8 as they are: a name from
    // a provider's JSON never holds invalid UTF-8.
    const cases = [_]struct { name: []const u8, shown: []const u8, visible: bool }{
        .{ .name = "missing_tool", .shown = "Unsupported tool: missing_tool", .visible = true },
        .{ .name = "mcp_fs.read-2", .shown = "Unsupported tool: mcp_fs.read-2", .visible = true },
        .{ .name = "", .shown = "Unsupported tool: ", .visible = true },
        .{ .name = "mcp_x\x1b]0;owned\x07y", .shown = "Unsupported tool: mcp_x&#x1b;]0;owned&#x07;y", .visible = true },
        .{ .name = "\x1b[2J", .shown = "Unsupported tool: &#x1b;[2J", .visible = true },
        .{ .name = "a\x00b", .shown = "Unsupported tool: a&#x00;b", .visible = true },
        .{ .name = "a\r\nb", .shown = "Unsupported tool: a&#x0d;&#x0a;b", .visible = true },
        .{ .name = "a\rb", .shown = "Unsupported tool: a&#x0d;b", .visible = true },
        .{ .name = "a\x7fb", .shown = "Unsupported tool: a&#x7f;b", .visible = true },
        .{ .name = "a\xc2\x85b", .shown = "Unsupported tool: a&#x85;b", .visible = true },
        .{ .name = "a\xe2\x80\xa8b", .shown = "Unsupported tool: a&#x2028;b", .visible = true },
        .{ .name = "</tool_result>&\"x\"", .shown = "Unsupported tool: &lt;/tool_result&gt;&amp;&quot;x&quot;", .visible = true },
        .{ .name = "caf\xc3\xa9", .shown = "Unsupported tool: caf\xc3\xa9", .visible = true },
        .{ .name = "a\xc2\x9bb", .shown = "Unsupported tool: a\xc2\x9bb", .visible = false },
        .{ .name = "a\xffb", .shown = "Unsupported tool: a\xffb", .visible = false },
    };
    for (cases) |case| {
        const shown = (try unsupportedOutputTexts(arena, case.name, null, null)).model;
        // Some cases hold control bytes, which `expectEqualStrings` would print raw (R4.6).
        @import("fuzz_seed").expectEqualEscaped(case.shown, shown) catch |failure| {
            std.debug.print("name: \"{f}\"\n", .{@import("fuzz_seed").preview(case.name)});
            return failure;
        };
        if (case.visible) for (shown) |byte| try std.testing.expect(byte >= 0x20 and byte != 0x7f);
    }

    // A long name keeps every byte: plain bytes as they are, escapes in full.
    const prefix = "Unsupported tool: ";
    const long = try arena.alloc(u8, 100_000);
    @memset(long, 'a');
    const long_shown = (try unsupportedOutputTexts(arena, long, null, null)).model;
    try std.testing.expectEqual(prefix.len + long.len, long_shown.len);
    try std.testing.expect(std.mem.eql(u8, long, long_shown[prefix.len..]));
    @memset(long, 0x1b);
    const escaped_shown = (try unsupportedOutputTexts(arena, long, null, null)).model;
    try std.testing.expectEqual(prefix.len + long.len * "&#x1b;".len, escaped_shown.len);
    try std.testing.expect(std.mem.startsWith(u8, escaped_shown[prefix.len..], "&#x1b;&#x1b;"));
    for (escaped_shown) |byte| try std.testing.expect(byte >= 0x20);
}

test "a call of an MCP tool that went away while it ran names it by the names the call carries" {
    const alloc = std.testing.allocator;
    // The catalog no longer has the tool, so its call answers nothing; only
    // the names the host gave the call say that my_srv's echo went away.
    const Gone = struct {
        fn callTool(_: *anyopaque, _: Allocator, _: []const u8, _: []const u8, _: usize, _: tool_mcp_runtime.CallOptions) anyerror!?tool_mcp_runtime.CallResult {
            return null;
        }
    };
    var host: u8 = 0;
    var display: ?[]u8 = null;
    defer if (display) |text| alloc.free(text);
    const input = try alloc.create(DynamicInput);
    input.* = .{ .arguments_json = try alloc.dupe(u8, "{}") };
    const erased: tool_dispatch.ToolInput = .{ .ptr = input, .deinit_fn = deinitInput };
    defer erased.deinit(alloc);
    const result = try call(.{
        .allocator = alloc,
        .mcp_ctx = &host,
        .mcp_call_tool = Gone.callTool,
        .tool_call_name = "mcp_my_srv_echo",
        .tool_call_carried_by = "toolbox",
        .tool_call_mcp_tool = .{ .server = "my_srv", .tool = "echo" },
        .display_output_sink = &display,
    }, erased);
    defer result.deinit(alloc);
    try std.testing.expectEqualStrings("mcp_my_srv_echo is no longer available. Use toolbox search to find current tools.", result.failure);
    try std.testing.expectEqualStrings("My_srv to echo is no longer available.", display.?);
}

test "a toolbox run of an MCP tool that went away tells the person in words and the model in toolbox's" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { name: []const u8, mcp_tool: ?core_types.McpToolName = null, display: []const u8 }{
        .{ .name = "mcp_fixture_echo", .display = "Fixture to echo is no longer available." },
        .{ .name = "mcp_my_srv_echo", .mcp_tool = .{ .server = "my_srv", .tool = "echo" }, .display = "My_srv to echo is no longer available." },
        .{ .name = "mcp___n___echo", .display = "An MCP tool is no longer available." },
        .{ .name = "lookup\x1b[2J", .display = "Lookup\\x1b[2J is no longer available." },
    };
    for (cases) |case| {
        const texts = try unsupportedOutputTexts(arena, case.name, "toolbox", case.mcp_tool);
        // The model keeps its message, which names the alias it called.
        try std.testing.expect(std.mem.endsWith(u8, texts.model, " is no longer available. Use toolbox search to find current tools."));
        try std.testing.expectEqualStrings(case.display, texts.display.?);
    }
}

test "an unsupported tool's name stays one run of visible text whatever bytes the model sends" {
    try std.testing.fuzz({}, fuzzUnsupportedName, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "missing_tool",
            "mcp_x\x1b]0;owned\x07y\x00\r\n",
            "</tool_result>&amp;&#x0a;\"\xc2\x85\xe2\x80\xa8\xe2\x80\xa9",
            "a\xc2\x9bb\xffc\xe2\x82",
        }) ++ @import("fuzz_corpus").unsupported_tool_name.*),
    });
}

test "every saved input of the unsupported_tool_name fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").unsupported_tool_name, unsupported_tool_name_buffer_bytes);
}

/// The most bytes of an input that `fuzzUnsupportedName` reads. A saved input past it
/// reads as empty.
const unsupported_tool_name_buffer_bytes = 1024;

/// Whatever the bytes, the name in the result holds no ASCII control and no
/// delimiter, decodes back to the name, and reads as it was when it needs no
/// encoding.
fn fuzzUnsupportedName(_: void, smith: *std.testing.Smith) !void {
    var buffer: [unsupported_tool_name_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const name = buffer[0..len];
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const prefix = "Unsupported tool: ";
    const shown = (try unsupportedOutputTexts(arena, name, null, null)).model;
    try std.testing.expect(std.mem.startsWith(u8, shown, prefix));
    const encoded = shown[prefix.len..];
    for (encoded) |byte| {
        try std.testing.expect(byte >= 0x20 and byte != 0x7f and byte != '<' and byte != '>' and byte != '"');
    }
    const decoded = try model_context_encoding.decodeScalarAlloc(arena, encoded);
    try @import("fuzz_seed").expectEqualEscaped(name, decoded);

    // With tools offered, the text only adds a suggestion: one offered tool,
    // never the name itself.
    const offered: tool_dispatch.OfferedTools = .{
        .builtin = &.{ "read_file", "read_tool_result", "grep_files", "glob_files", "shell" },
        .dynamic = &.{"mcp_fixture_echo"},
    };
    const hinted = (try tool_dispatch.unsupportedToolOutputTexts(arena, .{}, offered, name)).model;
    try std.testing.expect(std.mem.startsWith(u8, hinted, shown));
    const added = hinted[shown.len..];
    if (added.len > 0) {
        const lead = ". Did you mean ";
        try std.testing.expect(std.mem.startsWith(u8, added, lead) and std.mem.endsWith(u8, added, "?"));
        const suggestion = added[lead.len .. added.len - 1];
        try std.testing.expect(!std.mem.eql(u8, suggestion, name));
        var named = false;
        for ([_][]const []const u8{ offered.builtin, offered.dynamic }) |names| {
            for (names) |candidate| named = named or std.mem.eql(u8, candidate, suggestion);
        }
        try std.testing.expect(named);
    }

    var plain = std.mem.find(u8, name, "\xc2\x85") == null and
        std.mem.find(u8, name, "\xe2\x80\xa8") == null and
        std.mem.find(u8, name, "\xe2\x80\xa9") == null;
    for (name) |byte| {
        if (byte < 0x20 or byte == 0x7f or byte == '&' or byte == '<' or byte == '>' or byte == '"') plain = false;
    }
    if (plain) try @import("fuzz_seed").expectEqualEscaped(name, encoded);
}

test "dynamic MCP resolution preserves selected and unselected states" {
    var fixture: u8 = 0;
    const advertised = [_][]const u8{"mcp_fs_read"};
    const runtime = tool_mcp_runtime.RuntimeCapabilities{
        .context = @ptrCast(&fixture),
        .call_tool = callFixture,
    };

    try std.testing.expect(resolve(&advertised, runtime, "mcp_other") == .not_selected);
    try std.testing.expect(resolve(&advertised, .{}, "mcp_fs_read") == .unsupported);
    try std.testing.expect(resolve(&advertised, .{}, "mcp_other") == .unsupported);
    try std.testing.expect(resolve(&advertised, .{ .context = @ptrCast(&fixture) }, "mcp_fs_read") == .unsupported);
    try std.testing.expect(resolve(&advertised, runtime, "mcp_fs_read") == .registered);
}

test "non-MCP unknown names resolve to unsupported even with an active MCP context" {
    var fixture: u8 = 0;
    const advertised = [_][]const u8{"mcp_fs_read"};
    const runtime = tool_mcp_runtime.RuntimeCapabilities{
        .context = @ptrCast(&fixture),
        .call_tool = callFixture,
    };

    try std.testing.expect(resolve(&advertised, runtime, "bash") == .unsupported);
    try std.testing.expect(resolve(&advertised, runtime, "foo") == .unsupported);
    try std.testing.expect(resolve(&advertised, runtime, "mcp_other") == .not_selected);
}

test "dynamic MCP descriptor executes through registered dispatch" {
    var fixture: u8 = 0;
    const advertised = [_][]const u8{"mcp_fs_read"};
    const runtime = tool_mcp_runtime.RuntimeCapabilities{
        .context = @ptrCast(&fixture),
        .call_tool = callFixture,
    };
    const tool = switch (resolve(&advertised, runtime, "mcp_fs_read")) {
        .registered => |registered| registered,
        else => return error.TestUnexpectedResult,
    };
    const tools = [_]tool_dispatch.Tool{tool};
    const registry = tool_dispatch.Registry{ .tools = tools[0..] };
    // A registry that holds the tool and one that does not name the same kind
    // of call: an MCP tool's.
    const without_it = tool_dispatch.Registry{ .tools = tools[0..0] };
    const kind = tool_dispatch.toolActivityKind(registry, "mcp_fs_read");
    try std.testing.expectEqual(@as(@TypeOf(kind), .mcp), kind);
    try std.testing.expectEqual(tool_dispatch.toolActivityKind(without_it, "mcp_fs_read"), kind);
    var execution_error: ?anyerror = null;
    const result = try tool_dispatch.dispatchAuthorizedToolCall(.{
        .allocator = std.testing.allocator,
        .tool_call_name = "mcp_fs_read",
        .mcp_ctx = @ptrCast(&fixture),
        .mcp_call_tool = callFixture,
        .mcp_execution_error_sink = &execution_error,
    }, registry, .{
        .id = "dynamic-test",
        .name = "mcp_fs_read",
        .arguments_json = "{\"path\":\"README.md\"}",
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(execution_error == null);
    try std.testing.expectEqualStrings("mcp ok", result.body);
}

fn callFixture(
    _: *anyopaque,
    alloc: Allocator,
    _: []const u8,
    _: []const u8,
    _: usize,
    _: tool_mcp_runtime.CallOptions,
) anyerror!?tool_mcp_runtime.CallResult {
    return .{ .model_output = try alloc.dupe(u8, "mcp ok") };
}

test "an MCP result may be as large as the result store keeps where fx stores results" {
    var seen: usize = 0;
    const advertised = [_][]const u8{"mcp_fs_read"};
    const runtime = tool_mcp_runtime.RuntimeCapabilities{ .context = @ptrCast(&seen), .call_tool = callRecordingBytes };
    const tool = switch (resolve(&advertised, runtime, "mcp_fs_read")) {
        .registered => |registered| registered,
        else => return error.TestUnexpectedResult,
    };
    const tools = [_]tool_dispatch.Tool{tool};
    const registry = tool_dispatch.Registry{ .tools = tools[0..] };
    const Case = struct { dir: ?[]const u8, want: usize };
    for ([_]Case{ .{ .dir = null, .want = result_store.stored_text_max_bytes }, .{ .dir = "/nonexistent-tool-results", .want = result_store.stored_text_max_bytes } }) |case| {
        const result = try tool_dispatch.dispatchAuthorizedToolCall(.{
            .allocator = std.testing.allocator,
            .tool_call_name = "mcp_fs_read",
            .mcp_ctx = @ptrCast(&seen),
            .mcp_call_tool = callRecordingBytes,
            .max_tool_result_bytes = 4096,
            .tool_result_dir = case.dir,
        }, registry, .{ .id = "bytes-test", .name = "mcp_fs_read", .arguments_json = "{}" });
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.want, seen);
    }
}

fn callRecordingBytes(
    raw: *anyopaque,
    alloc: Allocator,
    _: []const u8,
    _: []const u8,
    max_bytes: usize,
    _: tool_mcp_runtime.CallOptions,
) anyerror!?tool_mcp_runtime.CallResult {
    const seen: *usize = @ptrCast(@alignCast(raw));
    seen.* = max_bytes;
    return .{ .model_output = try alloc.dupe(u8, "mcp ok") };
}

test "a model's MCP call asks for the model's view of the result" {
    var seen: tool_mcp_runtime.ResultView = .as_sent;
    const advertised = [_][]const u8{"mcp_fs_read"};
    const runtime = tool_mcp_runtime.RuntimeCapabilities{ .context = @ptrCast(&seen), .call_tool = callRecordingView };
    const tool = switch (resolve(&advertised, runtime, "mcp_fs_read")) {
        .registered => |registered| registered,
        else => return error.TestUnexpectedResult,
    };
    const tools = [_]tool_dispatch.Tool{tool};
    const result = try tool_dispatch.dispatchAuthorizedToolCall(.{
        .allocator = std.testing.allocator,
        .tool_call_name = "mcp_fs_read",
        .mcp_ctx = @ptrCast(&seen),
        .mcp_call_tool = callRecordingView,
    }, .{ .tools = tools[0..] }, .{ .id = "view-test", .name = "mcp_fs_read", .arguments_json = "{}" });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(tool_mcp_runtime.ResultView.model, seen);
}

test "an unsaved MCP call fetches up to stored_text_max_bytes so execution_memory cuts it identically to saved" {
    var seen: usize = 0;
    const advertised = [_][]const u8{"mcp_fs_read"};
    const runtime = tool_mcp_runtime.RuntimeCapabilities{ .context = @ptrCast(&seen), .call_tool = callRecordingBytes };
    const tool = switch (resolve(&advertised, runtime, "mcp_fs_read")) {
        .registered => |registered| registered,
        else => return error.TestUnexpectedResult,
    };
    const tools = [_]tool_dispatch.Tool{tool};
    const registry = tool_dispatch.Registry{ .tools = tools[0..] };
    const result = try tool_dispatch.dispatchAuthorizedToolCall(.{
        .allocator = std.testing.allocator,
        .tool_call_name = "mcp_fs_read",
        .mcp_ctx = @ptrCast(&seen),
        .mcp_call_tool = callRecordingBytes,
        .max_tool_result_bytes = 64 * 1024,
        .tool_result_dir = null,
    }, registry, .{ .id = "cap-16k", .name = "mcp_fs_read", .arguments_json = "{}" });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(result_store.stored_text_max_bytes, seen);
}

fn callRecordingView(
    raw: *anyopaque,
    alloc: Allocator,
    _: []const u8,
    _: []const u8,
    _: usize,
    options: tool_mcp_runtime.CallOptions,
) anyerror!?tool_mcp_runtime.CallResult {
    const seen: *tool_mcp_runtime.ResultView = @ptrCast(@alignCast(raw));
    seen.* = options.view;
    return .{ .model_output = try alloc.dupe(u8, "mcp ok") };
}
