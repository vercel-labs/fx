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
/// Any JSON whitespace may sit around the separator, also a line break and
/// the `12<tab>` line number `read_file` puts in front of a line, so a field
/// split over lines hides too. A key that ends its line hides the block
/// indented under it, as YAML nests a value and pretty JSON wraps one, and a
/// YAML `|` or `>` block hides whole. The text mask catches secret-shaped
/// values and `KEY=value`; a file or a command's output can also hold an
/// opaque value under such a key, and this JSON leaves fx for scripts and CI
/// logs. A count, digits under a key that ends in `tokens`, such as
/// `max_tokens: 1200`, stays. Text that is one JSON object or array, such as
/// a command's result, is masked by its structure (`maskJsonDocument`), so
/// no guess about its escapes decides where a value ends. The caller owns
/// the returned text.
fn maskSecretFields(alloc: Allocator, text: []const u8) Allocator.Error![]u8 {
    return maskFieldsNested(alloc, text, 0);
}

/// Deepest JSON inside JSON strings that `maskSecretFields` reads by its
/// structure; deeper text is masked as text.
const json_mask_max_nesting = 8;

fn maskFieldsNested(alloc: Allocator, text: []const u8, nesting: usize) Allocator.Error![]u8 {
    if (nesting < json_mask_max_nesting) {
        if (try maskJsonDocument(alloc, text, nesting)) |masked| return masked;
    }
    return maskTextFields(alloc, text);
}

fn maskTextFields(alloc: Allocator, text: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var written: usize = 0;
    var at: usize = 0;
    while (at < text.len) {
        const value = secretFieldValueAt(text, at) orelse {
            at += 1;
            continue;
        };
        const end = coveredFieldsEnd(text, value);
        try out.appendSlice(alloc, text[written..value.start]);
        try out.appendSlice(alloc, field_mask);
        written = end;
        at = end;
    }
    try out.appendSlice(alloc, text[written..]);
    return out.toOwnedSlice(alloc);
}

/// Where a mask over `value` ends so that it leaves no secret bare: past the
/// value of each secret field whose key starts inside it. A mask that took a
/// field's key by mistake then takes its value too, so a wrong guess about
/// where a value ends masks more, never less. A lookup reads at most its
/// value and `text_max_bytes` past it, and the lookups together may read
/// `coverage_budget_factor` times the mask's bytes and `text_max_bytes`
/// each; past that, the mask runs to the text's end, so text built to make
/// them read it again and again is masked, not read.
fn coveredFieldsEnd(text: []const u8, value: FieldValue) usize {
    var budget = coverage_budget_factor * (value.end - value.start + text_max_bytes);
    var end = value.end;
    var at = value.start + 1;
    while (at < end) : (at += 1) {
        const inner = secretFieldValueAt(text, at) orelse continue;
        const cost = inner.end - at + text_max_bytes;
        if (cost > budget) return text.len;
        budget -= cost;
        end = @max(end, inner.end);
    }
    return end;
}

const coverage_budget_factor = 4;

/// `text` masked by its JSON structure, or null when it is not one JSON
/// object or array within `json_depth.max_depth`. A member whose key names a
/// secret hides its whole value (`hidesMemberValue`), and every other string
/// is masked as the text it holds (`maskFieldsNested`), so a `\n` in it is a
/// line break and JSON in it is read the same way. Bytes outside a masked
/// value stay as they are. The caller owns the returned text.
fn maskJsonDocument(alloc: Allocator, text: []const u8, nesting: usize) Allocator.Error!?[]u8 {
    const first = skipJsonSpace(text, 0);
    if (first >= text.len or (text[first] != '{' and text[first] != '[')) return null;
    if (json_depth.exceeds(text)) return null;
    if (!try std.json.validate(alloc, text)) return null;
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const masked = writeMaskedJson(alloc, &out.writer, text, first, nesting) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
    };
    if (!masked) {
        out.deinit();
        return null;
    }
    return try out.toOwnedSlice();
}

/// Writes `text`, valid JSON from `first`, as `maskJsonDocument` says, and
/// whether it could read every string it met.
fn writeMaskedJson(alloc: Allocator, writer: *std.Io.Writer, text: []const u8, first: usize, nesting: usize) !bool {
    var written: usize = 0;
    var at = first;
    while (at < text.len) {
        if (text[at] != '"') {
            at += 1;
            continue;
        }
        const string_end = jsonStringEnd(text, at);
        const after = skipJsonSpace(text, string_end);
        if (after < text.len and text[after] == ':') {
            const value_start = skipJsonSpace(text, after + 1);
            const value_end = jsonValueEnd(text, value_start);
            const key = try decodeJsonString(alloc, text[at..string_end]) orelse return false;
            defer alloc.free(key);
            if (try hidesJsonMember(alloc, key, text[value_start..value_end])) {
                try writer.writeAll(text[written..value_start]);
                try text_utils.writeJsonCompact(field_mask, writer);
                written = value_end;
                at = value_end;
            } else {
                at = value_start;
            }
            continue;
        }
        const decoded = try decodeJsonString(alloc, text[at..string_end]) orelse return false;
        defer alloc.free(decoded);
        const masked = try maskFieldsNested(alloc, decoded, nesting + 1);
        defer alloc.free(masked);
        if (!std.mem.eql(u8, masked, decoded)) {
            try writer.writeAll(text[written..at]);
            try text_utils.writeJsonCompact(masked, writer);
            written = string_end;
        }
        at = string_end;
    }
    try writer.writeAll(text[written..]);
    return true;
}

