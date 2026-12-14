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
const builtin_commands = @import("../../builtins/commands.zig");

const Allocator = std.mem.Allocator;

/// Longest string fx shows in a call's `arguments`, and longest
/// `result.text`, in bytes; `fx ask --help` states it.
const text_max_bytes: usize = builtin_commands.ask_tool_call_text_max_bytes;

/// A call's `arguments_json` as the JSON text of `arguments`: masked for
/// `tool_name`, then bounded as `boundArguments` says, or null as it says.
/// The caller owns the returned text.
pub fn maskArguments(alloc: Allocator, tool_name: []const u8, arguments_json: []const u8) Allocator.Error!?[]u8 {
    const masked = try execution_memory.redactToolArgumentsJson(alloc, tool_name, arguments_json);
    defer alloc.free(masked);
    return boundArguments(alloc, masked);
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

/// Whether a JSON member's value hides by its key: the key holds a name or a
/// part of fx's key rule, with any separator (`text_utils.hasSecretKeyPart`),
/// so `x-api-key`, `db_passwd`, and `awsAccessKeyId` hide too, whatever the
/// value nests. A flag or null holds no secret, a count stays (`text_utils.isCountKey`),
/// and a value that is the mask and nothing else stays as it is; a value that
/// only begins with the mask, such as `[redacted]:tail`, hides.
fn hidesMemberValue(key: []const u8, value: std.json.Value) bool {
    if (!text_utils.hasSecretKeyPart(key)) return false;
    return switch (value) {
        .bool, .null => false,
        .integer, .float, .number_string => !text_utils.isCountKey(key),
        .string => |text| !std.ascii.eqlIgnoreCase(text, field_mask),
        .array, .object => true,
    };
}

fn writeBoundString(alloc: Allocator, writer: *std.Io.Writer, text: []const u8) !void {
    const shown = try maskFreeText(alloc, text);
    defer alloc.free(shown);
    try text_utils.writeJsonCompact(shown, writer);
}

const field_mask = "[redacted]";

/// A shell call's `command_result` object as `command_result` shows it:
/// masked and bounded as `boundArguments` says, so its `command` is free
/// text cut as `maskFreeText` says. Its `cwd` is the folder the command ran
/// in, a path fx chose, not text the command wrote: it gets the display mask
/// and the length limit, but no cut, so a folder such as `token-service`
/// still shows. Null when it is not a JSON object. The caller owns the
/// returned text.
pub fn showCommandResult(alloc: Allocator, command_result_json: []const u8) Allocator.Error!?[]u8 {
    if (json_depth.exceeds(command_result_json)) return null;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, command_result_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    writeCommandResult(alloc, &out.writer, parsed.value.object) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
    };
    return try out.toOwnedSlice();
}

fn writeCommandResult(alloc: Allocator, writer: *std.Io.Writer, object: std.json.ObjectMap) !void {
    try writer.writeByte('{');
    var entries = object.iterator();
    var first = true;
    while (entries.next()) |entry| {
        if (!first) try writer.writeByte(',');
        first = false;
        try text_utils.writeJsonCompact(entry.key_ptr.*, writer);
        try writer.writeByte(':');
        const value = entry.value_ptr.*;
        if (std.mem.eql(u8, entry.key_ptr.*, "cwd") and value == .string) {
            const masked = try execution_memory.maskTextForDisplay(alloc, value.string);
            defer alloc.free(masked);
            const valid = try text_utils.dupeValidUtf8(alloc, masked);
            defer alloc.free(valid);
            try text_utils.writeJsonCompact(text_utils.utf8PrefixByBytes(valid, text_max_bytes), writer);
        } else if (hidesMemberValue(entry.key_ptr.*, value)) {
            try text_utils.writeJsonCompact(field_mask, writer);
        } else {
            try writeBoundValue(alloc, writer, value);
        }
    }
    try writer.writeByte('}');
}

/// The start of the marker that ends free text cut before a secret-named
/// field.
pub const secret_cut_marker = "…[cut before a secret-named field";

