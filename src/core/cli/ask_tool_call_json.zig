//! What `fx ask --json` and `--stream-events` show of one tool call: its
//! arguments, its result, and its times. This JSON leaves fx, so arguments
//! and results are masked (`maskArguments`, `previewResult`) and bounded, so
//! a large write or output cannot grow the JSON without limit.

const std = @import("std");
const execution_memory = @import("../agent/execution_memory.zig");
const json_depth = @import("../shared/json_depth.zig");
const local_time = @import("../shared/local_time.zig");
const text_utils = @import("../shared/text_utils.zig");
const url_reader = @import("../shared/url_reader.zig");
const toolbox = @import("../tooling/toolbox.zig");
const tool_call_metrics = @import("../workspace/tool_call_metrics.zig");
const builtin_commands = @import("../../builtins/commands.zig");

const Allocator = std.mem.Allocator;

/// Longest string fx shows in a call's `arguments`, and longest
/// `result.text`, in bytes; `fx ask --help` states it.
const text_max_bytes: usize = builtin_commands.ask_tool_call_text_max_bytes;

/// A call's `arguments_json` as the JSON text of `arguments`: masked for
/// `tool_name` (`maskCallArguments`), then bounded as `boundArguments` says,
/// or null as it says. The caller owns the returned text.
pub fn maskArguments(alloc: Allocator, tool_name: []const u8, arguments_json: []const u8) Allocator.Error!?[]u8 {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const masked = (try maskCallArguments(arena_state.allocator(), tool_name, arguments_json)) orelse return null;
    return boundArguments(alloc, masked);
}

/// `arguments_json` with the value of each member whose key names a secret
/// (`text_utils.isSecretKey`, fx's one key rule) written as `[REDACTED]`,
/// each other string masked with `text_utils.maskSecrets`, and a fetch's
/// `url` written by the URL rule (`url_reader.displayAlloc`), which hides
/// one it cannot read whole, such as `user:password@host` with no scheme,
/// that the free-text mask does not see as a URL. A toolbox run of a fetch
/// shows the arguments it carries, masked as the fetch's. Null when they
/// are not a JSON object fx can read. Lives in `arena`.
fn maskCallArguments(arena: Allocator, tool_name: []const u8, arguments_json: []const u8) Allocator.Error!?[]const u8 {
    if (json_depth.exceeds(arguments_json)) return null;
    var parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (parsed != .object) return null;
    var fetch = tool_call_metrics.omitsPayloadsForName(tool_name);
    if (try toolbox.carriedCall(arena, tool_name, arguments_json)) |carried| {
        if (tool_call_metrics.omitsPayloadsForName(carried.name)) {
            fetch = true;
            const carried_arguments = std.json.parseFromSliceLeaky(std.json.Value, arena, carried.arguments_json, .{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => std.json.Value{ .string = url_reader.unreadable_text },
            };
            try parsed.object.put(arena, "arguments", carried_arguments);
        }
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    writeMaskedValue(arena, &out.writer, parsed, fetch) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
    };
    return out.written();
}

fn writeMaskedValue(arena: Allocator, writer: *std.Io.Writer, value: std.json.Value, fetch: bool) !void {
    switch (value) {
        .string => |text| try text_utils.writeJsonCompact(try text_utils.maskSecrets(arena, text), writer),
        .array => |array| {
            try writer.writeByte('[');
            for (array.items, 0..) |item, index| {
                if (index > 0) try writer.writeByte(',');
                try writeMaskedValue(arena, writer, item, fetch);
            }
            try writer.writeByte(']');
        },
        .object => |object| {
            try writer.writeByte('{');
            var entries = object.iterator();
            var first = true;
            while (entries.next()) |entry| {
                if (!first) try writer.writeByte(',');
                first = false;
                const key = entry.key_ptr.*;
                try text_utils.writeJsonCompact(key, writer);
                try writer.writeByte(':');
                if (fetch and std.mem.eql(u8, key, "url")) {
                    const shown = switch (entry.value_ptr.*) {
                        .string => |url| try url_reader.displayAlloc(arena, url),
                        else => url_reader.unreadable_text,
                    };
                    try text_utils.writeJsonCompact(shown, writer);
                } else if (text_utils.isSecretKey(key)) {
                    try text_utils.writeJsonCompact("[REDACTED]", writer);
                } else {
                    try writeMaskedValue(arena, writer, entry.value_ptr.*, fetch);
                }
            }
            try writer.writeByte('}');
        },
        else => try text_utils.writeJsonCompact(value, writer),
    }
}

/// Arguments that are already masked, as the JSON text of `arguments`: each
/// string longer than `text_max_bytes` is cut and says how much it lost.
/// Null when they are not a JSON object or nest deeper than
/// `json_depth.max_depth`: fx never echoes arguments it could not read, as
/// it keeps malformed ones out of its output and traces. The caller owns the
/// returned text.
pub fn boundArguments(alloc: Allocator, masked_json: []const u8) Allocator.Error!?[]u8 {
    if (json_depth.exceeds(masked_json)) return null;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, masked_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    writeBoundValue(alloc, &out.writer, parsed.value) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
    };
    return try out.toOwnedSlice();
}

