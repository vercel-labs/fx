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

/// A call's `arguments_json` as the JSON text of `arguments`: masked and
/// bounded in one pass for `tool_name` via `maskFreeText`, or null when they
/// are unreadable, not a JSON object, or nest deeper than
/// `json_depth.max_depth`. The caller owns the returned text.
pub fn maskArguments(alloc: Allocator, tool_name: []const u8, arguments_json: []const u8) Allocator.Error!?[]u8 {
    return execution_memory.redactObjectArgumentsJson(alloc, tool_name, arguments_json, maskFreeText);
}

/// Arguments that are already masked, as the JSON text of `arguments`: each
/// string longer than `text_max_bytes` is cut and says how much it lost.
/// Null when they are not a JSON object or nest deeper than
/// `json_depth.max_depth`: fx never echoes arguments it could not read, as
/// it keeps malformed ones out of its output and traces. The caller owns the
/// returned text.
fn boundArguments(alloc: Allocator, masked_json: []const u8) Allocator.Error!?[]u8 {
    return formatJsonObject(alloc, masked_json, writeBoundObject);
}

fn formatJsonObject(alloc: Allocator, raw_json: []const u8, comptime write_object: anytype) Allocator.Error!?[]u8 {
    if (json_depth.exceeds(raw_json)) return null;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, raw_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    write_object(alloc, &out.writer, parsed.value.object) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
    };
    return try out.toOwnedSlice();
}

