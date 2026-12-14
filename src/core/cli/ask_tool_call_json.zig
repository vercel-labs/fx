//! What `fx ask --json` and `--stream-events` show of one tool call: its
//! arguments, its result, its command, and its times. A JSON object fx parses
//! is masked by key; free text, whose language fx does not know, gets the
//! display mask and is cut before its first line with a secret-named word
//! (`maskFreeText`). Every string is bounded, so a large write or output
//! cannot grow the JSON without limit.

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
/// (`text_utils.isSecretKey`, fx's one key rule) written as `[redacted]`
/// (`field_mask`) whatever its shape,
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
                    try text_utils.writeJsonCompact(field_mask, writer);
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
                if (hidesMemberValue(entry.key_ptr.*, entry.value_ptr.*)) {
                    try text_utils.writeJsonCompact(field_mask, writer);
                } else {
                    try writeBoundValue(alloc, writer, entry.value_ptr.*);
                }
            }
            try writer.writeByte('}');
        },
        else => try text_utils.writeJsonCompact(value, writer),
    }
}

/// Whether a JSON member's value hides by its key: fx's one key rule
/// (`text_utils.isSecretKey`) on the member's own name, so a compound name
/// such as `api_token` or `AWS_SECRET_ACCESS_KEY` hides too, whatever the
/// value nests. A flag or null holds no secret, a count stays (`isCountKey`),
/// and a value already masked stays as it is.
fn hidesMemberValue(key: []const u8, value: std.json.Value) bool {
    if (!text_utils.isSecretKey(key)) return false;
    return switch (value) {
        .bool, .null => false,
        .integer, .float, .number_string => !isCountKey(key),
        .string => |text| !std.ascii.startsWithIgnoreCase(text, field_mask),
        .array, .object => true,
    };
}

fn writeBoundString(alloc: Allocator, writer: *std.Io.Writer, text: []const u8) !void {
    const shown = try maskFreeText(alloc, text);
    defer alloc.free(shown);
    try text_utils.writeJsonCompact(shown, writer);
}

const field_mask = "[redacted]";

fn isCountKey(key: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(key, "tokens");
}

/// A shell call's `command_result` object as `command_result` shows it:
/// masked and bounded as `boundArguments` says, so its `command` is free
/// text cut as `maskFreeText` says. Null when it is not a JSON object.
/// The caller owns the returned text.
pub fn showCommandResult(alloc: Allocator, command_result_json: []const u8) Allocator.Error!?[]u8 {
    return boundArguments(alloc, command_result_json);
}

/// The start of the marker that ends free text cut before a secret-named
/// field.
pub const secret_cut_marker = "…[cut before a secret-named field";

/// What fx shows of free text, text whose language fx does not know, such
/// as a file, a command's output, or a string argument: the display mask
/// every client gets (`execution_memory.maskTextForDisplay`), then only the
/// lines before the first line that holds a secret-named word
/// (`secretLineStart`), at most `text_max_bytes`, each cut ending with a
/// marker that counts the bytes it cut.
///
/// Where a secret's value ends depends on the text's language: YAML, TOML,
/// Python, and JSON inside a JSON string end the same bytes in different
/// places. So fx never reads quotes, brackets, or escapes here to find that
/// end; nothing on or after a secret-named word's line leaves at all. Text
/// before it holds no secret key, and a secret value there with no key
/// around it gets the display mask, as every client's view does. The caller
/// owns the returned text.
pub fn maskFreeText(alloc: Allocator, text: []const u8) Allocator.Error![]u8 {
    const masked = try execution_memory.maskTextForDisplay(alloc, text);
    defer alloc.free(masked);
    const valid = try text_utils.dupeValidUtf8(alloc, masked);
    defer alloc.free(valid);
    const secret_at = secretLineStart(valid);
    const shown = text_utils.utf8PrefixByBytes(valid[0..(secret_at orelse valid.len)], text_max_bytes);
    if (secret_at != null) {
        return alloc.print("{s}" ++ secret_cut_marker ++ "; {d} more bytes]", .{ shown, valid.len - shown.len });
    }
    if (shown.len < valid.len) {
        return alloc.print("{s}…[{d} more bytes]", .{ shown, valid.len - shown.len });
    }
    return alloc.dupe(u8, valid);
}

