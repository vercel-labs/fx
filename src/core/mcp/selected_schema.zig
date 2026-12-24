const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const collections = @import("../shared/collections.zig");
const context_limits = @import("../config/context_limits.zig");
const model_context_encoding = @import("../shared/model_context_encoding.zig");
const model_tool_schema = @import("../tooling/model_tool_schema.zig");
const tool_mcp_runtime = @import("../tooling/tool_mcp_runtime.zig");
const McpTool = @import("catalog_state.zig").McpTool;
const tool_words = @import("tool_words.zig");
const Allocator = std.mem.Allocator;
const testing_allocator = @import("../shared/testing_allocator.zig");
const encodeScalarAlloc = model_context_encoding.scalarAlloc;

pub const AlwaysLoadedTools = struct {
    tools: []tool_mcp_runtime.SelectedTool,
    /// Owned context notice naming tools the schema budget left unloaded.
    notice: ?[]u8 = null,

    pub fn deinit(self: *AlwaysLoadedTools, alloc: Allocator) void {
        tool_mcp_runtime.freeSelectedTools(alloc, self.tools);
        if (self.notice) |notice| alloc.free(notice);
        self.* = undefined;
    }
};

/// Always-loaded tools share one `mcp_selected_schema_bytes` budget, in the
/// order they are added. Once one doesn't fit, it and every later one are
/// only counted, and stay reachable through toolbox.
pub const AlwaysLoaded = struct {
    selected: collections.List(tool_mcp_runtime.SelectedTool) = .empty,
    remaining: usize,
    omitted: usize = 0,

    pub fn init(limits: context_limits.Values) AlwaysLoaded {
        return .{ .remaining = limits.mcp_selected_schema_bytes.effectiveBytes() };
    }

    pub fn deinit(b: *AlwaysLoaded, alloc: Allocator) void {
        for (b.selected.items) |tool| tool.deinit(alloc);
        // The list's whole capacity, not just its tools.
        b.selected.deinit(alloc);
        b.* = undefined;
    }

    pub fn add(
        b: *AlwaysLoaded,
        alloc: Allocator,
        tool: McpTool,
        server_instructions: ?[]const u8,
        binding: tool_mcp_runtime.Binding,
        limits: context_limits.Values,
    ) !void {
        if (b.omitted > 0) {
            b.omitted += 1;
            return;
        }
        var projection = try project(alloc, tool, server_instructions, limits);
        const payload = switch (projection) {
            .selected, .rejected => |value| value,
        };
        if (projection == .rejected or payload.model_output.len > b.remaining) {
            if (projection == .selected) b.omitted += 1;
            projection.deinit(alloc);
            return;
        }
        if (payload.notice) |notice| alloc.free(notice);
        errdefer alloc.free(payload.model_output);
        const name = try alloc.dupe(u8, tool.prefixed_name);
        errdefer alloc.free(name);
        try b.selected.append(alloc, .{ .name = name, .schema_json = payload.model_output, .mcp_binding = binding });
        b.remaining -= payload.model_output.len;
    }

    /// Hands the tools over, with a notice when the budget left any out.
    pub fn finish(b: *AlwaysLoaded, alloc: Allocator) !AlwaysLoadedTools {
        const one = b.omitted == 1;
        const notice = if (b.omitted > 0) try fmt_rt.allocPrint(
            alloc,
            "{d} MCP tool{s} that load{s} at start didn't fit the mcp_selected_schema_bytes limit; the model can still find and use {s}",
            .{ b.omitted, if (one) "" else "s", if (one) "s" else "", if (one) "it" else "them" },
        ) else null;
        errdefer if (notice) |value| alloc.free(value);
        return .{ .tools = try b.selected.toOwnedSlice(alloc), .notice = notice };
    }
};

pub fn project(alloc: Allocator, tool: McpTool, server_instructions: ?[]const u8, limits: context_limits.Values) !tool_mcp_runtime.ToolSchemaResult {
    const instruction_limit = limits.mcp_server_instructions_bytes;
    const observed = if (server_instructions) |value| value.len else 0;
    const instructions = if (server_instructions) |value| value[0..context_limits.lineSafePrefixLength(value, instruction_limit.effectiveBytes())] else null;
    const truncated = if (instructions) |value| value.len < observed else false;
    const schema = try buildToolSchemaJsonWithLimitMarker(alloc, tool, instructions, truncated, observed, instruction_limit);
    var schema_owned = true;
    errdefer if (schema_owned) alloc.free(schema);
    const limit = limits.mcp_selected_schema_bytes;
    if (schema.len > limit.effectiveBytes()) {
        const schema_bytes = schema.len;
        alloc.free(schema);
        schema_owned = false;
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try out.writer.writeAll("{\"context_limit_rejection\":{\"name\":\"mcp_selected_schema_bytes\",\"tool\":");
        try model_context_encoding.writeJsonScalar(alloc, &out.writer, tool.prefixed_name);
        try fmt_rt.print(&out.writer, ",\"action\":\"rejected\",\"observed_bytes\":{d},\"effective_bytes\":{d},\"source\":\"{s}\",\"override\":\"--context-limit mcp_selected_schema_bytes=BYTES|off\"}}}}", .{ schema_bytes, limit.effectiveBytes(), limit.source.label() });
        const output = try out.toOwnedSlice();
        errdefer alloc.free(output);
        return .{ .rejected = .{ .model_output = output, .notice = try renderSchemaNotice(alloc, tool.prefixed_name, .schema_rejected, schema_bytes, limit) } };
    }
    return .{ .selected = .{ .model_output = schema, .notice = if (truncated) try renderSchemaNotice(alloc, tool.prefixed_name, .instructions_cut, observed, instruction_limit) else null } };
}