fn writeBoundValue(alloc: Allocator, writer: *std.Io.Writer, value: std.json.Value) !void {
    switch (value) {
        .string => |text| try writeBoundString(alloc, writer, text),
        .array => |array| {
            try writer.writeByte('[');
            for (array.items, 0..) |item, index| {
                if (index > 0) try writer.writeByte(',');
                try writeBoundValue(alloc, writer, item);
            }
            try writer.writeByte(']');
        },
        .object => |object| {
            try writer.writeByte('{');
            var entries = object.iterator();
            var first = true;
            while (entries.next()) |entry| {
                if (!first) try writer.writeByte(',');
                first = false;
                try text_utils.writeJsonCompact(entry.key_ptr.*, writer);
                try writer.writeByte(':');
                try writeBoundValue(alloc, writer, entry.value_ptr.*);
            }
            try writer.writeByte('}');
        },
        else => try text_utils.writeJsonCompact(value, writer),
    }
}

fn writeBoundString(alloc: Allocator, writer: *std.Io.Writer, text: []const u8) !void {
    const fields_masked = try maskSecretFields(alloc, text);
    defer alloc.free(fields_masked);
    const valid = try text_utils.dupeValidUtf8(alloc, fields_masked);
    defer alloc.free(valid);
    const kept = text_utils.utf8PrefixByBytes(valid, text_max_bytes);
    if (kept.len == valid.len) return text_utils.writeJsonCompact(valid, writer);
    var marked: std.Io.Writer.Allocating = .init(alloc);
    defer marked.deinit();
    try marked.writer.print("{s}…[{d} more bytes]", .{ kept, valid.len - kept.len });
    try text_utils.writeJsonCompact(marked.written(), writer);
}

const field_mask = "[redacted]";
/// Longest key `maskSecretFields` reads; a longer run of key bytes is no key.
const field_key_max_bytes = 64;

/// `text` with the value of each field whose key names a secret
/// (`text_utils.isSecretKey`, fx's one key rule) replaced by `[redacted]`:
/// `key: value`, `key = value`, and `"key": "value"`, as YAML, TOML, .env,
/// and JSON write them, also inside a JSON string as `\"key\":\"value\"`.
/// The text mask catches secret-shaped values and `KEY=value`; a file or a
/// command's output can also hold an opaque value under such a key, and
/// this JSON leaves fx for scripts and CI logs. A count, digits under a key
/// that ends in `tokens`, such as `max_tokens: 1200`, stays. The caller owns
/// the returned text.
pub fn maskSecretFields(alloc: Allocator, text: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var written: usize = 0;
    var at: usize = 0;
    while (at < text.len) {
        const value = secretFieldValueAt(text, at) orelse {
            at += 1;
            continue;
        };
        try out.appendSlice(alloc, text[written..value.start]);
        try out.appendSlice(alloc, field_mask);
        written = value.end;
        at = value.end;
    }
    try out.appendSlice(alloc, text[written..]);
    return out.toOwnedSlice(alloc);
}

const FieldValue = struct { start: usize, end: usize };

fn isFieldKeyByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-' or byte == '.';
}

/// The length of the quote at `at`: `"`, `'`, or the `\"` a JSON string
/// writes for a quote inside it; zero for none.
fn quoteLenAt(text: []const u8, at: usize) usize {
    if (at >= text.len) return 0;
    if (text[at] == '"' or text[at] == '\'') return 1;
    if (text[at] == '\\' and at + 1 < text.len and text[at + 1] == '"') return 2;
    return 0;
}