/// The start of the first line of `text` that holds a secret-named word
/// (`text_utils.hasSecretKeyPart`), or null when no line does. A word is a
/// run of letters, digits, `_`, `-`, and `.`, each written as itself, as a
/// JSON `\uXXXX` escape after any run of backslashes (so JSON inside a JSON
/// string too), or as a URL `%XX` escape, so `\u0061pi_key` and `api%5Fkey`
/// name a secret. An escape need not be one: `%4api_key` is a literal key in
/// JSON, and decoding it would read `Jpi_key`; `%4a\u0070i_key` holds a
/// literal `%4a` and a JSON escape at once. So the text is read once for
/// each choice of the two encodings, each decoded or not, and the earliest
/// line wins. A line ends at `\n`, `\r`, or the `\n` and `\r` escapes a
/// JSON string writes for them, so a command's JSON result cuts at its own
/// lines. At most four linear passes, no lookahead past an escape.
fn secretLineStart(text: []const u8) ?usize {
    // A reading that decodes an encoding differs only where the text holds
    // that encoding's first byte, so text without one skips those readings.
    const has_json_escape = std.mem.findScalar(u8, text, '\\') != null;
    const has_url_escape = std.mem.findScalar(u8, text, '%') != null;
    var earliest: ?usize = null;
    for ([_]bool{ false, true }) |json| {
        if (json and !has_json_escape) continue;
        for ([_]bool{ false, true }) |url| {
            if (url and !has_url_escape) continue;
            const start = secretLineStartRead(text, .{ .json = json, .url = url }) orelse continue;
            earliest = @min(start, earliest orelse start);
        }
    }
    return earliest;
}

/// Which escapes `secretLineStart` decodes in one read of the text: JSON
/// `\uXXXX` escapes, URL `%XX` escapes, both, or neither.
const Escapes = struct { json: bool, url: bool };

fn secretLineStartRead(text: []const u8, escapes: Escapes) ?usize {
    var line_start: usize = 0;
    var window: [text_utils.secret_key_word_max_bytes]u8 = undefined;
    var window_len: usize = 0;
    var at: usize = 0;
    while (at < text.len) {
        const break_len = lineBreakLenAt(text, at);
        if (break_len > 0) {
            at += break_len;
            line_start = at;
            window_len = 0;
            continue;
        }
        const decoded = wordByteAt(text, at, escapes) orelse {
            window_len = 0;
            // Past a run of backslashes at once, but its last one, which can
            // start a `\n` escape.
            at = if (text[at] == '\\') @max(at + 1, backslashRunEnd(text, at) - 1) else at + 1;
            continue;
        };
        if (window_len == window.len) {
            @memmove(window[0 .. window.len - 1], window[1..]);
            window_len -= 1;
        }
        window[window_len] = decoded.byte;
        window_len += 1;
        if (text_utils.endsWithSecretKeyPart(window[0..window_len])) return line_start;
        at += decoded.len;
    }
    return null;
}

/// One byte of a word and how many bytes of the text spell it.
const WordByte = struct { byte: u8, len: usize };

/// The word byte at `at`, written as itself or with an escape that
/// `escapes` decodes, as `secretLineStart` says, or null when none starts
/// there.
fn wordByteAt(text: []const u8, at: usize, escapes: Escapes) ?WordByte {
    const byte = text[at];
    if (isWordByte(byte)) return .{ .byte = byte, .len = 1 };
    if (escapes.url and byte == '%' and at + 3 <= text.len) {
        const value = std.fmt.parseInt(u8, text[at + 1 .. at + 3], 16) catch return null;
        return if (isWordByte(value)) .{ .byte = value, .len = 3 } else null;
    }
    if (escapes.json and byte == '\\') {
        const run_end = backslashRunEnd(text, at);
        if (run_end + 5 > text.len or text[run_end] != 'u') return null;
        const code = std.fmt.parseInt(u16, text[run_end + 1 .. run_end + 5], 16) catch return null;
        if (code >= 0x80 or !isWordByte(@intCast(code))) return null;
        return .{ .byte = @intCast(code), .len = run_end + 5 - at };
    }
    return null;
}