/// What fx shows of free text, text whose language fx does not know, such
/// as a file, a command's output, or a string argument: only the lines
/// before the first line that holds a secret-named word (`secretLineStart`),
/// found on the text's own bytes, then the display mask every client gets
/// (`execution_memory.maskTextForDisplay`) on those lines, at most
/// `text_max_bytes`. A cut ends with a marker that counts the bytes it hid:
/// the secret marker when the text stops at a secret-named line, and
/// `…[N more bytes]` when it stops at the length limit first.
///
/// Where a secret's value ends depends on the text's language: YAML, TOML,
/// Python, and JSON inside a JSON string end the same bytes in different
/// places. So fx never reads quotes, brackets, or escapes here to find that
/// end; nothing on or after a secret-named word's line leaves at all. Text
/// before it holds no secret key, and a secret value there with no key
/// around it gets the display mask, as every client's view does. The caller
/// owns the returned text.
pub fn maskFreeText(alloc: Allocator, text: []const u8) Allocator.Error![]u8 {
    const shown = try showFreeText(alloc, text);
    defer alloc.free(shown.text);
    return switch (shown.cut) {
        .none => alloc.dupe(u8, shown.text),
        .length => alloc.print("{s}…[{d} more bytes]", .{ shown.text, shown.hidden }),
        .secret => alloc.print("{s}" ++ secret_cut_marker ++ "; {d} more bytes]", .{ shown.text, shown.hidden }),
    };
}

fn holdsSecretWord(text: []const u8) bool {
    return secretLineStart(text) != null;
}

/// What a stream that shows free text a line at a time shows of its next
/// line (`showNextLine`).
pub const NextLine = union(enum) {
    /// The line as it shows, owned by the caller. `runs_on` is true when a
    /// mask can still reach the next line from this one: the line ends in a
    /// shell line continuation, or a mask ran past its line break. Then the
    /// next line is read together with this one.
    shown: struct { text: []u8, runs_on: bool },
    /// Nothing more of the stream shows: the line names a secret, or a mask
    /// over it also covers lines already shown.
    cut,
};

/// What a stream of free text that shows a line at a time, such as a
/// command's output, shows of its next `line`, so that the lines together
/// show no more than `maskFreeText` shows of the whole text. A line that
/// holds a secret-named word is cut, with all after it. Any other line gets
/// the display mask read together with `before`, the lines already shown
/// that ran on (`NextLine.shown.runs_on`), so a MySQL password after a line
/// continuation, or a quoted password that runs past its line break, is
/// masked on this line too. When that mask also changes how `before` shows,
/// a mask covers lines already shown, and the line is cut. The shown text is
/// at most `text_max_bytes` and ends with `…[N more bytes]` when cut there.
pub fn showNextLine(alloc: Allocator, before: []const u8, line: []const u8) Allocator.Error!NextLine {
    if (holdsSecretWord(line)) return .cut;
    const joined = try std.mem.concat(alloc, u8, &.{ before, line });
    defer alloc.free(joined);
    const valid = try text_utils.dupeValidUtf8(alloc, joined);
    defer alloc.free(valid);
    const valid_before = try text_utils.dupeValidUtf8(alloc, before);
    defer alloc.free(valid_before);
    const masked = try execution_memory.maskTextForDisplay(alloc, valid);
    defer alloc.free(masked);
    const masked_before = try execution_memory.maskTextForDisplay(alloc, valid_before);
    defer alloc.free(masked_before);
    if (!std.mem.startsWith(u8, masked, masked_before)) return .cut;
    const tail = masked[masked_before.len..];
    const runs_on = text_utils.endsInLineContinuation(line) or !std.mem.endsWith(u8, tail, "\n");
    const shown = text_utils.utf8PrefixByBytes(tail, text_max_bytes);
    const text = if (shown.len < tail.len)
        try alloc.print("{s}…[{d} more bytes]", .{ shown, tail.len - shown.len })
    else
        try alloc.dupe(u8, shown);
    return .{ .shown = .{ .text = text, .runs_on = runs_on } };
}