/// Whether the member `key` hides `value_json`, by `hidesMemberValue`; a
/// value fx cannot read under a secret key hides.
fn hidesJsonMember(alloc: Allocator, key: []const u8, value_json: []const u8) Allocator.Error!bool {
    if (!text_utils.isSecretKey(key)) return false;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, value_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return true,
    };
    defer parsed.deinit();
    return hidesMemberValue(key, parsed.value);
}

/// The text a JSON string token holds, or null when it is no valid string.
/// The caller owns the returned text.
fn decodeJsonString(alloc: Allocator, token: []const u8) Allocator.Error!?[]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, token, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .string) return null;
    return try alloc.dupe(u8, parsed.value.string);
}

fn skipJsonSpace(text: []const u8, start: usize) usize {
    var at = start;
    while (at < text.len) : (at += 1) {
        switch (text[at]) {
            ' ', '\t', '\r', '\n' => {},
            else => break,
        }
    }
    return at;
}

/// Past the closing quote of the JSON string whose opening quote is at `at`.
fn jsonStringEnd(text: []const u8, at: usize) usize {
    var end = at + 1;
    while (end < text.len) {
        switch (text[end]) {
            '\\' => end += 2,
            '"' => return end + 1,
            else => end += 1,
        }
    }
    return text.len;
}