fn backslashRunEnd(text: []const u8, at: usize) usize {
    var end = at;
    while (end < text.len and text[end] == '\\') end += 1;
    return end;
}

fn isWordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-' or byte == '.';
}

/// The length of the line break at `at`: `\n` or `\r`, or the `\n` and
/// `\r` escapes a JSON string writes for them; zero for none.
fn lineBreakLenAt(text: []const u8, at: usize) usize {
    if (text[at] == '\n' or text[at] == '\r') return 1;
    if (text[at] == '\\' and at + 1 < text.len and (text[at + 1] == 'n' or text[at + 1] == 'r')) return 2;
    return 0;
}

/// What the model read from a call, as `result` shows it.
pub const ResultPreview = struct {
    /// The masked result as `maskFreeText` cuts it: at most
    /// `text_max_bytes` at a character boundary, and before its first line
    /// with a secret-named word, with a marker. Owned by the caller.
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

/// `result_text` as `result` shows it: masked and cut as `maskFreeText`
/// says, since a result is free text, with the size of the whole result.
/// It is truncated when any byte of the masked result is not shown.
pub fn previewResult(alloc: Allocator, result_text: []const u8) Allocator.Error!ResultPreview {
    const masked = try execution_memory.maskTextForDisplay(alloc, result_text);
    defer alloc.free(masked);
    const valid = try text_utils.dupeValidUtf8(alloc, masked);
    defer alloc.free(valid);
    const secret_at = secretLineStart(valid);
    const shown = text_utils.utf8PrefixByBytes(valid[0..(secret_at orelse valid.len)], text_max_bytes);
    const text = if (secret_at != null)
        try alloc.print("{s}" ++ secret_cut_marker ++ "; {d} more bytes]", .{ shown, valid.len - shown.len })
    else
        try alloc.dupe(u8, shown);
    return .{ .text = text, .bytes = result_text.len, .truncated = shown.len < valid.len };
}

/// When fx started and ended a call, in milliseconds since the Unix epoch.
pub const CallTimes = struct {
    started_ms: i64,
    ended_ms: i64,

    /// Never negative, and saturates rather than overflow on a clock at the
    /// ends of i64.
    pub fn durationMs(self: CallTimes) i64 {
        if (self.ended_ms <= self.started_ms) return 0;
        return std.math.sub(i64, self.ended_ms, self.started_ms) catch std.math.maxInt(i64);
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
    // The command names API_KEY, so none of it shows.
    try std.testing.expectEqualStrings("{\"command\":\"…[cut before a secret-named field; 23 more bytes]\",\"token\":\"[redacted]\",\"n\":3,\"ok\":true,\"list\":[1,\"a\",null]}", shown);
}

test "maskArguments hides the whole value of a credential member whatever its shape, an HTTP Basic authorization too" {
    // The names the old exact argument key list masked (finding #161).
    const alloc = std.testing.allocator;
    const arguments =
        \\{"url":"https://api.example.com/v1","authorization":"Basic dXNlcjpvcGFxdWUtYmFzaWM=","headers":{"Authorization":"Basic b3BhcXVlLWhlYWRlcg==","Proxy-Authorization":"Basic b3BhcXVlLXByb3h5"},"credentials":{"user":"u","pass":"opaque-cred-object"},"credential":["opaque-cred-list"],"cookie":"opaque-cookie-value","privatekey":7,"accesskey":true}
    ;
    const shown = (try maskArguments(alloc, "mcp_api_call", arguments)).?;
    defer alloc.free(shown);
    errdefer std.debug.print("shown: {s}\n", .{shown});
    for ([_][]const u8{ "dXNlcjpvcGFxdWUtYmFzaWM", "b3BhcXVl", "opaque-" }) |secret| try std.testing.expect(std.mem.find(u8, shown, secret) == null);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, shown, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqualStrings("https://api.example.com/v1", object.get("url").?.string);
    for ([_][]const u8{ "authorization", "credentials", "credential", "cookie", "privatekey", "accesskey" }) |key| {
        try std.testing.expectEqualStrings(field_mask, object.get(key).?.string);
    }
    const headers = object.get("headers").?.object;
    try std.testing.expectEqualStrings(field_mask, headers.get("Authorization").?.string);
    try std.testing.expectEqualStrings(field_mask, headers.get("Proxy-Authorization").?.string);
}

test "maskArguments hides a quoted credential that a shell word joins to a URL ending in its key" {
    // `https://host/p?token='value'` is one shell word: the URL ends at the
    // quote, and the quoted value after it is the token's (finding #162).
    const alloc = std.testing.allocator;
    const shown = (try maskArguments(alloc, "shell", "{\"command\":\"curl https://api.example.com/v1/items?token='opaque-args-single' https://api.example.com/v1/items?api_key=\\\"opaque-args-double\\\"\"}")).?;
    defer alloc.free(shown);
    errdefer std.debug.print("shown: {s}\n", .{shown});
    try std.testing.expect(std.mem.find(u8, shown, "opaque-args") == null);
    // The command names `token`, so the bound step cuts it before that line
    // (`maskFreeText`).
    try std.testing.expect(std.mem.startsWith(u8, shown, "{\"command\":\"" ++ secret_cut_marker));
}

test "maskArguments hides a URL password that a shell word quotes, and keeps the arguments valid JSON" {
    // The command's decoded text holds the shell's own quotes, which end no
    // JSON string, so each URL runs on to its `@` (finding #169).
    const alloc = std.testing.allocator;
    const shown = (try maskArguments(alloc, "shell", "{\"command\":\"curl https://alice:\\\"opaque-args-dq1\\\"@api.example.com/v1/a https://\\\"bob\\\":\\\"opaque-args-dq2\\\"@api.example.com/v1/b https://carol:'opaque-args-sq'@api.example.com/v1/c\",\"description\":\"mail ops@example.com\"}")).?;
    defer alloc.free(shown);
    errdefer std.debug.print("shown: {s}\n", .{shown});
    try std.testing.expect(std.mem.find(u8, shown, "opaque-args") == null);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, shown, .{});
    defer parsed.deinit();
    const command = parsed.value.object.get("command").?.string;
    for ([_][]const u8{ "@api.example.com/v1/a", "@api.example.com/v1/b", "@api.example.com/v1/c" }) |path| {
        try std.testing.expect(std.mem.find(u8, command, path) != null);
    }
    try std.testing.expectEqualStrings("mail ops@example.com", parsed.value.object.get("description").?.string);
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
    const short = try previewResult(alloc, "ok sk-proj-FAKEVALUE7777777777777777");
    defer short.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, short.text, "FAKEVALUE") == null);
    try std.testing.expect(std.mem.startsWith(u8, short.text, "ok "));
    try std.testing.expectEqual(@as(usize, 36), short.bytes);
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
    const plain = try previewResult(alloc, "ok done");
    defer plain.deinit(alloc);
    try plain.writeJson(&out.writer);
    try std.testing.expectEqualStrings("{\"text\":\"ok done\",\"bytes\":7,\"truncated\":false}", out.written());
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