test "a stream shows each line with the lines a mask runs on from" {
    const alloc = std.testing.allocator;
    const Step = struct { line: []const u8, shown: ?[]const u8, runs_on: bool = false };
    const Case = struct { name: []const u8, steps: []const Step };
    const cases = [_]Case{
        .{ .name = "plain lines", .steps = &.{
            .{ .line = "one\n", .shown = "one\n" },
            .{ .line = "two", .shown = "two", .runs_on = true },
        } },
        .{ .name = "a password after a line continuation", .steps = &.{
            .{ .line = "mysql \\\n", .shown = "mysql \\\n", .runs_on = true },
            .{ .line = "  -pS3cretVal\n", .shown = "  -p[redacted]\n" },
            .{ .line = "next\n", .shown = "next\n" },
        } },
        .{ .name = "a quoted password that runs past its line break", .steps = &.{
            .{ .line = "mysql -p'abc\n", .shown = "mysql -p'[redacted]", .runs_on = true },
            .{ .line = "S3cretVal'\n", .shown = "'\n" },
            .{ .line = "next\n", .shown = "next\n" },
        } },
        .{ .name = "a secret-named word", .steps = &.{
            .{ .line = "ok\n", .shown = "ok\n" },
            .{ .line = "api_key=S3cretVal\n", .shown = null },
        } },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        var before: std.ArrayList(u8) = .empty;
        defer before.deinit(alloc);
        for (case.steps) |step| {
            const next = try showNextLine(alloc, before.items, step.line);
            const expected = step.shown orelse {
                try std.testing.expect(next == .cut);
                break;
            };
            try std.testing.expect(next == .shown);
            defer alloc.free(next.shown.text);
            try std.testing.expectEqualStrings(expected, next.shown.text);
            try std.testing.expectEqual(step.runs_on, next.shown.runs_on);
            if (next.shown.runs_on) try before.appendSlice(alloc, step.line) else before.clearRetainingCapacity();
        }
    }
}

test "a stream line longer than the limit ends with how many bytes it lost" {
    const alloc = std.testing.allocator;
    const line: [text_max_bytes + 10]u8 = @splat('a');
    const next = try showNextLine(alloc, "", &line);
    try std.testing.expect(next == .shown);
    defer alloc.free(next.shown.text);
    try std.testing.expect(std.mem.endsWith(u8, next.shown.text, "…[10 more bytes]"));
}

/// Free text as `maskFreeText` shows it, before its marker.
const ShownText = struct {
    /// The masked lines shown, at most `text_max_bytes`. Owned by the caller.
    text: []u8,
    cut: Cut,
    /// The bytes after `text`: masked bytes of the lines before the cut, and
    /// the text's own bytes after it.
    hidden: usize,

    const Cut = enum { none, length, secret };
};

fn showFreeText(alloc: Allocator, text: []const u8) Allocator.Error!ShownText {
    const valid = try text_utils.dupeValidUtf8(alloc, text);
    defer alloc.free(valid);
    // The cut is found on the text's own words: a display mask can rewrite a
    // span that holds one, such as a cookie header around `api_key:`.
    const secret_at = secretLineStart(valid);
    const before = valid[0..(secret_at orelse valid.len)];
    const masked = try execution_memory.maskTextForDisplay(alloc, before);
    defer alloc.free(masked);
    var kept: []const u8 = masked;
    if (secret_at != null) {
        // A mask over the whole text can span the cut, such as a key block
        // that the cut splits. The lines from where the two masks differ are
        // left out, so no part of such a span shows.
        const masked_whole = try execution_memory.maskTextForDisplay(alloc, valid);
        defer alloc.free(masked_whole);
        const same = std.mem.findDiff(u8, masked, masked_whole) orelse masked.len;
        if (same < masked.len) kept = masked[0..lineStartBefore(masked, same)];
    }
    const shown = text_utils.utf8PrefixByBytes(kept, text_max_bytes);
    const hidden = (masked.len - shown.len) + (valid.len - before.len);
    const cut: ShownText.Cut = if (shown.len < kept.len)
        .length
    else if (secret_at != null)
        .secret
    else
        .none;
    return .{ .text = try alloc.dupe(u8, shown), .cut = cut, .hidden = hidden };
}

/// The start of the line that holds `text[at]`.
fn lineStartBefore(text: []const u8, at: usize) usize {
    var start = at;
    while (start > 0) : (start -= 1) {
        if (text[start - 1] == '\n' or text[start - 1] == '\r') break;
    }
    return start;
}