/// Past the end of the JSON value that starts at `start`, in valid JSON.
fn jsonValueEnd(text: []const u8, start: usize) usize {
    if (start >= text.len) return text.len;
    switch (text[start]) {
        '"' => return jsonStringEnd(text, start),
        '{', '[' => {
            var depth: usize = 0;
            var end = start;
            while (end < text.len) {
                switch (text[end]) {
                    '"' => {
                        end = jsonStringEnd(text, end);
                        continue;
                    },
                    '{', '[' => depth += 1,
                    '}', ']' => {
                        depth -= 1;
                        if (depth == 0) return end + 1;
                    },
                    else => {},
                }
                end += 1;
            }
            return text.len;
        },
        else => {
            var end = start;
            while (end < text.len) : (end += 1) {
                switch (text[end]) {
                    ',', '}', ']', ' ', '\t', '\r', '\n' => break,
                    else => {},
                }
            }
            return end;
        },
    }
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

/// The length of the line break at `at`: `\n`, `\r\n`, or the `\n` and
/// `\r\n` escapes a JSON string writes for them; zero for none.
fn lineBreakLenAt(text: []const u8, at: usize) usize {
    if (at >= text.len) return 0;
    if (text[at] == '\n') return 1;
    if (std.mem.startsWith(u8, text[at..], "\r\n")) return 2;
    if (std.mem.startsWith(u8, text[at..], "\\n")) return 2;
    if (std.mem.startsWith(u8, text[at..], "\\r\\n")) return 4;
    return 0;
}

/// The length of the tab at `at`, raw or as the `\t` escape; zero for none.
fn tabLenAt(text: []const u8, at: usize) usize {
    if (at >= text.len) return 0;
    if (text[at] == '\t') return 1;
    if (std.mem.startsWith(u8, text[at..], "\\t")) return 2;
    return 0;
}

/// The length of the line number `read_file` writes at a line's start, such
/// as `12<tab>` or, padded to the widest number, `7  <tab>`; zero for none.
fn lineNumberLenAt(text: []const u8, start: usize) usize {
    var at = start;
    while (at < text.len and text[at] == ' ') at += 1;
    const digits_start = at;
    while (at < text.len and std.ascii.isDigit(text[at])) at += 1;
    if (at == digits_start) return 0;
    while (at < text.len and text[at] == ' ') at += 1;
    const tab_len = tabLenAt(text, at);
    if (tab_len == 0) return 0;
    return at + tab_len - start;
}

/// Past spaces and tabs on one line.
fn skipLineSpace(text: []const u8, start: usize) usize {
    var at = start;
    while (at < text.len) {
        if (text[at] == ' ') {
            at += 1;
        } else if (tabLenAt(text, at) > 0) {
            at += tabLenAt(text, at);
        } else break;
    }
    return at;
}

/// Past any JSON whitespace, line breaks, and the line numbers after them.
fn skipFieldSpace(text: []const u8, start: usize) usize {
    var at = skipLineSpace(text, start);
    while (lineBreakLenAt(text, at) > 0) {
        at += lineBreakLenAt(text, at);
        at += lineNumberLenAt(text, at);
        at = skipLineSpace(text, at);
    }
    return at;
}

/// Where the line that holds `start` ends: its line break, or the text's end.
fn lineEndAt(text: []const u8, start: usize) usize {
    var at = start;
    while (at < text.len) {
        if (lineBreakLenAt(text, at) > 0) return at;
        // A JSON escape is two bytes; stepping over it keeps `\\n` text apart from a break.
        at += if (text[at] == '\\' and at + 1 < text.len) 2 else 1;
    }
    return text.len;
}

/// Where the line that holds `at` starts, past its line number.
fn lineContentStart(text: []const u8, at: usize) usize {
    var start = at;
    while (start > 0) : (start -= 1) {
        if (text[start - 1] == '\n') break;
        if (start >= 2 and text[start - 2] == '\\' and text[start - 1] == 'n') break;
    }
    return start + lineNumberLenAt(text, start);
}

fn indentAt(text: []const u8, content_start: usize) usize {
    var indent: usize = 0;
    var at = content_start;
    while (at < text.len) {
        if (text[at] == ' ') {
            at += 1;
        } else if (tabLenAt(text, at) > 0) {
            at += tabLenAt(text, at);
        } else break;
        indent += 1;
    }
    return indent;
}

/// The lines after the one that holds `from` that are indented deeper than
/// the line of the key at `key_at`, as one span from `from`; null for none.
fn indentedBlockAfter(text: []const u8, key_at: usize, from: usize) ?FieldValue {
    const key_indent = indentAt(text, lineContentStart(text, key_at));
    var line_end = lineEndAt(text, from);
    var block_end: ?usize = null;
    while (line_end < text.len) {
        const line_start = line_end + lineBreakLenAt(text, line_end);
        const content_start = line_start + lineNumberLenAt(text, line_start);
        const after_indent = skipLineSpace(text, content_start);
        line_end = lineEndAt(text, after_indent);
        if (after_indent == line_end) continue;
        if (indentAt(text, content_start) <= key_indent) break;
        block_end = line_end;
    }
    return .{ .start = from, .end = block_end orelse return null };
}

/// Whether a YAML block scalar starts at `at`: `|` or `>`, maybe with its
/// chomping and indent marks, alone on the rest of its line.
fn isBlockScalarAt(text: []const u8, at: usize) bool {
    if (at >= text.len or (text[at] != '|' and text[at] != '>')) return false;
    var end = at + 1;
    while (end < text.len and (text[end] == '-' or text[end] == '+' or std.ascii.isDigit(text[end]))) end += 1;
    const rest = skipLineSpace(text, end);
    return rest >= text.len or lineBreakLenAt(text, rest) > 0;
}

/// A field's key and the separator after it.
const FieldKey = struct { key: []const u8, separator: usize };

/// The field whose key starts at `at`, whatever the key names, or null.
fn fieldKeyAt(text: []const u8, at: usize) ?FieldKey {
    if (at > 0 and isFieldKeyByte(text[at - 1])) return null;
    const key_quote_len = quoteLenAt(text, at);
    const key_start = at + key_quote_len;
    var key_end = key_start;
    while (key_end < text.len and isFieldKeyByte(text[key_end])) key_end += 1;
    if (key_end == key_start or key_end - key_start > field_key_max_bytes) return null;
    var after_key = key_end;
    if (key_quote_len > 0) {
        if (!std.mem.eql(u8, text[at..key_start], text[key_end..@min(text.len, key_end + key_quote_len)])) return null;
        after_key += key_quote_len;
    }
    const separator = skipFieldSpace(text, after_key);
    if (separator >= text.len or (text[separator] != ':' and text[separator] != '=')) return null;
    return .{ .key = text[key_start..key_end], .separator = separator };
}

/// The value of the secret field whose key starts at `at`, or null.
fn secretFieldValueAt(text: []const u8, at: usize) ?FieldValue {
    const field = fieldKeyAt(text, at) orelse return null;
    const key = field.key;
    if (!text_utils.isSecretKey(key)) return null;
    const value = fieldValueAfter(text, at, skipLineSpace(text, field.separator + 1)) orelse return null;
    if (std.ascii.startsWithIgnoreCase(text[value.start..], field_mask)) return null;
    if (isCountKey(key) and isDigits(text[value.start..value.end])) return null;
    return value;
}

/// The value that starts at `value_at`, after the separator of the key at
/// `key_at` and the spaces on its line.
fn fieldValueAfter(text: []const u8, key_at: usize, value_at: usize) ?FieldValue {
    if (value_at >= text.len) return null;
    if (lineBreakLenAt(text, value_at) > 0) {
        if (indentedBlockAfter(text, key_at, value_at)) |block| return block;
        // A JSON value wrapped to a line of the same depth.
        const next = skipFieldSpace(text, value_at);
        if (quoteLenAt(text, next) == 0 and (next >= text.len or !std.ascii.isDigit(text[next]))) return null;
        return fieldValueAt(text, key_at, next);
    }
    if (isBlockScalarAt(text, value_at)) {
        return indentedBlockAfter(text, key_at, value_at) orelse fieldValueAt(text, key_at, value_at);
    }
    if (text[value_at] == '{' or text[value_at] == '[') return bracketedValueAt(text, value_at);
    return fieldValueAt(text, key_at, value_at);
}

/// The quoted string or the one bare word at `at`, the value of the key at
/// `key_at`. A bare word ends at space, a separator, or a quote or
/// backslash, so a value inside a JSON string never takes the escape after
/// it. A quoted string runs to where it closes (`quotedEnd`); one that never
/// closes masks its first line and the lines indented deeper than its key,
/// as YAML continues a value, so it fails closed without taking the fields
/// after it.
fn fieldValueAt(text: []const u8, key_at: usize, at: usize) ?FieldValue {
    if (at >= text.len) return null;
    const quote_len = quoteLenAt(text, at);
    if (quote_len > 0) {
        const start = at + quote_len;
        const close = quotedEnd(text, start, text[at..start], .at_value_end);
        var end = close.end;
        if (!close.closed) {
            if (indentedBlockAfter(text, key_at, end)) |block| end = block.end;
        }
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

/// Where a quoted string ends: at its closing quote, or, when it never
/// closes, at the end of its first line.
const QuoteEnd = struct { end: usize, closed: bool };

/// Which quote closes a string. A field's value closes only where a value
/// can end; inside a JSON object or array, which also holds keys, any
/// quote that no escape hides closes it, as JSON reads it.
const Closing = enum { at_value_end, at_any_quote };

/// Where the string that `quote` opened before `start` closes. For a field's
/// value (`.at_value_end`), a quote closes it only where a value can end
/// (`endsValueAt`), so the opening quote of a field after an unclosed value
/// never does. Its own line is
/// read whole; a YAML quoted value may run over lines, folded or after a
/// backslash, so the lines after are searched too, within `text_max_bytes`
/// of the first line's end, and a value that closes there is one value
/// whatever its lines read like. In `"` a backslash escapes the byte after
/// it. In `'`, `''` is a quote, and a backslash is read both as a byte, as
/// YAML and TOML read it, and as an escape, as Python and JavaScript do;
/// the longer value wins.
fn quotedEnd(text: []const u8, start: usize, quote: []const u8, closing: Closing) QuoteEnd {
    if (quote.len == 2) {
        const end = innerQuotedEnd(text, start);
        return .{ .end = end, .closed = std.mem.startsWith(u8, text[end..], quote) };
    }
    const quote_byte = quote[0];
    if (quote_byte == '"') return quotedEndRead(text, start, quote_byte, closing, .escapes);
    // A single-quoted value's language is unknown: YAML and TOML read its
    // backslash as a byte, Python and JavaScript as an escape. The longer of
    // the two ends is kept, so the mask covers either reading.
    const as_byte = quotedEndRead(text, start, quote_byte, closing, .byte);
    const as_escape = quotedEndRead(text, start, quote_byte, closing, .escapes);
    return if (as_escape.end > as_byte.end) as_escape else as_byte;
}

/// How a backslash inside a quoted value reads.
const Backslash = enum { byte, escapes };

fn quotedEndRead(text: []const u8, start: usize, quote_byte: u8, closing: Closing, backslash: Backslash) QuoteEnd {
    var first_line_end: ?usize = null;
    var end = start;
    while (end < text.len) {
        if (first_line_end) |line_end| {
            if (end - line_end > text_max_bytes) break;
        }
        const byte = text[end];
        if (byte == quote_byte) {
            if (quote_byte == '\'' and end + 1 < text.len and text[end + 1] == '\'') {
                end += 2;
                continue;
            }
            if (closing == .at_any_quote or endsValueAt(text, end + 1)) return .{ .end = end, .closed = true };
            end += 1;
            continue;
        }
        if (backslash == .escapes and byte == '\\' and end + 1 < text.len) {
            if (isLineBreakByte(text[end + 1]) and first_line_end == null) first_line_end = end + 1;
            end += 2;
            continue;
        }
        if (isLineBreakByte(byte) and first_line_end == null) first_line_end = end;
        end += 1;
    }
    return .{ .end = first_line_end orelse text.len, .closed = false };
}

fn isLineBreakByte(byte: u8) bool {
    return byte == '\n' or byte == '\r';
}

/// Whether a value can end at `at`: only space up to a line end, a
/// separator, a closing bracket, a comment, or the text's end.
fn endsValueAt(text: []const u8, at: usize) bool {
    const next = skipLineSpace(text, at);
    if (next >= text.len) return true;
    return switch (text[next]) {
        '\n', '\r', ',', '}', ']', '#' => true,
        else => false,
    };
}

/// Where a string inside a JSON string, opened by `\"`, closes. The outer
/// escapes are read first: `\\` is a backslash and `\"` a quote, so the
/// inner string's own escaped quote, `\\\"`, does not close it. It closes
/// at a quote no inner backslash escapes, or at an escaped line break or the
/// outer string's end, where it never closed.
fn innerQuotedEnd(text: []const u8, start: usize) usize {
    var end = start;
    var inner_escape = false;
    while (end < text.len) {
        if (text[end] == '"' or text[end] == '\n') return end;
        if (text[end] == '\\' and end + 1 < text.len) {
            const decoded: u8 = switch (text[end + 1]) {
                'n', 'r' => return end,
                '\\' => '\\',
                '"' => '"',
                else => 0,
            };
            if (decoded == '"' and !inner_escape) return end;
            inner_escape = decoded == '\\' and !inner_escape;
            end += 2;
            continue;
        }
        inner_escape = false;
        end += 1;
    }
    return text.len;
}

/// The JSON object or array, or the YAML or TOML flow collection, that
/// starts at `at`, to its closing bracket. A `#` at a line's start or after
/// space starts a comment to the line's end, as YAML and TOML read it, so a
/// quote in a comment opens no string. The bracket that closes the
/// collection counts only where a value can end (`endsValueAt`), or, in
/// JSON inside a JSON string, which writes its quotes as `\"`, before a
/// `\n` escape. One inside a string that a wrong quote pairing left open
/// is read as text, so a mistake masks more, never less. A collection that
/// never closes, or holds a string that never closes, runs to the text's
/// end, so no line is read twice. A single-quoted string's backslash reads
/// as a byte in YAML and TOML and as an escape in Python and JavaScript, so
/// the collection is read whole once each way and masked to the later end;
/// the two readings never mix inside one read.
fn bracketedValueAt(text: []const u8, at: usize) FieldValue {
    const as_byte = bracketedRead(text, at, .byte);
    const as_escape = bracketedRead(text, at, .escapes);
    return .{ .start = at, .end = @max(as_byte.end, as_escape.end) };
}

fn bracketedRead(text: []const u8, at: usize, backslash: Backslash) FieldValue {
    var depth: usize = 0;
    var end = at;
    var in_json_string = false;
    while (end < text.len) {
        const quote_len = quoteLenAt(text, end);
        if (quote_len > 0) {
            if (quote_len == 2) in_json_string = true;
            const close = switch (quote_len) {
                2 => quotedEnd(text, end + 2, text[end .. end + 2], .at_any_quote),
                else => quotedEndRead(text, end + 1, text[end], .at_any_quote, if (text[end] == '"') .escapes else backslash),
            };
            if (!close.closed) break;
            end = @min(text.len, close.end + quote_len);
            continue;
        }
        if (startsCommentAt(text, end)) {
            end = lineEndAt(text, end);
            continue;
        }
        switch (text[end]) {
            '{', '[' => depth += 1,
            '}', ']' => {
                if (depth == 1 and !endsCollectionAt(text, end + 1, in_json_string)) {
                    end += 1;
                    continue;
                }
                depth -|= 1;
                if (depth == 0) return .{ .start = at, .end = end + 1 };
            },
            else => {},
        }
        end += 1;
    }
    return .{ .start = at, .end = text.len };
}

fn endsCollectionAt(text: []const u8, at: usize, in_json_string: bool) bool {
    if (endsValueAt(text, at)) return true;
    return in_json_string and lineBreakLenAt(text, skipLineSpace(text, at)) > 0;
}

fn startsCommentAt(text: []const u8, at: usize) bool {
    if (text[at] != '#') return false;
    if (at == 0) return true;
    return switch (text[at - 1]) {
        ' ', '\t', '\n', '\r' => true,
        else => false,
    };
}

fn isCountKey(key: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(key, "tokens");
}

fn isDigits(value: []const u8) bool {
    if (value.len == 0) return false;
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
    try std.testing.expectEqualStrings("{\"command\":\"API_KEY=[redacted] make\",\"token\":\"[redacted]\",\"n\":3,\"ok\":true,\"list\":[1,\"a\",null]}", shown);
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
    try std.testing.expect(std.mem.find(u8, shown, "api.example.com/v1/items") != null);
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
    try std.testing.expectEqualStrings("{\"api_key\": \"[redacted]\", \"access_token\":\"[redacted]\", \"max_tokens\": 1200, \"token\": \"[redacted]\", \"name\": \"demo\"}", json);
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

test "maskSecretFields reads any JSON whitespace between a secret key and its value" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{
        "{\n  \"api_key\":\n    \"opaque-1\",\n  \"client_secret\" :\r\n\t\"opaque-2\"\n}",
        "<path>c.json</path>\n<content>\n1\t{\n2\t  \"api_key\":\n3\t    \"opaque-3\"\n4\t}\n</content>",
        "{\"output_delta\":\"{\\n  \\\"api_key\\\":\\n    \\\"opaque-4\\\"\\n}\\n\"}",
    };
    for (cases) |text| {
        const masked = try maskSecretFields(alloc, text);
        defer alloc.free(masked);
        try std.testing.expect(std.mem.find(u8, masked, "opaque") == null);
    }
    const escaped = try maskSecretFields(alloc, cases[2]);
    defer alloc.free(escaped);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, escaped, .{});
    defer parsed.deinit();
    const numbered = try maskSecretFields(alloc, cases[1]);
    defer alloc.free(numbered);
    try std.testing.expect(std.mem.endsWith(u8, numbered, "\n4\t}\n</content>"));
}

test "maskSecretFields hides the indented block under a secret key" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{
        "api_key: |\n  opaque-5\n  opaque-6\nname: demo\n",
        "deploy_token:\n  value: opaque-7\n  more: opaque-8\nname: demo\n",
        "1\tsecret: >-\n2\t  opaque-9\n3\tname: demo\n",
        "8  \tname: demo\n9  \tdeploy_token:\n10 \t  opaque-10\n11 \t  opaque-11\n",
    };
    for (cases) |text| {
        const masked = try maskSecretFields(alloc, text);
        defer alloc.free(masked);
        try std.testing.expect(std.mem.find(u8, masked, "opaque") == null);
        try std.testing.expect(std.mem.find(u8, masked, "name: demo") != null);
    }
}

test "maskSecretFields hides a JSON-in-JSON secret whole across its escaped quotes and keeps the JSON valid" {
    const alloc = std.testing.allocator;
    // A shell result: its output is a JSON string holding JSON, whose secret
    // holds an escaped quote.
    const shell_result = "{\"output_delta\":\"{\\\"client_secret\\\":\\\"head\\\\\\\"LEAK_TAIL_999\\\",\\\"name\\\":\\\"demo\\\"}\"}";
    const masked = try maskSecretFields(alloc, shell_result);
    defer alloc.free(masked);
    try std.testing.expect(std.mem.find(u8, masked, "LEAK_TAIL") == null);
    try std.testing.expect(std.mem.find(u8, masked, "head") == null);
    var outer = try std.json.parseFromSlice(std.json.Value, alloc, masked, .{});
    defer outer.deinit();
    var inner = try std.json.parseFromSlice(std.json.Value, alloc, outer.value.object.get("output_delta").?.string, .{});
    defer inner.deinit();
    try std.testing.expectEqualStrings("[redacted]", inner.value.object.get("client_secret").?.string);
    try std.testing.expectEqualStrings("demo", inner.value.object.get("name").?.string);
}

test "maskSecretFields ends a quoted value at its line, also after a backslash, and keeps the next line" {
    const alloc = std.testing.allocator;
    const masked = try maskSecretFields(alloc, "1\tapi_key: \"opaque-head\\\n2\tpublic_name: visible_demo\n");
    defer alloc.free(masked);
    try std.testing.expect(std.mem.find(u8, masked, "opaque") == null);
    try std.testing.expect(std.mem.find(u8, masked, "2\tpublic_name: visible_demo\n") != null);
}

test "maskSecretFields hides a quoted value continued over lines to its closing quote" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{
        "1\tclient_secret: \"\\\n2\t  opaque-continued\"\n3\tname: demo\n",
        "client_secret: \"part-one\n  opaque-folded\"\nname: demo\n",
        "api_key: 'first\n  opaque-single'\nname: demo\n",
    };
    for (cases) |text| {
        const masked = try maskSecretFields(alloc, text);
        defer alloc.free(masked);
        try std.testing.expect(std.mem.find(u8, masked, "opaque") == null);
        try std.testing.expect(std.mem.find(u8, masked, "name: demo") != null);
    }
}

