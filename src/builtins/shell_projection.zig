//! The model tool projection for every surface that advertises tools. Choice
//! between the four `shell` schemas and the `FX_WEB_SEARCH_BACKEND=none`
//! override live here so CLI, TUI, ACP, libfx, and subagents share one path.

const std = @import("std");
const build_options = @import("build_options");
const builtin_gateway = @import("gateway.zig");
const builtin_tools = @import("tools.zig");
const modes = @import("modes.zig");
const mode_registry = @import("../core/modes/mode_registry.zig");
const model_tool_schema = @import("../core/tooling/model_tool_schema.zig");
const tool_dispatch = @import("../core/tooling/tool_dispatch.zig");
const tool_projection = @import("../core/tooling/tool_projection.zig");
const tool_set_contract = @import("../core/tooling/tool_set.zig");

const ShellVariant = builtin_tools.ShellVariant;

/// Builds through `registry`, the mode-aware path that `fx ask` and ACP use.
/// The default variant is the plain build.
pub fn buildModelToolProjection(
    alloc: std.mem.Allocator,
    registry: mode_registry.Registry,
    tool_set: tool_set_contract.ToolSet,
    mode_id: []const u8,
    options: tool_projection.Options,
    variant: ShellVariant,
) !tool_projection.EffectiveToolProjection {
    const effective = applyWebSearchAvailability(options);
    const tools = (try swappedTools(alloc, tool_set, variant)) orelse
        return registry.buildModelToolProjection(alloc, tool_set, mode_id, effective);
    defer alloc.free(tools);
    return registry.buildModelToolProjection(alloc, withTools(tool_set, tools), mode_id, effective);
}

/// Builds for a set with no mode, the path the TUI uses. The default variant
/// is the plain build.
pub fn buildModelToolProjectionForSet(
    alloc: std.mem.Allocator,
    tool_set: tool_set_contract.ToolSet,
    options: tool_projection.Options,
    variant: ShellVariant,
) !tool_projection.EffectiveToolProjection {
    const effective = applyWebSearchAvailability(options);
    const tools = (try swappedTools(alloc, tool_set, variant)) orelse
        return tool_projection.buildModelToolProjectionForSet(alloc, tool_set, effective);
    defer alloc.free(tools);
    return tool_projection.buildModelToolProjectionForSet(alloc, withTools(tool_set, tools), effective);
}

fn withWebSearchDisabled(options: tool_projection.Options, disabled: bool) tool_projection.Options {
    if (!disabled or !options.web_search_available) return options;
    var out = options;
    out.web_search_available = false;
    return out;
}

fn applyWebSearchAvailability(options: tool_projection.Options) tool_projection.Options {
    var out = withWebSearchDisabled(options, builtin_gateway.webSearchDisabled());
    // A provider without built-in web search cannot run the tool, and fx has
    // no other runner for it, so the model never sees it.
    if (!out.web_search_provider_available) out.web_search_available = false;
    return out;
}

/// A copy of the tool list with its `shell` tool replaced. Null when the
/// variant is the default, or when the set has no terminal `shell` tool.
fn swappedTools(
    alloc: std.mem.Allocator,
    tool_set: tool_set_contract.ToolSet,
    variant: ShellVariant,
) !?[]tool_dispatch.Tool {
    // libfx's addon is built without fx's built-in tools (builtin_tools in build.zig). Its shell
    // schema is then never swapped, so the tools' descriptions stay out of the addon.
    if (comptime !build_options.builtin_tools) return null;
    if (!variant.process_only and !variant.runner) return null;
    const shell_index = shellIndex(tool_set) orelse return null;
    const tools = try alloc.dupe(tool_dispatch.Tool, tool_set.registry.tools);
    tools[shell_index] = builtin_tools.shellSpecFor(variant);
    return tools;
}

fn shellIndex(tool_set: tool_set_contract.ToolSet) ?usize {
    for (tool_set.registry.tools, 0..) |tool, index| {
        if (tool.executor_kind == .terminal and std.mem.eql(u8, tool.name, "shell")) return index;
    }
    return null;
}

fn withTools(tool_set: tool_set_contract.ToolSet, tools: []const tool_dispatch.Tool) tool_set_contract.ToolSet {
    return .{
        .registry = .{ .tools = tools },
        .order = tool_set.order,
        .read_only_tool_names = tool_set.read_only_tool_names,
    };
}

fn functionNamed(projection: tool_projection.EffectiveToolProjection, name: []const u8) ?model_tool_schema.FunctionSchema {
    for (projection.advertised_functions) |function| {
        if (std.mem.eql(u8, function.name, name)) return function;
    }
    return null;
}