fn writeBoundObject(alloc: Allocator, writer: *std.Io.Writer, object: std.json.ObjectMap) !void {
    return writeBoundValue(alloc, writer, .{ .object = object });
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
    return formatJsonObject(alloc, command_result_json, writeCommandResult);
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

/// Whether `text` holds a secret-named word, as `maskFreeText` reads words;
/// a stream that shows text a line at a time asks this of each line.
pub fn holdsSecretWord(text: []const u8) bool {
    return secretLineStart(text) != null;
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
    if (secret_at != null and masked.len > 0) {
        // A mask over the whole text can span the cut, such as a key block
        // that the cut splits. The lines from where the two masks differ are
        // left out, so no part of such a span shows.
        const masked_whole = try execution_memory.maskTextForDisplay(alloc, valid);
        defer alloc.free(masked_whole);
        const same = std.mem.findDiff(u8, masked, masked_whole) orelse masked.len;
        if (same < masked.len) kept = masked[0..lineStartBefore(masked, same)];
    }
    var shown = text_utils.utf8PrefixByBytes(kept, text_max_bytes);
    if (shown.len < kept.len) shown = shown[0 .. secretLineStart(shown) orelse shown.len];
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
/// run of letters, digits, `_`, `-`, and `.`.
///
/// The text is read each way a reader of it can decode it: as it is, after
/// one to `json_decodes_max` JSON string decodes, or with every run of
/// backslashes before `uXXXX` read as one escape (`JsonReading`); each with
/// URL `%XX` escapes decoded last or not. A decoder writes plain bytes, so a
/// byte that one decode writes, such as the `\` of `\\` or `\u005c`, the `u`
/// of `\u0075`, or the `%` of `\u0025`, starts an escape in the next decode.
/// An escape need not be one: `%4api_key` is a literal key in JSON, and in
/// `\\u004api_key` the two backslashes are one literal backslash; the reading
/// that does not decode them sees `api_key`. JSON inside a JSON string doubles
/// every backslash run, and a shell call's result writes the command's output
/// as one more JSON string, so JSON a command prints nested three levels deep
/// takes four decodes. The earliest line wins.
///
/// A line ends at `\n`, `\r`, or the `\n` and `\r` escapes one JSON decode
/// writes for them (`LineBreaks`), so a command's JSON result cuts at its own
/// lines. At most twelve linear passes: a decode differs from what it reads
/// only from the first `\` or `%` there, so a reading that shows none before
/// it ends leaves out the decodes after it.
fn secretLineStart(text: []const u8) ?usize {
    var earliest: ?usize = null;
    var decodes: u3 = 0;
    while (true) : (decodes += 1) {
        const read = secretLineStartBothWays(text, .{ .decodes = decodes });
        earliest = earlierStart(earliest, read.start);
        if (!read.showed_backslash or decodes == json_decodes_max) break;
    }
    if (std.mem.findScalar(u8, text, '\\') != null) {
        earliest = earlierStart(earliest, secretLineStartBothWays(text, .any_run).start);
    }
    return earliest;
}

fn earlierStart(a: ?usize, b: ?usize) ?usize {
    const first = a orelse return b;
    return @min(first, b orelse first);
}

/// Most JSON string decodes a reading makes: JSON nested three levels deep
/// that a command prints, in its shell call's result.
const json_decodes_max = 4;

const JsonReading = union(enum) {
    /// This many JSON string decodes, one after another; none reads the
    /// text as it is.
    decodes: u3,
    /// Each run of backslashes before `uXXXX` read as one escape, whose
    /// byte joins the word before the run.
    any_run,
};

/// What one read of the text found, and which bytes that start an escape
/// it showed before it ended.
const ReadResult = struct { start: ?usize, showed_backslash: bool, showed_percent: bool };

/// `json` read with URL escapes left as they are, and decoded when the
/// first read showed a `%`.
fn secretLineStartBothWays(text: []const u8, json: JsonReading) ReadResult {
    const plain = secretLineStartRead(text, json, false);
    if (!plain.showed_percent) return plain;
    const url = secretLineStartRead(text, json, true);
    return .{ .start = earlierStart(plain.start, url.start), .showed_backslash = plain.showed_backslash, .showed_percent = true };
}

noinline fn secretLineStartRead(text: []const u8, json: JsonReading, url: bool) ReadResult {
    var reader: Reader = .init(text, json, url);
    var breaks: LineBreaks = .init(text);
    var result: ReadResult = .{ .start = null, .showed_backslash = false, .showed_percent = false };
    var window: [text_utils.max_benign_key_bytes - 1]u8 = undefined;
    var window_len: usize = 0;
    var overflow = false;
    while (reader.next()) |read| {
        const prev_line = breaks.line_start;
        const word_byte = isWordByte(read.byte);
        if (breaks.passTo(read.at) or !word_byte) {
            if (!overflow and window_len > 0 and text_utils.hasSecretKeyPart(window[0..window_len])) {
                result.start = prev_line;
                return result;
            }
            window_len = 0;
            overflow = false;
        }
        result.showed_backslash = result.showed_backslash or read.byte == '\\';
        result.showed_percent = result.showed_percent or read.byte == '%';
        if (!word_byte) continue;
        if (window_len == if (overflow) text_utils.secret_key_word_max_bytes else window.len) {
            if (!overflow and text_utils.hasRawSecretKeyPart(window[0..window_len])) break;
            const keep = text_utils.secret_key_word_max_bytes - 1;
            @memmove(window[0..keep], window[window_len - keep .. window_len]);
            window_len = keep;
            overflow = true;
        }
        window[window_len] = read.byte;
        window_len += 1;
        if (overflow and text_utils.endsWithSecretKeyPart(window[0..window_len])) break;
    } else if (overflow or window_len == 0 or !text_utils.hasSecretKeyPart(window[0..window_len])) return result;
    result.start = breaks.line_start;
    return result;
}

/// One byte a reading shows, and where in the text its spelling starts.
const ReadByte = struct { byte: u8, at: usize };

/// The byte a reading shows for an escape of a character outside ASCII:
/// one that starts no word and no escape, as each byte of its UTF-8 does.
const non_ascii_byte: u8 = 0x80;

/// The bytes of one reading of a text, one at a time: the text goes through
/// each decode in turn, and a decode reads ahead in what the one before it
/// shows only after a `\` or `%`, at most `Decoder.ahead_max` bytes.
const Reader = struct {
    text: []const u8,
    at: usize = 0,
    decoders: [json_decodes_max + 1]Decoder = undefined,
    decoder_count: usize = 0,

    fn init(text: []const u8, json: JsonReading, url: bool) Reader {
        var reader: Reader = .{ .text = text };
        switch (json) {
            .decodes => |decodes| for (0..decodes) |_| reader.add(.json),
            .any_run => reader.add(.any_run),
        }
        if (url) reader.add(.url);
        return reader;
    }

    fn add(self: *Reader, kind: Decoder.Kind) void {
        self.decoders[self.decoder_count] = .{ .kind = kind };
        self.decoder_count += 1;
    }

    fn next(self: *Reader) ?ReadByte {
        // Each decode passes a byte that starts no escape as it is, when it
        // holds no bytes read ahead.
        if (self.at < self.text.len and self.text[self.at] != '\\' and self.text[self.at] != '%' and !self.holdsBytesAhead()) {
            defer self.at += 1;
            return .{ .byte = self.text[self.at], .at = self.at };
        }
        return self.shown(self.decoder_count);
    }

    fn holdsBytesAhead(self: *const Reader) bool {
        for (self.decoders[0..self.decoder_count]) |decoder| {
            if (decoder.ahead_len > 0) return true;
        }
        return false;
    }

    /// The next byte that the first `depth` decoders show.
    fn shown(self: *Reader, depth: usize) ?ReadByte {
        if (depth == 0) {
            if (self.at == self.text.len) return null;
            defer self.at += 1;
            return .{ .byte = self.text[self.at], .at = self.at };
        }
        const decoder = &self.decoders[depth - 1];
        while (true) {
            if (!self.readAhead(depth, 1)) return null;
            if (decoder.decodeNext(self, depth)) |read| return read;
        }
    }

    /// Reads ahead until decoder `depth` holds `count` bytes; false when the
    /// text ends first.
    fn readAhead(self: *Reader, depth: usize, count: usize) bool {
        const decoder = &self.decoders[depth - 1];
        while (decoder.ahead_len < count) {
            decoder.ahead[decoder.ahead_len] = self.shown(depth - 1) orelse return false;
            decoder.ahead_len += 1;
        }
        return true;
    }
};

/// One decode of a reading, with the bytes it has read ahead.
const Decoder = struct {
    kind: Kind,
    ahead: [ahead_max]ReadByte = undefined,
    ahead_len: usize = 0,

    const Kind = enum { json, any_run, url };
    const ahead_max = "\\u0000".len;

    /// The next byte this decode shows, from at least one byte ahead, or
    /// null when it only passed some. Reads more ahead through `reader`.
    fn decodeNext(self: *Decoder, reader: *Reader, depth: usize) ?ReadByte {
        const first = self.ahead[0];
        return switch (self.kind) {
            .json => if (first.byte == '\\') self.decodeJson(reader, depth) else self.take(1, first.byte),
            .any_run => if (first.byte == '\\') self.decodeAnyRun(reader, depth) else self.take(1, first.byte),
            .url => if (first.byte == '%') self.decodeUrl(reader, depth) else self.take(1, first.byte),
        };
    }

    /// The escape a JSON string spells from the `\` ahead. An escape that
    /// is not one stays as its bytes, as a lenient parser keeps it.
    fn decodeJson(self: *Decoder, reader: *Reader, depth: usize) ReadByte {
        if (!reader.readAhead(depth, 2)) return self.take(1, '\\');
        if (jsonEscapeByte(self.ahead[1].byte)) |byte| return self.take(2, byte);
        return self.takeUnicodeEscape(reader, depth) orelse self.take(1, '\\');
    }

    /// As `JsonReading.any_run` says: a backslash that another follows is
    /// passed, so the run's last one, with the escape after it, shows the
    /// escape's byte.
    fn decodeAnyRun(self: *Decoder, reader: *Reader, depth: usize) ?ReadByte {
        if (reader.readAhead(depth, 2) and self.ahead[1].byte == '\\') {
            _ = self.take(1, '\\');
            return null;
        }
        return self.takeUnicodeEscape(reader, depth) orelse self.take(1, '\\');
    }

    fn decodeUrl(self: *Decoder, reader: *Reader, depth: usize) ReadByte {
        if (reader.readAhead(depth, 3)) {
            const digits = [_]u8{ self.ahead[1].byte, self.ahead[2].byte };
            if (hexValue(&digits)) |value| return self.take(3, @intCast(value));
        }
        return self.take(1, '%');
    }

    /// The `\uXXXX` escape whose backslash and next byte are ahead, taken,
    /// or null when none is there.
    fn takeUnicodeEscape(self: *Decoder, reader: *Reader, depth: usize) ?ReadByte {
        if (self.ahead_len < 2 or self.ahead[1].byte != 'u' or !reader.readAhead(depth, 6)) return null;
        var digits: [4]u8 = undefined;
        for (&digits, self.ahead[2..6]) |*digit, read| digit.* = read.byte;
        const code = hexValue(&digits) orelse return null;
        return self.take(6, if (code < 0x80) @intCast(code) else non_ascii_byte);
    }

    /// `byte`, spelled by the first `len` bytes ahead, which it drops.
    fn take(self: *Decoder, len: usize, byte: u8) ReadByte {
        const at = self.ahead[0].at;
        @memmove(self.ahead[0 .. self.ahead_len - len], self.ahead[len..self.ahead_len]);
        self.ahead_len -= len;
        return .{ .byte = byte, .at = at };
    }
};

/// The byte a JSON string's two-byte escape `\` and `letter` spells, or null
/// when it spells none.
fn jsonEscapeByte(letter: u8) ?u8 {
    return switch (letter) {
        '\\', '"', '/' => letter,
        'b' => 0x08,
        'f' => 0x0c,
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        else => null,
    };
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

/// The line breaks of a text, passed in order: `\n` or `\r`, or the `\n` or
/// `\r` escape that one JSON decode writes for them, after an odd run of
/// backslashes. An even run is a literal backslash in a JSON string, such as
/// `C:\\new`, so it ends no line, and a value before it on the line of a
/// nested secret-named key does not show.
const LineBreaks = struct {
    text: []const u8,
    /// Where the line after the last break passed starts.
    line_start: usize = 0,
    /// Where the next break ends, or null when no break is left.
    next_end: ?usize,

    fn init(text: []const u8) LineBreaks {
        return .{ .text = text, .next_end = lineBreakEndFrom(text, 0) };
    }

    /// Passes each break that ends at or before `at`, and says whether it
    /// passed one.
    fn passTo(self: *LineBreaks, at: usize) bool {
        var passed = false;
        while (self.next_end) |end| {
            if (end > at) break;
            self.line_start = end;
            self.next_end = lineBreakEndFrom(self.text, end);
            passed = true;
        }
        return passed;
    }
};

/// The end of the first line break at or after `from`, which is not inside
/// a run of backslashes, or null when none is.
fn lineBreakEndFrom(text: []const u8, from: usize) ?usize {
    var at = from;
    while (at < text.len) {
        if (text[at] == '\n' or text[at] == '\r') return at + 1;
        if (text[at] != '\\') {
            at += 1;
            continue;
        }
        const run_end = backslashRunEnd(text, at);
        const escapes_break = run_end < text.len and (text[run_end] == 'n' or text[run_end] == 'r');
        if (escapes_break and (run_end - at) % 2 == 1) return run_end + 1;
        at = run_end;
    }
    return null;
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
    try std.testing.expectEqualStrings("{\"command\":\"…[cut before a secret-named field; 27 more bytes]\",\"token\":\"[REDACTED]\",\"n\":3,\"ok\":true,\"list\":[1,\"a\",null]}", shown);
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
/// value ends let through. With the cut, none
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
    "client_secret = \"\"\"\nopaque-toml-line-1\nopaque-toml-line-2\n\"\"\"\n",
    "client_secret: \"api_key: x\nopaque-inner-leak\n]\n",
    "api_key: \"x\\\nopaque-after-bs\n",
    "api_tokens:\n- opaque-seq-1\n- opaque-seq-2\n",
    "api_key: | # keep secret\n  opaque-commented-block\n",
    "\"secrets\":\n{\n  \"a\": \"opaque-wrapped-obj\"\n}\n",
    "api_token: \"ghp_123456789012345678901234567890123456:opaque-prefix-tail\"\n",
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

/// Free text and the same text in a string argument both stop before
/// `shape`'s line and show none of it.
fn expectCutBeforeShape(alloc: Allocator, comptime shape: []const u8) !void {
    const text = "head: ok\n" ++ shape;
    const preview = try previewResult(alloc, text);
    defer preview.deinit(alloc);
    try std.testing.expectStringStartsWith(preview.text, "head: ok\n" ++ secret_cut_marker);
    try std.testing.expect(std.mem.find(u8, preview.text, "opaque") == null);

    var arguments: std.Io.Writer.Allocating = .init(alloc);
    defer arguments.deinit();
    try arguments.writer.writeAll("{\"content\":");
    try text_utils.writeJsonCompact(text, &arguments.writer);
    try arguments.writer.writeByte('}');
    const shown = (try boundArguments(alloc, arguments.written())).?;
    defer alloc.free(shown);
    try std.testing.expectStringStartsWith(shown, "{\"content\":\"head: ok\\n" ++ secret_cut_marker);
    try std.testing.expect(std.mem.find(u8, shown, "opaque") == null);
}

test "free text reads a key that mixes literal backslashes with JSON escapes, at each nesting level" {
    const alloc = std.testing.allocator;
    // JSON reads `{"\\u004a\u0070i_key": 1}` as the
    // key `\u004api_key`. JSON inside a JSON string doubles each run, and its
    // own writer can spell a byte with an escape of its own, such as `\u0069`.
    const shapes = [_][]const u8{
        "{\"\\\\u004a\\u0070i_key\": \"opaque-same-enc\"}",
        "{\"output_delta\":\"{\\\"\\\\\\\\u004a\\\\u0070i_key\\\": \\\"opaque-nested-same-enc\\\"}\"}",
        "{\"output_delta\":\"{\\\"\\\\\\\\u004a\\\\u0070\\u0069_key\\\": \\\"opaque-outer-escape\\\"}\"}",
        "{\"o\":\"{\\\"p\\\":\\\"{\\\\\\\"\\\\\\\\\\\\\\\\u004a\\\\\\\\u0070i_\\u006bey\\\\\\\": \\\\\\\"opaque-level-3\\\\\\\"}\\\"}\"}",
    };
    inline for (shapes) |shape| try expectCutBeforeShape(alloc, shape);
}

test "free text reads a key whose escape the decode before it writes, as a real JSON or URL decoder does" {
    const alloc = std.testing.allocator;
    // A JSON decoder writes plain bytes, so a `\`,
    // `u`, hex digit, or `%` that one decode writes starts an escape in the
    // next one.
    const shapes = [_][]const u8{
        \\{"o":"{\"\\\u00750061pi_key\":\"opaque-syn-u\"}"}
        ,
        \\{"o":"{\"\u005cu0061pi_key\":\"opaque-syn-bs\"}"}
        ,
        \\{"o":"{\"\\u00\u00361pi_key\":\"opaque-syn-hex\"}"}
        ,
        \\{"u":"https://example.com/?api\u00255Fkey=opaque-syn-pct"}
        ,
    };
    inline for (shapes) |shape| try expectCutBeforeShape(alloc, shape);
}

test "free text reads JSON nested three levels deep inside the output envelope of a shell call" {
    const alloc = std.testing.allocator;
    // A shell call's result writes the command's
    // output as one more JSON string, which doubles every backslash run.
    const level_3 =
        \\{"o":"{\"p\":\"{\\\"\\\\\\\\u004a\\\\u0070i_\u006bey\\\": \\\"opaque-level-3\\\"}\"}"}
    ;
    var envelope: std.Io.Writer.Allocating = .init(alloc);
    defer envelope.deinit();
    try envelope.writer.writeAll("{\"state\":\"completed\",\"exit_code\":0,\"output_delta\":");
    try text_utils.writeJsonCompact("head: ok\n" ++ level_3 ++ "\n", &envelope.writer);
    try envelope.writer.writeByte('}');
    const preview = try previewResult(alloc, envelope.written());
    defer preview.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, preview.text, "opaque") == null);
    try std.testing.expectStringStartsWith(preview.text, "{\"state\":\"completed\",\"exit_code\":0,\"output_delta\":\"head: ok\\n" ++ secret_cut_marker);
}

test "a key nested two levels deep cuts its whole line, also past a doubled backslash before an n" {
    const alloc = std.testing.allocator;
    // `C:\\new` is a literal backslash in a JSON
    // string, not a line break, so the value before it is on the key's line.
    try expectCutBeforeShape(alloc,
        \\{"val":"opaque-before-winpath","p":"C:\\new","o":"{\"\\\\u004a\\u0070\u0069_key\":\"opaque-after-winpath\"}"}
    );
}

test "the scan finds a secret-named word whenever the oracle's escape readings do, for every run before each escape" {
    // Each of `a`, `p`, and `i` in `api_key` is written as itself or as an
    // escape after a run of one to eight backslashes. `a` is spelled
    // `\u004a`, so a run that leaves it literal shows the `a` that ends
    // `u004a`, and a run that decodes it shows `J`.
    const max_run = 8;
    const letters = [_][]const u8{ "a", "p", "i" };
    const escapes = [_][]const u8{ "u004a", "u0070", "u0069" };
    var buf: [128]u8 = undefined;
    for (0..max_run + 1) |run_a| for (0..max_run + 1) |run_p| for (0..max_run + 1) |run_i| {
        const runs = [_]usize{ run_a, run_p, run_i };
        @memcpy(buf[0.."x: ".len], "x: ");
        var len: usize = "x: ".len;
        for (runs, letters, escapes) |run, letter, escape| {
            if (run == 0) {
                buf[len] = letter[0];
                len += 1;
                continue;
            }
            @memset(buf[len .. len + run], '\\');
            len += run;
            @memcpy(buf[len .. len + escape.len], escape);
            len += escape.len;
        }
        @memcpy(buf[len .. len + "_key".len], "_key");
        len += "_key".len;
        const text = buf[0..len];
        if (!try escapeReadingsHoldSecretWord(std.testing.allocator, text)) continue;
        std.testing.expect(holdsSecretWord(text)) catch |err| {
            std.debug.print("missed: {s}\n", .{text});
            return err;
        };
    };
}

test "free text reads only ASCII hex digits in an escape" {
    const alloc = std.testing.allocator;
    // `std.fmt.parseInt` reads `+04a` and `0_4a`
    // as 0x4a; an escape holds four hex digits and nothing else.
    try std.testing.expectEqual(@as(?u16, null), hexValue("+04a"));
    try std.testing.expectEqual(@as(?u16, null), hexValue("0_4a"));
    try std.testing.expectEqual(@as(?u16, null), hexValue("+4"));
    try std.testing.expectEqual(@as(?u16, 0x4a), hexValue("004A"));
    try expectCutBeforeShape(alloc, "{\"\\u+04a\\u0070i_key\": \"opaque-plus\"}");
    try expectCutBeforeShape(alloc, "{\"\\u0_4a\\u0070i_key\": \"opaque-under\"}");
}

test "free text reads a key that mixes a URL escape with a JSON escape in either order" {
    const alloc = std.testing.allocator;
    try expectCutBeforeShape(alloc, "x: \\\\u004a%70i_key: opaque-reverse");
    try expectCutBeforeShape(alloc, "\\u0061pi%5Fkey=opaque-both");
    try expectCutBeforeShape(alloc, "%4a\\u0070i_key=opaque-forward");
}

test "the fuzz oracle reads escapes on its own, apart from the scan" {
    const alloc = std.testing.allocator;
    const secret = [_][]const u8{
        "api_key",
        "\\u0061pi_key",
        "%4a\\u0070i_key",
        "\\\\u004a%70i_key",
        "{\"\\\\u004a\\u0070i_key\": 1}",
        "\\\\\\\\u004a\\\\u0070\\u0069_key",
        "\\u0061pi%5Fkey",
        "\\u+04a\\u0070i_key",
        // A byte an escape wrote starts an escape in the next decode, as a
        // real decoder reads it: `\u0025` is a `%`, and `\u005c` a backslash.
        "api\\u00255Fkey",
        "\\u005cu0061pi_key",
        "\\\\\\u00750061pi_key",
        // Four decodes, as a shell call's output envelope adds one.
        "\\\\\\\\\\\\\\\\u0061pi_key",
    };
    for (secret) |text| try std.testing.expect(try escapeReadingsHoldSecretWord(alloc, text));
    const plain = [_][]const u8{
        "name: demo",
        "\\u004api",
        "%4api",
        "\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\u0061pi_key",
    };
    for (plain) |text| try std.testing.expect(!try escapeReadingsHoldSecretWord(alloc, text));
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
/// without the line scan, so a word the scan split or skipped still fails;
/// in every escape reading the scan makes; and in every escape reading of
/// the oracle's own (`escapeReadingsHoldSecretWord`), so a word the scan
/// misread still fails.
fn expectNoSecretWordIn(alloc: Allocator, text: []const u8) !void {
    const shown = beforeSecretCut(text);
    try std.testing.expect(!text_utils.hasSecretKeyPart(shown));
    try std.testing.expect(!holdsSecretWord(shown));
    const holds = escapeReadingsHoldSecretWord(alloc, shown) catch |err| switch (err) {
        // The fuzz target's fixed buffer ran out: this round checks nothing more.
        error.OutOfMemory => return,
    };
    try std.testing.expect(!holds);
}

/// Every string in `value` holds no secret-named word before its cut, as
/// `expectNoSecretWordIn` checks.
fn expectNoSecretWordShown(alloc: Allocator, value: std.json.Value) !void {
    switch (value) {
        .string => |text| try expectNoSecretWordIn(alloc, text),
        .array => |array| for (array.items) |item| try expectNoSecretWordShown(alloc, item),
        .object => |object| for (object.values()) |item| try expectNoSecretWordShown(alloc, item),
        else => {},
    }
}

test "benign_secret_words: secretLineStart keeps detokenizer.py and matches hasSecretKeyPart across 256-byte boundary" {
    const alloc = std.testing.allocator;

    const benign = [_][]const u8{
        "file=detokenizer.py",
        "detokenizer.py:12: ok",
        "\"detokenizer.py\"",
        "--model detokenizer.py",
        "https://example.com/detokenizer.py?x=1",
        "tokenizer_config.json",
        "secretary_report.txt",
    };
    for (benign) |sample| {
        std.testing.expect(!holdsSecretWord(sample)) catch |err| {
            std.debug.print("expected !holdsSecretWord({s})\n", .{sample});
            return err;
        };
        const preview = try previewResult(alloc, sample);
        defer preview.deinit(alloc);
        try std.testing.expect(!preview.truncated);
        try std.testing.expect(std.mem.find(u8, preview.text, secret_cut_marker) == null);
    }

    const mixed = "detokenizer.py\napi_token=tok_test_1";
    try std.testing.expectEqual(@as(?usize, "detokenizer.py\n".len), secretLineStart(mixed));
    const mixed_preview = try previewResult(alloc, mixed);
    defer mixed_preview.deinit(alloc);
    try std.testing.expect(mixed_preview.truncated);
    try std.testing.expect(std.mem.startsWith(u8, mixed_preview.text, "detokenizer.py\n" ++ secret_cut_marker));
    try std.testing.expect(std.mem.find(u8, mixed_preview.text, "tok_test_1") == null);

    try std.testing.expectEqual(@as(?usize, 0), secretLineStart("detoken\\nizer"));
    try std.testing.expectEqual(@as(?usize, "tokenizer\\n".len), secretLineStart("tokenizer\\ntoken"));
    const esc_preview = try previewResult(alloc, "tokenizer\\ntoken");
    defer esc_preview.deinit(alloc);
    try std.testing.expect(esc_preview.truncated);
    try std.testing.expect(std.mem.startsWith(u8, esc_preview.text, "tokenizer\\n" ++ secret_cut_marker));

    const boundary_255 = text_utils.repeat("a", 246) ++ "tokenizer";
    const boundary_256 = text_utils.repeat("a", 247) ++ "tokenizer";
    const boundary_257 = text_utils.repeat("a", 248) ++ "tokenizer";
    const boundary_258 = text_utils.repeat("a", 253) ++ "token";
    const boundary_plain = text_utils.repeat("a", 256) ++ "x";
    const boundary_key = text_utils.repeat("a", 243) ++ "tokenizer_key";
    try std.testing.expect(!holdsSecretWord(boundary_255));
    try std.testing.expect(holdsSecretWord(boundary_256));
    const boundary_256_preview = try previewResult(alloc, boundary_256);
    defer boundary_256_preview.deinit(alloc);
    try expectNoSecretWordIn(alloc, boundary_256_preview.text);
    try std.testing.expect(holdsSecretWord(boundary_257));
    try std.testing.expect(holdsSecretWord(boundary_258));
    try std.testing.expect(!holdsSecretWord(boundary_plain));
    try std.testing.expect(holdsSecretWord(boundary_key));

    const trunc_cases = [_][]const u8{
        text_utils.repeat(" ", 4091) ++ "tokenizer",
        text_utils.repeat(" ", 4090) ++ "secretary",
        text_utils.repeat(" ", 4089) ++ "%74okenizer",
    };
    for (trunc_cases) |sample| {
        const preview = try previewResult(alloc, sample);
        defer preview.deinit(alloc);
        try std.testing.expect(preview.truncated);
        try expectNoSecretWordIn(alloc, preview.text);
        const masked = try maskFreeText(alloc, sample);
        defer alloc.free(masked);
        try expectNoSecretWordIn(alloc, masked);
    }

    const trunc_multiline = "a\n" ++ text_utils.repeat(" ", 4089) ++ "tokenizer";
    const trunc_ml_preview = try previewResult(alloc, trunc_multiline);
    defer trunc_ml_preview.deinit(alloc);
    try std.testing.expect(trunc_ml_preview.truncated);
    try std.testing.expectEqualStrings("a\n", trunc_ml_preview.text);
    try expectNoSecretWordIn(alloc, trunc_ml_preview.text);
    const trunc_ml_masked = try maskFreeText(alloc, trunc_multiline);
    defer alloc.free(trunc_ml_masked);
    try std.testing.expect(std.mem.startsWith(u8, trunc_ml_masked, "a\n"));
    try expectNoSecretWordIn(alloc, trunc_ml_masked);

    const trunc_plain = text_utils.repeat("x", 4097);
    const trunc_plain_preview = try previewResult(alloc, trunc_plain);
    defer trunc_plain_preview.deinit(alloc);
    try std.testing.expect(trunc_plain_preview.truncated);
    try std.testing.expectEqualStrings(text_utils.repeat("x", 4096), trunc_plain_preview.text);
    try expectNoSecretWordIn(alloc, trunc_plain_preview.text);
    const trunc_plain_masked = try maskFreeText(alloc, trunc_plain);
    defer alloc.free(trunc_plain_masked);
    try std.testing.expect(std.mem.startsWith(u8, trunc_plain_masked, text_utils.repeat("x", 4096)));
    try expectNoSecretWordIn(alloc, trunc_plain_masked);

    const escaped_boundary_hidden = [_][]const u8{
        "\\n" ++ text_utils.repeat("a", 247) ++ "tokenizer",
        "\\r" ++ text_utils.repeat("a", 247) ++ "tokenizer",
        "\\\\\\n" ++ text_utils.repeat("a", 247) ++ "tokenizer",
        "\\n" ++ text_utils.repeat("a", 247) ++ "secretary",
        "\\n%61" ++ text_utils.repeat("a", 246) ++ "tokenizer",
    };
    for (escaped_boundary_hidden) |sample| {
        try std.testing.expect(text_utils.hasSecretKeyPart(sample));
        try std.testing.expect(holdsSecretWord(sample));
        const preview = try previewResult(alloc, sample);
        defer preview.deinit(alloc);
        try expectNoSecretWordIn(alloc, preview.text);
    }

    const escaped_boundary_benign = "\\n" ++ text_utils.repeat("a", 246) ++ "tokenizer";
    try std.testing.expect(!text_utils.hasSecretKeyPart(escaped_boundary_benign));
    try std.testing.expect(!holdsSecretWord(escaped_boundary_benign));
    const esc_benign_preview = try previewResult(alloc, escaped_boundary_benign);
    defer esc_benign_preview.deinit(alloc);
    try expectNoSecretWordIn(alloc, esc_benign_preview.text);

    try std.testing.expect(!hidesMemberValue("detokenizer", .{ .string = "gpt2" }));
    try std.testing.expect(!hidesMemberValue("tokenizer_config", .{ .string = "cfg.json" }));
    try std.testing.expect(hidesMemberValue("api_token", .{ .string = "tok_test_1" }));
    try std.testing.expect(!hidesMemberValue("max_tokens", .{ .integer = 100 }));

    const shown = (try maskArguments(alloc, "read_file", "{\"detokenizer\":\"gpt2\",\"tokenizer_config\":\"cfg.json\",\"api_token\":\"tok_test_1\",\"max_tokens\":100}")).?;
    defer alloc.free(shown);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, shown, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqualStrings("gpt2", obj.get("detokenizer").?.string);
    try std.testing.expectEqualStrings("cfg.json", obj.get("tokenizer_config").?.string);
    try std.testing.expect(std.ascii.eqlIgnoreCase(obj.get("api_token").?.string, "[redacted]"));
    try std.testing.expectEqual(@as(i64, 100), obj.get("max_tokens").?.integer);
}

test "benign_secret_words: seeded streaming scan matches hasSecretKeyPart" {
    const alloc = std.testing.allocator;
    const atoms = [_][]const u8{
        "a",
        "b",
        "_",
        "-",
        ".",
        " ",
        "\n",
        "\r",
        "\\n",
        "tokenizer",
        "detokenizer",
        "secretary",
        "token",
        "secret",
        "tokenizer_key",
        "%69",
        "\\u0069",
    };

    var prng = std.Random.DefaultPrng.init(0x2026_6019);
    const rng = prng.random();
    var buf: [320]u8 = undefined;

    for (0..2_000) |iter| {
        const target_len = switch (iter % 16) {
            0 => @as(usize, 0),
            1 => 255,
            2 => 256,
            3 => 257,
            else => rng.uintAtMost(usize, buf.len),
        };
        var len: usize = 0;
        if (iter % 8 == 4 and target_len >= 255) {
            const run = 255 + (iter % 3);
            const fill = @min(run, target_len);
            @memset(buf[0..fill], 'a');
            len = fill;
        }
        while (len < target_len) {
            const atom = atoms[rng.uintLessThan(usize, atoms.len)];
            if (len + atom.len > target_len) {
                buf[len] = 'a';
                len += 1;
                continue;
            }
            @memcpy(buf[len .. len + atom.len], atom);
            len += atom.len;
        }
        const sample = buf[0..len];

        const preview = try previewResult(alloc, sample);
        defer preview.deinit(alloc);
        try expectNoSecretWordIn(alloc, preview.text);

        var has_escape_or_break = false;
        var max_word_run: usize = 0;
        var cur_word_run: usize = 0;
        for (sample) |ch| {
            if (ch == '\\' or ch == '%' or ch == '\r' or ch == '\n') has_escape_or_break = true;
            if (isWordByte(ch)) {
                cur_word_run += 1;
                max_word_run = @max(max_word_run, cur_word_run);
            } else {
                cur_word_run = 0;
            }
        }
        if (!has_escape_or_break) {
            const expected = text_utils.hasSecretKeyPart(sample);
            const actual = holdsSecretWord(sample);
            if (max_word_run <= 255) {
                std.testing.expectEqual(expected, actual) catch |err| {
                    std.debug.print("stream fuzz iter={d} mismatch len={d} expected={} actual={} sample={s}\n", .{ iter, sample.len, expected, actual, sample });
                    return err;
                };
            } else if (expected) {
                try std.testing.expect(actual);
            }
        }
    }

    std.testing.expect(!holdsSecretWord("detokenizer.py")) catch |err| {
        std.debug.print("expected !holdsSecretWord(detokenizer.py)\n", .{});
        return err;
    };
}

/// The JSON decodes the oracle reads, as many as the scan reads.
const oracle_json_decodes = 4;

/// Whether `text` holds a name or part of the key rule in one of the
/// readings the scan must cover, written apart from the scan so that the
/// fuzz target checks it: `text` decoded as JSON zero to four times, each
/// time as a JSON parser decodes a string, then with URL escapes decoded or
/// not. Each decode writes plain bytes, so a later one reads a byte an
/// earlier one wrote as it reads any other: `\u005c` is a backslash that
/// can start the next decode's escape.
fn escapeReadingsHoldSecretWord(alloc: Allocator, text: []const u8) Allocator.Error!bool {
    const bytes = try alloc.dupe(u8, text);
    defer alloc.free(bytes);
    const url_read = try alloc.alloc(u8, text.len);
    defer alloc.free(url_read);
    var len = text.len;
    var decodes: usize = 0;
    while (true) : (decodes += 1) {
        if (text_utils.hasSecretKeyPart(bytes[0..len])) return true;
        if (text_utils.hasSecretKeyPart(oracleUrlDecode(url_read, bytes[0..len]))) return true;
        if (decodes == oracle_json_decodes) return false;
        len = oracleJsonDecode(bytes[0..len]);
    }
}

/// Decodes the JSON string escapes in `bytes` in place, as a JSON parser
/// does. An escape that is not one stays as its bytes. Returns the decoded
/// length.
fn oracleJsonDecode(bytes: []u8) usize {
    var in: usize = 0;
    var out: usize = 0;
    while (in < bytes.len) : (out += 1) {
        const spelled = oracleJsonByte(bytes[in..]);
        bytes[out] = spelled.byte;
        in += spelled.len;
    }
    return out;
}

/// The byte a JSON string spells at the start of `bytes`, which is not
/// empty, and how many bytes spell it. A control byte or a character outside
/// ASCII reads as a space, which no later decode reads otherwise.
fn oracleJsonByte(bytes: []const u8) struct { byte: u8, len: usize } {
    if (bytes[0] != '\\' or bytes.len < 2) return .{ .byte = bytes[0], .len = 1 };
    switch (bytes[1]) {
        '\\', '"', '/' => return .{ .byte = bytes[1], .len = 2 },
        'b', 'f', 'n', 'r', 't' => return .{ .byte = ' ', .len = 2 },
        else => {},
    }
    const code = if (bytes[1] == 'u' and bytes.len >= 6) oracleHex(bytes[2..6]) else null;
    if (code) |value| return .{ .byte = if (value < 0x80) @intCast(value) else ' ', .len = 6 };
    return .{ .byte = '\\', .len = 1 };
}

/// `bytes` with each URL `%XX` escape that spells a word byte decoded, and
/// any other escape read as a space, written to `out`.
fn oracleUrlDecode(out: []u8, bytes: []const u8) []const u8 {
    var in: usize = 0;
    var len: usize = 0;
    while (in < bytes.len) : (len += 1) {
        const value = if (bytes[in] == '%' and in + 3 <= bytes.len) oracleHex(bytes[in + 1 .. in + 3]) else null;
        if (value) |byte| {
            out[len] = if (isWordByte(@intCast(byte))) @intCast(byte) else ' ';
            in += 3;
        } else {
            out[len] = bytes[in];
            in += 1;
        }
    }
    return out[0..len];
}

fn oracleHex(digits: []const u8) ?u16 {
    for (digits) |digit| if (!std.ascii.isHex(digit)) return null;
    return std.fmt.parseInt(u16, digits, 16) catch null;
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
        try expectNoSecretWordShown(alloc, parsed);
    }
    const preview = previewResult(alloc, input) catch return;
    try std.testing.expect(preview.text.len <= text_max_bytes + cut_marker_max_bytes);
    try std.testing.expect(std.unicode.utf8ValidateSlice(preview.text));
    try expectNoSecretWordIn(alloc, preview.text);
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
            "{\"o\":\"{\\\"\\\\\\\\u004a\\\\u0070\\u0069_key\\\": \\\"v\\\"}\"}",
            "x: \\\\u004a%70i_key: v\n\\u+04a\\u0070i_key: w",
            \\{"o":"{\"\\\u00750061pi_key\":\"v\",\"u\":\"a?api\u00255Fkey=w\"}"}
            ,
            \\{"v":"x","p":"C:\\new","o":"{\"\u005cu0061pi_key\":\"y\"}"}
            ,
        }) ++ @import("fuzz_corpus").ask_tool_call_json.*),
    });
}

