const std = @import("std");
const edit_range = @import("../../core/tooling/edit_range.zig");
const file_mutation_contract = @import("../../core/tooling/file_mutation_contract.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const tool_args = @import("../../core/tooling/tool_args.zig");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const text_utils = @import("../../core/shared/text_utils.zig");

const Allocator = std.mem.Allocator;
const max_content_bytes: usize = 4 * 1024 * 1024;

/// Typed input for the core edit_file tool.
pub const Input = file_mutation_contract.EditInput;

/// The fields edit_file takes, in the order its schema advertises them
/// (`src/builtins/tools.zig` pins the two lists equal).
pub const fields = [_][]const u8{ "path", "old_string", "edit_range", "new_string" };

/// Decodes edit_file JSON into an owned Input released by ToolInput.deinit.
pub fn decode(
    ctx: tool_dispatch.DispatchContext,
    args_json: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var args: tool_args.ArgsDecoder = .{ .alloc = ctx.allocator, .scratch = ctx.scratch_allocator, .tool = "edit_file" };
    var parsed = args.parse(args_json) catch |err| return .{ .failure = try args.takeFailure(err) };
    defer parsed.deinit();
    const object = parsed.value.object;
    // Every wrong field is named at once, so one corrected call can pass.
    args.checkFields(object, &fields, &.{ "path", "old_string", "new_string" }) catch |err| return .{ .failure = try args.takeFailure(err) };
    const path = args.requiredString(object, "path") catch |err| return .{ .failure = try args.takeFailure(err) };
    const old = args.requiredString(object, "old_string") catch |err| return .{ .failure = try args.takeFailure(err) };
    const new = args.requiredString(object, "new_string") catch |err| return .{ .failure = try args.takeFailure(err) };
    const range = args.optionalString(object, "edit_range") catch |err| return .{ .failure = try args.takeFailure(err) };

    const input = try ctx.allocator.create(Input);
    errdefer ctx.allocator.destroy(input);
    const owned_path = try ctx.allocator.dupe(u8, path);
    errdefer ctx.allocator.free(owned_path);
    const owned_old = try ctx.allocator.dupe(u8, old);
    errdefer ctx.allocator.free(owned_old);
    const owned_range = if (range) |token| try ctx.allocator.dupe(u8, token) else null;
    errdefer if (owned_range) |token| ctx.allocator.free(token);
    const owned_new = try ctx.allocator.dupe(u8, new);
    errdefer ctx.allocator.free(owned_new);
    input.* = .{
        .path = owned_path,
        .old_string = owned_old,
        .edit_range = owned_range,
        .new_string = owned_new,
    };
    return .{ .input = .{ .ptr = input, .deinit_fn = inputDeinit } };
}

fn inputDeinit(ptr: *anyopaque, alloc: Allocator) void {
    const input: *Input = @ptrCast(@alignCast(ptr));
    input.deinit(alloc);
    alloc.destroy(input);
}

pub fn takeFileMutationInput(
    tool_input: tool_dispatch.ToolInput,
    alloc: Allocator,
) file_mutation_contract.FileMutationInput {
    const input = tool_input.as(Input);
    const moved = input.*;
    alloc.destroy(input);
    return .{ .edit = moved };
}

pub fn validate(
    ctx: tool_dispatch.DispatchContext,
    tool_input: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!?[]u8 {
    const input = tool_input.as(Input);
    if (input.path.len > std.Io.Dir.max_path_bytes) {
        return try ctx.allocator.dupe(
            u8,
            "file mutation preparation failed: path exceeds the preparation limit",
        );
    }
    if (input.old_string.len > max_content_bytes) {
        return try ctx.allocator.dupe(u8, "edit_file failed: old_string exceeds the 4 MiB preparation limit");
    }
    if (input.edit_range) |range| {
        if (edit_range.parse(range) == null) return try ctx.allocator.dupe(u8, edit_range.malformed_message);
    }
    if (input.new_string.len > max_content_bytes) {
        return try ctx.allocator.dupe(
            u8,
            "edit_file failed: new_string exceeds the 4 MiB preparation limit",
        );
    }
    return null;
}

pub fn call(
    ctx: tool_dispatch.DispatchContext,
    _: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    return .{ .failure = try ctx.allocator.dupe(
        u8,
        "edit_file execution requires canonical tool runtime authorization",
    ) };
}

/// Reports that edit_file mutates filesystem state.
pub fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return false;
}

/// Reports that edit_file can destroy prior file content.
pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return true;
}