/// The start of the first line of `text` that holds a secret-named word
/// (`text_utils.hasSecretKeyPart`), or null when no line does. A word is a
/// run of letters, digits, `_`, `-`, and `.`, each written as itself, as a
/// JSON `\uXXXX` escape, or as a URL `%XX` escape, so `\u0061pi_key` and
/// `api%5Fkey` name a secret.
///
/// An escape need not be one: `%4api_key` is a literal key in JSON, and
/// decoding it would read `Jpi_key`; `%4a\u0070i_key` holds a literal `%4a`
/// and a JSON escape at once; in `\\u004api\u005fkey` the first two
/// backslashes are a literal backslash, as JSON reads them, while JSON inside
/// a JSON string writes one escape with two, and each level of nesting doubles
/// every run. So the text is read once for each choice: URL escapes decoded
/// or not, and JSON escapes not decoded, decoded as JSON at nesting level 1,
/// 2, or 3 reads them (`isEscapeRun`), or decoded after any run. The earliest
/// line wins. A line ends at `\n`, `\r`, or the `\n` and `\r` escapes a JSON
/// string writes for them, so a command's JSON result cuts at its own lines.
/// At most ten linear passes, and one for text with no backslash or `%`; no
/// lookahead past an escape.
fn secretLineStart(text: []const u8) ?usize {
    // A reading that decodes an encoding differs only where the text holds
    // that encoding's first byte, so text without one skips those readings.
    const has_json_escape = std.mem.findScalar(u8, text, '\\') != null;
    const has_url_escape = std.mem.findScalar(u8, text, '%') != null;
    var earliest: ?usize = null;
    for ([_]JsonEscapes{ .as_is, .{ .level = 1 }, .{ .level = 2 }, .{ .level = 3 }, .any_run }) |json| {
        if (json != .as_is and !has_json_escape) continue;
        for ([_]bool{ false, true }) |url| {
            if (url and !has_url_escape) continue;
            const start = secretLineStartRead(text, .{ .json = json, .url = url }) orelse continue;
            earliest = @min(start, earliest orelse start);
        }
    }
    return earliest;
}

/// How one read of `secretLineStart` takes a JSON `\uXXXX` escape: as its
/// bytes, as JSON nested `level` deep reads it, or as an escape after any
/// run of backslashes.
const JsonEscapes = union(enum) { as_is, level: u6, any_run };

/// Whether a run of `run` backslashes before a `u` starts an escape in the
/// read `json`. JSON nested `level` deep writes each backslash of its own
/// text as 2^(level - 1) of them, and its own run is an escape when it is
/// odd, so the whole run must be an odd count of those units.
fn isEscapeRun(run: usize, json: JsonEscapes) bool {
    return switch (json) {
        .as_is => false,
        .any_run => true,
        .level => |level| blk: {
            const unit = @as(usize, 1) << @intCast(level - 1);
            break :blk run % unit == 0 and (run / unit) % 2 == 1;
        },
    };
}

/// Which escapes `secretLineStart` decodes in one read of the text.
const Escapes = struct { json: JsonEscapes, url: bool };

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
            at = pastNonWordByte(text, at, escapes);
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

/// Where the read goes on from a byte at `at` that starts no word byte. A
/// run of backslashes is passed at once. A read at a nesting level passes a
/// run that is no escape there whole, as its literal backslashes; other
/// reads stop at its last backslash, which can start a `\n` escape.
fn pastNonWordByte(text: []const u8, at: usize, escapes: Escapes) usize {
    if (text[at] != '\\') return at + 1;
    const run_end = backslashRunEnd(text, at);
    if (escapes.json == .level and !isEscapeRun(run_end - at, escapes.json)) return run_end;
    return @max(at + 1, run_end - 1);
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
        const value = hexValue(text[at + 1 .. at + 3]) orelse return null;
        return if (isWordByte(@intCast(value))) .{ .byte = @intCast(value), .len = 3 } else null;
    }
    if (escapes.json != .as_is and byte == '\\') {
        const run_end = backslashRunEnd(text, at);
        if (!isEscapeRun(run_end - at, escapes.json)) return null;
        if (run_end + 5 > text.len or text[run_end] != 'u') return null;
        const code = hexValue(text[run_end + 1 .. run_end + 5]) orelse return null;
        if (code >= 0x80 or !isWordByte(@intCast(code))) return null;
        return .{ .byte = @intCast(code), .len = run_end + 5 - at };
    }
    return null;
}