test "maskSecretFields hides a long quoted secret on one line whole, closed or not" {
    const alloc = std.testing.allocator;
    const long = text_utils.repeat("k", text_max_bytes + 904);
    const cases = [_][]const u8{
        "private_key: \"" ++ long ++ "\"\nname: demo\n",
        "private_key: \"" ++ long,
        "{\"private_key\": \"" ++ long ++ "\", \"name\": \"demo\"}",
    };
    for (cases) |text| {
        const masked = try maskSecretFields(alloc, text);
        defer alloc.free(masked);
        try std.testing.expect(std.mem.find(u8, masked, "kkk") == null);
    }
    const shown = (try maskArguments(alloc, "write_file", "{\"path\":\"k.pem\",\"content\":\"private_key: \\\"" ++ long ++ "\\\"\\n\"}")).?;
    defer alloc.free(shown);
    try std.testing.expect(std.mem.find(u8, shown, "kkk") == null);
    const preview = try previewResult(alloc, "1\tprivate_key: \"" ++ long ++ "\"\n");
    defer preview.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, preview.text, "kkk") == null);
}

test "maskSecretFields reads a YAML single-quoted value's backslash as a byte and never swallows the next secret field" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{
        "secret_path: 'C:\\opaque-path\\'\napi_key: 'opaque-145'\nname: demo\n",
        "1\tsecret_path: 'it''s opaque-quoted'\n2\tname: demo\n",
        "client_secret: \"open\napi_key: \"opaque-next\"\nname: demo\n",
    };
    for (cases) |text| {
        const masked = try maskSecretFields(alloc, text);
        defer alloc.free(masked);
        try std.testing.expect(std.mem.find(u8, masked, "opaque") == null);
        try std.testing.expect(std.mem.find(u8, masked, "name: demo") != null);
    }
}