test "boundArguments hides the value of every member whose key names a secret, nested too" {
    const alloc = std.testing.allocator;
    const shown = (try boundArguments(alloc,
        \\{"api_token":"opaque-1","env":{"AWS_SECRET_ACCESS_KEY":"opaque-2","REGION":"us-east-1"},"list":[{"github_token":"opaque-3"}],"secrets":{"a":"opaque-4"},"db_password":7,"stripe_api_key":"o5","database_url":"postgres://u:p@h/o6","webhook_secret":"o7","aws_access_key_id":"o8","max_tokens":1200,"has_token":true,"path":"x"}
    )).?;
    defer alloc.free(shown);
    try std.testing.expectEqualStrings(
        \\{"api_token":"[redacted]","env":{"AWS_SECRET_ACCESS_KEY":"[redacted]","REGION":"us-east-1"},"list":[{"github_token":"[redacted]"}],"secrets":"[redacted]","db_password":"[redacted]","stripe_api_key":"[redacted]","database_url":"[redacted]","webhook_secret":"[redacted]","aws_access_key_id":"[redacted]","max_tokens":1200,"has_token":true,"path":"x"}
    , shown);
}

/// One shape for each secret-masking finding that a guess about where a
/// value ends let through (vercel-labs/fx/132 to /165). With the cut, none
/// of their bytes can leave, whatever the language.
const finding_shapes = [_][]const u8{
    "api_key:\n    \"opaque-132\"\n",
    "1\tapi_key: opaque-134\n",
    "client_secret: \"\\\n  opaque-144\"\n",
    "secret_path: 'C:\\opaque-145\\'\napi_key: 'opaque-145b'\n",
    "private_key: \"" ++ text_utils.repeat("x", text_max_bytes + 10) ++ "opaque-146\"\n",
    "client_secret: 'part-one\n  token: opaque-148a opaque-148b\n  opaque-148c'\n",
    "{\"secrets\": {\"child\": {\"a\": \"b\"}, \"other\": \"opaque-149\"}}\n",
    "secrets: [  # the team's keys\n  'abc]opaque-150',\n  opaque-150b\n]\n",
    "client_secret = \"\"\"part-one\"\\nopaque-151\"\"\"\n",
    "{\"output_delta\":\"api_key = 'opaque-152a'\\nclient_secret = ',opaque-152b'\\n\"}\n",
    "client_secret = 'abc\\', opaque-158'\n",
    "secrets: ['C:\\', 'x], y', opaque-159]\n",
    "client_secret: 'part-one\n  part-two\\''\n  opaque-165\n",
    "{\"o\":\"{\\\"client_secret\\\":\\\"opaque-json-in-json\\\"}\"}\n",
    "opaque-before x-api-key: y\n",
};

