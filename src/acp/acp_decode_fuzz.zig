//! The `acp_decode` fuzz target of `acp.decode` and `acp.encode`, which sits in fx because the `protocol` module imports only std.

const std = @import("std");
const acp = @import("protocol").acp;
const fuzz_seed = @import("fuzz_seed");

/// The most JSON bytes one input holds.
const acp_decode_buffer_bytes = 4096;

test "every ACP v1 message type decodes or refuses fuzzed JSON, and what decodes encodes and decodes again to the same bytes" {
    try std.testing.fuzz({}, fuzzAcpDecode, .{
        .corpus = &(fuzz_seed.slices(.{
            "",
            "{}",
            "[]",
            "null",
            "{\"sessionId\":\"s\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"hi\"}}}",
            "{\"stopReason\":\"end_turn\",\"_meta\":{\"a\":[1,2.5,null,true]}}",
            "{\"action\":\"later\",\"until\":5}",
        }) ++ @import("fuzz_corpus").acp_decode.*),
    });
}

test "every saved input of the acp_decode fuzz target starts with the length of the bytes it holds, within its buffer" {
    try fuzz_seed.expectSavedSlicesWithin(@import("fuzz_corpus").acp_decode, acp_decode_buffer_bytes);
}

/// Parses the input's text, changes the parsed value as the input's later
/// reads say, and decodes it as each message type. Any decode error is a
/// refusal; what decodes must encode, and that text must decode as the same
/// type and encode to the same bytes.
fn fuzzAcpDecode(_: void, smith: *std.testing.Smith) !void {
    var input: [acp_decode_buffer_bytes]u8 = undefined;
    const text = input[0..smith.slice(&input)];
    errdefer std.debug.print("text: \"{f}\"\n", .{fuzz_seed.preview(text)});
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var value = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return;
    try changeJson(arena, smith, &value);
    for (acp.messages) |message| {
        errdefer std.debug.print("message: {s}\n", .{message.name});
        const written = try decodeAndEncode(arena, message.type, value) orelse continue;
        errdefer std.debug.print("written: {s}\n", .{written});
        const again = try std.json.parseFromSliceLeaky(std.json.Value, arena, written, .{});
        const rewritten = try decodeAndEncode(arena, message.type, again) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(written, rewritten);
    }
}

/// `value` decoded as `t` and encoded, in `arena`; null when decode refuses it.
fn decodeAndEncode(arena: std.mem.Allocator, t: *const acp.Type, value: std.json.Value) !?[]const u8 {
    const bytes = arena.rawAlloc(t.size, .fromByteUnits(t.alignment), @returnAddress()) orelse return error.OutOfMemory;
    acp.decode(arena, t, bytes, value) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    var out: std.Io.Writer.Allocating = .init(arena);
    try acp.encode(t, bytes, &out.writer);
    return out.written();
}

/// Strings a changed value can take: the empty one, a tag no type has, and
/// text that needs escapes.
const fuzz_strings = [_][]const u8{ "", "x-unknown", "\"\\\n\u{e9}\u{1f600}" };
/// Numbers a changed value can take as JSON text, past what i64 and f64 hold.
const fuzz_number_texts = [_][]const u8{ "18446744073709551616", "-9223372036854775809", "1e999", "-1e999" };

/// Changes `value` as the input's reads after its text say. A read of 0
/// keeps a value and visits its members, and an input with no reads left
/// reads 0, so a saved input decodes as its text. Each value it writes is
/// one that some JSON text parses to.
fn changeJson(arena: std.mem.Allocator, smith: *std.testing.Smith, value: *std.json.Value) !void {
    switch (smith.valueRangeAtMost(u8, 0, 9)) {
        0 => switch (value.*) {
            .object => |*object| {
                var index: usize = 0;
                while (index < object.count()) {
                    if (smith.valueRangeAtMost(u8, 0, 15) == 15) {
                        object.orderedRemoveAt(index);
                        continue;
                    }
                    try changeJson(arena, smith, &object.values()[index]);
                    index += 1;
                }
            },
            .array => |array| for (array.items) |*item| try changeJson(arena, smith, item),
            else => {},
        },
        1 => value.* = .null,
        2 => value.* = .{ .bool = smith.value(bool) },
        3 => value.* = .{ .integer = smith.value(i64) },
        4 => value.* = .{ .float = @as(f64, @floatFromInt(smith.value(i32))) / 8.0 },
        5 => value.* = .{ .number_string = fuzz_number_texts[smith.index(fuzz_number_texts.len)] },
        6 => value.* = .{ .string = fuzz_strings[smith.index(fuzz_strings.len)] },
        7 => value.* = .{ .object = .empty },
        8 => value.* = .{ .array = .init(arena) },
        else => {
            // Copied first: the result is written into `value.*` as it is built.
            const inner = value.*;
            value.* = .{ .array = try wrapped(arena, inner) };
        },
    }
}

/// A one-item array that holds `value`, so values nest deeper.
fn wrapped(arena: std.mem.Allocator, value: std.json.Value) !std.json.Array {
    var array: std.json.Array = .init(arena);
    try array.append(value);
    return array;
}