test "every saved input of the ask_tool_call_json fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").ask_tool_call_json, fuzz_input_bytes);
}

test "maskArguments matches showCommandResult hidden byte counts and preserves credential rules" {
    const debug_trace = @import("../shared/debug_trace.zig");
    const url_reader = @import("../shared/url_reader.zig");
    const alloc = std.testing.allocator;
    const Helper = struct {
        fn commandField(a: Allocator, json_text: []const u8) ![]u8 {
            const parsed = try std.json.parseFromSlice(std.json.Value, a, json_text, .{});
            defer parsed.deinit();
            return a.dupe(u8, parsed.value.object.get("command").?.string);
        }

        fn fieldString(a: Allocator, json_text: []const u8, key: []const u8) ![]u8 {
            const parsed = try std.json.parseFromSlice(std.json.Value, a, json_text, .{});
            defer parsed.deinit();
            return a.dupe(u8, parsed.value.object.get(key).?.string);
        }

        fn expectCommandAligned(a: Allocator, command: []const u8, expected: ?[]const u8) !void {
            const args_raw = try a.print("{{\"command\":{f}}}", .{std.json.fmt(command, .{})});
            defer a.free(args_raw);
            const res_raw = try a.print("{{\"kind\":\"command\",\"command\":{f},\"cwd\":\"/tmp\",\"exit_code\":0,\"timed_out\":false}}", .{std.json.fmt(command, .{})});
            defer a.free(res_raw);
            const args_shown = (try maskArguments(a, "shell", args_raw)) orelse return error.TestUnexpectedResult;
            defer a.free(args_shown);
            const res_shown = (try showCommandResult(a, res_raw)) orelse return error.TestUnexpectedResult;
            defer a.free(res_shown);
            const args_cmd = try commandField(a, args_shown);
            defer a.free(args_cmd);
            const res_cmd = try commandField(a, res_shown);
            defer a.free(res_cmd);
            try std.testing.expectEqualStrings(res_cmd, args_cmd);
            if (expected) |want| try std.testing.expectEqualStrings(want, args_cmd);
        }
    };

    // Short and long shell commands keep exact hidden byte counts matching showCommandResult.
    const val30 = "synthValue0123456789abcdefghij";
    comptime std.debug.assert(val30.len == 30);
    const short_cmd = "API_KEY=" ++ val30 ++ " printf ok";
    const long_30_cmd = "# " ++ text_utils.repeat("x", 4100) ++ "\nAPI_KEY=" ++ val30 ++ " printf ok";
    const long_2_cmd = "# " ++ text_utils.repeat("x", 4100) ++ "\nAPI_KEY=ab printf ok";
    try Helper.expectCommandAligned(alloc, short_cmd, secret_cut_marker ++ "; 48 more bytes]");
    try Helper.expectCommandAligned(alloc, long_30_cmd, long_30_cmd[0..text_max_bytes] ++ "…[55 more bytes]");
    try Helper.expectCommandAligned(alloc, long_2_cmd, long_2_cmd[0..text_max_bytes] ++ "…[27 more bytes]");

    // A quoted cookie header containing api_key is cut before masking can rewrite the key name.
    const cookie_text = "Cookie: \"sid=1; api_key: \"opaque-cookie-val\"\nname: demo";
    const cookie_shell_raw = try alloc.print("{{\"command\":{f}}}", .{std.json.fmt(cookie_text, .{})});
    defer alloc.free(cookie_shell_raw);
    const cookie_shell_shown = (try maskArguments(alloc, "shell", cookie_shell_raw)) orelse return error.TestUnexpectedResult;
    defer alloc.free(cookie_shell_shown);
    try std.testing.expect(std.mem.find(u8, cookie_shell_shown, "opaque-cookie-val") == null);
    try Helper.expectCommandAligned(alloc, cookie_text, null);

    const cookie_fetch_raw = try alloc.print("{{\"url\":\"https://example.com/ok\",\"prompt\":{f}}}", .{std.json.fmt(cookie_text, .{})});
    defer alloc.free(cookie_fetch_raw);
    const cookie_fetch_shown = (try maskArguments(alloc, "web_fetch", cookie_fetch_raw)) orelse return error.TestUnexpectedResult;
    defer alloc.free(cookie_fetch_shown);
    try std.testing.expect(std.mem.find(u8, cookie_fetch_shown, "opaque-cookie-val") == null);
    const cookie_prompt = try Helper.fieldString(alloc, cookie_fetch_shown, "prompt");
    defer alloc.free(cookie_prompt);
    try std.testing.expect(std.mem.startsWith(u8, cookie_prompt, secret_cut_marker));

    // All six credential argument keys remain uppercase [REDACTED].
    const creds_raw =
        \\{"authorization":"opaque-auth-val","cookie":"opaque-cookie-hdr","set_cookie":"opaque-set-cookie","setcookie":"opaque-setcookie","credential":"opaque-cred-val","credentials":"opaque-creds-val"}
    ;
    const creds_shown = (try maskArguments(alloc, "read_file", creds_raw)) orelse return error.TestUnexpectedResult;
    defer alloc.free(creds_shown);
    try std.testing.expect(std.mem.find(u8, creds_shown, "opaque") == null);
    for ([_][]const u8{ "authorization", "cookie", "set_cookie", "setcookie", "credential", "credentials" }) |key| {
        const value = try Helper.fieldString(alloc, creds_shown, key);
        defer alloc.free(value);
        try std.testing.expectEqualStrings("[REDACTED]", value);
    }

    // web_fetch non-http URLs, secret-named hosts, non-string URLs, and over-limit URLs stay hidden and bounded.
    const non_http = (try maskArguments(alloc, "web_fetch", "{\"url\":\"ftp://user:opaque-ftp@example.com/x\"}")) orelse return error.TestUnexpectedResult;
    defer alloc.free(non_http);
    try std.testing.expect(std.mem.find(u8, non_http, "opaque-ftp") == null);
    const non_http_url = try Helper.fieldString(alloc, non_http, "url");
    defer alloc.free(non_http_url);
    try std.testing.expectEqualStrings(url_reader.unreadable_text, non_http_url);

    const host_secret = (try maskArguments(alloc, "web_fetch", "{\"url\":\"https://token.example.com/x\"}")) orelse return error.TestUnexpectedResult;
    defer alloc.free(host_secret);
    try std.testing.expect(std.mem.find(u8, host_secret, "example.com") == null);
    const host_url = try Helper.fieldString(alloc, host_secret, "url");
    defer alloc.free(host_url);
    try std.testing.expect(std.mem.eql(u8, host_url, url_reader.unreadable_text) or std.mem.startsWith(u8, host_url, secret_cut_marker));

    const non_str = (try maskArguments(alloc, "web_fetch", "{\"url\":[\"opaque-secret\"]}")) orelse return error.TestUnexpectedResult;
    defer alloc.free(non_str);
    try std.testing.expect(std.mem.find(u8, non_str, "opaque-secret") == null);
    const non_str_url = try Helper.fieldString(alloc, non_str, "url");
    defer alloc.free(non_str_url);
    try std.testing.expectEqualStrings(url_reader.unreadable_text, non_str_url);

    const long_url_raw = "{\"url\":\"https://example.com/" ++ text_utils.repeat("a", 4200) ++ "\"}";
    const long_url_shown = (try maskArguments(alloc, "web_fetch", long_url_raw)) orelse return error.TestUnexpectedResult;
    defer alloc.free(long_url_shown);
    const long_url_val = try Helper.fieldString(alloc, long_url_shown, "url");
    defer alloc.free(long_url_val);
    try std.testing.expect(long_url_val.len <= text_max_bytes + cut_marker_max_bytes);
    try std.testing.expect(std.mem.endsWith(u8, long_url_val, "…[124 more bytes]"));

    // toolbox nested JSON-string arguments stay hidden and bounded once; unread nested arguments fall back to [redacted URL].
    const inner_fetch = "{\"url\":\"https://alice:opaque-url-pw@example.com/a\",\"prompt\":\"x-api-key: opaque-nested\"}";
    const tb_nested_raw = try alloc.print("{{\"run\":\"web_fetch\",\"arguments\":{f}}}", .{std.json.fmt(inner_fetch, .{})});
    defer alloc.free(tb_nested_raw);
    const tb_nested_shown = (try maskArguments(alloc, "toolbox", tb_nested_raw)) orelse return error.TestUnexpectedResult;
    defer alloc.free(tb_nested_shown);
    try std.testing.expect(std.mem.find(u8, tb_nested_shown, "opaque-url-pw") == null);
    try std.testing.expect(std.mem.find(u8, tb_nested_shown, "opaque-nested") == null);
    const tb_nested_args = try Helper.fieldString(alloc, tb_nested_shown, "arguments");
    defer alloc.free(tb_nested_args);
    try std.testing.expectEqualStrings(
        "{\"url\":\"https://[redacted]@example.com/a\",\"prompt\":\"" ++ secret_cut_marker ++ "; 24 more bytes]\"}",
        tb_nested_args,
    );

    const inner_long = "{\"url\":\"https://example.com/" ++ text_utils.repeat("a", 4200) ++ "\"}";
    const tb_long_raw = try alloc.print("{{\"run\":\"web_fetch\",\"arguments\":{f}}}", .{std.json.fmt(inner_long, .{})});
    defer alloc.free(tb_long_raw);
    const tb_long_shown = (try maskArguments(alloc, "toolbox", tb_long_raw)) orelse return error.TestUnexpectedResult;
    defer alloc.free(tb_long_shown);
    const tb_long_args = try Helper.fieldString(alloc, tb_long_shown, "arguments");
    defer alloc.free(tb_long_args);
    try std.testing.expect(tb_long_args.len <= text_max_bytes + cut_marker_max_bytes);
    const tb_long_url = try Helper.fieldString(alloc, tb_long_args, "url");
    defer alloc.free(tb_long_url);
    try std.testing.expect(std.mem.startsWith(u8, tb_long_url, "https://example.com/"));
    try std.testing.expect(std.mem.endsWith(u8, tb_long_url, "…[124 more bytes]"));
    try std.testing.expectEqual(text_max_bytes + "…[124 more bytes]".len, tb_long_url.len);

    // Two-layer stringified toolbox -> toolbox -> web_fetch succeeds and masks the inner URL.
    const tb_two_l2 = "{\"url\":\"https://alice:opaque-two@example.com/a\"}";
    const tb_two_l1 = try alloc.print("{{\"run\":\"web_fetch\",\"arguments\":{f}}}", .{std.json.fmt(tb_two_l2, .{})});
    defer alloc.free(tb_two_l1);
    const tb_two_raw = try alloc.print("{{\"run\":\"toolbox\",\"arguments\":{f}}}", .{std.json.fmt(tb_two_l1, .{})});
    defer alloc.free(tb_two_raw);
    const tb_two_shown = (try maskArguments(alloc, "toolbox", tb_two_raw)) orelse return error.TestUnexpectedResult;
    defer alloc.free(tb_two_shown);
    try std.testing.expect(std.mem.find(u8, tb_two_shown, "opaque-two") == null);
    const tb_two_a1 = try Helper.fieldString(alloc, tb_two_shown, "arguments");
    defer alloc.free(tb_two_a1);
    const tb_two_a2 = try Helper.fieldString(alloc, tb_two_a1, "arguments");
    defer alloc.free(tb_two_a2);
    const tb_two_url = try Helper.fieldString(alloc, tb_two_a2, "url");
    defer alloc.free(tb_two_url);
    try std.testing.expectEqualStrings("https://[redacted]@example.com/a", tb_two_url);

    // Mixed object and stringified toolbox nesting shares json_depth.max_depth: 33 + 31 fits, 33 + 32 falls back.
    const mixed_inner_ok = text_utils.repeat("{\"run\":\"toolbox\",\"arguments\":", 29) ++
        "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"https://alice:opaque-fit@example.com/a\"}}" ++
        text_utils.repeat("}", 29);
    const mixed_ok_raw = try alloc.print("{s}{f}{s}", .{
        text_utils.repeat("{\"run\":\"toolbox\",\"arguments\":", 33),
        std.json.fmt(mixed_inner_ok, .{}),
        text_utils.repeat("}", 33),
    });
    defer alloc.free(mixed_ok_raw);
    const mixed_ok_shown = (try maskArguments(alloc, "toolbox", mixed_ok_raw)) orelse return error.TestUnexpectedResult;
    defer alloc.free(mixed_ok_shown);
    try std.testing.expect(std.mem.find(u8, mixed_ok_shown, "opaque-fit") == null);
    const mixed_ok_parsed = try std.json.parseFromSlice(std.json.Value, alloc, mixed_ok_shown, .{});
    defer mixed_ok_parsed.deinit();
    var mixed_ok_cur = mixed_ok_parsed.value;
    for (0..33) |_| mixed_ok_cur = mixed_ok_cur.object.get("arguments").?;
    try std.testing.expect(!std.mem.eql(u8, mixed_ok_cur.string, url_reader.unreadable_text));
    try std.testing.expect(std.mem.find(u8, mixed_ok_cur.string, "https://[redacted]@example.com/a") != null);

    const mixed_inner_deep = text_utils.repeat("{\"run\":\"toolbox\",\"arguments\":", 30) ++
        "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"https://alice:opaque-deep@example.com/a\"}}" ++
        text_utils.repeat("}", 30);
    const mixed_deep_raw = try alloc.print("{s}{f}{s}", .{
        text_utils.repeat("{\"run\":\"toolbox\",\"arguments\":", 33),
        std.json.fmt(mixed_inner_deep, .{}),
        text_utils.repeat("}", 33),
    });
    defer alloc.free(mixed_deep_raw);
    const mixed_deep_shown = (try maskArguments(alloc, "toolbox", mixed_deep_raw)) orelse return error.TestUnexpectedResult;
    defer alloc.free(mixed_deep_shown);
    try std.testing.expect(std.mem.find(u8, mixed_deep_shown, "opaque-deep") == null);
    const mixed_deep_parsed = try std.json.parseFromSlice(std.json.Value, alloc, mixed_deep_shown, .{});
    defer mixed_deep_parsed.deinit();
    var mixed_deep_cur = mixed_deep_parsed.value;
    for (0..33) |_| mixed_deep_cur = mixed_deep_cur.object.get("arguments").?;
    try std.testing.expectEqualStrings(url_reader.unreadable_text, mixed_deep_cur.string);

    const tb_unread_inner = (try maskArguments(alloc, "toolbox", "{\"run\":\"web_fetch\",\"arguments\":\"not-json\"}")) orelse return error.TestUnexpectedResult;
    defer alloc.free(tb_unread_inner);
    const tb_unread_val = try Helper.fieldString(alloc, tb_unread_inner, "arguments");
    defer alloc.free(tb_unread_val);
    try std.testing.expectEqualStrings(url_reader.unreadable_text, tb_unread_val);

    try std.testing.expect(try maskArguments(alloc, "toolbox", "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"https://alice:opaque-top@example.com\"") == null);

    // Depth past json_depth.max_depth, non-object JSON, malformed JSON, and duplicate keys return null.
    const deep = text_utils.repeat("{\"a\":", json_depth.max_depth + 1) ++ "1" ++ text_utils.repeat("}", json_depth.max_depth + 1);
    const deep_tb = "{\"run\":\"web_fetch\",\"arguments\":" ++ deep ++ "}";
    try std.testing.expect(try maskArguments(alloc, "shell", deep) == null);
    try std.testing.expect(try maskArguments(alloc, "toolbox", deep) == null);
    try std.testing.expect(try maskArguments(alloc, "toolbox", deep_tb) == null);
    for ([_][]const u8{ "[1,2]", "\"text\"", "42", "true", "{\"a\":", "{\"api_key\":\"a\",\"api_key\":\"b\"}" }) |raw| {
        try std.testing.expect(try maskArguments(alloc, "shell", raw) == null);
    }

    // Cutting at offset 0 skips whole-text display masking and emits no secret_redacted_v1 trace event.
    var trace = try debug_trace.TestTraceFile.start(alloc, "mask-free-zero.log", "core");
    defer trace.deinit(alloc);
    const zero_shown = try maskFreeText(alloc, "API_KEY=synth-value-12345");
    defer alloc.free(zero_shown);
    try std.testing.expectEqualStrings(secret_cut_marker ++ "; 25 more bytes]", zero_shown);
    const log = try trace.finish(alloc, 64 * 1024);
    defer alloc.free(log);
    errdefer std.debug.print("unexpected trace: {s}\n", .{log});
    try std.testing.expect(std.mem.find(u8, log, "secret_redacted_v1") == null);
}

test "maskArguments fuzz matches showCommandResult and never leaks cut values" {
    var prng = std.Random.DefaultPrng.init(0x4a7b_2c91);
    const rand = prng.random();
    const alphabet = "0123456789abcdefghjkmnpqrstvwxyz";
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var iter: usize = 0;
    while (iter < 500) : (iter += 1) {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();

        const prefix_bucket = rand.uintLessThan(u8, 4);
        const prefix_len: usize = switch (prefix_bucket) {
            0 => 0,
            1 => rand.intRangeAtMost(usize, 1, 64),
            2 => rand.intRangeAtMost(usize, text_max_bytes - 48, text_max_bytes + 48),
            else => rand.intRangeAtMost(usize, 0, 4300),
        };
        const val_len = rand.intRangeAtMost(usize, 1, 60);
        const val = try arena.alloc(u8, val_len);
        for (val) |*b| b.* = alphabet[rand.uintLessThan(usize, alphabet.len)];
        if (val_len >= 12) @memcpy(val[0..4], "zQ9m");

        var cmd: std.ArrayList(u8) = .empty;
        if (prefix_len > 0) {
            var p: usize = 0;
            while (p < prefix_len) : (p += 1) {
                const c: u8 = switch (rand.uintLessThan(u8, 16)) {
                    0 => ' ',
                    1 => '\n',
                    else => 'x',
                };
                try cmd.append(arena, c);
            }
        }

        const kind = rand.uintLessThan(u8, 4);
        var forbidden_tok: ?[]const u8 = null;
        var forbidden_val: ?[]const u8 = null;
        switch (kind) {
            0 => {
                if (prefix_len > 0) try cmd.append(arena, if (rand.boolean()) '\n' else ' ');
                try cmd.appendSlice(arena, "API_KEY=");
                try cmd.appendSlice(arena, val);
                try cmd.appendSlice(arena, " printf ok");
                if (val_len >= 12) forbidden_val = val;
            },
            1 => {
                if (prefix_len > 0) try cmd.append(arena, '\n');
                const q: u8 = if (rand.boolean()) '\'' else '"';
                try cmd.appendSlice(arena, "API_KEY=");
                try cmd.append(arena, q);
                try cmd.appendSlice(arena, val);
                try cmd.append(arena, q);
                try cmd.appendSlice(arena, " printf ok");
                if (val_len >= 12) forbidden_val = val;
            },
            2 => {
                if (prefix_len > 0) try cmd.append(arena, if (rand.boolean()) '\n' else ' ');
                const body_len = rand.intRangeAtMost(usize, 24, 40);
                const body = try arena.alloc(u8, body_len);
                for (body) |*b| b.* = alphabet[rand.uintLessThan(usize, alphabet.len)];
                @memcpy(body[0..4], "tK8v");
                try cmd.appendSlice(arena, "sk-proj-FAKE");
                try cmd.appendSlice(arena, body);
                forbidden_tok = body;
                if (rand.boolean()) {
                    try cmd.appendSlice(arena, "\nAPI_KEY=");
                    try cmd.appendSlice(arena, val);
                    if (val_len >= 12) forbidden_val = val;
                }
            },
            else => {
                if (prefix_len > 0) try cmd.append(arena, '\n');
                try cmd.appendSlice(arena, "Cookie: \"sid=1; api_key: \"");
                try cmd.appendSlice(arena, val);
                try cmd.appendSlice(arena, "\"\nname: demo");
                if (val_len >= 12) forbidden_val = val;
            },
        }

        const args_raw = try arena.print("{{\"command\":{f}}}", .{std.json.fmt(cmd.items, .{})});
        const res_raw = try arena.print("{{\"kind\":\"command\",\"command\":{f},\"cwd\":\"/tmp\",\"exit_code\":0,\"timed_out\":false}}", .{std.json.fmt(cmd.items, .{})});
        const args_shown = (try maskArguments(arena, "shell", args_raw)) orelse return error.TestUnexpectedResult;
        const res_shown = (try showCommandResult(arena, res_raw)) orelse return error.TestUnexpectedResult;
        const args_parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, args_shown, .{});
        const res_parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, res_shown, .{});
        const args_cmd = args_parsed.object.get("command").?.string;
        const res_cmd = res_parsed.object.get("command").?.string;
        errdefer std.debug.print("iter={d} kind={d} prefix_len={d} val_len={d}\n", .{ iter, kind, prefix_len, val_len });
        try std.testing.expectEqualStrings(res_cmd, args_cmd);
        try std.testing.expect(args_cmd.len <= text_max_bytes + cut_marker_max_bytes);
        try std.testing.expect(std.unicode.utf8ValidateSlice(args_cmd));
        if (forbidden_val) |needle| try std.testing.expect(std.mem.find(u8, args_cmd, needle) == null);
        if (forbidden_tok) |needle| try std.testing.expect(std.mem.find(u8, args_cmd, needle) == null);
    }
}
