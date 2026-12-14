//! The exit doors: where fx text leaves the person's own screen and machine,
//! such as `fx ask` output, the `/trace` report, and debug traces. Each door
//! masks the text at its writer, once, with a mask from `text_utils`, so no
//! field can skip it. A JSON document stays valid JSON: only its string
//! values are masked, never its raw bytes.
const std = @import("std");
const text_utils = @import("text_utils.zig");
const json_decode = @import("json_decode.zig");

const Allocator = std.mem.Allocator;

/// A door's mask, such as `text_utils.maskSecrets`: the text masked, or the
/// text itself when it holds nothing to mask.
pub const Mask = *const fn (Allocator, []const u8) Allocator.Error![]const u8;

/// `text` as a door writes it. A whole JSON document has each of its strings
/// masked. Any other text is masked line by line: a line that is a JSON
/// document has its strings masked, as in a JSON Lines file, and any other
/// line is masked as free text. The result lives in `arena`, or is `text`
/// itself.
pub fn maskText(arena: Allocator, text: []const u8, mask: Mask) Allocator.Error![]const u8 {
    if (try isJsonDocument(arena, text)) return maskJsonDocument(arena, text, mask);
    var out: std.Io.Writer.Allocating = .init(arena);
    var changed = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) out.writer.writeByte('\n') catch return error.OutOfMemory;
        first = false;
        const shown = if (try isJsonDocument(arena, line)) try maskJsonDocument(arena, line, mask) else try mask(arena, line);
        if (!std.mem.eql(u8, shown, line)) changed = true;
        out.writer.writeAll(shown) catch return error.OutOfMemory;
    }
    if (!changed) return text;
    return out.written();
}

/// Whether `text` is one JSON object or array, with only spaces around it.
fn isJsonDocument(arena: Allocator, text: []const u8) Allocator.Error!bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0 or (trimmed[0] != '{' and trimmed[0] != '[')) return false;
    return std.json.validate(arena, trimmed);
}

/// `json`, a valid JSON document, with the value of each `"password"` or
/// `"Cookie"` member masked, which no string holds alone
/// (`text_utils.maskJsonMemberSecrets`), and then each string masked with
/// its escapes decoded, so a `\n` in it ends a line, as it does for a reader
/// of the document.
fn maskJsonDocument(arena: Allocator, json: []const u8, mask: Mask) Allocator.Error![]const u8 {
    return maskJsonStrings(arena, try text_utils.maskJsonMemberSecrets(arena, json), mask);
}

/// `json`, a valid JSON document, with each string masked by `mask` and
/// written again as a JSON string. Every other byte stays as it was. The
/// result lives in `arena`, or is `json` itself.
fn maskJsonStrings(arena: Allocator, json: []const u8, mask: Mask) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var copied: usize = 0;
    var changed = false;
    var index: usize = 0;
    while (index < json.len) : (index += 1) {
        if (json[index] != '"') continue;
        const end = closingQuote(json, index + 1);
        const literal = json[index .. end + 1];
        index = end;
        const decoded = json_decode.parseFromSliceLeaky([]const u8, arena, literal, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // A valid document's strings all decode; were one not to, it
            // is masked as free text, so its secret still hides.
            else => literal,
        };
        const masked = try mask(arena, decoded);
        if (std.mem.eql(u8, masked, decoded)) continue;
        out.writer.writeAll(json[copied .. end + 1 - literal.len]) catch return error.OutOfMemory;
        text_utils.writeJsonString(&out.writer, masked) catch return error.OutOfMemory;
        copied = end + 1;
        changed = true;
    }
    if (!changed) return json;
    out.writer.writeAll(json[copied..]) catch return error.OutOfMemory;
    return out.written();
}

/// The index of the quote that closes the string whose text starts at
/// `start`, or the last index when none does.
fn closingQuote(json: []const u8, start: usize) usize {
    var index = start;
    while (index < json.len) : (index += 1) {
        switch (json[index]) {
            '\\' => index += 1,
            '"' => return index,
            else => {},
        }
    }
    return json.len - 1;
}