fn buildToolSchemaJsonWithLimitMarker(
    alloc: Allocator,
    tool: McpTool,
    instructions: ?[]const u8,
    instructions_truncated: bool,
    instruction_observed_bytes: usize,
    limit: context_limits.Resolved,
) ![]u8 {
    // The instructions follow the description after a blank line, so the
    // description's own trailing whitespace would show as more blank lines.
    const description = if (instructions != null) std.mem.trimEnd(u8, tool.description, &std.ascii.whitespace) else tool.description;
    const encoded_description = try encodeScalarAlloc(alloc, description);
    defer alloc.free(encoded_description);
    const encoded_instructions = if (instructions) |text| try encodeScalarAlloc(alloc, text) else null;
    defer if (encoded_instructions) |text| alloc.free(text);
    const merged_description = if (instructions != null)
        if (instructions_truncated)
            try fmt_rt.allocPrint(
                alloc,
                "{s}\n\nServer instructions: {s}\n<context_limit name=\"mcp_server_instructions_bytes\" action=\"truncated\" observed_bytes=\"{d}\" effective_bytes=\"{d}\" source=\"{s}\" override=\"--context-limit mcp_server_instructions_bytes=BYTES|off\" />",
                .{ encoded_description, encoded_instructions.?, instruction_observed_bytes, limit.effectiveBytes(), limit.source.label() },
            )
        else
            try fmt_rt.allocPrint(alloc, "{s}\n\nServer instructions: {s}", .{ encoded_description, encoded_instructions.? })
    else
        try alloc.dupe(u8, encoded_description);
    defer alloc.free(merged_description);
    return model_tool_schema.dynamicFunctionSchemaJsonAlloc(
        alloc,
        tool.prefixed_name,
        merged_description,
        tool.input_schema_json,
    );
}

/// What a limit did to an MCP tool's schema.
const SchemaCut = enum {
    /// The whole schema was over `mcp_selected_schema_bytes`, so the tool was left out.
    schema_rejected,
    /// The server's instructions were over `mcp_server_instructions_bytes` and were cut.
    instructions_cut,
};

fn renderSchemaNotice(
    alloc: Allocator,
    tool_name: []const u8,
    cut: SchemaCut,
    observed_bytes: usize,
    limit: context_limits.Resolved,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    try out.writer.writeAll(switch (cut) {
        .schema_rejected => "",
        .instructions_cut => "The server instructions for ",
    });
    try out.writer.writeAll(try tool_words.words(scratch_state.allocator(), tool_name, null, ""));
    const limit_name: context_limits.Name = switch (cut) {
        .schema_rejected => .mcp_selected_schema_bytes,
        .instructions_cut => .mcp_server_instructions_bytes,
    };
    switch (cut) {
        .schema_rejected => try fmt_rt.print(&out.writer, " was left out: its schema is {f}, over ", .{context_limits.byteAmount(observed_bytes)}),
        .instructions_cut => try fmt_rt.print(&out.writer, " were cut: they are {f}, over ", .{context_limits.byteAmount(observed_bytes)}),
    }
    try context_limits.writeLimit(&out.writer, limit_name, limit.effectiveBytes(), "bytes", limit.source);
    try context_limits.writeChangeHint(&out.writer, limit_name);
    return try out.toOwnedSlice();
}

const testing = std.testing;