test "maskSecretFields hides a single-quoted secret whole when a backslash escapes an apostrophe in it, as Python and JavaScript read it" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{
        "client_secret = 'abc\\', opaque-x'\nname = 'demo'\n",
        "    \"api_key\": 'it\\'s, opaque-y',\n    \"name\": 'demo',\n",
    };
    for (cases) |text| {
        const masked = try maskSecretFields(alloc, text);
        defer alloc.free(masked);
        std.testing.expect(std.mem.find(u8, masked, "opaque") == null) catch |err| {
            std.debug.print("leaked: {s}\n", .{masked});
            return err;
        };
        try std.testing.expect(std.mem.find(u8, masked, "demo") != null);
    }
    // Read with the backslash as a byte, this array never closes, so the
    // mask runs to the text's end: more is masked, nothing leaks.
    const array = try maskSecretFields(alloc, "secrets = ['a\\', opaque-z', 'b']\nname = 'demo'\n");
    defer alloc.free(array);
    try std.testing.expect(std.mem.find(u8, array, "opaque") == null);
}

test "maskSecretFields hides a whole secret collection whose element ends in a backslash, for either reading of it" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{
        "secrets: ['C:\\', 'x], y', opaque-a]\nname: demo\n",
        "api_tokens = ['a\\', 'b], c', 'opaque-b']\nname = 'demo'\n",
    };
    for (cases) |text| {
        const masked = try maskSecretFields(alloc, text);
        defer alloc.free(masked);
        std.testing.expect(std.mem.find(u8, masked, "opaque") == null) catch |err| {
            std.debug.print("leaked: {s}\n", .{masked});
            return err;
        };
        try std.testing.expect(std.mem.find(u8, masked, "demo") != null);
    }
    const bound = (try boundArguments(alloc, "{\"content\":\"secrets: ['C:\\\\', 'x], y', opaque-c]\\nname: demo\\n\"}")).?;
    defer alloc.free(bound);
    std.testing.expect(std.mem.find(u8, bound, "opaque") == null) catch |err| {
        std.debug.print("leaked: {s}\n", .{bound});
        return err;
    };
}

