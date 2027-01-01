//! The front door of ACP v1's message types: one Zig type for each message in `spec/acp/v1/schema.json`, read and written by one table-driven codec.
//!
//! Decode a message into its type with its table:
//!
//!     var request: acp.types.PromptRequest = undefined;
//!     try acp.decode(arena, acp.types.PromptRequest.table, &request, params);
//!
//! and write one back with `acp.encode(T.table, &value, writer)`. Nothing in
//! fx calls them yet.

const std = @import("std");
const shape = @import("shape.zig");
const codec = @import("codec.zig");

pub const types = @import("types.zig");
pub const Type = shape.Type;
pub const Message = shape.Message;
pub const Side = shape.Side;
pub const Direction = shape.Direction;
pub const messages: []const Message = &types.messages;
pub const decode = codec.decode;
pub const encode = codec.encode;
pub const DecodeError = codec.DecodeError;
pub const EncodeError = codec.EncodeError;

const schema_json = @embedFile("../spec/acp/v1/schema.json");
const round_trip_samples = @embedFile("round_trip_samples.txt");

fn messageIndex(name: []const u8) ?usize {
    for (messages, 0..) |message, index| {
        if (std.mem.eql(u8, message.name, name)) return index;
    }
    return null;
}

test "every generated ACP v1 type and table compiles" {
    std.testing.refAllDecls(types);
}

test "every message in the ACP v1 schema has a type with the schema's method and side" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const schema = try std.json.parseFromSliceLeaky(std.json.Value, arena, schema_json, .{});
    const defs = schema.object.get("$defs").?.object;
    var found: usize = 0;
    for (defs.keys(), defs.values()) |name, body| {
        const method = body.object.get("x-method") orelse continue;
        found += 1;
        const index = messageIndex(name) orelse {
            std.debug.print("schema message {s} has no type\n", .{name});
            return error.TestUnexpectedResult;
        };
        const message = messages[index];
        try std.testing.expectEqualStrings(method.string, message.method);
        try std.testing.expectEqualStrings(body.object.get("x-side").?.string, @tagName(message.side));
        try std.testing.expect(message.type.kind == .object);
    }
    try std.testing.expectEqual(found, messages.len);
}

/// Decodes `text` as `t`, encodes it, and checks the bytes match; then does
/// the same with what it wrote.
fn expectRoundTrip(arena: std.mem.Allocator, t: *const Type, text: []const u8) !void {
    var current = text;
    for (0..2) |_| {
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, current, .{});
        const bytes = arena.rawAlloc(t.size, .fromByteUnits(t.alignment), @returnAddress()) orelse return error.OutOfMemory;
        try decode(arena, t, bytes, value);
        var out: std.Io.Writer.Allocating = .init(arena);
        try encode(t, bytes, &out.writer);
        try std.testing.expectEqualStrings(text, out.written());
        current = out.written();
    }
}

test "every ACP v1 message sample decodes and encodes back to the same bytes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var sampled: [types.messages.len]bool = @splat(false);
    var lines = std.mem.splitScalar(u8, round_trip_samples, '\n');
    var count: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const space = std.mem.findScalar(u8, line, ' ') orelse return error.TestUnexpectedResult;
        const name = line[0..space];
        const index = messageIndex(name) orelse {
            std.debug.print("sample of unknown message {s}\n", .{name});
            return error.TestUnexpectedResult;
        };
        sampled[index] = true;
        _ = arena_state.reset(.retain_capacity);
        expectRoundTrip(arena_state.allocator(), messages[index].type, line[space + 1 ..]) catch |err| {
            std.debug.print("{s} sample: {s}\n", .{ name, line[space + 1 ..] });
            return err;
        };
        count += 1;
    }
    for (sampled, messages) |was_sampled, message| {
        if (!was_sampled) {
            std.debug.print("message {s} has no sample\n", .{message.name});
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expect(count >= messages.len);
}

test "a decoded session update reads through its Zig type" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\{"sessionId":"s-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hello"}}}
    ;
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    var notification: types.SessionNotification = undefined;
    try decode(arena, types.SessionNotification.table, &notification, value);
    try std.testing.expectEqualStrings("s-1", notification.session_id);
    try std.testing.expectEqual(types.SessionUpdate.Kind.agent_message_chunk, notification.update.kind);
    const content = notification.update.value.agent_message_chunk.content;
    try std.testing.expectEqual(types.ContentBlock.Kind.text, content.kind);
    try std.testing.expectEqualStrings("hello", content.value.text.text);
    try std.testing.expect(notification.update.value.agent_message_chunk.message_id == null);
}

test "a message built in Zig encodes its required and default members" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const response: types.PromptResponse = .{ .stop_reason = .max_turn_requests };
    try encode(types.PromptResponse.table, &response, &out.writer);
    try std.testing.expectEqualStrings("{\"stopReason\":\"max_turn_requests\"}", out.written());
}
