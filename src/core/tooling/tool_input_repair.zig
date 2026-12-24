//! Runs validate-then-repair (`src/core/tool_repair/`) on a built-in tool's
//! call against the input schema the model was shown.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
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

/// Checks a call of `tool` as sent and repairs it only when it fails. The
/// check is the tool's own: its rules' check when it has one, or else its
/// decode, run with `ctx`, so a call the tool accepts is never changed and
/// a repair the tool refuses is never used. The schema only names where to
/// repair. Results are allocated in `arena`.
pub fn validateThenRepair(
    arena: Allocator,
    tool: tool_dispatch.Tool,
    ctx: tool_dispatch.DispatchContext,
    arguments_json: []const u8,
) Allocator.Error!tool_repair.Outcome {
    var fields: [max_contract_fields]tool_repair.Field = undefined;
    const contract = contractOf(tool.model_schema.input_schema, &fields) orelse return .valid;
    var rules = tool.input_rules;
    const check: DecodeCheck = .{ .tool = tool, .ctx = ctx };
    if (rules.accepts_fn == null) {
        rules.context = &check;
        rules.accepts_fn = DecodeCheck.accepts;
    }
    return tool_repair.validateThenRepair(arena, contract, rules, arguments_json);
}

const DecodeCheck = struct {
    tool: tool_dispatch.Tool,
    ctx: tool_dispatch.DispatchContext,

    fn accepts(context: ?*const anyopaque, scratch: Allocator, arguments_json: []const u8) Allocator.Error!bool {
        const self: *const DecodeCheck = @ptrCast(@alignCast(context.?));
        var ctx = self.ctx;
        ctx.allocator = scratch;
        const decoded = self.tool.decode(ctx, arguments_json) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        switch (decoded) {
            .input => |input| {
                input.deinit(scratch);
                return true;
            },
            .failure => |text| {
                scratch.free(text);
                return false;
            },
        }
    }
};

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
        try fmt_rt.appendPrint(&out, arena, "{s}:{s}", .{ item.field, @tagName(item.kind) });
    }
    return out.items;
}

/// Accepts what `probeSchema` describes, as a tool's own check would.
fn probeAccepts(_: ?*const anyopaque, scratch: Allocator, arguments_json: []const u8) Allocator.Error!bool {
    const value = std.json.parseFromSliceLeaky(std.json.Value, scratch, arguments_json, .{}) catch return false;
    if (value != .object) return false;
    const path = value.object.get("path") orelse return false;
    if (path != .string) return false;
    if (value.object.get("limit")) |limit| if (limit != .integer) return false;
    if (value.object.get("globs")) |globs| if (globs != .array) return false;
    return true;
}

test "a built-in schema becomes a contract with its types, required fields, and paths" {
    const probe: tool_dispatch.Tool = .{
        .name = "probe",
        .description = "probe",
        .model_schema = .{ .name = "probe", .description = "probe", .input_schema = comptime model_tool_schema.ObjectSchema.pack(.{
            .properties = &.{
                .{ .name = "path", .json_type = .string },
                .{ .name = "limit", .json_type = .integer },
                .{ .name = "globs", .json_type = .array, .shape = &.{ .array_values = .{ .json_type = .string } } },
            },
            .required = &.{"path"},
            .additional_properties = false,
        }) },
        .input_rules = .{ .accepts_fn = probeAccepts },
        .decode = undefined,
        .call = undefined,
        .reads_only_fn = undefined,
        .irreversible_fn = undefined,
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx: tool_dispatch.DispatchContext = .{ .allocator = arena };
    const valid = "{\"path\":\"a.zig\",\"limit\":2,\"globs\":[\"*.zig\"]}";
    try std.testing.expect(try validateThenRepair(arena, probe, ctx, valid) == .valid);
    const outcome = try validateThenRepair(arena, probe, ctx, "{\"path\":\"[a.zig](http://a.zig)\",\"limit\":null,\"globs\":\"*.zig\"}");
    try std.testing.expectEqualStrings("{\"path\":\"a.zig\",\"globs\":[\"*.zig\"]}", outcome.repaired.arguments_json);
    try std.testing.expectEqualStrings(
        "path:markdown_autolink_path,limit:null_for_optional,globs:bare_string_for_array",
        try describeApplied(arena, outcome.repaired.applied),
    );
    try std.testing.expect(try validateThenRepair(arena, probe, ctx, "{\"limit\":2}") == .invalid);
}