const url_secret = "https://user:tok_test_EXIT1@example.com/p";

test "a JSON document keeps every byte but its masked strings, and still parses" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const json = "{\"type\":\"tool_start\",\"target\":\"curl " ++ url_secret ++ "\",\"n\":1,\"list\":[\"API_KEY=\\\"tok_test_EXIT2 x\\\" ls\",true]}\n";
    const shown = try maskText(arena, json, text_utils.maskSecrets);
    try std.testing.expect(std.mem.find(u8, shown, "tok_test_") == null);
    var parsed = try std.json.parseFromSlice(std.json.Value, arena, shown, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqualStrings("tool_start", object.get("type").?.string);
    try std.testing.expectEqual(@as(i64, 1), object.get("n").?.integer);
    try std.testing.expect(std.mem.startsWith(u8, object.get("target").?.string, "curl https://"));
    try std.testing.expect(object.get("list").?.array.items[1].bool);
    try std.testing.expect(std.mem.endsWith(u8, shown, "]}\n"));
}

test "a JSON Lines text has each line's strings masked, and free text is masked as text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const lines = "{\"a\":\"" ++ url_secret ++ "\"}\nRunning curl " ++ url_secret ++ "\n[\"API_KEY=tok_test_EXIT3\"]\n";
    const shown = try maskText(arena, lines, text_utils.maskSecrets);
    try std.testing.expect(std.mem.find(u8, shown, "tok_test_") == null);
    var split = std.mem.splitScalar(u8, shown, '\n');
    var parsed_first = try std.json.parseFromSlice(std.json.Value, arena, split.next().?, .{});
    defer parsed_first.deinit();
    try std.testing.expect(std.mem.startsWith(u8, split.next().?, "Running curl https://"));
    var parsed_third = try std.json.parseFromSlice(std.json.Value, arena, split.next().?, .{});
    defer parsed_third.deinit();
    try std.testing.expectEqualStrings("", split.next().?);
}

test "a JSON document's password and cookie members are masked, though no string holds a secret alone" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const json = "{\"type\":\"tool_start\",\"input\":{\"db_password\":\"hunterEXIT4\",\"Cookie\":\"sid=tok_test_EXIT5\",\"note\":\"" ++ url_secret ++ "\"}}";
    for ([_]Mask{ text_utils.maskSecrets, text_utils.maskSecretsCutShort }) |mask| {
        const shown = try maskText(arena, json, mask);
        errdefer std.debug.print("{s}\n", .{shown});
        try std.testing.expect(std.mem.find(u8, shown, "EXIT4") == null);
        try std.testing.expect(std.mem.find(u8, shown, "tok_test_") == null);
        try std.testing.expect(try std.json.validate(arena, shown));
    }
}

test "a quoted credential that a shell word joins to a URL ending in its key is masked, in free text and in a JSON document" {
    // The URL ends at the quote, and the quoted value after it is the
    // token's (finding #162).
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const texts = [_][]const u8{
        "curl https://api.example.com/v1?token='opaque-door-single' -o out",
        "curl https://api.example.com/v1?token=\"opaque-door-double\" -o out",
        "{\"command\":\"curl https://api.example.com/v1?token='opaque-door-json-single'\"}",
        "{\"command\":\"curl https://api.example.com/v1?token=\\\"opaque-door-json-double\\\" -o out\"}",
    };
    for (texts) |text| {
        const shown = try maskText(arena, text, text_utils.maskSecrets);
        errdefer std.debug.print("shown: {s}\n", .{shown});
        try std.testing.expect(std.mem.find(u8, shown, "opaque-door") == null);
        try std.testing.expect(std.mem.find(u8, shown, "api.example.com/v1") != null);
        if (text[0] == '{') try std.testing.expect(try std.json.validate(arena, shown));
    }
}

test "text with nothing to mask is written as it is" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "plain answer\n", "{\"a\":\"b\",\"c\":[1,2]}\n", "", "{not json" }) |text| {
        const shown = try maskText(arena, text, text_utils.maskSecrets);
        try std.testing.expectEqual(text.ptr, shown.ptr);
    }
}