test "boundArguments hides a single-quoted secret with an escaped apostrophe in an argument string" {
    const alloc = std.testing.allocator;
    const bound = (try boundArguments(alloc, "{\"content\":\"client_secret = 'abc\\\\', opaque-w'\\nname = 'demo'\\n\"}")).?;
    defer alloc.free(bound);
    std.testing.expect(std.mem.find(u8, bound, "opaque") == null) catch |err| {
        std.debug.print("leaked: {s}\n", .{bound});
        return err;
    };
}

test "maskSecretFields hides a closed multi-line quoted secret whole, also when a line inside it reads like a field" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{
        "client_secret: 'part-one\n  token: opaque-a opaque-b\n  opaque-c'\nname: demo\n",
        "1\tclient_secret: \"part-one\\\n2\t  api_key: opaque-d opaque-e\n3\t  opaque-f\"\n4\tname: demo\n",
    };
    for (cases) |text| {
        const masked = try maskSecretFields(alloc, text);
        defer alloc.free(masked);
        try std.testing.expect(std.mem.find(u8, masked, "opaque") == null);
        try std.testing.expect(std.mem.find(u8, masked, "name: demo") != null);
    }
}

test "maskSecretFields hides a whole secret object whose child object holds strings, and its siblings" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{
        "{\"secrets\": {\"child\": {\"a\": \"b\"}, \"other\": \"opaque-x\"}, \"name\": \"demo\"}",
        "{\n  \"client_secrets\": {\n    \"child\": {\"a\": \"b\"},\n    \"other\": \"opaque-y\"\n  },\n  \"name\": \"demo\"\n}\n",
        "{'secrets': {'child': {'a': 'b'}, 'other': 'opaque-z'}, 'name': 'demo'}",
        "{\\\"secrets\\\": {\\\"child\\\": {\\\"a\\\": \\\"b\\\"}, \\\"other\\\": \\\"opaque-w\\\"}, \\\"name\\\": \\\"demo\\\"}",
    };
    for (cases) |text| {
        const masked = try maskSecretFields(alloc, text);
        defer alloc.free(masked);
        std.testing.expect(std.mem.find(u8, masked, "opaque") == null) catch |err| {
            std.debug.print("leaked: {s}\n", .{masked});
            return err;
        };
        try std.testing.expect(std.mem.find(u8, masked, "demo") != null);
    }
}