fn hasProperty(function: model_tool_schema.FunctionSchema, name: []const u8) bool {
    const schema = function.input_schema;
    for (0..schema.propertyCount()) |i| {
        if (std.mem.eql(u8, schema.propertyName(i), name)) return true;
    }
    return false;
}

test "the default variant is the plain projection, and each runner variant adds only its shell schema" {
    const alloc = std.testing.allocator;
    const tool_set = builtin_tools.advertisement_set;

    var direct = try modes.registry.buildModelToolProjection(alloc, tool_set, "auto", .{});
    defer direct.deinit(alloc);
    var plain = try buildModelToolProjection(alloc, modes.registry, tool_set, "auto", .{}, .{});
    defer plain.deinit(alloc);
    try std.testing.expectEqual(direct.advertised_functions.len, plain.advertised_functions.len);
    for (direct.advertised_functions, plain.advertised_functions) |want, got| {
        const want_json = try model_tool_schema.builtinFunctionSchemaJsonAlloc(alloc, want);
        defer alloc.free(want_json);
        const got_json = try model_tool_schema.builtinFunctionSchemaJsonAlloc(alloc, got);
        defer alloc.free(got_json);
        try std.testing.expectEqualStrings(want_json, got_json);
    }

    var runner = try buildModelToolProjection(alloc, modes.registry, tool_set, "auto", .{}, .{ .runner = true });
    defer runner.deinit(alloc);
    const runner_shell = functionNamed(runner, "shell") orelse return error.TestUnexpectedResult;
    try std.testing.expect(hasProperty(runner_shell, "runner"));
    try std.testing.expect(hasProperty(runner_shell, "tty"));

    var process_only = try buildModelToolProjection(alloc, modes.registry, tool_set, "auto", .{}, .{ .process_only = true, .runner = true });
    defer process_only.deinit(alloc);
    const process_shell = functionNamed(process_only, "shell") orelse return error.TestUnexpectedResult;
    try std.testing.expect(hasProperty(process_shell, "runner"));
    try std.testing.expect(!hasProperty(process_shell, "tty"));
}

test "withWebSearchDisabled removes web_search from both mode and set projections" {
    const alloc = std.testing.allocator;
    const tool_set = builtin_tools.advertisement_set;

    const enabled_opts = withWebSearchDisabled(.{ .permission_mode = .yolo }, false);
    try std.testing.expect(enabled_opts.web_search_available);
    var enabled_mode = try buildModelToolProjection(alloc, modes.registry, tool_set, "auto", enabled_opts, .{});
    defer enabled_mode.deinit(alloc);
    try std.testing.expect(tool_projection.containsName(enabled_mode.advertised_names, "web_search"));
    var enabled_set = try buildModelToolProjectionForSet(alloc, tool_set, enabled_opts, .{});
    defer enabled_set.deinit(alloc);
    try std.testing.expect(tool_projection.containsName(enabled_set.advertised_names, "web_search"));

    const opts = withWebSearchDisabled(.{ .permission_mode = .yolo }, true);
    try std.testing.expect(!opts.web_search_available);

    var by_mode = try buildModelToolProjection(alloc, modes.registry, tool_set, "auto", opts, .{});
    defer by_mode.deinit(alloc);
    try std.testing.expect(!tool_projection.containsName(by_mode.advertised_names, "web_search"));

    var by_set = try buildModelToolProjectionForSet(alloc, tool_set, opts, .{});
    defer by_set.deinit(alloc);
    try std.testing.expect(!tool_projection.containsName(by_set.advertised_names, "web_search"));
}

test "web_search is hidden from every surface when the provider cannot run it" {
    const alloc = std.testing.allocator;
    const tool_set = builtin_tools.advertisement_set;

    const without_provider = applyWebSearchAvailability(.{
        .permission_mode = .yolo,
        .web_search_provider_available = false,
    });
    try std.testing.expect(!without_provider.web_search_available);
    var hidden_mode = try buildModelToolProjection(alloc, modes.registry, tool_set, "auto", without_provider, .{});
    defer hidden_mode.deinit(alloc);
    try std.testing.expect(!tool_projection.containsName(hidden_mode.advertised_names, "web_search"));
    try std.testing.expect(!tool_projection.containsName(hidden_mode.toolbox_builtins, "web_search"));
    var hidden_set = try buildModelToolProjectionForSet(alloc, tool_set, without_provider, .{});
    defer hidden_set.deinit(alloc);
    try std.testing.expect(!tool_projection.containsName(hidden_set.advertised_names, "web_search"));

    const with_provider = applyWebSearchAvailability(.{ .permission_mode = .yolo });
    try std.testing.expect(with_provider.web_search_available);
    var offered = try buildModelToolProjection(alloc, modes.registry, tool_set, "auto", with_provider, .{});
    defer offered.deinit(alloc);
    try std.testing.expect(tool_projection.containsName(offered.advertised_names, "web_search"));
}