test "free text stops before the first line with a secret-named word, for every shape the findings found" {
    const alloc = std.testing.allocator;
    inline for (finding_shapes) |shape| {
        const text = "head: ok\n" ++ shape ++ "tail: opaque-tail\n";
        const preview = try previewResult(alloc, text);
        defer preview.deinit(alloc);
        std.testing.expect(std.mem.find(u8, preview.text, "opaque") == null) catch |err| {
            std.debug.print("leaked: {s}\n", .{preview.text});
            return err;
        };
        try std.testing.expect(std.mem.startsWith(u8, preview.text, "head: ok\n" ++ secret_cut_marker));
        try std.testing.expect(preview.truncated);

        var arguments: std.Io.Writer.Allocating = .init(alloc);
        defer arguments.deinit();
        try arguments.writer.writeAll("{\"content\":");
        try text_utils.writeJsonCompact(text, &arguments.writer);
        try arguments.writer.writeByte('}');
        const shown = (try boundArguments(alloc, arguments.written())).?;
        defer alloc.free(shown);
        std.testing.expect(std.mem.find(u8, shown, "opaque") == null) catch |err| {
            std.debug.print("leaked: {s}\n", .{shown});
            return err;
        };
        try std.testing.expect(std.mem.startsWith(u8, shown, "{\"content\":\"head: ok\\n" ++ secret_cut_marker));
    }
}

test "free text reads a secret-named word that a JSON or URL escape spells" {
    const alloc = std.testing.allocator;
    const shapes = [_][]const u8{
        "{\"output_delta\":\"{\\\"\\\\u0061pi_key\\\": \\\"opaque-a\\\"}\\n\"}",
        "{\"\\u0061pi_key\": \"opaque-b\"}",
        "{\"cl\\u0069ent_s\\u0065cret\": \"opaque-c\"}",
        "https://example.com/p?api%5Fkey=opaque-d",
        "%54OKEN=opaque-e",
        "{\"%4api_key\": \"opaque-g\"}",
        "{\"\\u004api_key\": \"opaque-h\"}",
        "x\\\\%4api_key: opaque-i",
        "{\"%4a\\u0070i_key\": \"opaque-j\"}",
        "{\"output_delta\":\"{\\\"%4a\\\\u0070i_key\\\": \\\"opaque-k\\\"}\"}",
    };
    inline for (shapes) |shape| {
        const preview = try previewResult(alloc, "head: ok\n" ++ shape);
        defer preview.deinit(alloc);
        std.testing.expect(std.mem.find(u8, preview.text, "opaque") == null) catch |err| {
            std.debug.print("leaked: {s}\n", .{preview.text});
            return err;
        };
        try std.testing.expect(std.mem.startsWith(u8, preview.text, "head: ok\n" ++ secret_cut_marker));
    }
    const shown = (try boundArguments(alloc, "{\"content\":\"head: ok\\n{\\\"\\\\u0061pi_key\\\": \\\"opaque-f\\\"}\"}")).?;
    defer alloc.free(shown);
    try std.testing.expect(std.mem.find(u8, shown, "opaque") == null);
}