test "maskSecretFields reads a comment in a secret array as a comment, so its apostrophe pairs with no quote" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{
        "secrets: [  # the team's keys\n  'abc]opaque-p',\n  opaque-q\n]\nname: demo\n",
        "api_tokens = [ # it's here\n  'x]opaque-r',\n  'opaque-s',\n]\nname = \"demo\"\n",
        "1\tsecrets: [  # team's\n2\t  'a]opaque-t',\n3\t  opaque-u\n4\t]\n5\tname: demo\n",
    };
    for (cases) |text| {
        const masked = try maskSecretFields(alloc, text);
        defer alloc.free(masked);
        std.testing.expect(std.mem.find(u8, masked, "opaque") == null) catch |err| {
            std.debug.print("leaked: {s}\n", .{masked});
            return err;
        };
        try std.testing.expect(std.mem.find(u8, masked, "demo") != null);
    }
}

test "maskSecretFields keeps masking a secret collection past a closing bracket where no value can end" {
    const alloc = std.testing.allocator;
    const masked = try maskSecretFields(alloc, "secrets: [it's, 'a]opaque-v', opaque-w]\nname: demo\n");
    defer alloc.free(masked);
    std.testing.expect(std.mem.find(u8, masked, "opaque") == null) catch |err| {
        std.debug.print("leaked: {s}\n", .{masked});
        return err;
    };
}