fn noopInputDeinit(_: *anyopaque, _: Allocator) void {}

test "edit_file decode parses its arguments in the scratch allocator and leaves only the input in the turn" {
    // The null field's escaped name decodes to 8 KiB, which only the parse holds.
    const arguments = "{\"path\":\"notes.txt\",\"old_string\":\"old\",\"new_string\":\"new\",\"" ++ text_utils.repeat("\\u0070", 8 * 1024) ++ "\":null}";
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    const input = switch (try decode(.{ .allocator = turn.allocator(), .scratch_allocator = std.testing.allocator }, arguments)) {
        .input => |value| value.as(Input),
        .failure => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("notes.txt", input.path);
    try std.testing.expectEqualStrings("old", input.old_string);
    try std.testing.expectEqualStrings("new", input.new_string);
    try std.testing.expect(turn.requested_bytes < 4096);
}

test "edit_file decodes invalid argument shapes as failures" {
    const cases = [_]struct {
        json: []const u8,
        reason: []const u8,
    }{
        .{ .json = "{", .reason = "edit_file arguments must be valid JSON" },
        .{ .json = "[]", .reason = "edit_file arguments must be an object" },
        .{ .json = "{\"old_string\":\"a\",\"new_string\":\"b\"}", .reason = "edit_file requires string field \"path\"" },
        .{ .json = "{\"path\":1,\"old_string\":\"a\",\"new_string\":\"b\"}", .reason = "edit_file field \"path\" must be a string" },
        .{ .json = "{\"path\":\"/tmp/x\",\"new_string\":\"b\"}", .reason = "edit_file requires string field \"old_string\"" },
        .{ .json = "{\"path\":\"/tmp/x\",\"old_string\":1,\"new_string\":\"b\"}", .reason = "edit_file field \"old_string\" must be a string" },
        .{ .json = "{\"path\":\"/tmp/x\",\"old_string\":\"a\",\"edit_range\":1,\"new_string\":\"b\"}", .reason = "edit_file field \"edit_range\" must be a string" },
        .{ .json = "{\"path\":\"/tmp/x\",\"old_string\":null,\"edit_range\":\"v1:1:1:00\",\"new_string\":\"b\"}", .reason = "edit_file field \"old_string\" must be a string" },
        .{ .json = "{\"path\":\"/tmp/x\",\"old_string\":\"a\"}", .reason = "edit_file requires string field \"new_string\"" },
        .{ .json = "{\"path\":\"/tmp/x\",\"old_string\":\"a\",\"new_string\":1}", .reason = "edit_file field \"new_string\" must be a string" },
    };

    for (cases) |case| {
        const decoded = try decode(
            .{ .allocator = std.testing.allocator },
            case.json,
        );
        switch (decoded) {
            .failure => |reason| {
                defer std.testing.allocator.free(reason);
                try std.testing.expectEqualStrings(case.reason, reason);
            },
            .input => |input| {
                input.deinit(std.testing.allocator);
                return error.TestExpectedDecodeFailure;
            },
        }
    }
}

test "FXC-4152: edit_file names every wrong field in one failure" {
    const fields_note = "; its fields are path, old_string, edit_range, new_string";
    const cases = [_]struct { json: []const u8, reason: []const u8 }{
        .{
            .json = "{\"path\":\"a.txt\",\"old_text\":\"alpha\",\"new_text\":\"beta\"}",
            .reason = "edit_file has no fields \"old_text\", \"new_text\"; requires string fields \"old_string\", \"new_string\"" ++ fields_note,
        },
        .{
            .json = "{\"file\":\"a.txt\",\"old\":\"alpha\",\"new\":\"beta\"}",
            .reason = "edit_file has no fields \"file\", \"old\", \"new\"; requires string fields \"path\", \"old_string\", \"new_string\"" ++ fields_note,
        },
        .{ .json = "{\"path\":\"a.txt\"}", .reason = "edit_file requires string fields \"old_string\", \"new_string\"" },
        .{ .json = "{\"path\":1,\"old_string\":2,\"new_string\":\"b\"}", .reason = "edit_file fields \"path\", \"old_string\" must be strings" },
        .{
            .json = "{\"path\":\"a.txt\",\"old_string\":1,\"extra\":true}",
            .reason = "edit_file has no field \"extra\"; requires string field \"new_string\"; field \"old_string\" must be a string" ++ fields_note,
        },
    };
    for (cases) |case| {
        switch (try decode(.{ .allocator = std.testing.allocator }, case.json)) {
            .failure => |reason| {
                defer std.testing.allocator.free(reason);
                try std.testing.expectEqualStrings(case.reason, reason);
            },
            .input => |input| {
                input.deinit(std.testing.allocator);
                return error.TestExpectedDecodeFailure;
            },
        }
    }
}

test "edit_file decodes owned typed input for old_string and edit_range" {
    const valid_range = "v1:2:3:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    {
        const decoded = try decode(
            .{ .allocator = std.testing.allocator },
            "{\"path\":\"file.txt\",\"old_string\":\"old\",\"new_string\":\"new\"}",
        );
        const erased = switch (decoded) {
            .input => |input| input,
            .failure => |reason| {
                defer std.testing.allocator.free(reason);
                return error.TestExpectedDecodedInput;
            },
        };
        defer erased.deinit(std.testing.allocator);
        const input = erased.as(Input);
        try std.testing.expectEqualStrings("file.txt", input.path);
        try std.testing.expectEqualStrings("old", input.old_string);
        try std.testing.expectEqualStrings("new", input.new_string);
        try std.testing.expect(
            try validate(.{ .allocator = std.testing.allocator }, erased) == null,
        );
    }
    {
        const decoded = try decode(
            .{ .allocator = std.testing.allocator },
            "{\"path\":\"file.txt\",\"old_string\":\"old\",\"edit_range\":\"" ++ valid_range ++ "\",\"new_string\":\"new\"}",
        );
        const erased = switch (decoded) {
            .input => |input| input,
            .failure => |reason| {
                defer std.testing.allocator.free(reason);
                return error.TestExpectedDecodedInput;
            },
        };
        defer erased.deinit(std.testing.allocator);
        const input = erased.as(Input);
        try std.testing.expectEqualStrings("file.txt", input.path);
        try std.testing.expectEqualStrings("old", input.old_string);
        try std.testing.expectEqualStrings(valid_range, input.edit_range.?);
        try std.testing.expectEqualStrings("new", input.new_string);
        try std.testing.expect(
            try validate(.{ .allocator = std.testing.allocator }, erased) == null,
        );
    }
}