fn skipLineSpace(text: []const u8, start: usize) usize {
    var at = start;
    while (at < text.len and (text[at] == ' ' or text[at] == '\t')) at += 1;
    return at;
}

/// The value of the secret field whose key starts at `at`, or null.
fn secretFieldValueAt(text: []const u8, at: usize) ?FieldValue {
    if (at > 0 and isFieldKeyByte(text[at - 1])) return null;
    const key_quote_len = quoteLenAt(text, at);
    const key_start = at + key_quote_len;
    var key_end = key_start;
    while (key_end < text.len and isFieldKeyByte(text[key_end])) key_end += 1;
    if (key_end == key_start or key_end - key_start > field_key_max_bytes) return null;
    const key = text[key_start..key_end];
    var after_key = key_end;
    if (key_quote_len > 0) {
        if (!std.mem.eql(u8, text[at..key_start], text[key_end..@min(text.len, key_end + key_quote_len)])) return null;
        after_key += key_quote_len;
    }
    const separator = skipLineSpace(text, after_key);
    if (separator >= text.len or (text[separator] != ':' and text[separator] != '=')) return null;
    if (!text_utils.isSecretKey(key)) return null;
    const value_at = skipLineSpace(text, separator + 1);
    const value = fieldValueAt(text, value_at) orelse return null;
    if (std.ascii.startsWithIgnoreCase(text[value.start..], field_mask)) return null;
    if (isCount(key, text[value.start..value.end])) return null;
    return value;
}

/// The quoted string or the one bare word at `at`. A bare word ends at
/// space, a separator, or a quote or backslash, so a value inside a JSON
/// string never takes the escape after it.
fn fieldValueAt(text: []const u8, at: usize) ?FieldValue {
    const quote_len = quoteLenAt(text, at);
    if (quote_len > 0) {
        const quote = text[at .. at + quote_len];
        const start = at + quote_len;
        var end = start;
        while (end < text.len and text[end] != '\n') : (end += 1) {
            if (quote_len == 1 and text[end] == '\\') {
                end += 1;
                continue;
            }
            if (std.mem.startsWith(u8, text[end..], quote)) break;
        }
        end = @min(end, text.len);
        if (end == start) return null;
        return .{ .start = start, .end = end };
    }
    var end = at;
    while (end < text.len) : (end += 1) {
        switch (text[end]) {
            ' ', '\t', '\r', '\n', ',', ';', '}', ']', '"', '\'', '\\' => break,
            else => {},
        }
    }
    if (end == at) return null;
    return .{ .start = at, .end = end };
}

fn isCount(key: []const u8, value: []const u8) bool {
    if (!std.ascii.endsWithIgnoreCase(key, "tokens")) return false;
    for (value) |byte| {
        if (!std.ascii.isDigit(byte)) return false;
    }
    return true;
}

/// What the model read from a call, as `result` shows it.
pub const ResultPreview = struct {
    /// The masked result, cut to at most `text_max_bytes` at a
    /// character boundary. Owned by the caller.
    text: []u8,
    /// The size of the whole result the model read, in bytes.
    bytes: usize,
    truncated: bool,

    pub fn deinit(self: ResultPreview, alloc: Allocator) void {
        alloc.free(self.text);
    }

    pub fn writeJson(self: ResultPreview, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.writeAll("{\"text\":");
        try text_utils.writeJsonCompact(self.text, writer);
        try writer.print(",\"bytes\":{d},\"truncated\":{s}}}", .{ self.bytes, if (self.truncated) "true" else "false" });
    }
};

/// `result_text` masked and cut as `ResultPreview` says. It is masked whole
/// before the cut, so a cut never leaves part of a secret the mask missed.
/// A result can hold a file or a command's output, so its secret fields are
/// masked too (`maskSecretFields`).
pub fn previewResult(alloc: Allocator, result_text: []const u8) Allocator.Error!ResultPreview {
    const masked = try execution_memory.maskTextForDisplay(alloc, result_text);
    defer alloc.free(masked);
    const fields_masked = try maskSecretFields(alloc, masked);
    defer alloc.free(fields_masked);
    const valid = try text_utils.dupeValidUtf8(alloc, fields_masked);
    defer alloc.free(valid);
    const kept = text_utils.utf8PrefixByBytes(valid, text_max_bytes);
    return .{
        .text = try alloc.dupe(u8, kept),
        .bytes = result_text.len,
        .truncated = kept.len < valid.len,
    };
}