test "maskSecretFields ends a secret object at its bracket before an escaped line break" {
    const alloc = std.testing.allocator;
    const masked = try maskSecretFields(alloc, "{\\n  \\\"secrets\\\": {\\\"a\\\": \\\"opaque-x\\\"}\\n  \\\"name\\\": \\\"demo\\\"\\n}");
    defer alloc.free(masked);
    try std.testing.expect(std.mem.find(u8, masked, "opaque") == null);
    try std.testing.expect(std.mem.find(u8, masked, "\\\"name\\\": \\\"demo\\\"") != null);
}

test "maskSecretFields hides a TOML triple-quoted secret whole when a quote inside it comes before a \\n escape" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{
        "client_secret = \"\"\"part-one\"\\nopaque-x\"\"\"\nname = \"demo\"\n",
        "secrets = ['a]\\nopaque-y', 'opaque-z']\nname = \"demo\"\n",
    };
    for (cases) |text| {
        const masked = try maskSecretFields(alloc, text);
        defer alloc.free(masked);
        std.testing.expect(std.mem.find(u8, masked, "opaque") == null) catch |err| {
            std.debug.print("leaked: {s}\n", .{masked});
            return err;
        };
        try std.testing.expect(std.mem.find(u8, masked, "demo") != null);
    }
}

test "maskSecretFields masks a JSON result by its structure, each string as the text it holds" {
    const alloc = std.testing.allocator;
    const shell_result = "{\"output_delta\":\"api_key = 'opaque-a'\\nclient_secret = ',opaque-b'\\nname = 'demo'\\n\",\"exit_code\":0}";
    const masked = try maskSecretFields(alloc, shell_result);
    defer alloc.free(masked);
    std.testing.expect(std.mem.find(u8, masked, "opaque") == null) catch |err| {
        std.debug.print("leaked: {s}\n", .{masked});
        return err;
    };
    try std.testing.expect(std.mem.find(u8, masked, "name = 'demo'") != null);
    try std.testing.expect(std.mem.endsWith(u8, masked, ",\"exit_code\":0}"));
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, masked, .{});
    parsed.deinit();

    const pretty = "{\n  \"client_secrets\": {\"a\": [\"opaque-c\", {\"b\": \"opaque-d\"}]},\n  \"max_tokens\": 12,\n  \"name\": \"demo\"\n}";
    const masked_pretty = try maskSecretFields(alloc, pretty);
    defer alloc.free(masked_pretty);
    try std.testing.expectEqualStrings("{\n  \"client_secrets\": \"[redacted]\",\n  \"max_tokens\": 12,\n  \"name\": \"demo\"\n}", masked_pretty);
}

test "maskSecretFields grows a mask over a secret field whose key it covers, so no secret value is left bare" {
    const alloc = std.testing.allocator;
    const cut_result = "{\"output_delta\":\"api_key = 'opaque-a'\\nclient_secret = ',opaque-b'\\nname = 'demo'\\n";
    const masked = try maskSecretFields(alloc, cut_result);
    defer alloc.free(masked);
    std.testing.expect(std.mem.find(u8, masked, "opaque") == null) catch |err| {
        std.debug.print("leaked: {s}\n", .{masked});
        return err;
    };
}

test "maskSecretFields stays linear on many nested secret collections, closed or not, and masks them" {
    const alloc = std.testing.allocator;
    const units = [_][]const u8{ "a_token: [ ", "a_token: [ 'x\n", "a_token: [ ]x\n", "{\"a_token\": [\"x\", " };
    for (units) |unit| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(alloc);
        while (text.items.len < 256 * 1024) try text.appendSlice(alloc, unit);
        try text.appendSlice(alloc, "opaque-tail");
        const masked = try maskSecretFields(alloc, text.items);
        defer alloc.free(masked);
        try std.testing.expect(std.mem.find(u8, masked, "opaque") == null);
    }
}

test "maskSecretFields masks an unclosed quoted secret's first line and the lines indented under its key" {
    const alloc = std.testing.allocator;
    const masked = try maskSecretFields(alloc, "client_secret: \"opaque-g\n  opaque-h\nname: demo\n");
    defer alloc.free(masked);
    try std.testing.expect(std.mem.find(u8, masked, "opaque") == null);
    try std.testing.expect(std.mem.find(u8, masked, "\nname: demo\n") != null);
}

test "durationMs never overflows on clocks at the ends of i64" {
    try std.testing.expectEqual(@as(i64, std.math.maxInt(i64)), (CallTimes{ .started_ms = std.math.minInt(i64), .ended_ms = std.math.maxInt(i64) }).durationMs());
    try std.testing.expectEqual(@as(i64, 0), (CallTimes{ .started_ms = std.math.maxInt(i64), .ended_ms = std.math.minInt(i64) }).durationMs());
    try std.testing.expectEqual(@as(i64, 5), (CallTimes{ .started_ms = 10, .ended_ms = 15 }).durationMs());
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
        }) ++ @import("fuzz_corpus").ask_tool_call_json.*),
    });
}

test "every saved input of the ask_tool_call_json fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").ask_tool_call_json, fuzz_input_bytes);
}