test "edit_file validation enforces independent preparation limits and edit_range syntax" {
    const alloc = std.testing.allocator;
    const oversized_path = try alloc.alloc(u8, std.Io.Dir.max_path_bytes + 1);
    defer alloc.free(oversized_path);
    @memset(oversized_path, 'p');
    const oversized_value = try alloc.alloc(u8, 4 * 1024 * 1024 + 1);
    defer alloc.free(oversized_value);
    @memset(oversized_value, 'x');

    const cases = [_]struct {
        input: Input,
        reason: []const u8,
    }{
        .{
            .input = .{
                .path = oversized_path,
                .old_string = @constCast("old"),
                .new_string = @constCast("new"),
            },
            .reason = "file mutation preparation failed: path exceeds the preparation limit",
        },
        .{
            .input = .{
                .path = @constCast("file.txt"),
                .old_string = oversized_value,
                .new_string = @constCast("new"),
            },
            .reason = "edit_file failed: old_string exceeds the 4 MiB preparation limit",
        },
        .{
            .input = .{
                .path = @constCast("file.txt"),
                .old_string = @constCast("old"),
                .edit_range = @constCast("v1:0:1:not-a-digest"),
                .new_string = @constCast("new"),
            },
            .reason = edit_range.malformed_message,
        },
        .{
            .input = .{
                .path = @constCast("file.txt"),
                .old_string = @constCast("old"),
                .new_string = oversized_value,
            },
            .reason = "edit_file failed: new_string exceeds the 4 MiB preparation limit",
        },
    };

    for (cases) |case| {
        var input = case.input;
        const erased = tool_dispatch.ToolInput{
            .ptr = &input,
            .deinit_fn = noopInputDeinit,
        };
        const reason = try validate(.{ .allocator = alloc }, erased) orelse
            return error.TestExpectedValidationFailure;
        defer alloc.free(reason);
        try std.testing.expectEqualStrings(case.reason, reason);
    }
}