/// When fx started and ended a call, in milliseconds since the Unix epoch.
pub const CallTimes = struct {
    started_ms: i64,
    ended_ms: i64,

    pub fn durationMs(self: CallTimes) i64 {
        return @max(0, self.ended_ms - self.started_ms);
    }
};

/// Writes `,"<name>":"<ISO 8601 UTC time>"`, or `null` for a time that
/// `local_time.formatUtc` cannot write, such as a clock set before 1970.
pub fn writeTimeField(writer: *std.Io.Writer, name: []const u8, ms: i64) std.Io.Writer.Error!void {
    try writer.print(",\"{s}\":", .{name});
    var buf: [local_time.utc_text_max_bytes]u8 = undefined;
    const text = local_time.formatUtc(&buf, ms) catch return writer.writeAll("null");
    try text_utils.writeJsonCompact(text, writer);
}

/// Writes `,"started_at":…,"ended_at":…,"duration_ms":…`.
pub fn writeTimes(writer: *std.Io.Writer, times: CallTimes) std.Io.Writer.Error!void {
    try writeTimeField(writer, "started_at", times.started_ms);
    try writeTimeField(writer, "ended_at", times.ended_ms);
    try writer.print(",\"duration_ms\":{d}", .{times.durationMs()});
}

test "maskArguments masks secrets and keeps the shape and other values" {
    const alloc = std.testing.allocator;
    const shown = (try maskArguments(alloc, "shell", "{\"command\":\"API_KEY=FAKEVALUE77777 make\",\"token\":\"secret-value-123456\",\"n\":3,\"ok\":true,\"list\":[1,\"a\",null]}")).?;
    defer alloc.free(shown);
    try std.testing.expectEqualStrings("{\"command\":\"API_KEY=[redacted] make\",\"token\":\"[REDACTED]\",\"n\":3,\"ok\":true,\"list\":[1,\"a\",null]}", shown);
}

test "maskArguments writes a fetch URL with no scheme hidden whole, also when a toolbox run carries the fetch" {
    const alloc = std.testing.allocator;
    const direct = (try maskArguments(alloc, "web_fetch", "{\"url\":\"alice:tok_test_pw@example.com/p\"}")).?;
    defer alloc.free(direct);
    try std.testing.expectEqualStrings("{\"url\":\"" ++ url_reader.unreadable_text ++ "\"}", direct);

    const carried = (try maskArguments(alloc, "toolbox", "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"alice:tok_test_pw@example.com/p\"}}")).?;
    defer alloc.free(carried);
    try std.testing.expect(std.mem.find(u8, carried, "tok_test_pw") == null);
    try std.testing.expect(std.mem.find(u8, carried, url_reader.unreadable_text) != null);

    const not_string = (try maskArguments(alloc, "web_fetch", "{\"url\":[\"alice:tok_test_pw@example.com\"]}")).?;
    defer alloc.free(not_string);
    try std.testing.expectEqualStrings("{\"url\":\"" ++ url_reader.unreadable_text ++ "\"}", not_string);
}

test "boundArguments cuts each long string at a character boundary and says how much it cut" {
    const alloc = std.testing.allocator;
    // 4095 ASCII bytes and then a 3-byte character, so a cut at 4096 bytes
    // would split the character.
    const long = text_utils.repeat("a", text_max_bytes - 1) ++ "€tail";
    const shown = (try boundArguments(alloc, "{\"path\":\"x.txt\",\"content\":\"" ++ long ++ "\"}")).?;
    defer alloc.free(shown);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, shown, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("x.txt", parsed.value.object.get("path").?.string);
    const content = parsed.value.object.get("content").?.string;
    try std.testing.expectEqualStrings(text_utils.repeat("a", text_max_bytes - 1) ++ "…[7 more bytes]", content);
    try std.testing.expect(std.unicode.utf8ValidateSlice(content));
}

test "boundArguments keeps a string of exactly the limit whole" {
    const alloc = std.testing.allocator;
    const exact = text_utils.repeat("b", text_max_bytes);
    const shown = (try boundArguments(alloc, "{\"a\":[\"" ++ exact ++ "\"]}")).?;
    defer alloc.free(shown);
    try std.testing.expectEqualStrings("{\"a\":[\"" ++ exact ++ "\"]}", shown);
}