test "free text without a secret-named word shows whole, and the cut counts the bytes it hides" {
    const alloc = std.testing.allocator;
    const plain = try maskFreeText(alloc, "name: demo\nregion: us-east-1\n");
    defer alloc.free(plain);
    try std.testing.expectEqualStrings("name: demo\nregion: us-east-1\n", plain);

    const cut = try maskFreeText(alloc, "name: demo\r\ndb_password = x\n");
    defer alloc.free(cut);
    try std.testing.expectEqualStrings("name: demo\r\n" ++ secret_cut_marker ++ "; 16 more bytes]", cut);

    const escaped = try maskFreeText(alloc, "{\"output\":\"ok\\nAPI_TOKEN=x\\n\"}");
    defer alloc.free(escaped);
    try std.testing.expectEqualStrings("{\"output\":\"ok\\n" ++ secret_cut_marker ++ "; 22 more bytes]", escaped);
}

test "showCommandResult cuts a command that names a secret and keeps the other fields" {
    const alloc = std.testing.allocator;
    const shown = (try showCommandResult(alloc, "{\"kind\":\"command\",\"command\":\"printf 'client_secret: opaque' > .env\",\"cwd\":\"/tmp\",\"exit_code\":0,\"timed_out\":false}")).?;
    defer alloc.free(shown);
    try std.testing.expect(std.mem.find(u8, shown, "opaque") == null);
    try std.testing.expectEqualStrings("{\"kind\":\"command\",\"command\":\"…[cut before a secret-named field; 37 more bytes]\",\"cwd\":\"/tmp\",\"exit_code\":0,\"timed_out\":false}", shown);
    try std.testing.expect(try showCommandResult(alloc, "not json") == null);
}

test "free text masking reads each byte once, also on 256 KiB built to be slow" {
    const alloc = std.testing.allocator;
    const units = [_][]const u8{ "a_token: [ ", "a_token: [ 'x\n", "plain words only\n", "{\"a_token\": [\"x\", " };
    for (units) |unit| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(alloc);
        while (text.items.len < 256 * 1024) try text.appendSlice(alloc, unit);
        try text.appendSlice(alloc, "opaque-tail");
        const preview = try previewResult(alloc, text.items);
        defer preview.deinit(alloc);
        if (std.mem.find(u8, unit, "token") != null) try std.testing.expect(std.mem.find(u8, preview.text, "opaque") == null);
        try std.testing.expect(preview.text.len <= text_max_bytes + cut_marker_max_bytes);
    }
}

test "durationMs never overflows on clocks at the ends of i64" {
    try std.testing.expectEqual(@as(i64, std.math.maxInt(i64)), (CallTimes{ .started_ms = std.math.minInt(i64), .ended_ms = std.math.maxInt(i64) }).durationMs());
    try std.testing.expectEqual(@as(i64, 0), (CallTimes{ .started_ms = std.math.maxInt(i64), .ended_ms = std.math.minInt(i64) }).durationMs());
    try std.testing.expectEqual(@as(i64, 5), (CallTimes{ .started_ms = 10, .ended_ms = 15 }).durationMs());
}

/// The most bytes of a call's arguments or result the `ask_tool_call_json`
/// fuzz target reads: past the cut, so a round reaches it.
const fuzz_input_bytes = text_max_bytes + 512;
/// Room for the marker a cut string ends with, the secret cut's the longest.
const cut_marker_max_bytes = secret_cut_marker.len + "; 18446744073709551615 more bytes]".len;