/// The value of `digits`, ASCII hex digits only, or null when one is not.
fn hexValue(digits: []const u8) ?u16 {
    var value: u16 = 0;
    for (digits) |digit| value = value * 16 + (std.fmt.charToDigit(digit, 16) catch return null);
    return value;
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

/// `result_text` as `result` shows it: as `maskFreeText` shows free text,
/// since a result is free text, with the secret marker after a secret cut
/// and no marker after a length cut, and the size of the whole result. It
/// is truncated when any of its bytes is not shown.
pub fn previewResult(alloc: Allocator, result_text: []const u8) Allocator.Error!ResultPreview {
    const shown = try showFreeText(alloc, result_text);
    errdefer alloc.free(shown.text);
    const text = switch (shown.cut) {
        .none, .length => shown.text,
        .secret => blk: {
            defer alloc.free(shown.text);
            break :blk try alloc.print("{s}" ++ secret_cut_marker ++ "; {d} more bytes]", .{ shown.text, shown.hidden });
        },
    };
    return .{ .text = text, .bytes = result_text.len, .truncated = shown.cut != .none };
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
    try std.testing.expectEqualStrings("{\"command\":\"…[cut before a secret-named field; 23 more bytes]\",\"token\":\"[REDACTED]\",\"n\":3,\"ok\":true,\"list\":[1,\"a\",null]}", shown);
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
    // Deep review of #5908: B3 to B6.
    "client_secret = \"\"\"\nopaque-toml-line-1\nopaque-toml-line-2\n\"\"\"\n",
    "client_secret: \"api_key: x\nopaque-inner-leak\n]\n",
    "api_key: \"x\\\nopaque-after-bs\n",
    "api_tokens:\n- opaque-seq-1\n- opaque-seq-2\n",
    "api_key: | # keep secret\n  opaque-commented-block\n",
    "\"secrets\":\n{\n  \"a\": \"opaque-wrapped-obj\"\n}\n",
    "api_token: \"ghp_123456789012345678901234567890123456:opaque-prefix-tail\"\n",
    // Deep review of #6150: B1, B2, and F1.
    "client_secret: 'part1\n  C:\\''\n  opaque-yaml-line3\n",
    "client_secret = 'part1\\\n  part2\\', \\\n  opaque-py-line3\n",
    "client_secret='abc\\', opaque-unspaced-single'\n",
    "api_key=\"abc\\\", opaque-unspaced-double\"\n",
    "  \"password\": 'it\\'s, opaque-pw',\n",
    "{\"output_delta\":\"client_secret = 'abc\\\\', opaque-cutjson'\\n",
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
    try std.testing.expectEqualStrings("{\"output\":\"ok\\n" ++ secret_cut_marker ++ "; 15 more bytes]", escaped);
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

test "boundArguments hides members named by the key rule with any separator, and a value that only begins with the mask" {
    const alloc = std.testing.allocator;
    const shown = (try boundArguments(alloc,
        \\{"x-api-key":"opaque-x1","db_passwd":"opaque-p2","private-key":"opaque-k3","awsAccessKeyId":"opaque-a4","databaseUrl":"opaque-d5","api_token":"[redacted]:opaque-tail","token":"[REDACTED]","max_tokens":12,"has_token":true,"path":"x"}
    )).?;
    defer alloc.free(shown);
    try std.testing.expect(std.mem.find(u8, shown, "opaque") == null);
    try std.testing.expectEqualStrings(
        \\{"x-api-key":"[redacted]","db_passwd":"[redacted]","private-key":"[redacted]","awsAccessKeyId":"[redacted]","databaseUrl":"[redacted]","api_token":"[redacted]","token":"[REDACTED]","max_tokens":12,"has_token":true,"path":"x"}
    , shown);
}

test "free text is cut on its own words before the display mask runs, so a mask cannot erase a secret-named word" {
    const alloc = std.testing.allocator;
    const preview = try previewResult(alloc, "head: ok\nCookie: \"sid=1; api_key: \"opaque-cookie\"\nname: demo\n");
    defer preview.deinit(alloc);
    std.testing.expect(std.mem.find(u8, preview.text, "opaque") == null) catch |err| {
        std.debug.print("leaked: {s}\n", .{preview.text});
        return err;
    };
    try std.testing.expect(std.mem.startsWith(u8, preview.text, "head: ok\n" ++ secret_cut_marker));
}

test "a length cut before the first secret-named line ends without the secret marker" {
    const alloc = std.testing.allocator;
    const text = text_utils.repeat("a", text_max_bytes + 100) ++ "\napi_key: opaque-late\n";
    const preview = try previewResult(alloc, text);
    defer preview.deinit(alloc);
    try std.testing.expectEqualStrings(text_utils.repeat("a", text_max_bytes), preview.text);
    try std.testing.expect(preview.truncated);
    const shown = try maskFreeText(alloc, text);
    defer alloc.free(shown);
    try std.testing.expectEqualStrings(text_utils.repeat("a", text_max_bytes) ++ "…[122 more bytes]", shown);
}

test "free text reads a key whose literal backslashes sit beside a real JSON escape" {
    const alloc = std.testing.allocator;
    const shapes = [_][]const u8{
        "{\"\\\\u004api\\u005fkey\": \"opaque-combo2\"}",
        "{\"%4api\\u005fkey\": \"opaque-combo1\"}",
        "{\"output_delta\":\"{\\\"\\\\\\\\u004api\\\\u005fkey\\\": \\\"opaque-combo3\\\"}\"}",
    };
    inline for (shapes) |shape| {
        const preview = try previewResult(alloc, "head: ok\n" ++ shape);
        defer preview.deinit(alloc);
        std.testing.expect(std.mem.find(u8, preview.text, "opaque") == null) catch |err| {
            std.debug.print("leaked: {s}\n", .{preview.text});
            return err;
        };
    }
}

test "showCommandResult keeps a working folder whose name holds a secret-named word" {
    const alloc = std.testing.allocator;
    const shown = (try showCommandResult(alloc, "{\"kind\":\"command\",\"command\":\"make\",\"cwd\":\"/Users/example/token-service\",\"exit_code\":0}")).?;
    defer alloc.free(shown);
    try std.testing.expectEqualStrings("{\"kind\":\"command\",\"command\":\"make\",\"cwd\":\"/Users/example/token-service\",\"exit_code\":0}", shown);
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

/// The part of a shown string before the secret cut's marker, the last one,
/// so a marker the input wrote itself does not end the check early.
fn beforeSecretCut(text: []const u8) []const u8 {
    const at = std.mem.findLast(u8, text, secret_cut_marker) orelse return text;
    return text[0..at];
}

/// Shown text holds no name or part of the key rule: on the whole string,
/// without the line scan, so a word the scan split or skipped still fails,
/// and in every escape reading the scan makes.
fn expectNoSecretWordIn(text: []const u8) !void {
    const shown = beforeSecretCut(text);
    try std.testing.expect(!text_utils.hasSecretKeyPart(shown));
    try std.testing.expect(!holdsSecretWord(shown));
}

/// Every string in `value` holds no secret-named word before its cut, as
/// `expectNoSecretWordIn` checks.
fn expectNoSecretWordShown(value: std.json.Value) !void {
    switch (value) {
        .string => |text| try expectNoSecretWordIn(text),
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
    try expectNoSecretWordIn(preview.text);
    try std.testing.expectEqual(input.len, preview.bytes);
    try expectStreamLinesShown(alloc, input);
}

/// Fuzzed bytes as a stream's lines, shown one at a time (`showNextLine`):
/// each shown line is valid UTF-8 within the cut and shows no secret-named
/// word.
fn expectStreamLinesShown(alloc: Allocator, input: []const u8) !void {
    var before: std.ArrayList(u8) = .empty;
    var rest = input;
    while (rest.len > 0) {
        const line_len = if (std.mem.findScalar(u8, rest, '\n')) |line_end| line_end + 1 else rest.len;
        const line = rest[0..line_len];
        rest = rest[line_len..];
        const next = showNextLine(alloc, before.items, line) catch return;
        const shown = switch (next) {
            .cut => return,
            .shown => |shown| shown,
        };
        try std.testing.expect(shown.text.len <= text_max_bytes + cut_marker_max_bytes);
        try std.testing.expect(std.unicode.utf8ValidateSlice(shown.text));
        try expectNoSecretWordIn(shown.text);
        if (!shown.runs_on) {
            before.clearRetainingCapacity();
        } else {
            before.appendSlice(alloc, line) catch return;
        }
    }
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
            "mysql \\\n  -pS3cretVal\nmysql -p'abc\nS3cretVal'\nplain\n",
        }) ++ @import("fuzz_corpus").ask_tool_call_json.*),
    });
}

test "every saved input of the ask_tool_call_json fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").ask_tool_call_json, fuzz_input_bytes);
}
