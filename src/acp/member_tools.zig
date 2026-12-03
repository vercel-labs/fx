//! The tools a client's session offers: the host's own tools when its
//! client registered some, else fx's built-in pack where the process runs fx's
//! native tools. The descriptions of the calls are
//! `src/protocol/libfx/tool_call_presentation.zig`'s.
const std = @import("std");
const server = @import("server.zig");
const tool_call_presentation = @import("../protocol/libfx/tool_call_presentation.zig");
const builtin_tools = @import("../builtins/tools.zig");
const host_target = @import("../core/hosts/target.zig");
const testing_allocator = @import("../core/shared/testing_allocator.zig");
const tool_dispatch = @import("../core/tooling/tooling.zig").tool_dispatch;
const tool_set_contract = @import("../core/tooling/tooling.zig").tool_set;
const types = @import("../core/shared/types.zig");

const ToolCall = types.ToolCall;

pub fn activeToolSet(member: *const server.Member) tool_set_contract.ToolSet {
    if (member.host_tools.tools.len > 0) return member.host_tools.toolSet();
    if (comptime host_target.is_wasm) return tool_set_contract.empty;
    return if (member.host.cfg.allowsNativeTools()) builtin_tools.advertisement_set else tool_set_contract.empty;
}

pub fn activeToolRegistry(state: *const server.Member) tool_dispatch.Registry {
    return activeToolSet(state).registry;
}

test "describeToolCall flags internal discovery and names MCP identity" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = builtin_tools.registry;

    const search = try tool_call_presentation.describeToolCall(registry, arena, .{ .id = "a", .name = "toolbox", .arguments_json = "{\"search\":\"echo\"}" }, null);
    try std.testing.expect(search.meta.internal);
    const open = try tool_call_presentation.describeToolCall(registry, arena, .{ .id = "b", .name = "toolbox", .arguments_json = "{\"open\":\"mcp_mini_echo\"}" }, null);
    try std.testing.expect(open.meta.internal);
    const read = try tool_call_presentation.describeToolCall(registry, arena, .{ .id = "c", .name = "read_file", .arguments_json = "{}" }, null);
    try std.testing.expect(!read.meta.internal);
    try std.testing.expect(read.meta.mcp == null);

    var server_name = "mini".*;
    var tool_name = "browser_eval".*;
    const untitled = try tool_call_presentation.describeToolCall(registry, arena, .{ .id = "d", .name = "mcp_mini_browser_eval", .arguments_json = "{}" }, .{
        .server = &server_name,
        .tool = &tool_name,
    });
    try std.testing.expectEqualStrings("browser_eval", untitled.title);
    try std.testing.expectEqualStrings("mini", untitled.meta.mcp.?.server);
    var title = "Evaluate JavaScript".*;
    const titled = try tool_call_presentation.describeToolCall(registry, arena, .{ .id = "e", .name = "mcp_mini_browser_eval", .arguments_json = "{}" }, .{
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
    try std.testing.expectEqualStrings("Searching zig build test output for \"error:\"", (try tool_call_presentation.describeToolCall(registry, arena, read, null)).title);
    var unresolved = read;
    unresolved.resolved_display_target = null;
    try std.testing.expectEqualStrings("Searching command output", (try tool_call_presentation.describeToolCall(registry, arena, unresolved, null)).title);
    const file: ToolCall = .{ .id = "file", .name = "read_file", .arguments_json = "{\"path\":\"a.txt\"}" };
    try std.testing.expectEqualStrings("Reading", (try tool_call_presentation.describeToolCall(registry, arena, file, null)).title);
}

test "a shell call's title names a remote or isolated runner after its verb, and a local run's title stays the verb" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var call: ToolCall = .{ .id = "shell", .name = "shell", .arguments_json = "{\"command\":\"uname -a\"}" };
    call.command_placement = .remote;
    try std.testing.expectEqualStrings("Running on remote", (try tool_call_presentation.describeToolCall(builtin_tools.registry, arena, call, null)).title);
    call.command_placement = .isolated;
    try std.testing.expectEqualStrings("Running on isolated", (try tool_call_presentation.describeToolCall(builtin_tools.registry, arena, call, null)).title);
    call.command_placement = .local;
    try std.testing.expectEqualStrings("Running", (try tool_call_presentation.describeToolCall(builtin_tools.registry, arena, call, null)).title);
    call.command_placement = null;
    try std.testing.expectEqualStrings("Running", (try tool_call_presentation.describeToolCall(builtin_tools.registry, arena, call, null)).title);
}

test "FXC-2322_U1: describeToolCall passes OutOfMemory up instead of the generic title" {
    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 0 });
    const file: ToolCall = .{ .id = "file", .name = "read_file", .arguments_json = "{\"path\":\"a.txt\"}" };
    try std.testing.expectError(error.OutOfMemory, tool_call_presentation.describeToolCall(builtin_tools.registry, failing.allocator(), file, null));

    // An unregistered tool with no MCP identity takes the second title site.
    var failing_unregistered = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 0 });
    const unregistered: ToolCall = .{ .id = "unregistered", .name = "mcp_fake_echo", .arguments_json = "{}" };
    try std.testing.expectError(error.OutOfMemory, tool_call_presentation.describeToolCall(builtin_tools.registry, failing_unregistered.allocator(), unregistered, null));

    // With an MCP identity, the title comes from the identity and nothing allocates.
    var failing_identified = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 0 });
    var server_name = "fake".*;
    var tool_name = "echo".*;
    const identified = try tool_call_presentation.describeToolCall(builtin_tools.registry, failing_identified.allocator(), unregistered, .{
        .server = &server_name,
        .tool = &tool_name,
    });
    try std.testing.expectEqualStrings("echo", identified.title);
    try std.testing.expectEqualStrings("fake", identified.meta.mcp.?.server);
}