test "boundArguments gives null for arguments it cannot read as a JSON object" {
    const alloc = std.testing.allocator;
    const deep = text_utils.repeat("{\"a\":", json_depth.max_depth + 1) ++ "1" ++ text_utils.repeat("}", json_depth.max_depth + 1);
    const unread = [_][]const u8{
        "{\"command\":\"API_KEY=[redacted]",
        "{\"depth\":1,\"depth\":2}",
        "[1,2]",
        "\"text\"",
        "x\xffy",
        deep,
    };
    for (unread) |arguments| try std.testing.expect(try boundArguments(alloc, arguments) == null);
}

test "previewResult masks the result, cuts it at a character boundary, and counts every byte" {
    const alloc = std.testing.allocator;
    const short = try previewResult(alloc, "ok API_KEY=FAKEVALUE77777");
    defer short.deinit(alloc);
    try std.testing.expectEqualStrings("ok API_KEY=[redacted]", short.text);
    try std.testing.expectEqual(@as(usize, 25), short.bytes);
    try std.testing.expect(!short.truncated);

    const long_text = text_utils.repeat("é", text_max_bytes);
    const long = try previewResult(alloc, long_text);
    defer long.deinit(alloc);
    try std.testing.expectEqual(text_max_bytes, long.text.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(long.text));
    try std.testing.expectEqual(long_text.len, long.bytes);
    try std.testing.expect(long.truncated);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try short.writeJson(&out.writer);
    try std.testing.expectEqualStrings("{\"text\":\"ok API_KEY=[redacted]\",\"bytes\":25,\"truncated\":false}", out.written());
}

test "writeTimes writes ISO 8601 UTC times and a duration that is never negative" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeTimes(&out.writer, .{ .started_ms = 1_700_000_000_123, .ended_ms = 1_700_000_001_000 });
    try std.testing.expectEqualStrings(",\"started_at\":\"2023-11-14T22:13:20.123Z\",\"ended_at\":\"2023-11-14T22:13:21.000Z\",\"duration_ms\":877", out.written());

    out.clearRetainingCapacity();
    try writeTimes(&out.writer, .{ .started_ms = 2_000, .ended_ms = 1_000 });
    try std.testing.expectEqualStrings(",\"started_at\":\"1970-01-01T00:00:02.000Z\",\"ended_at\":\"1970-01-01T00:00:01.000Z\",\"duration_ms\":0", out.written());

    out.clearRetainingCapacity();
    try writeTimes(&out.writer, .{ .started_ms = -1, .ended_ms = -1 });
    try std.testing.expectEqualStrings(",\"started_at\":null,\"ended_at\":null,\"duration_ms\":0", out.written());
}

test "maskSecretFields masks opaque values under secret-named keys in YAML, TOML, .env, and JSON" {
    const alloc = std.testing.allocator;
    const read_file_output =
        "<path>config.yaml</path>\n<content>\n" ++
        "1\tapi_key: opaque-value-one\n" ++
        "2\tclient_secret: \"opaque two\"\n" ++
        "3\taccess_token = opaque3\n" ++
        "4\tname: demo\n" ++
        "</content>";
    const masked = try maskSecretFields(alloc, read_file_output);
    defer alloc.free(masked);
    try std.testing.expectEqualStrings(
        "<path>config.yaml</path>\n<content>\n" ++
            "1\tapi_key: [redacted]\n" ++
            "2\tclient_secret: \"[redacted]\"\n" ++
            "3\taccess_token = [redacted]\n" ++
            "4\tname: demo\n" ++
            "</content>",
        masked,
    );

    const json = try maskSecretFields(alloc, "{\"api_key\": \"opaque\", \"access_token\":\"x1\", \"max_tokens\": 1200, \"token\": 77, \"name\": \"demo\"}");
    defer alloc.free(json);
    try std.testing.expectEqualStrings("{\"api_key\": \"[redacted]\", \"access_token\":\"[redacted]\", \"max_tokens\": 1200, \"token\": [redacted], \"name\": \"demo\"}", json);
}

test "maskSecretFields masks fields inside a JSON string and leaves it valid JSON" {
    const alloc = std.testing.allocator;
    const shell_result = "{\"state\":\"completed\",\"output_delta\":\"{\\\"client_secret\\\":\\\"opaque\\\"}\\napi_key: opaque2\\n\"}";
    const masked = try maskSecretFields(alloc, shell_result);
    defer alloc.free(masked);
    try std.testing.expect(std.mem.find(u8, masked, "opaque") == null);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, masked, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("{\"client_secret\":\"[redacted]\"}\napi_key: [redacted]\n", parsed.value.object.get("output_delta").?.string);
}