fn expectStringsWithinCut(value: std.json.Value) !void {
    switch (value) {
        .string => |text| try std.testing.expect(text.len <= text_max_bytes + cut_marker_max_bytes),
        .array => |array| for (array.items) |item| try expectStringsWithinCut(item),
        .object => |object| for (object.values()) |item| try expectStringsWithinCut(item),
        else => {},
    }
}

/// The part of a shown string before the secret cut's marker.
fn beforeSecretCut(text: []const u8) []const u8 {
    const at = std.mem.find(u8, text, secret_cut_marker) orelse return text;
    return text[0..at];
}

/// Every string in `value` holds no name or part of the key rule before its
/// cut: checked on the whole string, without the line scan, so a word the
/// scan split or skipped still fails.
fn expectNoSecretWordShown(value: std.json.Value) !void {
    switch (value) {
        .string => |text| try std.testing.expect(!text_utils.hasSecretKeyPart(beforeSecretCut(text))),
        .array => |array| for (array.items) |item| try expectNoSecretWordShown(item),
        .object => |object| for (object.values()) |item| try expectNoSecretWordShown(item),
        else => {},
    }
}

/// Fuzzed bytes as a call's arguments and as its result: arguments show as
/// null or as a JSON object whose strings are all within the cut and show
/// no secret-named word, and a result shows as valid UTF-8 within the cut
/// that counts every byte and shows no secret-named word.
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
        try expectNoSecretWordShown(parsed);
    }
    const preview = previewResult(alloc, input) catch return;
    try std.testing.expect(preview.text.len <= text_max_bytes + cut_marker_max_bytes);
    try std.testing.expect(std.unicode.utf8ValidateSlice(preview.text));
    try std.testing.expect(!text_utils.hasSecretKeyPart(beforeSecretCut(preview.text)));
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
            "{\n  \"api_key\":\n    \"opaque\",\n  \"secrets\": {\"a\": [\"b\"]}\n}",
            "1\tdeploy_token: |\n2\t  opaque\n3\tname: demo\n",
            "{\"api_token\":\"x\",\"env\":{\"AWS_SECRET_ACCESS_KEY\":\"y\"},\"max_tokens\":5}",
            "{\"output_delta\":\"{\\\"client_secret\\\":\\\"a\\\\\\\"b\\\"}\"}",
            "1\tapi_key: \"open\\\n2\tpublic: x\n",
            "secret_path: 'C:\\x\\'\napi_key: 'y'\nclient_secret: \"a\\\n  b\"\nname: 'it''s'\n",
            "client_secret: 'a\n  token: b c\n  d'\nx: \"e\n  y: f\nname: g\n",
            "{\"secrets\": {\"c\": {\"a\": \"b\"}, \"o\": \"x\"}, \"n\": 1}",
            "secrets: [ # it's\n  'a]b',\n  c\n]\nn: 1\n",
            "client_secret = 'a\\', b'\nn = 'c'\n",
            "secrets: ['C:\\', 'x], y', z]\nn: 1\n",
            "client_secret = \"\"\"a\"\\nb\"\"\"\nn = 1\n",
            "{\"o\":\"api_key = 'a'\\nclient_secret = ',b'\\n\",\"t\":[{\"token\":7}]}",
            "{\"o\":\"{\\\"secrets\\\":{\\\"a\\\":\\\"b\\\"}}\"}",
            "client_secret: 'a\n  b\\''\n  c\nn: 1\n",
            "ok\\nx-api-key: v\\r\\nnext\n",
            "{\"o\":\"{\\\"\\\\u0061pi_key\\\": 1}\"}",
            "a?api%5Fkey=v&x=\\\\\\\\n",
            "{\"%4api_key\": \"v\"}\n{\"\\u004api_key\": 1}",
            "{\"%4a\\u0070i_key\": \"v\"}",
        }) ++ @import("fuzz_corpus").ask_tool_call_json.*),
    });
}

test "every saved input of the ask_tool_call_json fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").ask_tool_call_json, fuzz_input_bytes);
}
