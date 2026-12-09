//! Runs validate-then-repair (`src/core/tool_repair/`) on a built-in tool's
//! call against the input schema the model was shown.

const std = @import("std");
const tool_repair = @import("../tool_repair/tool_repair.zig");
const model_tool_schema = @import("model_tool_schema.zig");
const tool_dispatch = @import("tool_dispatch.zig");

const Allocator = std.mem.Allocator;

/// The most properties a built-in tool's input has. A larger schema is left
/// unchecked.
const max_contract_fields = 32;

/// Whether the layer checks a tool's calls. MCP tools repair their own
/// arguments when they are sent, and host tools are the host's. A toolbox
/// run's arguments are the input of the tool it runs, which toolbox reads
/// itself (`tests/e2e/toolbox.test.ts` "a toolbox run whose arguments the
/// model wrote as JSON text reaches the MCP tool as their object").
pub fn checksTool(executor_kind: tool_dispatch.ExecutorKind) bool {
    return switch (executor_kind) {
        .mcp_tool, .host, .toolbox => false,
        else => true,
    };
}

/// Checks `arguments_json` against `schema` and the tool's own rules, and
/// repairs it only when it fails. Results are allocated in `arena`.
pub fn validateThenRepair(
    arena: Allocator,
    schema: model_tool_schema.FunctionSchema,
    rules: tool_repair.ToolRules,
    arguments_json: []const u8,
) Allocator.Error!tool_repair.Outcome {
    var fields: [max_contract_fields]tool_repair.Field = undefined;
    const contract = contractOf(schema.input_schema, &fields) orelse return .valid;
    return tool_repair.validateThenRepair(arena, contract, rules, arguments_json);
}

/// The contract `input` advertises, with its fields in `buffer`. Null for a
/// schema with no properties or more than the buffer holds.
fn contractOf(input: model_tool_schema.ObjectSchema, buffer: []tool_repair.Field) ?tool_repair.Contract {
    const count = input.propertyCount();
    if (count == 0 or count > buffer.len) return null;
    for (0..count) |index| {
        const name = input.propertyName(index);
        buffer[index] = .{
            .name = name,
            .expected = expectedOf(input, index, name),
            .required = input.requires(name),
        };
    }
    return .{ .fields = buffer[0..count], .closed = input.additionalProperties() == false };
}

fn expectedOf(input: model_tool_schema.ObjectSchema, index: usize, name: []const u8) tool_repair.Expected {
    return switch (input.propertyType(index)) {
        .string => if (isPathName(name)) .path else .string,
        .integer => .integer,
        .boolean => .boolean,
        .object => .object,
        .array => if (input.propertyItemType(index) == .string) .string_array else .array,
    };
}

/// A field that names a file or folder, which fx opens rather than shows.
fn isPathName(name: []const u8) bool {
    return std.mem.eql(u8, name, "path") or std.mem.eql(u8, name, "cwd") or std.mem.endsWith(u8, name, "_path");
}

/// The repairs applied, as `field:kind` pairs joined by commas, for a trace.
pub fn describeApplied(arena: Allocator, applied: []const tool_repair.Applied) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (applied, 0..) |item, index| {
        if (index != 0) try out.append(arena, ',');
        try out.print(arena, "{s}:{s}", .{ item.field, @tagName(item.kind) });
    }
    return out.items;
}

test "a built-in schema becomes a contract with its types, required fields, and paths" {
    const schema: model_tool_schema.FunctionSchema = .{
        .name = "probe",
        .description = "probe",
        .input_schema = comptime model_tool_schema.ObjectSchema.pack(.{
            .properties = &.{
                .{ .name = "path", .json_type = .string },
                .{ .name = "limit", .json_type = .integer },
                .{ .name = "globs", .json_type = .array, .shape = &.{ .array_values = .{ .json_type = .string } } },
            },
            .required = &.{"path"},
            .additional_properties = false,
        }),
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const valid = "{\"path\":\"a.zig\",\"limit\":2,\"globs\":[\"*.zig\"]}";
    try std.testing.expect(try validateThenRepair(arena, schema, .{}, valid) == .valid);
    const outcome = try validateThenRepair(arena, schema, .{}, "{\"path\":\"[a.zig](http://a.zig)\",\"limit\":null,\"globs\":\"*.zig\"}");
    try std.testing.expectEqualStrings("{\"path\":\"a.zig\",\"globs\":[\"*.zig\"]}", outcome.repaired.arguments_json);
    try std.testing.expectEqualStrings(
        "path:markdown_autolink_path,limit:null_for_optional,globs:bare_string_for_array",
        try describeApplied(arena, outcome.repaired.applied),
    );
    try std.testing.expect(try validateThenRepair(arena, schema, .{}, "{\"limit\":2}") == .invalid);
}