test "maskSecretFields leaves text without secret fields, and masked text, as it is" {
    const alloc = std.testing.allocator;
    const plain = [_][]const u8{
        "the token is required",
        "name: demo, path = /tmp/x",
        "api_key:",
        "password: [redacted]",
        "mytoken_count",
        "input_tokens: 12",
    };
    for (plain) |text| {
        const masked = try maskSecretFields(alloc, text);
        defer alloc.free(masked);
        try std.testing.expectEqualStrings(text, masked);
    }
}

test "previewResult and argument strings mask secret fields" {
    const alloc = std.testing.allocator;
    const preview = try previewResult(alloc, "1\tclient_secret: opaque-client-value\n");
    defer preview.deinit(alloc);
    try std.testing.expectEqualStrings("1\tclient_secret: [redacted]\n", preview.text);

    const shown = (try maskArguments(alloc, "write_file", "{\"path\":\".env\",\"content\":\"access_token: opaque-access-value\\n\"}")).?;
    defer alloc.free(shown);
    try std.testing.expectEqualStrings("{\"path\":\".env\",\"content\":\"access_token: [redacted]\\n\"}", shown);
}

/// The most bytes of a call's arguments or result the `ask_tool_call_json`
/// fuzz target reads: past the cut, so a round reaches it.
const fuzz_input_bytes = text_max_bytes + 512;
/// Room for the `…[N more bytes]` a cut string ends with.
const cut_marker_max_bytes = 64;

fn expectStringsWithinCut(value: std.json.Value) !void {
    switch (value) {
        .string => |text| try std.testing.expect(text.len <= text_max_bytes + cut_marker_max_bytes),
        .array => |array| for (array.items) |item| try expectStringsWithinCut(item),
        .object => |object| for (object.values()) |item| try expectStringsWithinCut(item),
        else => {},
    }
}

/// Fuzzed bytes as a call's arguments and as its result: arguments show as
/// null or as a JSON object whose strings are all within the cut, secret
/// fields masked once stay the same when masked again, and a result shows
/// as valid UTF-8 within the cut that counts every byte.
fn fuzzToolCallJson(_: void, smith: *std.testing.Smith) !void {
    var input_buf: [fuzz_input_bytes]u8 = undefined;
    const input = input_buf[0..smith.slice(&input_buf)];
    var storage: [512 * 1024]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&storage);
    const alloc = fba.allocator();
    if (maskArguments(alloc, "shell", input) catch return) |shown| {
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, alloc, shown, .{}) catch |err| switch (err) {
            error.OutOfMemory => return,
            else => return err,
        };
        try std.testing.expect(parsed == .object);
        try expectStringsWithinCut(parsed);
    }
    const fields_masked = maskSecretFields(alloc, input) catch return;
    const masked_again = maskSecretFields(alloc, fields_masked) catch return;
    try std.testing.expectEqualStrings(fields_masked, masked_again);
    const preview = previewResult(alloc, input) catch return;
    try std.testing.expect(preview.text.len <= text_max_bytes);
    try std.testing.expect(std.unicode.utf8ValidateSlice(preview.text));
    try std.testing.expectEqual(input.len, preview.bytes);
}

test "fx ask tool call arguments and results stay bounded JSON on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzToolCallJson, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"action\":\"run\",\"command\":\"API_KEY=FAKEVALUE11111 make\",\"token\":\"secret-value-123456\"}",
            "{\"path\":\"a.txt\",\"content\":\"" ++ text_utils.repeat("x", text_max_bytes + 1) ++ "\"}",
            "{\"depth\":1,\"depth\":2}",
            "{\"a\":[1,{\"b\":\"\xc3\xa9\xff\"}]}",
            "<path>a.txt</path>\n<content>\n1\thello\n</content>",
            "1\tapi_key: opaque\n2\t\"client_secret\": \"x\\\"y\"\n3\tmax_tokens: 12\n",
        }) ++ @import("fuzz_corpus").ask_tool_call_json.*),
    });
}

test "every saved input of the ask_tool_call_json fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").ask_tool_call_json, fuzz_input_bytes);
}
