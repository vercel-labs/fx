const std = @import("std");
const model_context_encoding = @import("../../core/shared/model_context_encoding.zig");
const tool_args = @import("../../core/tooling/tool_args.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");

/// The fields a web tool takes, the one string it requires, and the word its
/// refusal of another field ends with: `web_fetch field "x" is not allowed`.
pub const Fields = struct {
    tool: []const u8,
    names: []const []const u8,
    required: []const u8,
    refused_word: []const u8,
};

pub const Checked = union(enum) {
    /// The required string, borrowed from the arguments.
    required: []const u8,
    /// The refusal, owned by the dispatch allocator.
    failure: []u8,
};

/// The required string of a web tool call, or one refusal that names every
/// wrong field: each field outside `fields.names`, even a null one, and the
/// required field when it is missing or not a string. The model reads each
/// name scalar-encoded and the person reads it plain (`failureWithScalar`).
pub fn check(ctx: tool_dispatch.DispatchContext, comptime fields: Fields, args: std.json.ObjectMap) std.mem.Allocator.Error!Checked {
    var unknown: tool_args.FieldNames = .{};
    var entries = args.iterator();
    while (entries.next()) |entry| {
        if (!tool_args.isOneOf(entry.key_ptr.*, fields.names)) unknown.add(entry.key_ptr.*);
    }
    const required = readRequired(fields.required, args);
    if (unknown.count == 0) return switch (required) {
        .text => |text| .{ .required = text },
        .problem => |problem| .{ .failure = try ctx.allocator.print("{s} {s}", .{ fields.tool, problem }) },
    };

    const one = unknown.count == 1;
    const required_problem: []const u8 = switch (required) {
        .text => "",
        .problem => |problem| problem,
    };
    const result = try tool_dispatch.failureWithScalar(ctx, fields.tool ++ " {s} {f} {s} not " ++ fields.refused_word ++ "{s}{s}", .{
        if (one) "field" else "fields",
        model_context_encoding.scalarList(unknown.named(), unknown.unnamedCount()),
        if (one) "is" else "are",
        if (required == .text) "" else "; ",
        required_problem,
    });
    return .{ .failure = result.failure };
}

const Required = union(enum) {
    text: []const u8,
    /// Fixed text that names what is wrong with the field.
    problem: []const u8,
};

fn readRequired(comptime key: []const u8, args: std.json.ObjectMap) Required {
    const value = args.get(key) orelse return .{ .problem = "field \"" ++ key ++ "\" is required" };
    return switch (value) {
        .string => |text| .{ .text = text },
        else => .{ .problem = "field \"" ++ key ++ "\" must be a string" },
    };
}