/// Adds four always-loaded tools and hands them over, as
/// `snapshotAlwaysLoadedTools` does. With four the list's capacity passes
/// its length.
fn loadFour(alloc: Allocator) !void {
    var loaded: AlwaysLoaded = .init(.{});
    errdefer loaded.deinit(alloc);
    var names = [_][5]u8{ "srv_a".*, "srv_b".*, "srv_c".*, "srv_d".* };
    var description = "Echoes text.".*;
    var schema = "{\"type\":\"object\"}".*;
    for (&names) |*name| {
        const tool: McpTool = .{ .original_name = name[4..], .prefixed_name = name, .description = &description, .input_schema_json = &schema, .tags = &.{} };
        // The schema's writer reports a failed allocation as WriteFailed.
        loaded.add(alloc, tool, null, .{ .runtime_generation = 1, .connection_generation = 1, .catalog_generation = 1, .auth_generation = 1 }, .{}) catch |err| return switch (err) {
            error.WriteFailed => error.OutOfMemory,
            else => err,
        };
    }
    var tools = try loaded.finish(alloc);
    defer tools.deinit(alloc);
    try testing.expectEqual(@as(usize, 4), tools.tools.len);
}

test "a description's trailing whitespace stays out of its join with the server's instructions" {
    const alloc = testing.allocator;
    var name = "srv_read".*;
    var schema = "{\"type\":\"object\"}".*;
    for ([_][]const u8{ "Reads a file.\n\x0b", "Reads a file.\r\n\x0c", "Reads a file. \t" }) |text| {
        const description = try alloc.dupe(u8, text);
        defer alloc.free(description);
        const tool: McpTool = .{ .original_name = name[4..], .prefixed_name = &name, .description = description, .input_schema_json = &schema, .tags = &.{} };
        var result = try project(alloc, tool, "be kind", .{});
        defer result.deinit(alloc);
        try testing.expect(result == .selected);
        try testing.expect(std.mem.find(u8, result.selected.model_output, "Reads a file.\\n\\nServer instructions: be kind") != null);
    }
}

test "always-loaded tools are freed whole when memory runs out partway" {
    try testing.checkAllAllocationFailures(testing_allocator.no_resize, loadFour, .{});
}

test "schema limit notices say what was left out in words, with no tag or key=value" {
    const alloc = testing.allocator;
    var name = "mcp_srv_read".*;
    var description = "Reads a file.".*;
    var schema = "{\"type\":\"object\"}".*;
    const tool: McpTool = .{ .original_name = name[4..], .prefixed_name = &name, .description = &description, .input_schema_json = &schema, .tags = &.{} };

    var limits = context_limits.Values{};
    limits.mcp_selected_schema_bytes = .{ .value = .{ .bytes = 10 }, .source = .command_line };
    var rejected = try project(alloc, tool, null, limits);
    defer rejected.deinit(alloc);
    try testing.expect(rejected == .rejected);
    const rejected_notice = rejected.rejected.notice.?;
    try testing.expect(std.mem.startsWith(u8, rejected_notice, "Srv to read was left out: its schema is "));
    try testing.expect(std.mem.endsWith(u8, rejected_notice, " bytes, over 10 bytes, the mcp_selected_schema_bytes limit set on the command line; change it with --context-limit mcp_selected_schema_bytes=BYTES|off"));

    var instruction_limits = context_limits.Values{};
    instruction_limits.mcp_server_instructions_bytes = .{ .value = .{ .bytes = 4 }, .source = .compiled_default };
    var cut = try project(alloc, tool, "be kind to files", instruction_limits);
    defer cut.deinit(alloc);
    try testing.expectEqualStrings(
        "The server instructions for Srv to read were cut: they are 16 bytes, over 4 bytes, the mcp_server_instructions_bytes limit set by default; change it with --context-limit mcp_server_instructions_bytes=BYTES|off",
        cut.selected.notice.?,
    );

    // The budget holds one copy of the tool's schema, so a second copy is left out.
    var whole = try project(alloc, tool, null, .{});
    defer whole.deinit(alloc);
    var one_schema = context_limits.Values{};
    one_schema.mcp_selected_schema_bytes = .{ .value = .{ .bytes = whole.selected.model_output.len }, .source = .command_line };
    var loaded: AlwaysLoaded = .init(one_schema);
    for (0..2) |_| loaded.add(alloc, tool, null, .{ .runtime_generation = 1, .connection_generation = 1, .catalog_generation = 1, .auth_generation = 1 }, one_schema) catch |err| return switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => err,
    };
    var tools = try loaded.finish(alloc);
    defer tools.deinit(alloc);
    try testing.expectEqualStrings(
        "1 MCP tool that loads at start didn't fit the mcp_selected_schema_bytes limit; the model can still find and use it",
        tools.notice.?,
    );
}

test "server instructions of one byte over their limit read in the singular" {
    const limit: context_limits.Resolved = .{ .value = .{ .bytes = 0 }, .source = .command_line };
    const notice = try renderSchemaNotice(testing.allocator, "mcp__srv__read", .instructions_cut, 1, limit);
    defer testing.allocator.free(notice);
    try testing.expect(std.mem.endsWith(u8, notice, " were cut: they are 1 byte, over 0 bytes, the mcp_server_instructions_bytes limit set on the command line; change it with --context-limit mcp_server_instructions_bytes=BYTES|off"));
}
